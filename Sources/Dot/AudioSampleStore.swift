import DotCore
import Foundation

/// The 16 kHz mono samples of one recording.
///
/// A take outlives the converter that feeds it. When the microphone changes
/// format, `Recorder` builds a new `AudioTapProcessor`, and the audio collected
/// before the change has to keep its place: the live loop and the transcript
/// ledger address the take by absolute offsets. The store is the piece the
/// successive processors share, so appending after a rebuild continues where
/// the previous processor stopped instead of starting a second recording at
/// zero.
///
/// The store also fences the processor a rebuild replaced. A tap callback can
/// still be running on the audio thread while the main actor installs the new
/// converter; the old processor keeps the generation it was built with, so its
/// late samples are dropped instead of landing after the new processor's. The
/// samples accepted before the swap keep their order.
///
/// The audio thread appends while the live loop reads ranges on the main
/// actor, so one lock guards the store's state. It is never held for the copy
/// of a range: the samples live in one-second chunks that are published under
/// the lock and never written again, and a reader takes the lock only to
/// snapshot the chunk list and copy the tail that is still being appended to.
/// Copying a long range then runs beside the audio thread instead of in front
/// of it.
final class AudioSampleStore: @unchecked Sendable {
    /// How many samples one published chunk holds: one second at 16 kHz.
    static let chunkCapacity = WAVSpec.sampleRate

    private let lock = NSLock()
    /// The full chunks of the take, in order. A chunk in here is immutable.
    private var chunks: [[Int16]] = []
    /// The samples that arrived since the last full chunk. It is the one buffer
    /// a writer appends to in place, and its capacity is reserved up front so
    /// an append allocates only when it fills the chunk.
    private var tail: [Int16] = []
    /// How many samples the take holds: the full chunks plus the tail.
    private var total = 0
    private var generation = 0

    init() {
        tail.reserveCapacity(Self.chunkCapacity)
    }

    /// How many samples the take holds.
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return total
    }

    /// The generation appends are currently accepted from.
    var currentGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    /// Closes the current generation and returns the one that follows.
    ///
    /// Called once per rebuild, on the main actor, before the new tap is
    /// installed. The processor that fed the take up to this point cannot
    /// append after the swap: its generation is no longer the live one.
    ///
    /// - Returns: the generation the new processor must append with.
    func beginGeneration() -> Int {
        lock.lock()
        generation += 1
        let current = generation
        lock.unlock()
        return current
    }

    /// Adds the samples one buffer produced, when they belong to the live
    /// generation.
    ///
    /// The check and the append happen under one lock, so a processor that was
    /// fenced out cannot interleave a late buffer into the new processor's
    /// audio.
    ///
    /// - Parameters:
    ///   - chunk: the samples to add at the end of the take.
    ///   - generation: the generation the processor was built with.
    /// - Returns: `true` when the samples were accepted.
    @discardableResult
    func append(_ chunk: [Int16], from generation: Int) -> Bool {
        guard !chunk.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation else { return false }
        appendLocked(chunk)
        return true
    }

    /// Adds samples produced by a gated start after its identity was verified.
    ///
    /// The append happens on the audio control queue, before the gate starts
    /// feeding the accepted processor, so no converter can interleave with it.
    func append(contentsOf chunk: [Int16]) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        appendLocked(chunk)
        lock.unlock()
    }

    /// Adds samples to the end of the take. The caller holds the lock.
    ///
    /// Whole chunks go straight into the published list, each a buffer of its
    /// own that is never written again. Whatever does not fill a chunk is
    /// appended to the tail in place; the tail is replaced, and its capacity
    /// reserved, only at a chunk boundary.
    private func appendLocked(_ chunk: [Int16]) {
        let capacity = Self.chunkCapacity
        var index = chunk.startIndex
        let end = chunk.endIndex
        if !tail.isEmpty {
            let take = min(capacity - tail.count, end - index)
            tail.append(contentsOf: chunk[index..<(index + take)])
            index += take
            if tail.count == capacity {
                chunks.append(tail)
                tail = []
                tail.reserveCapacity(capacity)
            }
        }
        while end - index >= capacity {
            chunks.append(Array(chunk[index..<(index + capacity)]))
            index += capacity
        }
        if index < end {
            tail.append(contentsOf: chunk[index..<end])
        }
        total += chunk.count
    }

    /// Every sample collected so far.
    func all() -> [Int16] {
        // `samples(in:)` clamps a range to what has arrived, so a range that
        // runs past the end is the whole take.
        samples(in: 0..<Int.max)
    }

    /// A copy of one range of the samples collected so far.
    ///
    /// The range is clamped to what has arrived, so a caller that raced the
    /// audio thread gets a shorter range instead of a crash. Only the range is
    /// copied: the live loop asks for one chunk, not for the whole take.
    ///
    /// The lock is held only to read the count, snapshot the published chunk
    /// list and copy the part of the range that lies in the tail, which is at
    /// most one chunk. The published chunks are immutable, so the rest of the
    /// copy runs outside the lock.
    func samples(in range: Range<Int>) -> [Int16] {
        lock.lock()
        let arrived = total
        let lower = min(max(range.lowerBound, 0), arrived)
        let upper = min(max(range.upperBound, lower), arrived)
        guard lower < upper else {
            lock.unlock()
            return []
        }
        let published = chunks
        let publishedCount = published.count * Self.chunkCapacity
        let tailStart = max(lower, publishedCount)
        let tailPart: [Int16] = upper > tailStart
            ? Array(tail[(tailStart - publishedCount)..<(upper - publishedCount)])
            : []
        lock.unlock()

        var result: [Int16] = []
        result.reserveCapacity(upper - lower)
        var cursor = lower
        let chunksEnd = min(upper, publishedCount)
        while cursor < chunksEnd {
            let chunkIndex = cursor / Self.chunkCapacity
            let offset = cursor % Self.chunkCapacity
            let take = min(Self.chunkCapacity - offset, chunksEnd - cursor)
            result.append(contentsOf: published[chunkIndex][offset..<(offset + take)])
            cursor += take
        }
        result.append(contentsOf: tailPart)
        return result
    }
}

extension AudioSampleStore: AppleLiveSampleSource {
    var sampleCount: Int { count }
}
