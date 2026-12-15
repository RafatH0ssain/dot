import DotCore
import Foundation
import os

/// The tail a stop still owes, before anything has been copied.
///
/// A stop hands its transcribe step the audio that is still open after the
/// live loop, as a range of the take the recorder handed over. The take and
/// the range travel to ``StopTailWork/prepare(_:noiseFloorDBFS:maxSegmentSeconds:)``
/// as values: nothing is copied or measured on the main actor.
struct StopTailRequest: Sendable {
    /// The whole take, as the recorder handed it over.
    let samples: [Int16]
    /// The offsets of the tail inside the take.
    let range: Range<Int>
}

/// A stop's tail after it was taken off the main actor: the audio to send and
/// how many requests it becomes.
struct StopTail: Sendable, Equatable {
    /// The samples of the tail the stop still owes.
    let samples: [Int16]
    /// How many requests the trimmed tail needs.
    let segments: Int
}

/// The one part of a stop that grows with the length of the take.
///
/// Copying the tail out of the take, cutting its room tone and counting the
/// requests it becomes all scale with the audio, so they run together on a
/// concurrent executor and the main actor only sees the result. The trimmer
/// and the segmenter are the ones the transcriber uses on the audio it sends,
/// so the plan names the requests that will really be made and a take whose
/// lead-in was cut is not reported as replanned.
enum StopTailWork {
    /// Copies the tail, trims its room tone and counts its segments away from
    /// the main actor.
    ///
    /// - Parameters:
    ///   - request: the take and the range of the tail still owed.
    ///   - noiseFloorDBFS: the room floor of the device that recorded the
    ///     take, or `nil` when nothing has measured it.
    ///   - maxSegmentSeconds: the longest segment one request may carry.
    /// - Returns: the copied tail and the number of requests it becomes.
    @concurrent
    static func prepare(
        _ request: StopTailRequest,
        noiseFloorDBFS: Double?,
        maxSegmentSeconds: Int
    ) async -> StopTail {
        let piece = Array(request.samples[request.range])
        #if DEBUG
        let hooks = debugHooks.withLock { $0 }
        hooks.willTrim()
        holdForSlowTrim(hooks.delay)
        #endif
        let segments = plannedSegments(
            samples: piece,
            noiseFloorDBFS: noiseFloorDBFS,
            maxSegmentSeconds: maxSegmentSeconds
        )
        #if DEBUG
        hooks.didTrim()
        #endif
        return StopTail(samples: piece, segments: segments)
    }

    /// How many requests a piece of audio needs once its room tone is cut.
    ///
    /// The transcriber counts its own segments from the audio it sends and
    /// cuts the room tone with the same trimmer and the same floor, so this is
    /// the count of the requests that will really be made.
    ///
    /// - Parameters:
    ///   - samples: the piece that is about to be sent.
    ///   - noiseFloorDBFS: the room floor of the device, or `nil`.
    ///   - maxSegmentSeconds: the longest segment one request may carry.
    /// - Returns: the number of requests the piece needs.
    static func plannedSegments(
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
}

#if DEBUG
/// Holds the calling thread for `delay` seconds.
///
/// It is a synchronous function so the wait stays a block on the thread that
/// is doing the work, as a slow trim is, instead of a suspension that would
/// leave the main actor free even if the trim itself ran on it.
private func holdForSlowTrim(_ delay: TimeInterval) {
    guard delay > 0 else { return }
    Thread.sleep(forTimeInterval: delay)
}

extension StopTailWork {
    /// What a test installs to hold a slow trim and to see when it runs.
    ///
    /// The app never sets these. They exist so a test can prove the main actor
    /// answers while the trim is still working: the wait blocks the thread
    /// doing the work, as a slow trim would, and the two callbacks fire on
    /// that same thread.
    struct DebugHooks: Sendable {
        /// A wait standing in for a slow trim, in seconds.
        var delay: TimeInterval = 0
        /// Runs on the thread doing the work before the trim.
        var willTrim: @Sendable () -> Void = {}
        /// Runs on that same thread after the trim.
        var didTrim: @Sendable () -> Void = {}
    }

    /// The hooks ``prepare(_:noiseFloorDBFS:maxSegmentSeconds:)`` reads in a
    /// debug build.
    ///
    /// They live behind a lock because the work reads them on whatever thread
    /// runs it while a test writes them on the main actor.
    static let debugHooks = OSAllocatedUnfairLock(initialState: DebugHooks())
}
#endif
