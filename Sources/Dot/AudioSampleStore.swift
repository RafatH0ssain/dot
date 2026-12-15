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
/// of a range. The samples live in one-second chunks that are published under
/// the lock and never written again. An append between chunk boundaries
/// allocates nothing and touches no list; at a chunk boundary the append
/// allocates the one-second published copy (32000 bytes, once per second)
/// under the lock, and the list reallocates only at its doubling steps. A
/// reader takes the lock only to collect the chunk references its range needs,
/// leaving the list itself uniquely held by the writer, and to copy the tail
/// that is still being appended to. A reader therefore cannot turn the
/// writer's next append into a copy of the list.
final class AudioSampleStore: @unchecked Sendable {
    /// How many samples one published chunk holds: one second at 16 kHz.
    static let chunkCapacity = WAVSpec.sampleRate

    /// How many chunk references the published list reserves first.
    private static let initialChunkReserve = 16

    private let lock = NSLock()
    /// The full chunks of the take, in order. A chunk in here is immutable,
    /// and the list is only written by the thread holding the lock. Its
    /// capacity is reserved in steps, so appending a chunk reallocates the list
    /// only when it outgrows the step.
    private var chunks: [[Int16]] = []
    /// The samples that arrived since the last full chunk. It is the one buffer
    /// a writer appends to in place; it keeps its reserved capacity across a
    /// published chunk, so no append allocates for it, boundary or not.
    private var tail: [Int16] = []
    /// How many samples the take holds: the full chunks plus the tail.
    private var total = 0
    private var generation = 0
    #if DEBUG
    /// How many times the published list was grown, for the allocation test.
    private var chunkListGrowths = 0
    #endif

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
    /// appended to the tail in place. At a chunk boundary the tail is copied
    /// into the list and emptied in place: its buffer is the one the next
    /// second of audio is appended to, so the only allocation is the copy that
    /// is published.
    private func appendLocked(_ chunk: [Int16]) {
        let capacity = Self.chunkCapacity
        var index = chunk.startIndex
        let end = chunk.endIndex
        if !tail.isEmpty {
            let take = min(capacity - tail.count, end - index)
            tail.append(contentsOf: chunk[index..<(index + take)])
            index += take
            if tail.count == capacity {
                publishTailLocked()
            }
        }
        while end - index >= capacity {
            publish(Self.copied(chunk[index..<(index + capacity)]))
            index += capacity
        }
        if index < end {
            tail.append(contentsOf: chunk[index..<end])
        }
        total += chunk.count
    }

    /// Publishes the full tail. The caller holds the lock.
    ///
    /// The list takes a copy of the tail's samples into a buffer of its own
    /// and the tail keeps its buffer, emptied in place. Only the published
    /// copy is ever shared with a reader, so the next append into the tail
    /// cannot be turned into a copy by one.
    private func publishTailLocked() {
        publish(Self.copied(tail[...]))
        tail.removeAll(keepingCapacity: true)
    }

    /// A copy of a slice that never shares the slice's buffer.
    ///
    /// `Array(slice)` can hand back the slice's own buffer when the slice is a
    /// whole array: a published chunk that shared a caller's buffer would
    /// change if the caller reused its array, and a reader that shared the
    /// tail or the list would make the writer copy it on the next append,
    /// under the lock. Copying through the buffer pointer always allocates.
    private static func copied<Element>(_ slice: ArraySlice<Element>) -> [Element] {
        slice.withUnsafeBufferPointer { Array($0) }
    }

    /// Adds one whole chunk to the published list. The caller holds the lock.
    ///
    /// The list reserves room in steps, doubling from a first step of
    /// ``initialChunkReserve``, so a chunk boundary reallocates it once every
    /// step of chunks rather than once per chunk.
    private func publish(_ chunk: [Int16]) {
        if chunks.count == chunks.capacity {
            #if DEBUG
            chunkListGrowths += 1
            #endif
            chunks.reserveCapacity(max(Self.initialChunkReserve, chunks.count * 2))
        }
        chunks.append(chunk)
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
    /// The lock is held only to read the count, collect the published chunks
    /// the range needs and copy the part of the range that lies in the tail,
    /// which is at most one chunk. The collected chunk references are the
    /// reader's own array: the published list itself stays uniquely held by
    /// the writer, so a chunk boundary arriving during the copy does not make
    /// the writer copy the list. The published chunks are immutable, so the
    /// copy of the range runs outside the lock.
    func samples(in range: Range<Int>) -> [Int16] {
        lock.lock()
        let arrived = total
        let lower = min(max(range.lowerBound, 0), arrived)
        let upper = min(max(range.upperBound, lower), arrived)
        guard lower < upper else {
            lock.unlock()
            return []
        }
        let capacity = Self.chunkCapacity
        let publishedCount = chunks.count * capacity
        let chunksEnd = min(upper, publishedCount)
        let firstChunk = lower / capacity
        let needed: [[Int16]]
        if chunksEnd > lower {
            let lastChunk = (chunksEnd - 1) / capacity
            needed = Self.copied(chunks[firstChunk...lastChunk])
        } else {
            needed = []
        }
        let tailStart = max(lower, publishedCount)
        let tailPart: [Int16] = upper > tailStart
            ? Self.copied(tail[(tailStart - publishedCount)..<(upper - publishedCount)])
            : []
        #if DEBUG
        let afterSnapshot = debugAfterSnapshot
        #endif
        lock.unlock()
        #if DEBUG
        afterSnapshot?()
        #endif

        var result: [Int16] = []
        result.reserveCapacity(upper - lower)
        var cursor = lower
        var chunkIndex = firstChunk
        while cursor < chunksEnd {
            let offset = cursor - chunkIndex * capacity
            let take = min(capacity - offset, chunksEnd - cursor)
            let chunk = needed[chunkIndex - firstChunk]
            result.append(contentsOf: chunk[offset..<(offset + take)])
            cursor += take
            chunkIndex += 1
        }
        result.append(contentsOf: tailPart)
        return result
    }

    #if DEBUG
    /// Where the store's own buffers sit, for the allocation test.
    ///
    /// The address of an array's buffer changes when the array reallocates,
    /// including the copy on write that a shared reference forces. A test can
    /// therefore read the addresses around an append to see whether anything
    /// but a deliberate growth step touched either buffer.
    ///
    /// - Returns: the address of the published list's buffer and how many
    ///   chunk references it holds and can hold, and the address of the tail's
    ///   buffer and its capacity.
    func debugBufferLayout() -> (
        chunks: UInt, chunksCount: Int, chunksCapacity: Int, tail: UInt, tailCapacity: Int
    ) {
        lock.lock()
        defer { lock.unlock() }
        let chunksAddress = chunks.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map { UInt(bitPattern: $0) } ?? 0
        }
        let tailAddress = tail.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map { UInt(bitPattern: $0) } ?? 0
        }
        return (chunksAddress, chunks.count, chunks.capacity, tailAddress, tail.capacity)
    }

    /// How many times the published list has been grown.
    var debugChunkListGrowths: Int {
        lock.lock()
        defer { lock.unlock() }
        return chunkListGrowths
    }

    /// A hook the reading thread runs after it has released the lock and
    /// before it copies the range, so a test can hold that read in flight
    /// while the writer appends. Nothing in the app sets it.
    var debugAfterSnapshot: (@Sendable () -> Void)?
    #endif
}

extension AudioSampleStore: AppleLiveSampleSource {
    var sampleCount: Int { count }
}
