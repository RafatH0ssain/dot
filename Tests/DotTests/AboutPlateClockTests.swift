import AppKit
import Darwin
import DotCore
import QuartzCore
import SwiftUI
import XCTest
@testable import Dot

/// The plate's one shared clock: it stops while the page cannot be seen,
/// its poses are continuous at 120 Hz from 60 Hz input, its visit telemetry
/// counts stalls, and its frame cost stays inside the budget.
@MainActor
final class AboutPlateClockTests: XCTestCase {
    /// An off-screen window whose occlusion and screen the test sets.
    private final class OcclusionWindow: OffscreenWindow {
        var occlusion: NSWindow.OcclusionState = .visible {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }
        var screenOverride: NSScreen?
        override var occlusionState: NSWindow.OcclusionState { occlusion }
        override var screen: NSScreen? { screenOverride ?? super.screen }
    }

    /// A screen at a rate no real display reports, so a report that writes a
    /// real screen's rate cannot pass for the rate the test set.
    private final class TestScreen: NSScreen {
        override var maximumFramesPerSecond: Int { 241 }
    }

    private struct Host {
        let window: OcclusionWindow
        let hosting: NSHostingView<AnyView>
        let probe: AboutLiveProbe
    }

    private func pump(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    /// Runs the main loop until `condition` holds, or `seconds` pass.
    @discardableResult
    private func wait(until condition: () -> Bool, seconds: Double = 3) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    /// Runs the main loop until `condition` holds, or `seconds` pass, keeping
    /// a ring alive on the plate on every pass.
    ///
    /// The pause loop unparks on a task the main actor runs when the run loop
    /// yields, and it unpauses only while the clock is unsettled. A ring lives
    /// 1.4 s, so a pass the machine holds for longer than that expires the
    /// ring armed before it, and the loop parks the clock at rest. The ring is
    /// therefore re-armed after every pass as well as before the first, and
    /// once the deadline passes the ring just armed still gets one more pass
    /// to reach the clock. The deadline is generous so only a real failure
    /// exhausts it.
    @discardableResult
    private func waitTicking(
        in store: AboutMotionStore,
        seconds: Double = 10,
        until condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        keepMoving(store)
        while !condition() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            if condition() { return true }
            keepMoving(store)
            if Date() >= deadline {
                // The ring just armed gets one more pass to reach the clock.
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
                return condition()
            }
        }
        return true
    }

    private func makeHost(now: (@MainActor @Sendable () -> Double)? = nil) throws -> Host {
        FontFixture.register()
        let probe = AboutLiveProbe()
        let size = CGSize(width: 820, height: 600)
        var page = AboutPage(version: "1.0", build: "1", updateCheck: { .upToDate }, probe: probe)
        if let now { page.now = now }
        let root = AnyView(
            DotPageScrollContainer(content: page.padding(.horizontal, 28).frame(maxWidth: .infinity, alignment: .leading))
                .frame(width: size.width, height: size.height)
        )
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = OcclusionWindow(size: size)
        window.contentView = hosting
        window.orderFrontRegardless()
        // The page reports its window from a posted task, which can arrive
        // later than a fixed pump on a busy machine.
        let attached = wait(until: { probe.store != nil && probe.windowPresent == true })
        XCTAssertTrue(attached, "the page never attached to its window")
        pump(0.05)
        return Host(window: window, hosting: hosting, probe: probe)
    }

    /// Keeps a ring alive on the plate so the clock always has something to
    /// draw while the test watches it. The ring is stamped with the store's
    /// own clock, so a store driven by a test clock sees it as current.
    private func keepMoving(_ store: AboutMotionStore) {
        store.emitRipple(at: CGPoint(x: 200, y: 60), at: store.now())
    }

    /// Ticks the shared clock delivers over `seconds`, refreshing a ring
    /// every half second so the clock never parks on its own.
    private func ticks(over seconds: Double, store: AboutMotionStore) -> Int {
        let before = store.tick
        var elapsed = 0.0
        while elapsed < seconds {
            keepMoving(store)
            pump(0.5)
            elapsed += 0.5
        }
        return store.tick - before
    }

    /// The clock stops completely while the page is hidden, while its window
    /// is ordered out and while the window is occluded, and runs again when
    /// it can be seen.
    func testTheClockStopsWhileThePlateCannotBeSeen() throws {
        DotMotion.reducesMotionOverride = false
        AboutEntranceGate.lastStartedAt = AboutTimebase.now()
        defer {
            DotMotion.reducesMotionOverride = nil
            AboutEntranceGate.lastStartedAt = nil
        }
        let host = try makeHost()
        defer { host.window.close() }
        let store = try XCTUnwrap(host.probe.store, "no store")

        let visible = ticks(over: 1, store: store)
        XCTAssertGreaterThan(visible, 30, "the clock did not run while the plate was visible")

        host.hosting.isHidden = true
        pump(0.05)
        let hidden = ticks(over: 2, store: store)
        host.hosting.isHidden = false
        pump(0.05)
        let afterUnhide = ticks(over: 0.5, store: store)

        host.window.orderOut(nil)
        pump(0.05)
        let orderedOut = ticks(over: 2, store: store)
        host.window.orderFrontRegardless()
        host.window.occlusion = .visible
        pump(0.05)
        let afterOrderFront = ticks(over: 0.5, store: store)

        host.window.occlusion = []
        pump(0.05)
        let occluded = ticks(over: 2, store: store)
        host.window.occlusion = .visible
        pump(0.05)
        let afterOcclusion = ticks(over: 0.5, store: store)

        print("PLATE-CLOCK ticks visible \(visible) hidden \(hidden) ordered-out \(orderedOut) occluded \(occluded); resumed \(afterUnhide)/\(afterOrderFront)/\(afterOcclusion)")
        XCTAssertEqual(hidden, 0, "the clock ticked while the page was hidden")
        XCTAssertEqual(orderedOut, 0, "the clock ticked while the window was ordered out")
        XCTAssertEqual(occluded, 0, "the clock ticked while the window was occluded")
        XCTAssertGreaterThan(afterUnhide, 10, "the clock did not resume after the page was shown")
        XCTAssertGreaterThan(afterOrderFront, 10, "the clock did not resume after the window came back")
        XCTAssertGreaterThan(afterOcclusion, 10, "the clock did not resume after the occlusion ended")

        // Resuming does not jump: the frame drawn is the frame of now.
        let now = AboutTimebase.now()
        let input = store.frameInput()
        let newest = try XCTUnwrap(input.ripples.min(by: { $0.elapsed < $1.elapsed }))
        let anchor = try XCTUnwrap(store.ripples.max(by: { $0.startedAt < $1.startedAt }))
        XCTAssertEqual(newest.elapsed, now - anchor.startedAt, accuracy: 6, "the resumed frame is not the frame of now")
    }

    /// The plate inside the real Settings window.
    ///
    /// The retained page host keeps a visited page alive and hides it with
    /// `NSView.isHidden`, and the retained window is ordered out on close. The
    /// plate's ticker must deliver nothing while the page or the window cannot
    /// be seen, resume within two frames when the page is shown again, and
    /// draw the frame of now rather than one from before the hide.
    func testTheSettingsWindowStopsAndResumesThePlateClock() throws {
        XCTAssertTrue(FontFixture.register())
        DotMotion.reducesMotionOverride = false
        AboutEntranceGate.lastStartedAt = AboutTimebase.now()
        defer {
            DotMotion.reducesMotionOverride = nil
            AboutEntranceGate.lastStartedAt = nil
        }
        let probe = AboutLiveProbe()
        let selection = SettingsReplaySelection()
        selection.aboutProbe = probe
        // The replay selection starts on General; name About before the window
        // opens so the later switch to General is a change the page sees.
        selection.page = .about
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        controller.show(
            store: store,
            providers: MenuBuilder.providerRows(config: store.config) { _ in false },
            tab: 4,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            selectionBinding: selection
        )
        defer { controller.close() }
        // The cached page host swaps its root view once as the window opens,
        // which rebuilds the page's window bridge; wait until the page has
        // attached for good before reading anything from it.
        XCTAssertTrue(
            wait(until: { probe.store != nil && probe.windowPresent == true }),
            "the About page never attached inside the Settings window")
        pump(0.15)
        XCTAssertTrue(wait(until: { probe.store != nil }), "the rebuilt About page left no store")
        let window = try XCTUnwrap(
            NSApplication.shared.windows.last { $0.title == "Dot Settings" },
            "no Settings window exists")
        XCTAssertEqual(window.frame.origin.x, -20_000, "the Settings window was placed on a display")
        let motion = try XCTUnwrap(probe.store, "the About page made no store")
        let ticker = try XCTUnwrap(plateTicker(in: window.contentView), "the About plate has no ticker")
        let click = CGPoint(x: 200, y: 60)

        // A click ring is spreading on the plate.
        motion.emitRipple(at: click, at: AboutTimebase.now())
        pump(0.15)
        XCTAssertGreaterThan(motion.tick, 0, "the opening About page did not tick")

        // Switching away hides the cached page. A ring is kept alive through
        // the whole second, so only the hidden page can stop the clock.
        selection.page = .general
        pump(0.1)
        let hiddenTicker = ticker.deliveredFrames
        let hiddenClock = motion.tick
        for _ in 0..<4 {
            motion.emitRipple(at: click, at: AboutTimebase.now())
            pump(0.25)
        }
        XCTAssertEqual(motion.tick - hiddenClock, 0, "the plate clock ticked while the page was hidden")
        XCTAssertLessThanOrEqual(
            ticker.deliveredFrames - hiddenTicker, 1,
            "the ticker delivered \(ticker.deliveredFrames - hiddenTicker) frames while the page was hidden")
        XCTAssertFalse(ticker.isRunning, "the ticker is still running while the page is hidden")

        // Switching back resumes the clock within two frames.
        selection.page = .about
        motion.emitRipple(at: click, at: AboutTimebase.now())
        let resumeTicker = ticker.deliveredFrames
        let resumeClock = motion.tick
        var resumedAfter = -1
        let resumeDeadline = Date().addingTimeInterval(1)
        while Date() < resumeDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            if motion.tick > resumeClock {
                resumedAfter = ticker.deliveredFrames - resumeTicker
                break
            }
        }
        XCTAssertGreaterThanOrEqual(resumedAfter, 0, "the plate clock did not resume when the page was shown")
        XCTAssertLessThanOrEqual(resumedAfter, 2, "the plate clock resumed after \(resumedAfter) ticker frames")

        // The ring the resumed frame draws is the frame of now, not one from
        // before the hide.
        let now = AboutTimebase.now()
        let frame = motion.frameInput()
        let drawn = try XCTUnwrap(frame.ripples.min { $0.elapsed < $1.elapsed }, "the resumed frame drew no ring")
        let anchor = try XCTUnwrap(motion.ripples.max { $0.startedAt < $1.startedAt }, "the store kept no ring anchor")
        XCTAssertEqual(drawn.elapsed, now - anchor.startedAt, accuracy: 6, "the resumed frame is not the frame of now")

        // The retained close orders the window out and keeps the page alive;
        // the clock must stop.
        motion.emitRipple(at: click, at: AboutTimebase.now())
        controller.close()
        pump(0.1)
        let closedTicker = ticker.deliveredFrames
        let closedClock = motion.tick
        for _ in 0..<4 {
            motion.emitRipple(at: click, at: AboutTimebase.now())
            pump(0.25)
        }
        XCTAssertEqual(motion.tick - closedClock, 0, "the plate clock ticked after the window was ordered out")
        XCTAssertLessThanOrEqual(
            ticker.deliveredFrames - closedTicker, 1,
            "the ticker delivered \(ticker.deliveredFrames - closedTicker) frames after the window was ordered out")
        XCTAssertFalse(ticker.isRunning, "the ticker is still running after the window was ordered out")
    }

    /// The plate's ticker inside a view tree.
    private func plateTicker(in view: NSView?) -> AboutPlateTicker? {
        guard let view else { return nil }
        if let plate = view as? AboutPlateClickView { return plate.ticker }
        for sub in view.subviews {
            if let found = plateTicker(in: sub) { return found }
        }
        return nil
    }

    /// Pointer events at 60 Hz still give a dot whose pose changes smoothly at
    /// 120 Hz: its second difference stays small. A pose updated only when an
    /// event arrives would stair-step and fail the same bound.
    func testSixtyHertzInputGivesContinuousPoses() {
        let store = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
        store.plateSize = AboutMotion.Plate.referenceSize
        let start = 1_000.0
        func pointer(at time: Double) -> CGPoint {
            let t = (time - start) / 1000
            return CGPoint(x: 120 + 220 * sin(t * 2.4), y: 60 + 28 * sin(t * 3.1))
        }
        var events: [Double] = []
        var time = start
        while time < start + 1_500 {
            events.append(time)
            time += 1000.0 / 60
        }
        var smooth: [CGPoint] = []
        var held: [CGPoint] = []
        var nextEvent = 0
        var lastEventPose = CGPoint.zero
        var sample = start
        while sample < start + 1_500 {
            while nextEvent < events.count, events[nextEvent] <= sample + 1e-9 {
                store.movePointer(pointer(at: events[nextEvent]), at: events[nextEvent])
                lastEventPose = store.input(at: events[nextEvent]).companion?.centre ?? .zero
                nextEvent += 1
            }
            smooth.append(store.input(at: sample).companion?.centre ?? .zero)
            held.append(lastEventPose)
            sample += 1000.0 / 120
        }
        func worstSecondDifference(_ poses: [CGPoint]) -> Double {
            var worst = 0.0
            // Skip the first 200 ms, while the dot pours out of the corner.
            for index in 25..<(poses.count - 1) {
                let dx = poses[index + 1].x - 2 * poses[index].x + poses[index - 1].x
                let dy = poses[index + 1].y - 2 * poses[index].y + poses[index - 1].y
                worst = max(worst, hypot(dx, dy))
            }
            return worst
        }
        let smoothWorst = worstSecondDifference(smooth)
        let heldWorst = worstSecondDifference(held)
        print(String(format: "POSE-120HZ second difference %.3f pt; held at events %.3f pt", smoothWorst, heldWorst))
        let bound = 1.0
        XCTAssertLessThanOrEqual(smoothWorst, bound, "the 120 Hz pose stair-steps")
        XCTAssertGreaterThan(heldWorst, bound, "the bound cannot tell a held pose from a continuous one")
    }

    /// The visit statistics count frames, the longest gap and every gap over
    /// one and a half frames, and skip the time the clock was stopped.
    func testTheVisitStatisticsCountAStall() {
        var steady = AboutVisitStatistics(displayHz: 120)
        var stalled = AboutVisitStatistics(displayHz: 120)
        var time = 0.0
        for frame in 0..<120 {
            steady.tick(at: Double(frame) * 1000 / 120)
            // One frame arrives 32 ms late and every later frame with it.
            stalled.tick(at: time)
            time += 1000.0 / 120 + (frame == 60 ? 32 : 0)
        }
        // A stop is not a gap.
        stalled.breakStretch()
        stalled.tick(at: time + 5_000)
        XCTAssertEqual(steady.frames, 119)
        XCTAssertEqual(steady.gapsOverOneAndAHalfFrames, 0, "a steady clock reported a stall")
        XCTAssertEqual(stalled.gapsOverOneAndAHalfFrames, 1, "the stalled frame was not counted")
        XCTAssertEqual(stalled.longestGapMS, 1000.0 / 120 + 32, accuracy: 1e-6)
        // The median is the centre of the bin that holds it, within half a
        // bin of the interval the clock delivered.
        let halfBin = AboutVisitStatistics.intervalBinWidthMS / 2
        XCTAssertEqual(steady.frameIntervalMS, 1000.0 / 120, accuracy: halfBin, "the median interval is not the delivered one")
        XCTAssertEqual(stalled.frameIntervalMS, 1000.0 / 120, accuracy: halfBin, "one late frame moved the median interval")
        XCTAssertEqual(
            stalled.expectedFrames,
            Int((stalled.durationMS / stalled.frameIntervalMS).rounded()),
            "the expected frame count is not the interval the clock delivered"
        )
        XCTAssertLessThan(stalled.durationMS, 2_000, "the stopped time was counted as a gap")
    }

    /// A visit far longer than any list of intervals would keep still reads
    /// its median, its longest gap and its single stall off the histogram.
    func testALongVisitKeepsItsMedianAndItsStalls() {
        var stats = AboutVisitStatistics(displayHz: 120)
        var time = 0.0
        for frame in 0..<200_000 {
            stats.tick(at: time)
            time += 1000.0 / 120 + (frame == 100_000 ? 32 : 0)
        }
        XCTAssertEqual(stats.frames, 199_999)
        XCTAssertEqual(
            stats.frameIntervalMS, 1000.0 / 120,
            accuracy: AboutVisitStatistics.intervalBinWidthMS / 2,
            "the median of a long visit is not the interval it delivered")
        XCTAssertEqual(stats.gapsOverOneAndAHalfFrames, 1, "the one stalled frame was lost")
        XCTAssertEqual(stats.longestGapMS, 1000.0 / 120 + 32, accuracy: 1e-6)
    }

    /// A 25.2 ms interval on a 60 Hz clock is over one and a half frames of the
    /// median the visit delivered, and is counted: a gap that lands in the
    /// same histogram bin as the threshold is not dropped.
    func testAFrameJustOverOneAndAHalfFramesAtSixtyHertzIsCounted() {
        var stats = AboutVisitStatistics(displayHz: 60)
        var time = 0.0
        for frame in 0..<120 {
            stats.tick(at: time)
            // Three frames arrive 8.53 ms late: a 25.2 ms interval.
            time += 1000.0 / 60 + (frame == 20 || frame == 60 || frame == 100 ? 8.5333 : 0)
        }
        let halfBin = AboutVisitStatistics.intervalBinWidthMS / 2
        XCTAssertEqual(stats.frames, 119)
        XCTAssertEqual(stats.frameIntervalMS, 1000.0 / 60, accuracy: halfBin, "the median is not the 60 Hz frame")
        XCTAssertEqual(stats.longestGapMS, 25.2, accuracy: 0.001)
        XCTAssertEqual(stats.gapsOverOneAndAHalfFrames, 3, "the 25.2 ms gaps were dropped")
    }

    /// A clock slower than the histogram's last bin still counts the gaps over
    /// one and a half frames of its median: a 250 ms clock reports its stalls
    /// instead of none.
    func testASlowClockCountsTheGapsOverOneAndAHalfFrames() {
        var stats = AboutVisitStatistics(displayHz: 60)
        var time = 0.0
        for frame in 0..<60 {
            stats.tick(at: time)
            // Two frames arrive 150 ms late: a 400 ms interval on a 250 ms clock.
            time += frame == 20 || frame == 40 ? 400 : 250
        }
        XCTAssertEqual(stats.frames, 59)
        XCTAssertEqual(stats.longestGapMS, 400, accuracy: 0.001)
        // The median lands in the histogram's last bin, whose centre is the
        // slowest median the histogram can report.
        XCTAssertEqual(stats.frameIntervalMS, 199.75, accuracy: 0.001)
        XCTAssertEqual(stats.gapsOverOneAndAHalfFrames, 2, "a slow clock reported no stalls")
    }

    /// One log line per visit with every field, from the store's own frames.
    func testAVisitLogsOneLineWithItsStatistics() {
        let clock = TestClockBox()
        let store = AboutMotionStore(now: { MainActor.assumeIsolated { clock.time } }, scheduler: AboutTimerWakeScheduler())
        var lines: [[String: LogValue]] = []
        store.onVisitEnded = { lines.append($0) }
        store.displayHz = 120
        store.attach()
        store.setPresented(true)
        store.emitRipple(at: CGPoint(x: 100, y: 60), at: clock.time)
        // The pause loop wakes on the run loop and unpauses the clock.
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(store.paused, "a ring did not start the clock")
        for frame in 0..<60 {
            clock.time += frame == 30 ? 40 : 1000.0 / 120
            store.frameTick()
        }
        store.setPresented(false, reason: .detached)
        store.detach()
        XCTAssertEqual(lines.count, 1, "a visit did not log exactly one line")
        let line = lines.first ?? [:]
        for key in ["duration_ms", "display_hz", "frame_interval_ms", "frames", "expected_frames", "longest_gap_ms",
                    "gaps_over_1_5_frames", "clicks", "wake_rings", "end_reason"] {
            XCTAssertNotNil(line[key], "the line has no \(key)")
        }
        if case .int(let gaps) = line["gaps_over_1_5_frames"] { XCTAssertEqual(gaps, 1) } else { XCTFail("gaps") }
        if case .int(let clicks) = line["clicks"] { XCTAssertEqual(clicks, 1) } else { XCTFail("clicks") }
        if case .double(let longest) = line["longest_gap_ms"] { XCTAssertEqual(longest, 40, accuracy: 0.1) } else { XCTFail("longest") }
        if case .double(let interval) = line["frame_interval_ms"] {
            XCTAssertEqual(
                interval, 1000.0 / 120, accuracy: AboutVisitStatistics.intervalBinWidthMS / 2,
                "the line has no median delivered interval")
        } else {
            XCTFail("frame_interval_ms")
        }
        if case .string(let reason) = line["end_reason"] {
            XCTAssertEqual(reason, "detached", "the line named the wrong end")
        } else {
            XCTFail("end_reason")
        }
    }

    /// Every end reason reaches the visit line.
    func testAVisitNamesItsEndReason() throws {
        func fields(for reason: AboutVisitEnd) -> [String: LogValue] {
            let clock = TestClockBox()
            let store = AboutMotionStore(now: { MainActor.assumeIsolated { clock.time } }, scheduler: AboutTimerWakeScheduler())
            var lines: [[String: LogValue]] = []
            store.onVisitEnded = { lines.append($0) }
            store.attach()
            store.setPresented(true)
            store.emitRipple(at: CGPoint(x: 100, y: 60), at: clock.time)
            // The pause loop wakes on the run loop and unpauses the clock.
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            for _ in 0..<3 {
                clock.time += 1000.0 / 120
                store.frameTick()
            }
            store.setPresented(false, reason: reason)
            store.detach()
            XCTAssertEqual(lines.count, 1, "\(reason.rawValue) did not log exactly one line")
            return lines.first ?? [:]
        }
        for reason in [AboutVisitEnd.hidden, .orderedOut, .occluded, .miniaturized, .closed, .detached] {
            let line = fields(for: reason)
            if case .string(let value)? = line["end_reason"] {
                XCTAssertEqual(value, reason.rawValue, "the line named the wrong end")
            } else {
                XCTFail("no end_reason for \(reason.rawValue)")
            }
        }
    }

    /// A visit still open when the app terminates writes its line to the real
    /// log before the app delegate flushes it. The plate's view observes the
    /// delegate's own notification, synchronously, where AppKit's termination
    /// notice arrives only after the flush.
    func testATerminationWritesTheOpenVisitBeforeTheLogFlushes() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-about-termination-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previousLogURL = Log.shared.url
        let logURL = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: logURL), "the test log could not be opened")
        defer {
            Log.shared.flush()
            if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
            try? FileManager.default.removeItem(at: directory)
        }

        // The view sits in a window that is on no display.
        let view = AboutPlateClickView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        let window = OcclusionWindow(size: CGSize(width: 64, height: 64))
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        let clock = TestClockBox()
        let store = AboutMotionStore(now: { MainActor.assumeIsolated { clock.time } }, scheduler: AboutTimerWakeScheduler())
        defer { store.detach() }
        view.bind(store)
        store.attach()
        store.emitRipple(at: CGPoint(x: 20, y: 20), at: clock.time)
        let advanced = Date().addingTimeInterval(2)
        while Date() < advanced, store.visit.frames < 2 {
            clock.time += 1000.0 / 120
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
        XCTAssertGreaterThanOrEqual(store.visit.frames, 2, "the plate's ticker never delivered two frames")

        NotificationCenter.default.post(name: .dotWillTerminate, object: nil)
        Log.shared.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        let line = try XCTUnwrap(
            text.split(separator: "\n").first { $0.contains("\"event\":\"about.motion\"") },
            "no about.motion line reached the log before it was flushed")
        XCTAssertTrue(
            line.contains("\"end_reason\":\"closed\""),
            "the termination line named the wrong end: \(line)")
    }

    /// The app delegate posts the plate's termination notice before it flushes
    /// the log, inside `applicationWillTerminate`.
    func testTheAppDelegateEndsTheOpenVisitBeforeItFlushesTheLog() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/Dot/AppDelegate.swift"),
            encoding: .utf8)
        let will = try XCTUnwrap(source.range(of: "func applicationWillTerminate("))
        let limit = source.range(of: "\n    // MARK:", range: will.upperBound..<source.endIndex)
            .map(\.lowerBound) ?? source.endIndex
        let body = source[will.lowerBound..<limit]
        let post = try XCTUnwrap(
            body.range(of: "NotificationCenter.default.post(name: .dotWillTerminate"),
            "the app delegate never ends the open About visit")
        let flush = try XCTUnwrap(
            body.range(of: "Log.shared.flush()"),
            "the app delegate never flushes the log")
        XCTAssertLessThan(post.lowerBound, flush.lowerBound, "the termination notice is posted after the log flush")
    }

    /// A new ticker takes the frame demand before the old one is dismantled.
    /// The old ticker's release must not clear the new one's callback, or the
    /// plate stays frozen until it is bound again.
    func testANewTickerKeepsTheDemandWhenTheOldOneReleasesIt() throws {
        let oldView = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let newView = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let store = AboutMotionStore(now: AboutTimebase.now, scheduler: AboutTimerWakeScheduler())
        let oldTicker = AboutPlateTicker(view: oldView)
        let newTicker = AboutPlateTicker(view: newView)
        defer {
            oldTicker.stop()
            newTicker.stop()
            store.detach()
        }
        store.attach()
        oldTicker.bind(store)
        newTicker.bind(store)
        // Make before dismantle: the page the new ticker belongs to binds it
        // before SwiftUI dismantles the old one.
        oldTicker.bind(nil)
        keepMoving(store)
        XCTAssertTrue(
            waitTicking(in: store, until: { !store.paused }),
            "the ring did not wake the clock")
        store.setPresented(true)
        let ticked = waitTicking(in: store, until: { store.tick > 0 })
        XCTAssertTrue(ticked, "the new ticker did not deliver ticks after the old one released the demand")
        XCTAssertTrue(newTicker.isRunning, "the new ticker is not the one running")
        XCTAssertFalse(oldTicker.isRunning, "the dismantled ticker is still running")
    }

    /// The main actor can be held for longer than a ring lives, as the CI
    /// runner held it for 1.3 s on the ticker handover: the pause loop's task
    /// runs only when the main actor yields, and by then the ring that kept
    /// the clock awake has expired. The plate is at rest then, and it must
    /// start again as soon as something moves on it. The clock and the wake
    /// scheduler are driven by hand so the ring's expiry lands before the
    /// loop's task runs every time.
    func testANewTickerTicksAfterTheMainActorWasHeldPastTheRingsLife() throws {
        let clock = TestClockBox()
        let scheduler = AboutDueScheduler()
        scheduler.time = clock.time
        let oldView = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let newView = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let store = AboutMotionStore(
            now: { MainActor.assumeIsolated { clock.time } }, scheduler: scheduler)
        let oldTicker = AboutPlateTicker(view: oldView)
        let newTicker = AboutPlateTicker(view: newView)
        defer {
            oldTicker.stop()
            newTicker.stop()
            store.detach()
        }
        store.attach()
        oldTicker.bind(store)
        newTicker.bind(store)
        oldTicker.bind(nil)
        store.emitRipple(at: CGPoint(x: 100, y: 60), at: clock.time)
        XCTAssertTrue(wait(until: { !store.paused }), "the ring did not wake the clock")
        // The main actor does not yield for longer than the ring lives: the
        // clock moves on to the wake the pause loop is waiting for without
        // the loop's task running in between, so when the task runs the ring
        // has expired and the clock is settled.
        clock.time += AboutMotion.Matrix.rippleDuration + 100
        scheduler.time = clock.time
        scheduler.fireAll()
        XCTAssertTrue(wait(until: { store.paused }), "the expired ring left the clock awake")
        store.setPresented(true)
        let ticked = waitTicking(in: store, until: { store.tick > 0 })
        XCTAssertTrue(ticked, "the plate did not tick once the main actor was free")
        XCTAssertTrue(newTicker.isRunning, "the new ticker is not the one running")
        XCTAssertFalse(oldTicker.isRunning, "the dismantled ticker is still running")
    }

    /// A page rebuilt in the make-before-dismantle order binds its view to the
    /// same store before SwiftUI dismantles the old one. The old view's
    /// dismantle must leave the new page's presentation and ticker alone.
    func testAnOldViewDismantledAfterTheNewPageKeepsThePlateTicking() throws {
        let store = AboutMotionStore(now: AboutTimebase.now, scheduler: AboutTimerWakeScheduler())
        store.attach()
        defer { store.detach() }
        let oldView = AboutPlateClickView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        oldView.bind(store)

        let newView = AboutPlateClickView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        let window = OcclusionWindow(size: CGSize(width: 64, height: 64))
        window.contentView = newView
        window.orderFrontRegardless()
        defer { window.close() }
        newView.bind(store)
        XCTAssertTrue(store.presented, "the new page did not present the plate")
        store.emitRipple(at: CGPoint(x: 20, y: 20), at: AboutTimebase.now())
        XCTAssertTrue(
            waitTicking(in: store, seconds: 2, until: { newView.ticker.isRunning }),
            "the new page's ticker never started")

        // Make before dismantle: the old view is dismantled after the new one
        // has bound the same store and started its ticker.
        oldView.bind(nil)
        XCTAssertTrue(store.presented, "the dismantled view withdrew the new page's presentation")
        XCTAssertTrue(newView.ticker.isRunning, "the dismantled view stopped the new page's ticker")
        let before = store.tick
        let end = Date().addingTimeInterval(0.3)
        while Date() < end {
            store.emitRipple(at: CGPoint(x: 20, y: 20), at: AboutTimebase.now())
            pump(0.05)
        }
        XCTAssertGreaterThan(store.tick, before, "the plate stopped ticking after the old view was dismantled")
    }

    /// A view replaced in the make-before-dismantle order can still report its
    /// presence after the new page has bound the same store and claimed its
    /// ticker. The old view's report must not withdraw the visible page's
    /// presentation once the new page owns the ticker.
    func testAnOldViewReportingPresenceCannotWithdrawTheNewPagesPresentation() throws {
        let store = AboutMotionStore(now: AboutTimebase.now, scheduler: AboutTimerWakeScheduler())
        store.attach()
        defer { store.detach() }
        let oldView = AboutPlateClickView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        let oldWindow = OcclusionWindow(size: CGSize(width: 64, height: 64))
        oldWindow.contentView = oldView
        oldWindow.orderFrontRegardless()
        defer { oldWindow.close() }
        oldView.bind(store)
        XCTAssertTrue(store.presented, "the old page did not present the plate")

        let newView = AboutPlateClickView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        let newWindow = OcclusionWindow(size: CGSize(width: 64, height: 64))
        newWindow.contentView = newView
        newWindow.orderFrontRegardless()
        defer { newWindow.close() }
        newView.bind(store)
        XCTAssertTrue(store.presented, "the new page did not present the plate")

        // A report from a view that no longer owns the demand is not the new
        // page's to make, even while the old view's own window can still be
        // seen: it must not change the rate logged for the page.
        oldWindow.screenOverride = TestScreen()
        store.displayHz = 137
        oldView.reportPresence()
        XCTAssertEqual(store.displayHz, 137, "the old view changed the new page's display rate")
        XCTAssertTrue(store.presented, "the old view withdrew the new page's presentation")
        oldWindow.screenOverride = nil

        // The old page's window goes away before the old view is dismantled,
        // and the old view reports that its plate can no longer be seen.
        oldWindow.orderOut(nil)
        oldView.reportPresence()
        XCTAssertTrue(store.presented, "the old view withdrew the new page's presentation")
    }

    /// A ticker whose page is gone without the page dismantling it, as a
    /// display link's strong target keeps one alive, must not withdraw the new
    /// page's presentation or stop the ticker that owns the frame demand.
    func testAnOrphanTickerLeavesTheNewPagesPresentationAndTickerAlone() throws {
        let store = AboutMotionStore(now: AboutTimebase.now, scheduler: AboutTimerWakeScheduler())
        store.attach()
        defer { store.detach() }
        let oldView = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let newView = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let oldTicker = AboutPlateTicker(view: oldView)
        let newTicker = AboutPlateTicker(view: newView)
        defer {
            oldTicker.stop()
            newTicker.stop()
        }
        // The page the old ticker belonged to is gone: its view reports the
        // plate cannot be seen, and nothing ever bound the ticker to nil.
        oldTicker.presence = { .detached }
        oldTicker.bind(store)
        // Make before dismantle: the new page binds the same store and takes
        // the frame demand before the old ticker is dismantled.
        newTicker.bind(store)
        store.setPresented(true)
        store.emitRipple(at: CGPoint(x: 100, y: 60), at: AboutTimebase.now())
        XCTAssertTrue(
            waitTicking(in: store, until: { newTicker.isRunning && store.tick > 0 }),
            "the new page's plate never ticked")
        // The orphan's link or timer is still alive: its next frame arrives.
        let orphanFrames = oldTicker.deliveredFrames
        oldTicker.start()
        XCTAssertTrue(
            wait(until: { oldTicker.deliveredFrames > orphanFrames }),
            "the orphan ticker never delivered a frame")
        XCTAssertTrue(store.presented, "the orphan ticker withdrew the new page's presentation")
        XCTAssertTrue(newTicker.isRunning, "the orphan ticker stopped the new page's ticker")
        XCTAssertFalse(oldTicker.isRunning, "a ticker that no longer owns the demand kept running")
        let before = store.tick
        XCTAssertTrue(
            waitTicking(in: store, seconds: 1, until: { store.tick > before }),
            "the plate stopped ticking after the orphan's frame")
    }

    /// A page rebuilt in the make-before-dismantle order runs its old ticker
    /// and its new one side by side until SwiftUI dismantles the old one.
    /// Only the ticker that owns the frame demand drives the shared clock, so
    /// the rebuilt page counts each frame once in its visit.
    func testARebuiltPageCountsEachFrameOnce() throws {
        let store = AboutMotionStore(now: AboutTimebase.now, scheduler: AboutTimerWakeScheduler())
        store.attach()
        defer { store.detach() }
        let oldView = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let newView = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let oldTicker = AboutPlateTicker(view: oldView)
        let newTicker = AboutPlateTicker(view: newView)
        defer {
            oldTicker.stop()
            newTicker.stop()
        }
        store.setPresented(true)
        oldTicker.bind(store)
        oldTicker.start()
        // Make before dismantle: the new page's ticker takes the frame demand
        // while the old one is still running.
        newTicker.bind(store)
        store.emitRipple(at: CGPoint(x: 100, y: 60), at: AboutTimebase.now())
        XCTAssertTrue(
            waitTicking(in: store, until: { newTicker.isRunning && store.tick > 0 }),
            "the rebuilt page never ticked")
        let visitBefore = store.visit.frames
        let newBefore = newTicker.deliveredFrames
        XCTAssertTrue(
            waitTicking(in: store, until: { newTicker.deliveredFrames - newBefore > 10 }),
            "the new ticker delivered no frames")
        let counted = store.visit.frames - visitBefore
        let delivered = newTicker.deliveredFrames - newBefore
        XCTAssertEqual(
            counted, delivered,
            "the rebuilt page counted \(counted) visit frames for \(delivered) delivered")
    }

    /// A ticker with nothing to drive stops on its first frame, and so does a
    /// ticker whose page cannot be seen even when the store already reads as
    /// not presented; neither keeps firing afterwards.
    func testATickerWithNothingToDriveStopsOnItsFirstFrame() {
        let orphanView = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let orphan = AboutPlateTicker(view: orphanView)
        orphan.start()
        XCTAssertTrue(orphan.isRunning, "the orphan ticker did not start")
        XCTAssertTrue(wait(until: { orphan.deliveredFrames > 0 }, seconds: 2), "the orphan ticker never fired")
        XCTAssertFalse(orphan.isRunning, "a ticker with no store kept its timer")
        let orphanFrames = orphan.deliveredFrames
        pump(0.5)
        XCTAssertEqual(orphan.deliveredFrames, orphanFrames, "a ticker with no store kept firing")

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let store = AboutMotionStore(now: AboutTimebase.now, scheduler: AboutTimerWakeScheduler())
        let ticker = AboutPlateTicker(view: view)
        defer {
            ticker.stop()
            store.detach()
        }
        ticker.presence = { .hidden }
        ticker.bind(store)
        store.setPresented(false)
        ticker.start()
        XCTAssertTrue(wait(until: { ticker.deliveredFrames > 0 }, seconds: 2), "the unseen ticker never fired")
        XCTAssertFalse(ticker.isRunning, "a ticker whose page cannot be seen kept firing")
        let seenFrames = ticker.deliveredFrames
        pump(0.5)
        XCTAssertEqual(ticker.deliveredFrames, seenFrames, "a ticker whose page cannot be seen kept firing")
    }

    /// Off every display the ticker can only run its timer fallback, which is
    /// the right source for a window on no screen; the screen-change restart
    /// cannot be staged here because no off-screen window reports a screen.
    func testTheTickerKeepsItsTimerWhileItsWindowHasNoScreen() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let ticker = AboutPlateTicker(view: view)
        defer { ticker.stop() }
        ticker.start()
        XCTAssertTrue(ticker.isRunning, "the timer fallback did not start")
        XCTAssertTrue(ticker.usesCurrentScreen, "the timer is not the right source for a window on no screen")
        let before = ticker.deliveredFrames
        ticker.restartForScreenIfNeeded()
        XCTAssertTrue(ticker.isRunning, "a screen check that changed nothing stopped the timer")
        XCTAssertTrue(wait(until: { ticker.deliveredFrames > before }, seconds: 2), "the timer stopped delivering frames")
    }

    @MainActor
    private final class TestClockBox {
        var time = 1_000_000.0
    }

    // MARK: Frame cost

    private struct FrameCost {
        var cpu: [Double] = []
        var instructions: [Double] = []
    }

    /// How long a driven frame may take to reach the leaves before the
    /// harness stops waiting for it. A frame whose update was delivered on
    /// its first run loop pass never reaches this bound. A product that
    /// stopped drawing reaches it on every frame: 660 frames then take 33 s
    /// per pass and the draw assertions fail.
    private static let frameDrawDeadline: Double = 0.05

    private func threadCPU() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000
    }

    private func retiredInstructions() -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_instructions : 0
    }

    private func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    /// Drives 600 frames of the real page with 4 rings, 8 wake rings, the
    /// dot following the pointer and a hovered row icon, and measures the
    /// main thread's work for each frame: the store's tick, SwiftUI's update,
    /// the canvases and the Core Animation commit.
    private func measureFrames(blend: Bool) throws -> FrameCost {
        AboutMeasurement.companionBlend = blend ? .difference : .normal
        defer { AboutMeasurement.companionBlend = .difference }
        let clock = TestClockBox()
        let host = try makeHost(now: { MainActor.assumeIsolated { clock.time } })
        defer { host.window.close() }
        let store = try XCTUnwrap(host.probe.store, "no store")
        store.settleEntrance()
        store.enterIcon(0)
        var cost = FrameCost()
        let frame = 1000.0 / 120
        let matrixBefore = host.probe.matrixSamples
        let companionBefore = host.probe.companionSamples
        for index in 0..<660 {
            clock.time += frame
            let t = Double(index) / 120
            // 1200 pt/s back and forth keeps 8 wake rings and the dot moving.
            let x = 280 + 230 * sin(t * 5.2)
            store.movePointer(CGPoint(x: x, y: 60 + 30 * sin(t * 3.3)), at: clock.time)
            if index % 40 == 0 {
                store.emitRipple(at: CGPoint(x: 60 + Double(index % 400), y: 50), at: clock.time)
            }
            let drawn = host.probe.matrixSamples
            let companionDrawn = host.probe.companionSamples
            let cpuStart = threadCPU()
            let instructionStart = retiredInstructions()
            store.frameTick()
            RunLoop.current.run(until: Date())
            // Every driven frame must draw before the next tick. SwiftUI
            // delivers the update the tick invalidated on a run loop pass or
            // on a layout pass; a pass that returns before that update has
            // run leaves the frame pending, and the next tick would coalesce
            // with it and this frame would go undrawn on a runner whose turn
            // returned early. Keep turning the loop and laying the host out
            // until both leaves have drawn, bounded so a product that stops
            // drawing fails the draw assertions instead of spinning here.
            if host.probe.matrixSamples == drawn || host.probe.companionSamples == companionDrawn {
                let deadline = Date().addingTimeInterval(Self.frameDrawDeadline)
                repeat {
                    host.hosting.layoutSubtreeIfNeeded()
                    if host.probe.matrixSamples != drawn,
                       host.probe.companionSamples != companionDrawn { break }
                    if Date() >= deadline { break }
                    RunLoop.current.run(until: Date().addingTimeInterval(0.001))
                } while true
            }
            host.hosting.layoutSubtreeIfNeeded()
            host.hosting.displayIfNeeded()
            CATransaction.flush()
            let cpu = threadCPU() - cpuStart
            let instructions = Double(retiredInstructions() &- instructionStart)
            // The first 60 frames warm the caches and are not counted.
            if index >= 60 {
                cost.cpu.append(cpu)
                cost.instructions.append(instructions)
            }
        }
        let matrixDraws = host.probe.matrixSamples - matrixBefore
        let companionDraws = host.probe.companionSamples - companionBefore
        print("PLATE-FRAME-DRAWS matrix \(matrixDraws) companion \(companionDraws) over 660 frames")
        XCTAssertGreaterThanOrEqual(matrixDraws, 600, "the harness did not redraw the lattice every frame")
        XCTAssertGreaterThanOrEqual(companionDraws, 600, "the harness did not redraw the dot every frame")
        let live = store.input(at: clock.time)
        XCTAssertEqual(live.ripples.count, AboutMotion.Matrix.maxRipples, "the harness did not keep 4 rings alive")
        XCTAssertEqual(live.wake.count, AboutMotion.Matrix.maxWakeSamples, "the harness did not keep 8 wake rings alive")
        XCTAssertNotNil(live.companion, "the dot was not out")
        return cost
    }

    /// Whether this test binary was built with optimisation, read at run
    /// time so neither branch is dead code.
    private static let isOptimised: Bool = {
        var optimised = true
        assert({ optimised = false; return true }())
        return optimised
    }()

    func testThePlateFrameCostStaysInsideTheBudget() throws {
        DotMotion.reducesMotionOverride = false
        AboutEntranceGate.lastStartedAt = 1_000_000
        defer {
            DotMotion.reducesMotionOverride = nil
            AboutEntranceGate.lastStartedAt = nil
        }
        var results: [Bool: FrameCost] = [:]
        for blend in [true, false] {
            results[blend] = try measureFrames(blend: blend)
        }
        let build = Self.isOptimised ? "release" : "debug"
        for blend in [true, false] {
            let cost = results[blend]!
            print(String(
                format: "PLATE-FRAME %@ blend %@ cpu ms p50 %.3f p95 %.3f p99 %.3f max %.3f; instructions p50 %.0f p99 %.0f",
                build, blend ? "on" : "off",
                percentile(cost.cpu, 0.5), percentile(cost.cpu, 0.95), percentile(cost.cpu, 0.99), cost.cpu.max() ?? 0,
                percentile(cost.instructions, 0.5), percentile(cost.instructions, 0.99)
            ))
        }
        let cost = results[true]!
        XCTAssertEqual(cost.cpu.count, 600)
        // The gate holds for the optimised build on a quiet machine.
        if build == "release", FrameTiming.isEnforced {
            XCTAssertLessThanOrEqual(percentile(cost.cpu, 0.99), 4, "p99 frame cost over 4 ms")
            XCTAssertLessThanOrEqual(cost.cpu.max() ?? 0, 8.33, "a frame cost more than one 120 Hz frame")
        }
    }
}
