import Dispatch
import Foundation
import XCTest
import os
@testable import Dot
import DotCore

/// The sample store a take keeps across converter rebuilds.
///
/// A microphone that changes format replaces the tap processor, not the take.
/// The offsets the live loop and the transcript ledger already used have to
/// keep naming the same audio afterwards, and a callback from the processor
/// that was replaced must not land in the new processor's audio. Nothing here
/// touches a microphone, an audio engine or a window.
final class AudioSampleStoreTests: XCTestCase {
    private func append(_ samples: [Int16], to store: AudioSampleStore) {
        store.append(samples, from: store.currentGeneration)
    }

    func testSamplesArriveInTheOrderTheyWereAppended() {
        let store = AudioSampleStore()
        append([1, 2, 3], to: store)
        append([4, 5], to: store)

        XCTAssertEqual(store.count, 5)
        XCTAssertEqual(store.all(), [1, 2, 3, 4, 5])
    }

    func testAnEmptyChunkLeavesTheTakeAlone() {
        let store = AudioSampleStore()

        XCTAssertFalse(store.append([], from: store.currentGeneration))
        XCTAssertEqual(store.count, 0)
        XCTAssertEqual(store.all(), [])
    }

    func testACommittedRangeStillNamesTheSameAudioAfterTheConverterIsRebuilt() {
        // The bug: the rebuilt processor used to start a second array at zero,
        // so a stop asked for `committed..<sampleCount` on audio that no longer
        // held the committed samples. The store keeps the prefix in place.
        let store = AudioSampleStore()
        append([1, 2, 3], to: store)
        let committed = store.count

        // The next processor appends instead of replacing.
        let generation = store.beginGeneration()
        XCTAssertTrue(store.append([4, 5], from: generation))

        XCTAssertEqual(store.samples(in: 0..<committed), [1, 2, 3])
        XCTAssertEqual(store.samples(in: committed..<store.count), [4, 5])
        XCTAssertEqual(store.samples(in: 0..<store.count), [1, 2, 3, 4, 5])
    }

    func testRangesAreClampedToTheSamplesThatHaveArrived() {
        let store = AudioSampleStore()
        append([10, 20, 30], to: store)

        XCTAssertEqual(store.samples(in: 1..<3), [20, 30])
        XCTAssertEqual(store.samples(in: 1..<99), [20, 30], "a range that runs past the audio is truncated")
        XCTAssertEqual(store.samples(in: 99..<120), [])
        XCTAssertEqual(store.samples(in: -5..<2), [10, 20])
        XCTAssertEqual(store.samples(in: 3..<3), [])
    }

    func testRangesAreACopyNotAViewOfTheTake() {
        let store = AudioSampleStore()
        append([1, 2, 3], to: store)
        var slice = store.samples(in: 0..<2)
        slice.append(99)

        XCTAssertEqual(store.all(), [1, 2, 3])
    }

    func testTheGenerationAdvancesByOneForEveryRebuild() {
        let store = AudioSampleStore()
        let first = store.currentGeneration

        XCTAssertEqual(store.beginGeneration(), first + 1)
        XCTAssertEqual(store.currentGeneration, first + 1)
        XCTAssertEqual(store.beginGeneration(), first + 2)
        XCTAssertEqual(store.currentGeneration, first + 2)
    }

    func testAppendsFromAFencedGenerationAreDroppedAndTheAcceptedOrderIsKept() {
        let store = AudioSampleStore()
        append([1, 2, 3], to: store)
        let staleGeneration = store.currentGeneration
        let accepted = store.all()

        let liveGeneration = store.beginGeneration()

        // A late callback of the processor that fed the take up to the rebuild.
        XCTAssertFalse(store.append([99, 98], from: staleGeneration))
        XCTAssertEqual(store.all(), accepted)

        // The processor that replaced it appends normally, after the prefix.
        XCTAssertTrue(store.append([4, 5], from: liveGeneration))
        XCTAssertEqual(store.all(), [1, 2, 3, 4, 5])
        XCTAssertEqual(store.samples(in: 0..<accepted.count), accepted)
    }

    func testAnAppendFromAGenerationThatNeverExistedIsDropped() {
        let store = AudioSampleStore()
        append([1], to: store)

        XCTAssertFalse(store.append([2], from: store.currentGeneration + 1))
        XCTAssertEqual(store.all(), [1])
    }

    func testEveryChunkFromEveryThreadArrives() {
        // The audio thread appends while the live loop reads. Appends from
        // concurrent queues must not lose a chunk or corrupt the count.
        let store = AudioSampleStore()
        let generation = store.currentGeneration
        let chunks = 64
        let size = 128

        DispatchQueue.concurrentPerform(iterations: chunks) { index in
            store.append([Int16](repeating: Int16(index % 7), count: size), from: generation)
        }

        XCTAssertEqual(store.count, chunks * size)
        XCTAssertEqual(store.all().count, chunks * size)
    }

    // MARK: - The chunked store answers like a plain array

    /// A deterministic generator, so a failure replays from the seed alone.
    private struct SplitMix64: RandomNumberGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    /// What a plain array holds for the same clamped range.
    private static func reference(_ samples: [Int16], in range: Range<Int>) -> [Int16] {
        let lower = min(max(range.lowerBound, 0), samples.count)
        let upper = min(max(range.upperBound, lower), samples.count)
        guard lower < upper else { return [] }
        return Array(samples[lower..<upper])
    }

    /// The chunked store answers exactly like a single plain array.
    ///
    /// Random append sizes and random ranges, replayed from one seed that the
    /// failure messages report: the count, the whole take and every range must
    /// equal what a naive array would hold, across chunk boundaries, past the
    /// end of the audio and before its start.
    func testRandomAppendsAndRangesMatchAPlainArray() {
        let seed: UInt64 = 0x5EED_0000_D07
        var generator = SplitMix64(seed: seed)
        let store = AudioSampleStore()
        var generation = store.currentGeneration
        var reference: [Int16] = []
        var nextValue: Int16 = 0

        for step in 0..<150 {
            switch Int.random(in: 0..<10, using: &generator) {
            case 0:
                generation = store.beginGeneration()
            case 1:
                store.append(contentsOf: [])
            default:
                break
            }
            let size: Int
            switch Int.random(in: 0..<10, using: &generator) {
            case 0, 1:
                size = 0
            case 2:
                size = 1
            case 3..<6:
                size = Int.random(in: 1...800, using: &generator)
            case 6..<9:
                size = Int.random(in: 800...(WAVSpec.sampleRate * 2), using: &generator)
            default:
                size = Int.random(
                    in: (AudioSampleStore.chunkCapacity * 3)...(AudioSampleStore.chunkCapacity * 4),
                    using: &generator
                )
            }
            let chunk = (0..<size).map { _ -> Int16 in
                nextValue = nextValue &+ 1
                return nextValue
            }
            if Bool.random(using: &generator) {
                let accepted = store.append(chunk, from: generation)
                XCTAssertEqual(
                    accepted,
                    !chunk.isEmpty,
                    "an append of \(size) samples was refused at step \(step), seed \(seed)"
                )
            } else {
                store.append(contentsOf: chunk)
            }
            reference.append(contentsOf: chunk)

            XCTAssertEqual(
                store.count,
                reference.count,
                "the count differs at step \(step), seed \(seed)"
            )

            var ranges: [Range<Int>] = [
                0..<reference.count,
                max(0, reference.count - WAVSpec.sampleRate)..<(reference.count + 10),
                -50..<min(reference.count, WAVSpec.sampleRate + 7),
                reference.count..<(reference.count + 100),
            ]
            for _ in 0..<6 {
                let lower = Int.random(in: -100...(reference.count + 100), using: &generator)
                let length = Int.random(in: 0...(WAVSpec.sampleRate * 2 + 100), using: &generator)
                ranges.append(lower..<(lower + length))
            }
            for range in ranges {
                XCTAssertEqual(
                    store.samples(in: range),
                    Self.reference(reference, in: range),
                    "range \(range) differs at step \(step), seed \(seed)"
                )
            }
            if step.isMultiple(of: 10) {
                XCTAssertEqual(
                    store.all(),
                    reference,
                    "the whole take differs at step \(step), seed \(seed)"
                )
            }
        }
    }

    // MARK: - A long read does not stall the writer

    /// One measured run of the writer and the reader.
    private struct StallMeasurement {
        var appends = 0
        var copies = 0
        var maxAppend: Duration = .zero
        var totalAppend: Duration = .zero
    }

    /// The host's one-minute load average.
    private static func oneMinuteLoad() -> Double {
        var averages = [Double](repeating: 0, count: 3)
        let count = getloadavg(&averages, 3)
        return count > 0 ? averages[0] : 0
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds)
        return ((seconds * 1000 + attoseconds / 1e15) * 1000).rounded() / 1000
    }

    /// Runs the writer and the reader for `duration` seconds against `store`.
    ///
    /// The writer appends a 100 ms chunk of 16 kHz audio at a time, the size a
    /// tap buffer produces, and is timed around every append on its own
    /// thread. The reader copies the last sixty seconds in a tight loop, so
    /// the store always holds enough audio for every copy to be a full range.
    private static func measureStall(
        store: AudioSampleStore,
        duration: TimeInterval
    ) -> StallMeasurement {
        let generation = store.currentGeneration
        let chunk = WAVSpec.sampleRate / 10
        let rangeLength = WAVSpec.sampleRate * 60

        // Enough audio before the clock starts that every copy is sixty
        // seconds long, from the first one.
        var prefill = [Int16]()
        prefill.reserveCapacity(WAVSpec.sampleRate * 61)
        var value: Int16 = 0
        while prefill.count < WAVSpec.sampleRate * 61 {
            value = value &+ 1
            prefill.append(value)
        }
        store.append(contentsOf: prefill)

        let writer = OSAllocatedUnfairLock(initialState: StallMeasurement())
        let copies = OSAllocatedUnfairLock(initialState: 0)
        let group = DispatchGroup()
        let deadline = ContinuousClock.now + .seconds(duration)

        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            let payload = [Int16](repeating: 0x0101, count: chunk)
            var appends = 0
            var maxAppend: Duration = .zero
            var totalAppend: Duration = .zero
            while ContinuousClock.now < deadline {
                let started = ContinuousClock.now
                store.append(payload, from: generation)
                let elapsed = ContinuousClock.now - started
                appends += 1
                totalAppend += elapsed
                if elapsed > maxAppend { maxAppend = elapsed }
                // A real take grows at 16 kHz, far slower than this loop; the
                // pause keeps two seconds of proof to a few megabytes of audio.
                usleep(500)
            }
            let measured = StallMeasurement(
                appends: appends,
                maxAppend: maxAppend,
                totalAppend: totalAppend
            )
            writer.withLock { $0 = measured }
        }
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            var count = 0
            while ContinuousClock.now < deadline {
                let arrived = store.count
                let lower = max(0, arrived - rangeLength)
                let copied = store.samples(in: lower..<arrived)
                guard copied.count == arrived - lower else {
                    count = -1
                    break
                }
                count += 1
            }
            let measured = count
            copies.withLock { $0 = measured }
        }
        group.wait()

        let measuredCopies = copies.withLock { $0 }
        return writer.withLock { state in
            state.copies = measuredCopies
            return state
        }
    }

    /// A reader copying sixty seconds of audio does not hold up the writer.
    ///
    /// The writer's append is timed around the call, so it includes the wait
    /// for the store's lock: the wait the audio thread pays when the live loop
    /// reads a long range. The threshold is 2 ms. On a host whose one-minute
    /// load is above eight the measurement is reported and the assertion is
    /// deferred to a quieter run, because the host itself is the delay there.
    func testAReaderCopyingSixtySecondsDoesNotStallTheWriter() {
        let load = Self.oneMinuteLoad()
        let store = AudioSampleStore()
        let measurement = Self.measureStall(store: store, duration: 2)

        XCTAssertGreaterThan(
            measurement.appends,
            100,
            "the writer appended only \(measurement.appends) times in two seconds"
        )
        XCTAssertGreaterThan(
            measurement.copies,
            10,
            "the reader copied only \(measurement.copies) ranges in two seconds"
        )
        let maxMilliseconds = Self.milliseconds(measurement.maxAppend)
        let totalMilliseconds = Self.milliseconds(measurement.totalAppend)
        if load < 8 {
            XCTAssertLessThan(
                maxMilliseconds,
                2,
                "the writer waited \(maxMilliseconds) ms for the store while a reader copied 60 s ranges"
            )
        } else {
            print(
                "deferred: host load \(load); the writer's max append was \(maxMilliseconds) ms "
                    + "over \(measurement.appends) appends and \(measurement.copies) sixty-second copies, "
                    + "\(totalMilliseconds) ms in total; the store held \(store.count) samples"
            )
        }
    }
}
