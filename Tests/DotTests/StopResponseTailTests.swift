import AppKit
import DotCore
import XCTest
import os
@testable import Dot

/// The stop's tail, prepared where the app prepares it.
///
/// A stop hands its transcribe step the take and the range still owed; the
/// copy of the range, the room-tone trim and the segment count run off the
/// main actor. These tests hold that work to the algorithm it replaced and
/// prove the main actor keeps answering while a slow trim is running.
@MainActor
final class StopResponseTailTests: XCTestCase {
    /// A provider that answers like a service and keeps every WAV it was sent.
    private final class CapturingProvider: Provider, @unchecked Sendable {
        let id = "capturing"
        let displayName = "Capturing"
        private let lock = NSLock()
        private var wavs: [Data] = []

        var captured: [Data] { lock.withLock { wavs } }

        func isAvailable() async -> Bool { true }

        func transcribe(wav: Data, model: String?, language: String?) async throws -> String {
            lock.withLock { wavs.append(wav) }
            return "words"
        }
    }

    /// A meeting point between the thread doing the work and the main actor.
    private final class Signal: @unchecked Sendable {
        private let lock = NSLock()
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var fired = false

        func fire() {
            lock.lock()
            fired = true
            let pending = continuations
            continuations.removeAll()
            lock.unlock()
            for continuation in pending { continuation.resume() }
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if fired {
                    lock.unlock()
                    continuation.resume()
                } else {
                    continuations.append(continuation)
                    lock.unlock()
                }
            }
        }
    }

    /// Instants recorded on the thread doing the work, read on the main actor.
    private final class Instants: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: ContinuousClock.Instant] = [:]

        func set(_ name: String, _ instant: ContinuousClock.Instant = .now) {
            lock.withLock { values[name] = instant }
        }

        func get(_ name: String) -> ContinuousClock.Instant? {
            lock.withLock { values[name] }
        }
    }

    /// What a stop delivered, recorded on the main actor.
    private final class Deliveries {
        var texts: [String] = []
    }

    // MARK: - The fixed clip

    /// A stretch of a square wave at a known level, so every frame measures
    /// the level it was built at.
    private static func tone(seconds: Double, dbfs: Double) -> [Int16] {
        let amplitude = Int16((32_768 * pow(10, dbfs / 20)).rounded())
        let count = Int(seconds * Double(WAVSpec.sampleRate))
        return (0..<count).map { $0.isMultiple(of: 2) ? amplitude : -amplitude }
    }

    /// A stretch of digital silence, as a muted input records it.
    private static func silence(seconds: Double) -> [Int16] {
        [Int16](repeating: 0, count: Int(seconds * Double(WAVSpec.sampleRate)))
    }

    /// Room tone, two speech bursts with a pause between them, then room tone.
    ///
    /// 1.2 s of room tone at -58 dBFS, 0.8 s of speech at -18 dBFS, 1.0 s of
    /// digital silence, 0.6 s of speech at -20 dBFS and 1.4 s of room tone at
    /// -60 dBFS: 5.0 s, 80 000 samples.
    private static func burstClip() -> [Int16] {
        tone(seconds: 1.2, dbfs: -58)
            + tone(seconds: 0.8, dbfs: -18)
            + silence(seconds: 1.0)
            + tone(seconds: 0.6, dbfs: -20)
            + tone(seconds: 1.4, dbfs: -60)
    }

    /// The stop's plan as the main actor computed it before the tail was
    /// prepared off it: trim the whole piece, then count the segments.
    private static func originalPlannedSegments(
        samples: [Int16],
        noiseFloorDBFS: Double?,
        maxSegmentSeconds: Int
    ) -> Int {
        guard let noiseFloorDBFS else {
            return Segmenter.segmentCount(samples: samples.count, seconds: maxSegmentSeconds)
        }
        let trim = SilenceTrim.trim(samples, noiseFloorDBFS: noiseFloorDBFS)
        return Segmenter.segmentCount(samples: trim.range.count, seconds: maxSegmentSeconds)
    }

    /// Where each WAV sits in the trimmed audio, in samples.
    private static func segmentRanges(of wavs: [Data]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var cursor = 0
        for wav in wavs {
            let frames = (try? WAVWriter.parse(wav))?.frames ?? 0
            ranges.append(cursor..<(cursor + frames))
            cursor += frames
        }
        return ranges
    }

    /// The host's one-minute load average.
    private static func oneMinuteLoad() -> Double {
        var averages = [Double](repeating: 0, count: 3)
        let count = getloadavg(&averages, 3)
        return count > 0 ? averages[0] : 0
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds)
        return Int((seconds * 1000 + attoseconds / 1e15).rounded())
    }

    // MARK: - The work matches the synchronous stop path

    /// The prepared tail is the old synchronous stop path, byte for byte.
    ///
    /// One fixed clip with speech bursts and silence is prepared for several
    /// tails and room floors. The result has to match the stop as it ran on
    /// the main actor: the same copied samples, the same announced plan, and
    /// the WAVs the provider receives are byte-identical with the same segment
    /// ranges.
    func testThePreparedTailMatchesTheOldSynchronousStopPath() async throws {
        let clip = Self.burstClip()
        let maxSegmentSeconds = 2
        let floors: [Double?] = [-58, nil, -90]
        for floor in floors {
            for range in [0..<clip.count, (clip.count / 3)..<clip.count] {
                let label = "floor \(String(describing: floor)), range \(range)"
                let oldPiece = Array(clip[range])
                let oldSegments = Self.originalPlannedSegments(
                    samples: oldPiece,
                    noiseFloorDBFS: floor,
                    maxSegmentSeconds: maxSegmentSeconds
                )

                let tail = await StopTailWork.prepare(
                    StopTailRequest(samples: clip, range: range),
                    noiseFloorDBFS: floor,
                    maxSegmentSeconds: maxSegmentSeconds
                )

                XCTAssertEqual(
                    tail.samples,
                    oldPiece,
                    "the copied tail differs from the synchronous copy at \(label)"
                )
                XCTAssertEqual(
                    tail.segments,
                    oldSegments,
                    "the announced plan differs from the synchronous plan at \(label)"
                )

                let oldProvider = CapturingProvider()
                let oldReport = try await Transcriber.transcribe(
                    samples: oldPiece,
                    provider: oldProvider,
                    noiseFloorDBFS: floor,
                    maxSegmentSeconds: maxSegmentSeconds
                )
                let newProvider = CapturingProvider()
                let newReport = try await Transcriber.transcribe(
                    samples: tail.samples,
                    provider: newProvider,
                    noiseFloorDBFS: floor,
                    maxSegmentSeconds: maxSegmentSeconds
                )

                XCTAssertEqual(
                    newReport.total,
                    tail.segments,
                    "the announced plan does not name the requests that were made at \(label)"
                )
                XCTAssertEqual(newReport.total, oldReport.total, "the segment count differs at \(label)")
                XCTAssertEqual(
                    newProvider.captured,
                    oldProvider.captured,
                    "the WAV bytes differ from the synchronous path at \(label)"
                )
                let newRanges = Self.segmentRanges(of: newProvider.captured)
                XCTAssertEqual(
                    newRanges,
                    Self.segmentRanges(of: oldProvider.captured),
                    "the segment ranges differ at \(label)"
                )

                // What was sent is the audio the trimmer kept, cut at the same
                // edges: the trim is the one the synchronous path measured.
                let sent = newRanges.last?.upperBound ?? 0
                if let floor {
                    let trim = SilenceTrim.trim(oldPiece, noiseFloorDBFS: floor)
                    XCTAssertEqual(
                        sent,
                        trim.range.count,
                        "the sent audio is not the range the trimmer kept at \(label)"
                    )
                } else {
                    XCTAssertEqual(sent, oldPiece.count, "an untrimmed stop sent fewer samples at \(label)")
                }
            }
        }
    }

    // MARK: - The uncovered tail is scanned off the main actor

    /// The uncovered-speech scan as the main actor computed it before the
    /// scan moved: the uncovered tail in 256-sample frames, the first frame
    /// over the speech floor answering `true`.
    private static func referenceUncoveredHasSpeech(
        in samples: [Int16],
        uncoveredCount: Int
    ) -> Bool {
        guard uncoveredCount > 0 else { return false }
        let start = max(0, samples.count - uncoveredCount)
        guard start < samples.count else { return false }
        let hop = 256
        let frames = uncoveredCount / hop
        guard frames > 0 else { return false }
        var maxRMS = 0.0
        for f in 0..<frames {
            var sumSq = 0.0
            let fStart = start + f * hop
            for i in fStart..<(fStart + hop) {
                let s = Double(samples[i]) / 32768.0
                sumSq += s * s
            }
            let rms = sqrt(sumSq / Double(hop))
            if rms > maxRMS { maxRMS = rms }
            if maxRMS > 0.015 { return true }
        }
        return false
    }

    /// The off-main scan answers exactly what the synchronous scan answered.
    ///
    /// The take is the burst clip and the burst clip followed by two seconds of
    /// digital silence, scanned for tails that hold speech, tails that hold
    /// only silence, tails shorter than one 256-sample frame and tails that
    /// cover the whole take. The answer decides whether the stop reuses the
    /// live candidate and how much trailing audio it tolerates, so an equal
    /// answer is the same decision.
    func testTheUncoveredSpeechScanMatchesTheSynchronousScan() async {
        let clip = Self.burstClip()
        var silenced = clip
        silenced.append(contentsOf: Self.silence(seconds: 2))
        var seenTrue = 0
        var seenFalse = 0
        for samples in [clip, silenced] {
            var tails = [0, 1, 255, 256, 257, 1024, 16_000, 32_000, 40_000]
            tails.append(contentsOf: [
                samples.count / 3,
                samples.count / 2,
                samples.count - 257,
                samples.count - 256,
                samples.count - 1,
                samples.count,
            ])
            for uncovered in tails where uncovered >= 0 && uncovered <= samples.count {
                let expected = Self.referenceUncoveredHasSpeech(
                    in: samples,
                    uncoveredCount: uncovered
                )
                if expected { seenTrue += 1 } else { seenFalse += 1 }
                let scanned = await StopTailWork.scanUncoveredSpeech(
                    in: samples,
                    uncoveredCount: uncovered
                )
                XCTAssertEqual(
                    scanned,
                    expected,
                    "the off-main scan differs for tail \(uncovered) of \(samples.count) samples"
                )
                XCTAssertEqual(
                    StopTailWork.uncoveredHasSpeech(in: samples, uncoveredCount: uncovered),
                    expected,
                    "the synchronous scan differs for tail \(uncovered) of \(samples.count) samples"
                )
            }
        }
        XCTAssertGreaterThan(seenTrue, 0, "no scanned tail held speech")
        XCTAssertGreaterThan(seenFalse, 0, "no scanned tail was silent")
    }

    // MARK: - The main actor stays free while the trim runs

    /// A slow trim runs off the main actor: the card's actor keeps answering
    /// while it works.
    ///
    /// The trim is held for 300 ms through the debug hooks, which are
    /// task-local and bound to this test's task. The thread doing the work
    /// records when the trim starts and signals the test; the main actor runs
    /// the test's continuation in that window, and the test records how long
    /// that took. If the trim ran on the main actor, as the stop's
    /// `plannedSegments` did before, the continuation could not come back
    /// until the whole trim had returned.
    func testTheMainActorAnswersWhileTheTailTrimRuns() async throws {
        _ = NSApplication.shared
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.showRecording(elapsed: "0:00")

        let clip = Self.burstClip()
        let recording = Recorder.Recording(samples: clip, duration: 5, peakDBFS: -12)
        let started = Signal()
        let instants = Instants()
        let trimDelay: TimeInterval = 0.3
        let hooks = StopTailWork.DebugHooks(
            delay: trimDelay,
            willTrim: {
                instants.set("trimStart")
                started.fire()
            },
            didTrim: { instants.set("trimEnd") }
        )

        let deliveries = Deliveries()
        let handoff = StopHandoff(
            hud: hud,
            ledger: TranscriptLedger(commitSeconds: 30),
            liveTask: nil,
            capturedBook: [:],
            currentBook: { [:] },
            isTerminating: { false },
            ownsCard: { true },
            enterWorking: {},
            markMenuNotRecording: {},
            clearLedger: {},
            finishEmpty: {},
            applyCalibration: { _, _ in },
            observe: { _, _, _, _, _ in nil },
            transcribe: { request, _ in
                // The app's transcribe step prepares the tail the same way.
                let tail = await StopTailWork.prepare(
                    request,
                    noiseFloorDBFS: -58,
                    maxSegmentSeconds: 30
                )
                return "words \(tail.segments)"
            },
            drained: { _ in },
            deliver: { text, _, _ in deliveries.texts.append(text) },
            abandon: {},
            fail: { _ in }
        )

        let answeredAt = await StopTailWork.$debugHooks.withValue(hooks) {
            () -> ContinuousClock.Instant in
            let stop = StopResponse.perform(handoff, recording: recording)
            await started.wait()
            let at = ContinuousClock.now
            await stop.value
            return at
        }

        let trimStart = try XCTUnwrap(instants.get("trimStart"), "the slow trim never started")
        let trimEnd = try XCTUnwrap(instants.get("trimEnd"), "the slow trim never finished")
        XCTAssertEqual(deliveries.texts, ["words 1"], "the stop did not deliver the prepared tail")
        XCTAssertGreaterThanOrEqual(
            trimEnd - trimStart,
            .milliseconds(250),
            "the debug hooks did not hold a slow trim"
        )
        if answeredAt >= trimEnd {
            XCTFail("the main actor only answered after the \(Int(trimDelay * 1000)) ms trim had returned")
            return
        }
        let latency: Duration = answeredAt - trimStart
        let load = Self.oneMinuteLoad()
        if load >= 8 {
            throw XCTSkip(
                "deferred to a quiet host: the main actor answered \(Self.milliseconds(latency)) ms "
                    + "into the \(Int(trimDelay * 1000)) ms trim; host load \(load)"
            )
        }
        XCTAssertLessThan(
            latency,
            .milliseconds(50),
            "the main actor took \(Self.milliseconds(latency)) ms to answer while the trim ran"
        )
    }
}
