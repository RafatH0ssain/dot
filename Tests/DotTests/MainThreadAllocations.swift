import Darwin

/// Counts the heap allocations and frees made on the main thread while a
/// block runs, through libmalloc's `malloc_logger` hook.
///
/// libmalloc calls the hook, when one is set, on every malloc, calloc,
/// realloc and free in every zone; a realloc counts as one allocation and
/// one free. The hook is a C function that touches only two counters, so it
/// cannot allocate itself, and it ignores other threads, so a background
/// queue of the test runner does not count against the block.
enum MainThreadAllocations {
    private typealias Logger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

    nonisolated(unsafe) private static var allocations = 0
    nonisolated(unsafe) private static var frees = 0

    /// The address of libmalloc's `malloc_logger` pointer.
    nonisolated(unsafe) private static let slot: UnsafeMutablePointer<Logger?>? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return nil }
        return symbol.assumingMemoryBound(to: Logger?.self)
    }()

    static var isAvailable: Bool { slot != nil }

    /// The flags are `MALLOC_LOG_TYPE_ALLOCATE` (2) and
    /// `MALLOC_LOG_TYPE_DEALLOCATE` (4), written as literals so the hook
    /// reads no lazily initialised global.
    private static let logger: Logger = { type, _, _, _, _, _ in
        guard pthread_main_np() != 0 else { return }
        if type & 2 != 0 { MainThreadAllocations.allocations += 1 }
        if type & 4 != 0 { MainThreadAllocations.frees += 1 }
    }

    nonisolated(unsafe) private static var warmed = false

    /// The allocations and frees `body` made on the main thread. The first
    /// call measures an empty block once before `body`, so the hook's own
    /// first run (binding `pthread_main_np` and the counters) is not counted.
    static func count(_ body: () -> Void) -> (allocations: Int, frees: Int) {
        guard let slot else { return (0, 0) }
        if !warmed {
            warmed = true
            _ = measure(slot) {}
        }
        return measure(slot, body)
    }

    private static func measure(_ slot: UnsafeMutablePointer<Logger?>, _ body: () -> Void) -> (allocations: Int, frees: Int) {
        allocations = 0
        frees = 0
        let previous = slot.pointee
        let hook = logger
        slot.pointee = hook
        body()
        slot.pointee = previous
        return (allocations, frees)
    }
}
