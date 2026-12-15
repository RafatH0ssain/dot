import DotCore
import Foundation
import QuartzCore
import os

/// The visualizer's frames, measured where they reach the screen.
///
/// The owner judges the visualizer by his own takes, so each take ends with one
/// `visualizer.presenter.frames` line: how many frames the display reported
/// presented, how evenly they arrived, how long drawing them took and how many
/// were skipped. Presentation is reported by Metal on a thread of its own and
/// drawing by the visualizer's thread, so every record takes a lock.
///
/// It also keeps the process-wide count of presented frames that the main
/// thread's watchdogs read across a gap (see ``presentedFrames``).
final class VisualizerPresenterStatistics: Sendable {
    struct Summary: Equatable, Sendable {
        let presented: Int
        let intervalP50: Double
        let intervalP95: Double
        let intervalMax: Double
        let over25ms: Int
        let rasterP95: Double
        let rasterMax: Double
        let skipped: Int
        /// How long after the take began the thread committed its first
        /// drawable, in milliseconds, or -1 when it committed none.
        let firstCommitMS: Double
        /// How long after the take began the display first reported one of
        /// the thread's frames on screen, in milliseconds, or -1 when it
        /// reported none.
        let firstPresentedMS: Double
        /// How many frames the main thread drew while the thread's layer was
        /// shown and its frames had not yet taken the card over.
        let overlapFrames: Int
    }

    /// How many intervals and draw times a take keeps for its percentiles:
    /// sixty seconds at 120 Hz. The counts and the maxima cover the whole take.
    static let capacity = 7_200

    private static let presentedCounter = OSAllocatedUnfairLock(initialState: 0)

    /// Every frame a presenter has put on screen since launch.
    ///
    /// It only grows. `FrameDropMonitor` and `MainThreadHeartbeat` read it at
    /// both ends of a gap, so their lines can say how many visualizer frames
    /// reached the screen while the main thread was away.
    static var presentedFrames: Int {
        presentedCounter.withLock { $0 }
    }

    private static let driving = OSAllocatedUnfairLock(initialState: false)

    /// Whether a presenter is drawing the live take, which is when the
    /// watchdogs' lines say how many of its frames reached the screen.
    static var isDrivingTake: Bool {
        get { driving.withLock { $0 } }
        set { driving.withLock { $0 = newValue } }
    }

    /// The take's measurements. The two rings are allocated once and reused
    /// take after take; a take only moves the cursors back.
    private struct Window: Sendable {
        var active = false
        /// Which take this window measures. A frame or a report that arrives
        /// for an earlier take is not counted here: a drawable of the take
        /// before can still be in flight when the next take begins.
        var take = 0
        /// When the take began, on the media clock, for the two firsts below.
        var startedAt: CFTimeInterval = 0
        var presented = 0
        var lastPresentedAt: CFTimeInterval?
        var intervals = [Double](repeating: 0, count: VisualizerPresenterStatistics.capacity)
        var intervalCursor = 0
        var intervalStored = 0
        var intervalMax = 0.0
        var over25ms = 0
        var rasters = [Double](repeating: 0, count: VisualizerPresenterStatistics.capacity)
        var rasterCursor = 0
        var rasterStored = 0
        var rasterMax = 0.0
        var skipped = 0
        /// When the thread's first drawable was committed, if one was.
        var firstCommitAt: CFTimeInterval?
        /// When the display first reported one of its frames on screen, if it
        /// ever did.
        var firstPresentedAt: CFTimeInterval?
        /// Frames the main thread drew under the thread's shown layer.
        var overlapFrames = 0

        /// Starts over without letting go of the rings.
        mutating func reset(active: Bool) {
            self.active = active
            presented = 0
            lastPresentedAt = nil
            intervalCursor = 0
            intervalStored = 0
            intervalMax = 0
            over25ms = 0
            rasterCursor = 0
            rasterStored = 0
            rasterMax = 0
            skipped = 0
            firstCommitAt = nil
            firstPresentedAt = nil
            overlapFrames = 0
        }

        /// The figures of the take so far. The stored values are copied out,
        /// so the rings stay the window's own and are never copied on write.
        var snapshot: Snapshot {
            Snapshot(
                presented: presented,
                intervals: Array(intervals[0..<intervalStored]),
                intervalMax: intervalMax,
                over25ms: over25ms,
                rasters: Array(rasters[0..<rasterStored]),
                rasterMax: rasterMax,
                skipped: skipped,
                firstCommitAt: firstCommitAt,
                firstPresentedAt: firstPresentedAt,
                startedAt: startedAt,
                overlapFrames: overlapFrames
            )
        }
    }

    private struct Snapshot {
        let presented: Int
        let intervals: [Double]
        let intervalMax: Double
        let over25ms: Int
        let rasters: [Double]
        let rasterMax: Double
        let skipped: Int
        let firstCommitAt: CFTimeInterval?
        let firstPresentedAt: CFTimeInterval?
        let startedAt: CFTimeInterval
        let overlapFrames: Int
    }

    private let window = OSAllocatedUnfairLock(initialState: Window())

    /// How long each switch between the two layers took, in milliseconds,
    /// the last 1024 of them.
    private let handovers = OSAllocatedUnfairLock(initialState: [Double]())

    /// Records one switch between the Metal layer and the main thread's.
    func recordHandover(milliseconds: Double) {
        handovers.withLock { times in
            if times.count >= 1024 { times.removeFirst() }
            times.append(milliseconds)
        }
    }

    /// The switches recorded so far, oldest first.
    var handoverTimes: [Double] {
        handovers.withLock { $0 }
    }

    /// Starts a take's window.
    ///
    /// - Parameters:
    ///   - now: when the take began, on the media clock.
    ///   - take: which take the window measures; frames and reports that name
    ///     another take are not counted in it.
    func beginTake(now: CFTimeInterval = CACurrentMediaTime(), take: Int = 0) {
        window.withLock {
            $0.reset(active: true)
            $0.startedAt = now
            $0.take = take
        }
    }

    /// Notes that the thread committed its first drawable of the take.
    ///
    /// - Parameters:
    ///   - now: when it was committed, on the media clock.
    ///   - take: the take the frame belongs to.
    func recordCommit(now: CFTimeInterval = CACurrentMediaTime(), take: Int = 0) {
        window.withLock { window in
            guard window.active, window.take == take, window.firstCommitAt == nil else { return }
            window.firstCommitAt = now
        }
    }

    /// Records one frame the main thread drew while the thread's layer was
    /// shown and had not yet taken the card over.
    func recordOverlap() {
        window.withLock { window in
            guard window.active else { return }
            window.overlapFrames += 1
        }
    }

    /// Starts the next interval afresh, after the presenter was paused: the
    /// time the display slept is not an interval between two frames.
    func resetCadence() {
        window.withLock { $0.lastPresentedAt = nil }
    }

    /// Records a frame the display reported on screen.
    ///
    /// - Parameters:
    ///   - time: the drawable's `presentedTime`, on the media clock.
    ///   - reportedAt: when the report arrived, on the media clock, for the
    ///     take's first report.
    ///   - take: the take the frame belongs to.
    func recordPresented(
        at time: CFTimeInterval,
        reportedAt: CFTimeInterval = CACurrentMediaTime(),
        take: Int = 0
    ) {
        guard time > 0 else { return }
        Self.presentedCounter.withLock { $0 += 1 }
        window.withLock { window in
            guard window.active, window.take == take else { return }
            if window.firstPresentedAt == nil { window.firstPresentedAt = reportedAt }
            window.presented += 1
            if let last = window.lastPresentedAt, time > last {
                let interval = (time - last) * 1000
                window.intervals[window.intervalCursor] = interval
                window.intervalCursor = (window.intervalCursor + 1) % Self.capacity
                window.intervalStored = min(window.intervalStored + 1, Self.capacity)
                window.intervalMax = max(window.intervalMax, interval)
                if interval > 25 { window.over25ms += 1 }
            }
            if window.lastPresentedAt.map({ time > $0 }) ?? true {
                window.lastPresentedAt = time
            }
        }
    }

    /// Records how long one frame took to draw, in milliseconds.
    func recordRaster(milliseconds: Double) {
        window.withLock { window in
            guard window.active else { return }
            window.rasters[window.rasterCursor] = milliseconds
            window.rasterCursor = (window.rasterCursor + 1) % Self.capacity
            window.rasterStored = min(window.rasterStored + 1, Self.capacity)
            window.rasterMax = max(window.rasterMax, milliseconds)
        }
    }

    /// Records a frame that was not drawn or not presented.
    func recordSkipped() {
        window.withLock { window in
            guard window.active else { return }
            window.skipped += 1
        }
    }

    /// The statistics of the take so far.
    func current() -> Summary {
        let snapshot = window.withLock { $0.snapshot }
        return Self.summary(of: snapshot)
    }

    /// Ends the take's window and writes its line.
    ///
    /// - Returns: the summary, or `nil` when no take was being measured.
    @discardableResult
    func finishTake() -> Summary? {
        let finished: Snapshot? = window.withLock { window in
            guard window.active else { return nil }
            let snapshot = window.snapshot
            window.reset(active: false)
            return snapshot
        }
        guard let finished else { return nil }
        let summary = Self.summary(of: finished)
        Log.shared.info("visualizer.presenter.frames", [
            "presented": .int(summary.presented),
            "interval_p50_ms": .double(summary.intervalP50),
            "interval_p95_ms": .double(summary.intervalP95),
            "interval_max_ms": .double(summary.intervalMax),
            "over_25_ms": .int(summary.over25ms),
            "raster_p95_ms": .double(summary.rasterP95),
            "raster_max_ms": .double(summary.rasterMax),
            "skipped": .int(summary.skipped),
            "first_commit_ms": .double(summary.firstCommitMS),
            "first_presented_ms": .double(summary.firstPresentedMS),
            "overlap_frames": .int(summary.overlapFrames),
        ])
        return summary
    }

    private static func summary(of snapshot: Snapshot) -> Summary {
        Summary(
            presented: snapshot.presented,
            intervalP50: HUDFrameStatistics.percentile(snapshot.intervals, 0.50),
            intervalP95: HUDFrameStatistics.percentile(snapshot.intervals, 0.95),
            intervalMax: snapshot.intervalMax,
            over25ms: snapshot.over25ms,
            rasterP95: HUDFrameStatistics.percentile(snapshot.rasters, 0.95),
            rasterMax: snapshot.rasterMax,
            skipped: snapshot.skipped,
            firstCommitMS: snapshot.firstCommitAt.map { ($0 - snapshot.startedAt) * 1000 } ?? -1,
            firstPresentedMS: snapshot.firstPresentedAt.map { ($0 - snapshot.startedAt) * 1000 } ?? -1,
            overlapFrames: snapshot.overlapFrames
        )
    }
}
