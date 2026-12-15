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

    // MARK: - The append path reuses its buffers

    /// Appends reuse the store's buffers, and a read in flight does not change
    /// that.
    ///
    /// The store has two buffers of its own: the list of published chunks and
    /// the tail being appended to. An array's buffer address moves when the
    /// array reallocates or when a copy on write replaces a shared buffer, so
    /// the addresses read around an append show what that append did. The test
    /// checks an append that stays inside a chunk, the append that fills the
    /// chunk, ten more chunk boundaries each with a full read before it, and
    /// the step at which the published list finally outgrows its reservation.
    func testAppendsReuseTheBuffersAndAReadDoesNotMakeThemCopy() {
        let store = AudioSampleStore()
        let generation = store.currentGeneration
        let capacity = AudioSampleStore.chunkCapacity
        let full = [Int16](repeating: 7, count: capacity)
        let half = [Int16](repeating: 3, count: capacity / 2)

        // One published chunk and a half-full tail, so both buffers exist.
        store.append(contentsOf: full)
        store.append(half, from: generation)
        let settled = store.debugBufferLayout()
        XCTAssertGreaterThan(settled.chunks, 0, "the published list has no buffer")
        XCTAssertGreaterThan(settled.tail, 0, "the tail has no buffer")
        XCTAssertEqual(settled.chunksCount, 1)
        XCTAssertGreaterThanOrEqual(
            settled.chunksCapacity,
            16,
            "the published list reserved less than its first step"
        )
        XCTAssertGreaterThanOrEqual(settled.tailCapacity, capacity)
        XCTAssertEqual(store.debugChunkListGrowths, 1, "the first chunk did not take the list's first step")

        // An append that stays inside the chunk touches neither buffer.
        store.append([Int16](repeating: 4, count: 16), from: generation)
        let insideChunk = store.debugBufferLayout()
        XCTAssertEqual(insideChunk.chunks, settled.chunks, "an append inside a chunk moved the published list")
        XCTAssertEqual(insideChunk.tail, settled.tail, "an append inside a chunk moved the tail")
        XCTAssertEqual(store.debugChunkListGrowths, 1)

        // A full read, then the append that fills the tail. The read keeps its
        // own array of the chunk references it needs, so the list is still only
        // the writer's and the boundary append writes into the same buffer. The
        // tail is copied into the list and emptied in place: its buffer is the
        // one the next second of audio uses.
        let read = store.samples(in: 0..<store.count)
        XCTAssertEqual(read.count, capacity + capacity / 2 + 16)
        store.append([Int16](repeating: 5, count: capacity / 2 - 16), from: generation)
        let boundary = store.debugBufferLayout()
        XCTAssertEqual(boundary.chunksCount, 2)
        XCTAssertEqual(store.count, capacity * 2)
        XCTAssertEqual(
            boundary.chunks,
            settled.chunks,
            "a boundary append after a read moved or copied the published list"
        )
        XCTAssertEqual(boundary.tail, settled.tail, "a boundary append replaced the tail's buffer")
        XCTAssertGreaterThanOrEqual(boundary.tailCapacity, capacity)
        XCTAssertEqual(store.debugChunkListGrowths, 1, "a boundary append grew the list before it was full")

        // Ten more boundaries, each with a full read before it: the list keeps
        // its buffer and the tail keeps its own.
        var boundaries = 2
        while boundaries < 12 {
            _ = store.samples(in: 0..<store.count)
            store.append(half, from: generation)
            store.append(half, from: generation)
            boundaries += 1
            let layout = store.debugBufferLayout()
            XCTAssertEqual(layout.chunksCount, boundaries)
            XCTAssertLessThan(layout.chunksCount, layout.chunksCapacity, "the list outgrew its step early")
            XCTAssertEqual(layout.chunks, settled.chunks, "boundary \(boundaries) moved the published list")
            XCTAssertEqual(layout.tail, settled.tail, "boundary \(boundaries) replaced the tail's buffer")
        }
        XCTAssertEqual(
            store.debugChunkListGrowths,
            1,
            "ten boundaries inside the reserved step grew the published list"
        )

        // The list is reserved in steps: when its first step is full the next
        // chunk doubles it, and the tail is not touched.
        while store.debugBufferLayout().chunksCount < settled.chunksCapacity {
            store.append(full, from: generation)
        }
        let fullStep = store.debugBufferLayout()
        XCTAssertEqual(store.debugChunkListGrowths, 1, "the list grew before its first step was full")
        XCTAssertEqual(fullStep.tail, settled.tail, "filling the list's step replaced the tail's buffer")
        store.append(full, from: generation)
        let stepped = store.debugBufferLayout()
        XCTAssertEqual(store.debugChunkListGrowths, 2, "the list did not grow once at the end of its step")
        XCTAssertGreaterThanOrEqual(
            stepped.chunksCapacity,
            fullStep.chunksCapacity * 2,
            "the list did not double its step"
        )
        XCTAssertEqual(stepped.tail, settled.tail, "growing the published list replaced the tail's buffer")
    }

    /// A read held in flight does not make the next boundary append copy the
    /// writer's list.
    ///
    /// The reader is stopped after it has released the lock and collected the
    /// chunk references its range needs, so its read is in flight while the
    /// writer fills the tail and publishes the next chunk. The published
    /// list's buffer and the tail's buffer have to be the same addresses after
    /// that append as before it: the reader's collected references are its own
    /// array, not the writer's list, and the tail it copied is its own copy,
    /// so nothing the writer touches is shared and nothing is copied on write.
    func testAReadInFlightDoesNotMakeTheBoundaryAppendCopyTheList() {
        let store = AudioSampleStore()
        let generation = store.currentGeneration
        let capacity = AudioSampleStore.chunkCapacity
        let full = [Int16](repeating: 9, count: capacity)
        let half = [Int16](repeating: 4, count: capacity / 2)

        store.append(full, from: generation)
        store.append(half, from: generation)
        let settled = store.debugBufferLayout()
        XCTAssertEqual(settled.chunksCount, 1)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        store.debugAfterSnapshot = {
            entered.signal()
            release.wait()
        }
        let copied = OSAllocatedUnfairLock<[Int16]?>(initialState: nil)
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            let result = store.samples(in: 0..<store.count)
            copied.withLock { $0 = result }
        }
        entered.wait()
        XCTAssertNil(copied.withLock { $0 }, "the read finished before it was held")

        // The read has its snapshot and holds no lock. The append that fills
        // the tail publishes the chunk while the read is still in flight.
        store.append(half, from: generation)
        let crossed = store.debugBufferLayout()
        release.signal()
        group.wait()
        store.debugAfterSnapshot = nil

        XCTAssertEqual(crossed.chunksCount, 2)
        XCTAssertEqual(
            crossed.chunks,
            settled.chunks,
            "a boundary append copied the list while a read was in flight"
        )
        XCTAssertEqual(
            crossed.tail,
            settled.tail,
            "a boundary append replaced the tail's buffer while a read was in flight"
        )
        let result = copied.withLock { $0 }
        XCTAssertEqual(result?.count, capacity + capacity / 2)
        XCTAssertEqual(result?.last, 4, "the held read did not copy the tail it started with")
    }

    // MARK: - A long read does not stall the writer

    /// One measured run of the writer and the reader.
    private struct StallMeasurement: Sendable {
        var appends = 0
        var copies = 0
        var latenciesMilliseconds: [Double] = []
        var totalAppend: Duration = .zero
        var readerFailed = false

        /// The slowest append of the run.
        var maxMilliseconds: Double { latenciesMilliseconds.max() ?? 0 }

        /// The append one in a hundred is slower than.
        var p99Milliseconds: Double {
            let sorted = latenciesMilliseconds.sorted()
            guard !sorted.isEmpty else { return 0 }
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
        }
    }

    /// What the concurrent reader saw.
    private struct ReaderResult: Sendable {
        var copies = 0
        var failed = false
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

    /// The sample a take holds at `index`: one fixed pattern whose value
    /// changes on every sample, so a reader can tell a copy from a shifted or
    /// torn one.
    private static func patternSample(at index: Int) -> Int16 {
        Int16(index % 32749)
    }

    /// Whether a copied range holds the pattern the take was written with.
    ///
    /// Both ends of every chunk the range touches are checked, and every 4096th
    /// sample in between, so a torn chunk, a shifted copy or a stale tail shows
    /// up without walking all sixty seconds on every read.
    private static func patternHolds(_ copied: [Int16], from lower: Int) -> Bool {
        guard !copied.isEmpty else { return true }
        func matches(_ offset: Int) -> Bool {
            copied[offset] == Self.patternSample(at: lower + offset)
        }
        guard matches(0), matches(copied.count - 1) else { return false }
        for offset in stride(from: 0, to: copied.count, by: 4096) where !matches(offset) {
            return false
        }
        let capacity = AudioSampleStore.chunkCapacity
        var boundary = capacity - (lower % capacity)
        while boundary < copied.count {
            if boundary > 0, !matches(boundary - 1) { return false }
            if !matches(boundary) { return false }
            boundary += capacity
        }
        return true
    }

    /// Runs the writer and the reader for `duration` seconds against `store`.
    ///
    /// The writer appends a 100 ms chunk of 16 kHz audio at a time, the size a
    /// tap buffer produces, continuing the take's sample pattern, and is timed
    /// around every append on its own thread. The reader copies the last sixty
    /// seconds in a tight loop and checks that what it copied holds the
    /// pattern, so the store always holds enough audio for every copy to be a
    /// full range and every copy is checked for content.
    private static func measureStall(
        store: AudioSampleStore,
        duration: TimeInterval
    ) -> StallMeasurement {
        let generation = store.currentGeneration
        let chunk = WAVSpec.sampleRate / 10
        let rangeLength = WAVSpec.sampleRate * 60

        // Enough audio before the clock starts that every copy is sixty
        // seconds long, from the first one.
        let prefillCount = WAVSpec.sampleRate * 61
        let prefill = (0..<prefillCount).map { patternSample(at: $0) }
        store.append(contentsOf: prefill)

        let writer = OSAllocatedUnfairLock(initialState: StallMeasurement())
        let copies = OSAllocatedUnfairLock(initialState: ReaderResult())
        let group = DispatchGroup()
        let deadline = ContinuousClock.now + .seconds(duration)

        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            var appends = 0
            var latencies: [Double] = []
            var totalAppend: Duration = .zero
            while ContinuousClock.now < deadline {
                // The append continues the pattern the reader checks, so the
                // payload starts at the index the take ends on. Building it is
                // outside the timed region.
                let start = store.count
                let payload = (0..<chunk).map { Self.patternSample(at: start + $0) }
                let started = ContinuousClock.now
                store.append(payload, from: generation)
                let elapsed = ContinuousClock.now - started
                appends += 1
                totalAppend += elapsed
                latencies.append(Self.milliseconds(elapsed))
                // A real take grows at 16 kHz, far slower than this loop; the
                // pause keeps two seconds of proof to a few megabytes of audio.
                usleep(500)
            }
            let measured = StallMeasurement(
                appends: appends,
                latenciesMilliseconds: latencies,
                totalAppend: totalAppend
            )
            writer.withLock { $0 = measured }
        }
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            var result = ReaderResult()
            while ContinuousClock.now < deadline {
                let arrived = store.count
                let lower = max(0, arrived - rangeLength)
                let copied = store.samples(in: lower..<arrived)
                guard Self.patternHolds(copied, from: lower) else {
                    result.failed = true
                    break
                }
                result.copies += 1
            }
            let measured = result
            copies.withLock { $0 = measured }
        }
        group.wait()

        let readerResult = copies.withLock { $0 }
        return writer.withLock { state in
            state.copies = readerResult.copies
            state.readerFailed = readerResult.failed
            return state
        }
    }

    /// A reader copying sixty seconds of audio does not hold up the writer.
    ///
    /// The writer's append is timed around the call, so it includes the wait
    /// for the store's lock: the wait the audio thread pays when the live loop
    /// reads a long range. The bar is a p99 under 1 ms and a max under 10 ms
    /// over two seconds. The p99 ignores the one append a busy host parks, and
    /// the max still fails a writer that waits for a whole range copy, which
    /// cost tens of milliseconds before the lock was kept out of the copy. On a
    /// host whose one-minute load is at or above eight the test is skipped with
    /// its measured values instead of passing without checking them.
    func testAReaderCopyingSixtySecondsDoesNotStallTheWriter() throws {
        let load = Self.oneMinuteLoad()
        let store = AudioSampleStore()
        let measurement = Self.measureStall(store: store, duration: 2)
        let summary = "p99 \(measurement.p99Milliseconds) ms, max \(measurement.maxMilliseconds) ms, "
            + "\(Self.milliseconds(measurement.totalAppend)) ms in total over \(measurement.appends) appends "
            + "and \(measurement.copies) sixty-second copies; host load \(load)"

        let enoughAppends = measurement.appends > 100
        let enoughCopies = measurement.copies > 10
        if !enoughAppends {
            XCTFail("the writer appended only \(measurement.appends) times in two seconds")
        }
        if !enoughCopies {
            XCTFail("the reader copied only \(measurement.copies) ranges in two seconds")
        }
        if measurement.readerFailed {
            XCTFail("a sixty-second copy did not hold the pattern the take was written with")
        }
        guard enoughAppends, enoughCopies, !measurement.readerFailed else { return }
        if load >= 8 {
            throw XCTSkip("deferred to a quiet host: \(summary)")
        }
        XCTAssertLessThan(
            measurement.p99Milliseconds,
            1,
            "the writer's append p99 was too slow while a reader copied 60 s ranges: \(summary)"
        )
        XCTAssertLessThan(
            measurement.maxMilliseconds,
            10,
            "the writer's slowest append was too slow while a reader copied 60 s ranges: \(summary)"
        )
    }
}
