import AppKit
import DotCore
import Metal
import os
import QuartzCore
import XCTest
@testable import Dot

/// The visualizer keeps moving while the main thread is busy, starts and stops
/// with the card, and never makes the main thread wait for it.
@MainActor
final class VisualizerPresenterLifecycleTests: XCTestCase {
    private var log: TemporaryLog!
    private var presenters: [VisualizerPresenter] = []
    private var windows: [NSWindow] = []
    private var workersAtStart = 0

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        log = try TemporaryLog()
        workersAtStart = VisualizerPresenter.liveWorkerCount
        HUD.debugResetPresenterFallback()
    }

    override func tearDown() async throws {
        if longestCallMS > 0 {
            print(
                "PRESENTER-CALLS \(name) longest \(String(format: "%.3f", longestCallMS)) ms"
                    + " (cpu \(String(format: "%.3f", longestCallCPUMS)) ms, line \(longestCallLine))"
            )
        }
        for presenter in presenters {
            presenter.shutdown()
        }
        presenters.removeAll()
        for window in windows {
            window.close()
        }
        windows.removeAll()
        spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart }
        HUD.debugResetPresenterFallback()
        log.remove()
        try await super.tearDown()
    }

    /// The longest a presenter call kept the main thread, in milliseconds.
    private var longestCallMS = 0.0

    /// Where the longest call was made, for the line the test prints.
    private var longestCallLine = 0
    /// The longest call's thread CPU time, which separates its own work from
    /// time the main thread spent waiting for a core.
    private var longestCallCPUMS = 0.0

    private func timed<T>(line: Int = #line, _ body: () -> T) -> T {
        let started = CACurrentMediaTime()
        let cpuStarted = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let result = body()
        let elapsed = (CACurrentMediaTime() - started) * 1000
        if elapsed > longestCallMS {
            longestCallMS = elapsed
            longestCallLine = line
            longestCallCPUMS = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStarted) / 1e6
        }
        return result
    }

    private func environment(
        collector: DeliveredFrameCollector,
        presents: PresentationGate = PresentationGate(open: true),
        clock: VisualizerPresenterClock = .timer(interval: 1.0 / 120),
        scale: @escaping @MainActor (NSView) -> CGFloat? = { _ in 2 },
        device: @escaping @Sendable () -> (any MTLDevice)? = { presenterTestDevice() },
        fallbackDelay: TimeInterval? = nil,
        presentationDelay: TimeInterval? = nil
    ) -> VisualizerPresenter.Environment {
        var environment = VisualizerPresenter.Environment()
        environment.clock = clock
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 120 }
        environment.backingScale = scale
        environment.delivery = collector.delivery
        environment.reportsPresentation = { presents.isOpen }
        environment.makeDevice = device
        if let fallbackDelay { environment.fallbackDelay = fallbackDelay }
        if let presentationDelay { environment.presentationDelay = presentationDelay }
        return environment
    }

    /// How long a test that watches what the island draws through a window
    /// longer than the watchdogs' deadlines gives them: long enough that no
    /// fallback can fire while the test observes the window.
    ///
    /// A loaded host can miss a 0.35 s commit or a 1 s presentation deadline
    /// while the code is right, which would hand the take back in the middle
    /// of a window the test is measuring. The deadlines themselves are
    /// covered by the fallback tests.
    private static let heldWatchdogDelay: TimeInterval = 3600

    /// A presenter started the way the app starts one, ahead of any take.
    private func makePresenter(_ environment: VisualizerPresenter.Environment) -> VisualizerPresenter {
        let presenter = VisualizerPresenter(reader: ScriptedVoice.liveReader, environment: environment)
        presenters.append(presenter)
        presenter.warmUp()
        return presenter
    }

    /// A live view in a window kept off every display.
    private func makeHostedView(size: CGSize = CGSize(width: 316, height: 26)) -> LiveVisualizerNSView {
        let window = OffscreenWindow(size: CGSize(width: size.width + 40, height: size.height + 40))
        windows.append(window)
        let view = LiveVisualizerNSView(frame: CGRect(origin: CGPoint(x: 20, y: 20), size: size))
        window.contentView?.addSubview(view)
        return view
    }

    private func liveConfig(_ config: inout VisualizerPresenterConfig) {
        config.visualizer = .stretch
        config.material = .black
        config.visible = true
        config.isRecording = true
        config.revealTarget = 1
    }

    /// An offscreen card with a presenter of the test's making behind it, in
    /// a take, with its live view laid out.
    private func makeRecordingHUD(_ presenter: VisualizerPresenter) -> HUD {
        let hud = HUD(offscreen: true)
        hud.visualizer = .stretch
        hud.material = .black
        hud.debugSetReduceMotion(false)
        hud.setLevelProvider { ScriptedVoice.reading(at: CACurrentMediaTime()).level }
        hud.setSpectrumProvider { ScriptedVoice.reading(at: CACurrentMediaTime()).spectrum }
        hud.debugInstallVisualizerPresenter(presenter)
        hud.showRecording(elapsed: "0:00")
        hud.debugRootView.layoutSubtreeIfNeeded()
        return hud
    }

    /// Blocks the main thread for a wall-clock interval, the way a long main
    /// stretch at a card transition does.
    private func blockMainThread(milliseconds: Double) -> (start: CFTimeInterval, end: CFTimeInterval) {
        let start = CACurrentMediaTime()
        while (CACurrentMediaTime() - start) * 1000 < milliseconds {
            burnThreadCPU(milliseconds: 1)
        }
        return (start, CACurrentMediaTime())
    }

    // MARK: - A3

    /// A3: with the main thread blocked for 150 ms in a take, the visualizer's
    /// thread still makes frames that follow the voice, and the island's own
    /// path makes none: that is the freeze the thread removes.
    func testTheVisualizerMovesWhileTheMainThreadIsBlocked() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        XCTAssertTrue(hud.debugPresenterDrivesTake, "the take was not handed to the visualizer's thread")
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { collector.count >= 10 },
            "the visualizer's thread drew no frames; running \(presenter.isRunning)"
        )

        let sink = hud.debugFrameModel.visualizerSink
        XCTAssertTrue(
            spinMainRunLoop(upTo: FrameTiming.observationSeconds(2)) {
                sink.debugLayerIsHidden && hud.debugPresenterShowing
            },
            "the thread never committed a frame and took the layer over before the block"
        )
        let pushesBefore = sink.debugPushCount
        let block = blockMainThread(milliseconds: 150)
        let mainPushes = sink.debugPushCount - pushesBefore
        let during = collector.all.filter { $0.timestamp >= block.start && $0.timestamp <= block.end }
        let distinct = Set(during.map(\.level.bitPattern)).count

        // The island's own path, in the same take, blocked the same way.
        let control = HUD(offscreen: true)
        defer { control.hide() }
        control.visualizer = .stretch
        control.debugSetReduceMotion(false)
        control.setLevelProvider { ScriptedVoice.reading(at: CACurrentMediaTime()).level }
        control.setSpectrumProvider { ScriptedVoice.reading(at: CACurrentMediaTime()).spectrum }
        control.showRecording(elapsed: "0:00")
        spinMainRunLoop(upTo: 0.3)
        let controlSink = control.debugFrameModel.visualizerSink
        let controlBefore = controlSink.debugPushCount
        XCTAssertGreaterThan(controlBefore, 0, "the island's own path drew nothing before the block")
        _ = blockMainThread(milliseconds: 150)
        let controlPushes = controlSink.debugPushCount - controlBefore

        print(
            "PRESENTER-BLOCK blocked \(String(format: "%.1f", (block.end - block.start) * 1000)) ms:"
                + " presenter frames \(during.count), distinct levels \(distinct),"
                + " presenter-HUD main pushes \(mainPushes), main-path pushes \(controlPushes)"
        )
        XCTAssertGreaterThanOrEqual(distinct, FrameTiming.minimumCount(8), "the visualizer froze with the main thread")
        XCTAssertEqual(mainPushes, 0)
        XCTAssertEqual(controlPushes, 0)
    }

    /// While the thread draws, the card's own values follow the frame it drew
    /// last, read once per frame.
    func testTheCardShowsTheLevelOfTheThreadsLastFrame() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        XCTAssertTrue(spinMainRunLoop(upTo: 2) { collector.count >= 5 })
        hud.debugTick(now: CACurrentMediaTime())
        let values = try XCTUnwrap(presenter.reading().publication?.values)
        XCTAssertEqual(hud.debugFrameModel.level, values.level, accuracy: 0.05)
        XCTAssertGreaterThan(hud.debugFrameModel.level, 0)
    }

    // MARK: - A4

    /// It starts only once its view is in a window, and draws at the view's
    /// size and scale from then on.
    func testItDrawsOnlyOnceTheViewIsAttached() throws {
        let collector = DeliveredFrameCollector()
        let presenter = VisualizerPresenter(
            reader: ScriptedVoice.liveReader,
            environment: environment(collector: collector)
        )
        presenters.append(presenter)
        // The app warms the presenter up at launch, before any take, so its
        // cost is reported apart from the calls a take makes.
        let warmUpStarted = CACurrentMediaTime()
        presenter.warmUp()
        print("PRESENTER-WARMUP \(String(format: "%.3f", (CACurrentMediaTime() - warmUpStarted) * 1000)) ms")
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { VisualizerPresenter.liveWorkerCount == workersAtStart + 1 })
        timed { presenter.beginTake(calibration: nil) }
        timed { presenter.update(liveConfig) }
        spinMainRunLoop(upTo: 0.1)
        XCTAssertEqual(collector.count, 0, "frames were drawn before a view was given")

        let view = makeHostedView()
        timed { presenter.show(on: view) }
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { collector.count >= 5 })
        let frame = try XCTUnwrap(collector.all.last)
        XCTAssertEqual(frame.width, 632)
        XCTAssertEqual(frame.height, 52)
        XCTAssertEqual(presenter.debugMetalLayer?.superlayer, view.layer)
        if FrameTiming.isEnforced {
            XCTAssertLessThan(longestCallMS, 1, "a presenter call kept the main thread \(longestCallMS) ms")
        }
    }

    /// Fifty hides and shows: each pause stops the frames, each resume starts a
    /// new timebase, the thread is the same one throughout, and no call keeps
    /// the main thread a millisecond.
    func testHideAndShowFiftyTimes() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        let view = makeHostedView()
        timed { presenter.beginTake(calibration: nil) }
        timed { presenter.update(liveConfig) }
        var stalePauses = 0
        var wallMS: [Double] = []
        var cpuMS: [Double] = []
        func measured(_ call: () -> Void) {
            let sampleBefore = ExecutionSample.read()
            let started = CACurrentMediaTime()
            call()
            wallMS.append((CACurrentMediaTime() - started) * 1000)
            if let sampleBefore, let sampleAfter = ExecutionSample.read() {
                let before = sampleBefore.mainUserNS + sampleBefore.mainSystemNS
                let after = sampleAfter.mainUserNS + sampleAfter.mainSystemNS
                cpuMS.append(Double(after - before) / 1e6)
            }
        }
        for cycle in 0..<50 {
            measured { presenter.show(on: view) }
            let epoch = presenter.channel.state.withLock { $0.epoch }
            XCTAssertTrue(
                spinMainRunLoop(upTo: 1) { collector.all.contains { $0.epoch == epoch } },
                "cycle \(cycle) drew nothing after the show"
            )
            XCTAssertEqual(VisualizerPresenter.liveWorkerCount, workersAtStart + 1)
            let pausedAt = CACurrentMediaTime()
            measured { presenter.pause() }
            spinMainRunLoop(upTo: 0.03)
            // A frame already past its last check when the pause lands may
            // still arrive; no frame begun after the pause does.
            stalePauses += collector.all.filter { $0.epoch == epoch && $0.timestamp > pausedAt }.count
        }
        let epochs = Set(collector.all.map(\.epoch))
        let sortedWall = wallMS.sorted()
        func wallPercentile(_ p: Double) -> Double {
            sortedWall[min(sortedWall.count - 1, Int((Double(sortedWall.count - 1) * p).rounded(.up)))]
        }
        print(
            "PRESENTER-HIDESHOW cycles 50, calls \(wallMS.count), epochs \(epochs.count), frames \(collector.count),"
                + " frames after a pause \(stalePauses), wall p50 \(String(format: "%.3f", wallPercentile(0.5)))"
                + " p90 \(String(format: "%.3f", wallPercentile(0.9))) max \(String(format: "%.3f", sortedWall.last ?? 0)) ms,"
                + " cpu max \(String(format: "%.3f", cpuMS.max() ?? 0)) ms"
        )
        XCTAssertEqual(epochs.count, 50)
        XCTAssertEqual(stalePauses, 0)
        XCTAssertEqual(wallMS.count, 100)
        XCTAssertEqual(cpuMS.count, 100)
        // Wall time alone is not the check: on a loaded machine the main thread
        // is preempted for milliseconds even inside an uncontended lock.
        if FrameTiming.isEnforced {
            XCTAssertLessThan(wallPercentile(0.9), 1, "p90 of the presenter's calls kept the main thread too long")
            XCTAssertLessThan(cpuMS.max() ?? 0, 1, "a presenter call did a millisecond of work on the main thread")
        }
        // Each show switches to the thread's layer at its first commit and
        // each pause switches back, on the thread, in one transaction.
        let switches = presenter.statistics.handoverTimes.sorted()
        let switchP99 = switches.isEmpty ? .infinity : switches[min(switches.count - 1, Int((Double(switches.count - 1) * 0.99).rounded(.up)))]
        print(
            "PRESENTER-SWITCH transactions \(switches.count), p50 \(String(format: "%.3f", switches.isEmpty ? 0 : switches[switches.count / 2]))"
                + " p99 \(String(format: "%.3f", switchP99)) max \(String(format: "%.3f", switches.last ?? 0)) ms"
        )
        XCTAssertEqual(switches.count, 100, "every show and every pause switches the layers once")
        if FrameTiming.isEnforced {
            XCTAssertLessThan(switchP99, 2, "the thread's switch between the layers took too long")
        }
        timed { presenter.shutdown() }
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart },
            "the visualizer's thread did not finish"
        )
    }

    /// The card's own hide and show, fifty times: each take goes to the
    /// thread and comes back, and the island draws on its own path between.
    func testTheCardHandsEveryTakeBack() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        let hud = makeRecordingHUD(presenter)
        let sink = hud.debugFrameModel.visualizerSink
        for cycle in 0..<50 {
            if cycle > 0 {
                hud.showRecording(elapsed: "0:00")
                hud.debugRootView.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(hud.debugPresenterDrivesTake, "cycle \(cycle)")
            let epoch = presenter.channel.state.withLock { $0.epoch }
            XCTAssertTrue(spinMainRunLoop(upTo: 1) { collector.all.contains { $0.epoch == epoch } })
            XCTAssertTrue(
                spinMainRunLoop(upTo: 1) { sink.debugLayerIsHidden },
                "cycle \(cycle) never hid the island's layer"
            )
            hud.hide()
            XCTAssertFalse(hud.debugPresenterDrivesTake)
            XCTAssertTrue(
                spinMainRunLoop(upTo: 1) { !sink.debugLayerIsHidden },
                "cycle \(cycle) left the island's layer hidden"
            )
            XCTAssertFalse(presenter.isRunning)
            XCTAssertNil(presenter.debugMetalLayer)
        }
        XCTAssertTrue(hud.debugVisualizerPresenter === presenter)
        XCTAssertEqual(VisualizerPresenter.liveWorkerCount, workersAtStart + 1)
    }

    /// The take handed back continues from the thread's last frame: the
    /// island's next frame carries the meter the thread had.
    func testTheIslandGoesOnFromTheThreadsLastFrame() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        XCTAssertTrue(spinMainRunLoop(upTo: 2) { collector.count >= 30 })
        let published = try XCTUnwrap(presenter.channel.state.withLock { $0.publication })
        hud.showTranscribing()
        XCTAssertFalse(hud.debugPresenterDrivesTake)
        // The frame that was on screen is the card's at once; the rest of the
        // take follows as soon as the thread wakes.
        let held = try XCTUnwrap(hud.debugFrameModel.visualizerSink.latestFrame)
        XCTAssertGreaterThanOrEqual(held.writtenSamples ?? -1, published.frame.writtenSamples ?? 0)
        XCTAssertTrue(
            spinMainRunLoop(upTo: 1) { !hud.debugPresenterHandoffPending },
            "the rest of the take never arrived"
        )
        hud.debugTick(now: CACurrentMediaTime())
        let frame = try XCTUnwrap(hud.debugFrameModel.visualizerSink.latestFrame)
        XCTAssertGreaterThanOrEqual(frame.writtenSamples ?? -1, published.frame.writtenSamples ?? 0)
        XCTAssertFalse(frame.history.isEmpty, "the island lost the take's history")
    }

    /// A hand-back that is slow to arrive: the island holds the last committed
    /// frame, never goes on from its own meter, checks on every frame, and
    /// goes on from the thread's take once it arrives.
    func testASlowHandBackHoldsTheLastCommittedFrame() throws {
        let collector = DeliveredFrameCollector()
        let gate = ReaderGate()
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader {
                gate.pass()
                return ScriptedVoice.reading(at: CACurrentMediaTime())
            },
            environment: environment(collector: collector)
        )
        presenters.append(presenter)
        presenter.warmUp()
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        let sink = hud.debugFrameModel.visualizerSink
        XCTAssertTrue(spinMainRunLoop(upTo: 2) { collector.count >= 20 })
        // The thread stops inside a frame, so it cannot answer for a while.
        gate.closeNext()
        XCTAssertTrue(gate.waitUntilHeld(seconds: 1), "the thread never reached its next frame")
        let published = try XCTUnwrap(presenter.channel.state.withLock { $0.publication })
        hud.showTranscribing()
        XCTAssertFalse(hud.debugPresenterDrivesTake)
        let pushes = sink.debugPushCount
        var pendingTicks = 0
        var changed = 0
        for _ in 0..<20 {
            hud.debugTick(now: CACurrentMediaTime())
            if hud.debugPresenterHandoffPending { pendingTicks += 1 }
            if let shown = sink.latestFrame, !visualizerFrameDifferences(shown, published.frame).isEmpty { changed += 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 120))
        }
        let pushedWhileHeld = sink.debugPushCount - pushes
        gate.open()
        XCTAssertTrue(
            spinMainRunLoop(upTo: 1) { !hud.debugPresenterHandoffPending },
            "the rest of the take never arrived"
        )
        hud.debugTick(now: CACurrentMediaTime())
        let after = try XCTUnwrap(sink.latestFrame)
        print(
            "PRESENTER-SLOWHANDBACK ticks held \(pendingTicks) of 20, pushes while held \(pushedWhileHeld),"
                + " frames other than the committed one \(changed), written committed \(published.frame.writtenSamples ?? -1)"
                + " after arrival \(after.writtenSamples ?? -1)"
        )
        XCTAssertEqual(pendingTicks, 20, "the island stopped waiting for the take")
        XCTAssertEqual(pushedWhileHeld, 0, "the island drew from its own meter while the take was on its way")
        XCTAssertEqual(changed, 0, "the island showed something other than the last committed frame")
        XCTAssertGreaterThanOrEqual(after.writtenSamples ?? -1, published.frame.writtenSamples ?? .max)
        XCTAssertFalse(after.history.isEmpty)
        XCTAssertFalse(HUD.debugPresenterDisabled)
    }

    /// A thread that ended without answering: after a second the island
    /// goes on from the held frame's rings, logs why, and stops using the
    /// thread.
    func testAHandBackThatNeverComesFallsBackAfterASecond() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        let sink = hud.debugFrameModel.visualizerSink
        XCTAssertTrue(spinMainRunLoop(upTo: 2) { collector.count >= 20 })
        let published = try XCTUnwrap(presenter.channel.state.withLock { $0.publication })
        presenter.channel.requestExit()
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart },
            "the thread did not end"
        )
        let requested = CACurrentMediaTime()
        hud.showTranscribing()
        XCTAssertTrue(hud.debugPresenterHandoffPending)
        XCTAssertFalse(spinMainRunLoop(upTo: 0.8) { !hud.debugPresenterHandoffPending }, "gave up before a second")
        XCTAssertTrue(
            spinMainRunLoop(upTo: 1) { !hud.debugPresenterHandoffPending },
            "the island never gave up on the take"
        )
        let gaveUp = (CACurrentMediaTime() - requested) * 1000
        let lines = try log.lines("visualizer.presenter.fallback")
        let line = try XCTUnwrap(lines.last)
        hud.debugTick(now: CACurrentMediaTime())
        let after = try XCTUnwrap(sink.latestFrame)
        print(
            "PRESENTER-HANDOFF-TIMEOUT gave up after \(Int(gaveUp)) ms, line \(line),"
                + " written committed \(published.frame.writtenSamples ?? -1) after \(after.writtenSamples ?? -1)"
        )
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(line["reason"] as? String, "handoff_timeout")
        XCTAssertGreaterThanOrEqual((line["waited_ms"] as? Double) ?? 0, 1000)
        XCTAssertEqual(line["sticky"] as? Bool, true)
        XCTAssertTrue(HUD.debugPresenterDisabled)
        XCTAssertNil(hud.debugVisualizerPresenter)
        XCTAssertGreaterThanOrEqual(after.writtenSamples ?? -1, published.frame.writtenSamples ?? .max)
        XCTAssertFalse(after.history.isEmpty)
    }

    /// A handoff that never comes leaves the card on the take's meter as of
    /// the held frame, not on the meter the card stopped feeding when the
    /// thread took over. The meter's clock reads the tick that gave up, so
    /// the next push advances by the time since that tick and writes the one
    /// record tick a frame's time is worth, not the quarter second the frozen
    /// meter would have written.
    func testAHandBackTimeoutGoesOnFromTheTakeMeterAtTheTickThatGaveUp() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: false)
        let presenter = VisualizerPresenter(
            reader: ScriptedVoice.liveReader,
            environment: environment(collector: collector, presents: presents)
        )
        presenters.append(presenter)
        presenter.warmUp()
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        hud.debugStopRenderLoop()
        // The island draws and feeds its own meter while the thread's frames
        // are not reported on screen.
        for _ in 0..<4 {
            hud.debugTick(now: CACurrentMediaTime())
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 120))
        }
        XCTAssertFalse(hud.debugPresenterShowing)
        let frozen = try XCTUnwrap(
            mirroredProperty(try XCTUnwrap(cardMeter(hud)).state, "lastUpdate", as: TimeInterval.self),
            "the island never fed its own meter"
        )
        // The thread's frames are reported, and the thread takes the card
        // over: the island stops feeding its own meter.
        presents.isOpen = true
        var takenOver = false
        for _ in 0..<240 {
            hud.debugTick(now: CACurrentMediaTime())
            if hud.debugPresenterShowing {
                takenOver = true
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertTrue(takenOver, "the thread's frames never took over")
        // The thread ends, and the handoff it is owed never comes.
        presenter.channel.requestExit()
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart },
            "the thread did not end"
        )
        let held = try XCTUnwrap(presenter.channel.state.withLock { $0.publication })
        hud.showTranscribing()
        // The transcribing card presents again, which restarts the frame loop.
        hud.debugStopRenderLoop()
        XCTAssertTrue(hud.debugPresenterHandoffPending)
        var gaveUpAt: CFTimeInterval?
        let deadline = Date().addingTimeInterval(5)
        while hud.debugPresenterHandoffPending, Date() < deadline {
            let now = CACurrentMediaTime()
            hud.debugTick(now: now)
            if !hud.debugPresenterHandoffPending { gaveUpAt = now }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 120))
        }
        XCTAssertFalse(hud.debugPresenterHandoffPending, "the island never gave up on the take")
        let now = try XCTUnwrap(gaveUpAt)
        let meter = try XCTUnwrap(cardMeter(hud))
        let restored = meter.state
        let takeMeter = try XCTUnwrap(mirroredProperty(held, "meter", as: VoiceMeter.State.self))
        XCTAssertEqual(restored.level, takeMeter.level)
        XCTAssertEqual(restored.envelope, takeMeter.envelope)
        XCTAssertEqual(restored.shape, takeMeter.shape)
        XCTAssertEqual(restored.peak, takeMeter.peak)
        XCTAssertEqual(restored.phase, takeMeter.phase)
        XCTAssertEqual(restored.scrollPhase, takeMeter.scrollPhase)
        XCTAssertEqual(restored.calibration, takeMeter.calibration)
        XCTAssertEqual(restored.floorDBFS, takeMeter.floorDBFS)
        XCTAssertEqual(restored.writtenSamples, takeMeter.writtenSamples)
        XCTAssertEqual(meter.orderedHistory, held.frame.history)
        var speechTops: [Double] = []
        meter.copyOrderedSpeechTops(into: &speechTops)
        XCTAssertEqual(speechTops, held.frame.speechTops)
        XCTAssertEqual(
            mirroredProperty(restored, "historyIndex", as: Int.self),
            mirroredProperty(takeMeter, "historyIndex", as: Int.self)
        )
        XCTAssertEqual(
            mirroredProperty(restored, "clock", as: Double.self),
            mirroredProperty(takeMeter, "clock", as: Double.self)
        )
        XCTAssertEqual(
            mirroredProperty(restored, "previousDBFS", as: Double.self),
            mirroredProperty(takeMeter, "previousDBFS", as: Double.self)
        )
        XCTAssertEqual(
            mirroredProperty(restored, "steadySeconds", as: TimeInterval.self),
            mirroredProperty(takeMeter, "steadySeconds", as: TimeInterval.self)
        )
        // The meter's clock reads the tick that gave up, and the peak's hold
        // moved with it, so the time the meter was not running is not counted
        // against the hold.
        let lastUpdate = try XCTUnwrap(mirroredProperty(restored, "lastUpdate", as: TimeInterval.self))
        XCTAssertEqual(lastUpdate, now)
        XCTAssertGreaterThan(lastUpdate, frozen)
        let takeLastUpdate = try XCTUnwrap(mirroredProperty(takeMeter, "lastUpdate", as: TimeInterval.self))
        let takeHold = try XCTUnwrap(mirroredProperty(takeMeter, "peakHoldUntil", as: TimeInterval.self))
        let hold = try XCTUnwrap(mirroredProperty(restored, "peakHoldUntil", as: TimeInterval.self))
        XCTAssertEqual(hold, takeHold + (now - takeLastUpdate))
        // The next push advances by the time since the tick that gave up.
        let written = restored.writtenSamples
        meter.push(decibels: AudioLevel.decibels(0.25), now: now + 1.0 / 60)
        XCTAssertEqual(
            meter.writtenSamples,
            written + 1,
            "the next push wrote \(meter.writtenSamples - written) samples"
        )
    }

    /// The take is the thread's only once the frame that took it over is
    /// published: the card is never told the thread is showing without a
    /// publication to take back. A thread asked to stop between handing its
    /// frame to the display and publishing it never showed the take, so the
    /// card goes on from its own meter instead of waiting for a hand-back
    /// that will never come.
    func testTheCardIsNotToldTheThreadIsShowingBeforeItsFrameIsPublished() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: true)
        let hold = HoldGate()
        hold.close()
        var settings = environment(
            collector: collector,
            presents: presents,
            fallbackDelay: Self.heldWatchdogDelay,
            presentationDelay: Self.heldWatchdogDelay
        )
        settings.frameDelivered = { hold.pass() }
        let presenter = makePresenter(settings)
        let hud = makeRecordingHUD(presenter)
        defer {
            hold.release()
            hud.hide()
        }
        hud.debugStopRenderLoop()
        // The thread has handed its frame to the display and is stopped
        // before publishing it.
        XCTAssertTrue(hold.waitUntilHeld(seconds: 2), "the thread never handed a frame to the display")
        hud.debugTick(now: CACurrentMediaTime())
        let reading = presenter.reading()
        XCTAssertNil(reading.publication, "a publication was written before the thread was held")
        XCTAssertFalse(reading.isShowing, "the thread reported itself showing before its frame was published")
        XCTAssertFalse(
            hud.debugPresenterShowing,
            "the card was told the thread was showing before its frame was published"
        )
        // The thread ends in that moment.
        presenter.channel.requestExit()
        hold.release()
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart },
            "the thread did not end"
        )
        // The card was never told the thread showed the take, so it does not
        // wait for a take there is nothing to hand back from.
        hud.showTranscribing()
        XCTAssertFalse(
            hud.debugPresenterHandoffPending,
            "the card waited for a take the thread never showed"
        )
    }

    /// A thread that never started drew nothing and will not answer: the card
    /// takes the take back at once, on its own path, and logs one line.
    func testAThreadThatNeverStartedIsNotWaitedFor() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        // The thread is gone before any take, and says it could not start,
        // as a thread whose run loop source could not be made does.
        presenter.channel.requestExit()
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart },
            "the thread did not end"
        )
        presenter.channel.state.withLock { $0.failure = "start_failed" }
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        let sink = hud.debugFrameModel.visualizerSink
        hud.debugTick(now: CACurrentMediaTime())
        let pendingAfterFallback = hud.debugPresenterHandoffPending
        let pushes = sink.debugPushCount
        for _ in 0..<10 {
            hud.debugTick(now: CACurrentMediaTime())
        }
        let pushedOnItsOwnPath = sink.debugPushCount - pushes
        // Long enough for a hold to have timed out and said so.
        spinMainRunLoop(upTo: 1.3)
        let lines = try log.lines("visualizer.presenter.fallback")
        print(
            "PRESENTER-START-FAILED pending after the fallback \(pendingAfterFallback),"
                + " pushes on its own path in 10 ticks \(pushedOnItsOwnPath),"
                + " fallback lines \(lines.map { $0["reason"] as? String ?? "?" })"
        )
        XCTAssertFalse(hud.debugPresenterDrivesTake)
        XCTAssertFalse(pendingAfterFallback, "the card waited for a thread that never started")
        XCTAssertEqual(pushedOnItsOwnPath, 10, "the card did not draw the take on its own path")
        XCTAssertEqual(lines.map { $0["reason"] as? String }, ["start_failed"])
        XCTAssertEqual(lines.first?["sticky"] as? Bool, true)
    }

    /// The quit path ends the thread: with no take, with a take live, and
    /// when called again.
    func testShuttingDownIsSafeAndIdempotent() throws {
        let collector = DeliveredFrameCollector()
        let idle = makePresenter(environment(collector: collector))
        let idleHUD = HUD(offscreen: true)
        idleHUD.debugInstallVisualizerPresenter(idle)
        XCTAssertEqual(VisualizerPresenter.liveWorkerCount, workersAtStart + 1)
        timed { idleHUD.shutDownVisualizerPresenter() }
        timed { idleHUD.shutDownVisualizerPresenter() }
        XCTAssertNil(idleHUD.debugVisualizerPresenter)
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart },
            "the idle thread did not end"
        )

        let live = makePresenter(environment(collector: collector))
        let hud = makeRecordingHUD(live)
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { collector.count >= 5 })
        XCTAssertTrue(hud.debugPresenterDrivesTake)
        timed { hud.shutDownVisualizerPresenter() }
        XCTAssertFalse(hud.debugPresenterDrivesTake)
        XCTAssertFalse(hud.debugPresenterHandoffPending, "the quit waited for the rest of a take")
        XCTAssertNil(hud.debugVisualizerPresenter)
        XCTAssertNil(live.debugMetalLayer)
        timed { hud.shutDownVisualizerPresenter() }
        timed { live.shutdown() }
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart },
            "the live thread did not end"
        )
        let delivered = collector.count
        spinMainRunLoop(upTo: 0.1)
        XCTAssertEqual(collector.count, delivered, "frames were drawn after the quit")
        hud.debugTick(now: CACurrentMediaTime())
        XCTAssertEqual(try log.lines("visualizer.presenter.fallback").count, 0)
        if FrameTiming.isEnforced { XCTAssertLessThan(longestCallMS, 1) }
        hud.hide()
    }

    /// A new backing scale restarts the thread's clock and every frame after
    /// it is drawn at the new scale.
    func testAScaleChangeRebuildsTheSurfaces() throws {
        let collector = DeliveredFrameCollector()
        let scale = ScaleBox()
        let presenter = makePresenter(environment(collector: collector, scale: { _ in scale.value }))
        let view = makeHostedView()
        presenter.beginTake(calibration: nil)
        presenter.update(liveConfig)
        timed { presenter.show(on: view) }
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { collector.count >= 3 })
        let firstEpoch = presenter.channel.state.withLock { $0.epoch }

        scale.value = 1
        timed { presenter.show(on: view) }
        let secondEpoch = presenter.channel.state.withLock { $0.epoch }
        let generation = presenter.currentConfig.generation
        XCTAssertGreaterThan(secondEpoch, firstEpoch)
        XCTAssertEqual(presenter.debugMetalLayer?.contentsScale, 1)
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { collector.all.contains { $0.epoch == secondEpoch } })
        let after = collector.all.filter { $0.generation >= generation }
        XCTAssertFalse(after.isEmpty)
        XCTAssertTrue(after.allSatisfy { $0.scale == 1 && $0.width == 316 && $0.height == 26 })
        if FrameTiming.isEnforced { XCTAssertLessThan(longestCallMS, 1) }
    }

    /// A display that sleeps gets no frames; on wake the thread starts again
    /// on a new timebase.
    func testDisplaySleepPausesAndWakeResumes() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { collector.count >= 3 })
        hud.debugDisplaysDidSleep()
        XCTAssertFalse(presenter.isRunning)
        let asleep = collector.count
        spinMainRunLoop(upTo: 0.15)
        XCTAssertEqual(collector.count, asleep, "frames were drawn for a sleeping display")
        let epochAsleep = presenter.channel.state.withLock { $0.epoch }
        hud.debugDisplaysDidWake()
        XCTAssertTrue(presenter.isRunning)
        let epochAwake = presenter.channel.state.withLock { $0.epoch }
        XCTAssertGreaterThan(epochAwake, epochAsleep)
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { collector.all.contains { $0.epoch == epochAwake } })
        XCTAssertTrue(hud.debugPresenterDrivesTake)
    }

    /// A view taken out of its window in the middle of a frame: the frame
    /// being drawn is dropped, and nothing is drawn after.
    func testDetachingTheViewDuringAFrameDropsIt() throws {
        let collector = DeliveredFrameCollector()
        let gate = ReaderGate()
        var environment = environment(collector: collector)
        environment.clock = .timer(interval: 1.0 / 120)
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader {
                gate.pass()
                return ScriptedVoice.reading(at: CACurrentMediaTime())
            },
            environment: environment
        )
        presenters.append(presenter)
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.debugInstallVisualizerPresenter(presenter)
        hud.showRecording(elapsed: "0:00")
        hud.debugRootView.layoutSubtreeIfNeeded()
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { collector.count >= 3 })

        // The next frame stops inside its reading of the microphone, after it
        // read the configuration, until the main thread has detached the view.
        gate.closeNext()
        XCTAssertTrue(gate.waitUntilHeld(seconds: 1), "the thread never reached its next frame")
        let delivered = collector.count
        let skipped = presenter.statistics.current().skipped
        let view = try XCTUnwrap(findLiveView(in: hud.debugRootView))
        timed { view.removeFromSuperview() }
        XCTAssertFalse(presenter.isRunning)
        gate.open()
        spinMainRunLoop(upTo: 0.1)
        XCTAssertEqual(collector.count, delivered, "the frame drawn across the detach was shown")
        XCTAssertEqual(presenter.statistics.current().skipped, skipped + 1)
        if FrameTiming.isEnforced { XCTAssertLessThan(longestCallMS, 1) }
    }

    private func findLiveView(in view: NSView) -> LiveVisualizerNSView? {
        if let live = view as? LiveVisualizerNSView { return live }
        for subview in view.subviews {
            if let found = findLiveView(in: subview) { return found }
        }
        return nil
    }

    /// No frame on screen within the presentation delay (1 s) of the first
    /// commit hands that take back and logs why;
    /// the island draws the rest of it, and the next take tries the thread
    /// again.
    func testNoPresentationFallsBackForThatTake() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: false)
        let presenter = makePresenter(environment(collector: collector, presents: presents))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        XCTAssertTrue(hud.debugPresenterDrivesTake)
        XCTAssertTrue(spinMainRunLoop(upTo: 1.5) { !hud.debugPresenterDrivesTake }, "it never fell back")
        let line = try XCTUnwrap(log.lines("visualizer.presenter.fallback").last)
        XCTAssertEqual(line["reason"] as? String, "no_presentation")
        XCTAssertEqual(line["consecutive"] as? Int, 1)
        XCTAssertEqual(line["sticky"] as? Bool, false)
        XCTAssertEqual(try log.lines("visualizer.presenter.frames").count, 1, "the fallback take wrote no frame line")
        let sink = hud.debugFrameModel.visualizerSink
        XCTAssertFalse(sink.debugLayerIsHidden)
        spinMainRunLoop(upTo: 0.2)
        let before = sink.debugPushCount
        hud.debugTick(now: CACurrentMediaTime())
        XCTAssertEqual(sink.debugPushCount, before + 1, "the island did not take the take back")

        hud.hide()
        spinMainRunLoop(upTo: 0.3)
        hud.showRecording(elapsed: "0:00")
        hud.debugRootView.layoutSubtreeIfNeeded()
        XCTAssertTrue(hud.debugPresenterDrivesTake, "one take that showed nothing stopped the thread for good")
        XCTAssertTrue(hud.debugVisualizerPresenter === presenter)
    }

    /// Three takes in a row that show nothing stop the thread for the rest of
    /// the process; a later card stays on the island's path and nothing more
    /// is logged.
    func testThreeTakesWithoutPresentationStopTheThread() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: false)
        let presenter = makePresenter(environment(collector: collector, presents: presents))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        for take in 1...3 {
            if take > 1 {
                hud.hide()
                spinMainRunLoop(upTo: 0.3)
                hud.showRecording(elapsed: "0:00")
                hud.debugRootView.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(hud.debugPresenterDrivesTake, "take \(take) was not handed to the thread")
            XCTAssertTrue(spinMainRunLoop(upTo: 1.5) { !hud.debugPresenterDrivesTake }, "take \(take) never fell back")
        }
        let lines = try log.lines("visualizer.presenter.fallback")
        XCTAssertEqual(lines.compactMap { $0["consecutive"] as? Int }, [1, 2, 3])
        XCTAssertEqual(lines.compactMap { $0["sticky"] as? Bool }, [false, false, true])
        XCTAssertTrue(HUD.debugPresenterDisabled)
        XCTAssertNil(hud.debugVisualizerPresenter, "the card kept the thread it gave up on")
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart },
            "the thread given up on did not finish"
        )

        hud.hide()
        spinMainRunLoop(upTo: 0.3)
        hud.showRecording(elapsed: "0:01")
        hud.debugRootView.layoutSubtreeIfNeeded()
        XCTAssertFalse(hud.debugPresenterDrivesTake)
        let other = makeRecordingHUD(makePresenter(environment(collector: collector, presents: presents)))
        defer { other.hide() }
        XCTAssertFalse(other.debugPresenterDrivesTake, "a later card engaged the thread again")
        spinMainRunLoop(upTo: 0.6)
        XCTAssertEqual(try log.lines("visualizer.presenter.fallback").count, 3, "a stopped thread was logged again")
    }

    /// A take that shows a frame starts the count again.
    func testATakeThatPresentsResetsTheCount() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: false)
        let presenter = makePresenter(environment(collector: collector, presents: presents))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        for take in 1...2 {
            if take > 1 {
                hud.hide()
                spinMainRunLoop(upTo: 0.3)
                hud.showRecording(elapsed: "0:00")
                hud.debugRootView.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(spinMainRunLoop(upTo: 1.5) { !hud.debugPresenterDrivesTake })
        }
        XCTAssertEqual(HUD.debugNoPresentationStreak, 2)
        presents.isOpen = true
        hud.hide()
        spinMainRunLoop(upTo: 0.3)
        hud.showRecording(elapsed: "0:00")
        hud.debugRootView.layoutSubtreeIfNeeded()
        // The thread shows its layer at its first commit; the count starts
        // again on the frame that sees one of its frames presented.
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { hud.debugFrameModel.visualizerSink.debugLayerIsHidden })
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { HUD.debugNoPresentationStreak == 0 }, "the count was not reset")
        XCTAssertTrue(hud.debugPresenterDrivesTake)
        XCTAssertFalse(HUD.debugPresenterDisabled)
    }

    /// The layer a take used is let go as soon as the take is handed back,
    /// and the next take's layer is made ahead of it, off the call that
    /// starts the take.
    func testLayersAreReleasedPromptlyAndReadyAhead() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        let view = makeHostedView()
        presenter.beginTake(calibration: nil)
        presenter.update(liveConfig)
        XCTAssertTrue(presenter.debugHasSpareLayer, "warm-up made no layer ahead of the first take")
        presenter.show(on: view)
        XCTAssertFalse(presenter.debugHasSpareLayer, "the take did not use the layer made ahead")
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { presenter.debugHasSpareLayer }, "no layer was made for the next take")
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { collector.count >= 3 })
        weak var used: CAMetalLayer?
        autoreleasepool {
            used = presenter.debugMetalLayer
            _ = presenter.takeBack()
        }
        XCTAssertTrue(
            spinMainRunLoop(upTo: 1) { used == nil },
            "the visualizer's thread held the layer of a take handed back"
        )
    }

    // MARK: - No blank frames

    /// Until the thread commits its first frame of a take, the island's own
    /// layer is the one shown and it holds a frame; from that commit on, the
    /// thread's layer alone is shown and the island stops drawing under it.
    func testTheIslandShowsItsOwnLayerUntilTheThreadCommits() throws {
        let collector = DeliveredFrameCollector()
        let gate = ReaderGate()
        var environment = environment(collector: collector)
        environment.fallbackDelay = 30
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader {
                gate.pass()
                return ScriptedVoice.reading(at: CACurrentMediaTime())
            },
            environment: environment
        )
        presenters.append(presenter)
        presenter.warmUp()
        // The take's first frame stops inside its reading of the microphone.
        gate.closeNext()
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        let sink = hud.debugFrameModel.visualizerSink
        XCTAssertTrue(hud.debugPresenterDrivesTake)
        XCTAssertTrue(gate.waitUntilHeld(seconds: 1), "the thread never reached its first frame")
        let metalLayer = try XCTUnwrap(presenter.debugMetalLayer)
        var ticks = 0
        var islandHidden = 0
        var metalShown = 0
        var empty = 0
        let deadline = Date().addingTimeInterval(0.25)
        while Date() < deadline {
            hud.debugTick(now: CACurrentMediaTime())
            ticks += 1
            if sink.debugLayerIsHidden { islandHidden += 1 }
            if !metalLayer.isHidden { metalShown += 1 }
            if sink.latestFrame == nil { empty += 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 120))
        }
        gate.open()
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { sink.debugLayerIsHidden }, "the thread's frames never took over")
        XCTAssertFalse(metalLayer.isHidden)
        hud.debugTick(now: CACurrentMediaTime())
        XCTAssertTrue(hud.debugPresenterShowing)
        let pushesAfter = sink.debugPushCount
        for _ in 0..<10 {
            hud.debugTick(now: CACurrentMediaTime())
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        print(
            "PRESENTER-NOGAP ticks before the first commit \(ticks), island hidden \(islandHidden),"
                + " Metal shown \(metalShown), island empty \(empty), pushes after \(sink.debugPushCount - pushesAfter)"
        )
        XCTAssertGreaterThanOrEqual(ticks, FrameTiming.minimumCount(11))
        XCTAssertEqual(islandHidden, 0, "the island's layer was hidden before the thread committed a frame")
        XCTAssertEqual(metalShown, 0, "the Metal layer was shown before it held a frame")
        XCTAssertEqual(empty, 0, "the island's layer had no frame")
        XCTAssertEqual(sink.debugPushCount, pushesAfter, "the island kept drawing under the thread's frames")
        XCTAssertFalse(sink.debugLayerIsHidden == metalLayer.isHidden, "both layers or neither were shown")
    }

    // MARK: - Presentation that comes late, or never

    /// How long the display withholds its report in the late-presentation
    /// tests, from the thread's first commit.
    ///
    /// This is the owner's display as the app logged it. The card's content
    /// sits at opacity 0 for the first 0.30 s of the notch emergence
    /// (`HUDEmergence.contentOpacity` is `smoothstep(0.85, 1, progress)` of a
    /// 0.65 s spring, and progress reaches 0.85 at 0.306 s after the spring
    /// starts), and the card's first render pass is another 0.02 to 0.07 s
    /// after the take opens. Core Animation composites nothing under an
    /// ancestor of opacity 0, so every drawable committed to the thread's
    /// layer in that window is dropped and reports `presentedTime` 0
    /// (`MTLDrawable`: "Returns 0 if a frame has not been presented or has
    /// been skipped"), and the first real report comes several refreshes
    /// after the content appears. Three takes of the installed app logged
    /// `presented 0, skipped 0` at 0.35 s after their first commit, with 20 or
    /// more frames drawn in each, and fell back with `no_presentation`. 0.45 s
    /// is past the 0.35 s watch the presenter shipped with.
    private static let lateReportSeconds = 0.45

    /// Off every display a drawable is never reported presented, so the
    /// timer clock's gate stands in for the display: it is closed until the
    /// test opens it, as the compositor drops every drawable while the card's
    /// content is invisible.
    ///
    /// The island's layer stays shown until the display reports one of the
    /// thread's frames, the thread's layer is shown from its first commit so
    /// that its frames can be presented at all, and a report that arrives
    /// after the old watch neither hands the take back nor is ignored.
    func testTheIslandsLayerStaysShownUntilAFrameIsReportedOnScreen() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: false)
        let presenter = makePresenter(environment(collector: collector, presents: presents))
        var fallbacks: [String] = []
        presenter.onFallback = { fallbacks.append($0) }
        let view = makeHostedView()
        presenter.beginTake(calibration: nil)
        presenter.update(liveConfig)
        presenter.show(on: view)
        let epoch = presenter.channel.state.withLock { $0.epoch }
        XCTAssertTrue(
            spinMainRunLoop(upTo: FrameTiming.observationSeconds(1)) {
                presenter.channel.state.withLock { $0.committedEpoch } >= epoch
            },
            "the thread never committed a frame"
        )
        let committedAt = CACurrentMediaTime()
        let metalLayer = try XCTUnwrap(presenter.debugMetalLayer)
        var islandHidden = 0
        var showing = 0
        var metalHidden = 0
        var samples = 0
        while CACurrentMediaTime() - committedAt < Self.lateReportSeconds {
            samples += 1
            if view.drawingLayer.isHidden { islandHidden += 1 }
            if presenter.reading().isShowing { showing += 1 }
            if metalLayer.isHidden { metalHidden += 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 120))
        }
        presents.isOpen = true
        let tookOver = spinMainRunLoop(upTo: FrameTiming.observationSeconds(1)) {
            view.drawingLayer.isHidden && presenter.reading().isShowing
        }
        print(
            "PRESENTER-LATE samples \(samples), island hidden \(islandHidden), showing \(showing),"
                + " Metal hidden \(metalHidden), fallbacks \(fallbacks)"
        )
        // The loop samples at 1/120 s over 0.45 s, about 40 samples on an idle
        // Mac: at least 20 means half the window was observed, so the zeros
        // below are counts and not an empty loop.
        XCTAssertGreaterThanOrEqual(
            samples,
            FrameTiming.minimumCount(20),
            "only \(samples) samples in \(Self.lateReportSeconds) s; host load \(Self.hostLoadOneMinute()),"
                + " the machine starved the loop and the counts mean nothing"
        )
        XCTAssertEqual(islandHidden, 0, "the island's layer was hidden before any frame of the thread was on screen")
        XCTAssertEqual(showing, 0, "the island was told the thread's frames were shown before any was on screen")
        XCTAssertEqual(metalHidden, 0, "the thread's layer was hidden, so none of its frames could be presented")
        XCTAssertEqual(fallbacks, [], "a presentation reported \(Self.lateReportSeconds) s after the first commit fell back")
        XCTAssertTrue(tookOver, "the thread's frames never took over once the display reported one")
        XCTAssertFalse(metalLayer.isHidden)
    }

    /// The card itself, on the owner's display as the late-presentation test
    /// models it: the island draws a frame of its own on every tick until the
    /// display reports one of the thread's, so the visualizer never stops at
    /// the start of a take, and the take stays with the thread.
    func testTheCardNeverStopsDrawingWhileThePresenterIsUnproven() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: false)
        let presenter = makePresenter(environment(collector: collector, presents: presents))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        XCTAssertTrue(hud.debugPresenterDrivesTake)
        let sink = hud.debugFrameModel.visualizerSink
        let epoch = presenter.channel.state.withLock { $0.epoch }
        let started = CACurrentMediaTime()
        var committedAt: CFTimeInterval?
        var ticks = 0
        var stalled = 0
        var stalledAfterCommit = 0
        var shownUnseen = 0
        while CACurrentMediaTime() - started < FrameTiming.observationSeconds(3),
              !(presents.isOpen && hud.debugPresenterShowing) {
            if committedAt == nil, presenter.channel.state.withLock({ $0.committedEpoch }) >= epoch {
                committedAt = CACurrentMediaTime()
            }
            if let committedAt, CACurrentMediaTime() - committedAt >= Self.lateReportSeconds {
                presents.isOpen = true
            }
            let unseen = !presents.isOpen
            let before = sink.debugPushCount
            hud.debugTick(now: CACurrentMediaTime())
            if unseen {
                ticks += 1
                if hud.debugPresenterShowing || sink.debugLayerIsHidden { shownUnseen += 1 }
                if sink.debugPushCount == before {
                    stalled += 1
                    if committedAt != nil { stalledAfterCommit += 1 }
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        let fallbacks = try log.lines("visualizer.presenter.fallback")
        print(
            "PRESENTER-UNPROVEN ticks before the report \(ticks), ticks with no frame \(stalled)"
                + " (after the first commit \(stalledAfterCommit)), island hidden or thread seen showing \(shownUnseen),"
                + " committed \(committedAt != nil), shown \(hud.debugPresenterShowing), fallbacks \(fallbacks.count)"
        )
        // The window before the report is 0.45 s at 60 Hz, about 27 ticks: at
        // least 12 means a third of it was observed, so a starved machine is
        // reported rather than passing on two ticks.
        XCTAssertGreaterThanOrEqual(
            ticks,
            FrameTiming.minimumCount(12),
            "only \(ticks) ticks before the report; host load \(Self.hostLoadOneMinute()),"
                + " the machine starved the loop and the counts mean nothing"
        )
        XCTAssertNotNil(committedAt, "the thread never committed a frame")
        XCTAssertEqual(stalled, 0, "the island drew no frame on \(stalled) ticks while the thread's frames were unseen")
        XCTAssertEqual(shownUnseen, 0, "the island gave the card to frames no display had reported on screen")
        XCTAssertTrue(hud.debugPresenterShowing, "the thread's frames never took over once the display reported one")
        XCTAssertTrue(hud.debugPresenterDrivesTake, "the take was handed back although its frames reached the screen")
        XCTAssertEqual(fallbacks.count, 0, "a late presentation fell back")
        XCTAssertTrue(sink.debugLayerIsHidden)
    }

    /// A thread that never draws at all, held inside its first reading of
    /// the microphone: the island draws a frame of its own on every tick
    /// before and after the take is handed back, so a presenter that does
    /// nothing never freezes the card either.
    func testTheCardNeverStopsDrawingWhenThePresenterDrawsNothing() throws {
        let collector = DeliveredFrameCollector()
        let gate = ReaderGate()
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader {
                gate.pass()
                return ScriptedVoice.reading(at: CACurrentMediaTime())
            },
            environment: environment(collector: collector)
        )
        presenters.append(presenter)
        presenter.warmUp()
        gate.closeNext()
        let hud = makeRecordingHUD(presenter)
        defer {
            gate.open()
            hud.hide()
        }
        XCTAssertTrue(hud.debugPresenterDrivesTake)
        XCTAssertTrue(gate.waitUntilHeld(seconds: 1), "the thread never reached its first frame")
        let sink = hud.debugFrameModel.visualizerSink
        let started = CACurrentMediaTime()
        var ticks = 0
        var stalled = 0
        var levels = Set<UInt64>()
        var fellBackAfter: Double?
        while CACurrentMediaTime() - started < 0.6 {
            let before = sink.debugPushCount
            hud.debugTick(now: CACurrentMediaTime())
            ticks += 1
            if sink.debugPushCount == before { stalled += 1 }
            if let level = sink.latestFrame?.level { levels.insert(level.bitPattern) }
            if fellBackAfter == nil, !hud.debugPresenterDrivesTake {
                fellBackAfter = CACurrentMediaTime() - started
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        print(
            "PRESENTER-SILENT ticks \(ticks), ticks with no frame \(stalled), distinct levels \(levels.count),"
                + " fell back after \(fellBackAfter.map { String(format: "%.3f", $0) } ?? "never") s"
        )
        // The loop ticks at 60 Hz for 0.6 s, about 36 ticks: at least 12 means
        // a third of it was observed, so a starved machine is reported rather
        // than passing on two ticks.
        XCTAssertGreaterThanOrEqual(
            ticks,
            FrameTiming.minimumCount(12),
            "only \(ticks) ticks in 0.6 s; host load \(Self.hostLoadOneMinute()),"
                + " the machine starved the loop and the counts mean nothing"
        )
        XCTAssertEqual(stalled, 0, "the island drew no frame on \(stalled) ticks while the thread drew nothing")
        XCTAssertGreaterThanOrEqual(levels.count, FrameTiming.minimumCount(10), "the island's frames did not follow the voice")
        XCTAssertNotNil(fellBackAfter, "a thread that committed nothing was never given up on")
        let line = try XCTUnwrap(log.lines("visualizer.presenter.fallback").last)
        XCTAssertEqual(line["reason"] as? String, "no_commit")
    }

    /// The host's 1-minute load average, named in a failure message when a
    /// loop did not sample often enough for its counts to mean anything.
    private static func hostLoadOneMinute() -> String {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) == 3 else { return "unknown" }
        return String(format: "%.1f", loads[0])
    }

    /// The take's frame line says when the thread first committed and when
    /// the display first reported one of its frames on screen, both measured
    /// from the start of the take, and that the island drew nothing under the
    /// thread's layer once its frames were the ones on screen.
    func testTheFrameLineSaysWhenTheThreadCommittedAndFirstPresented() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: true)
        let presenter = makePresenter(environment(collector: collector, presents: presents))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        hud.debugStopRenderLoop()
        XCTAssertTrue(hud.debugPresenterDrivesTake)
        XCTAssertTrue(
            spinMainRunLoop(upTo: FrameTiming.observationSeconds(2)) { presenter.reading().isShowing },
            "the thread's frames never took over"
        )
        // Three ticks with the thread's frames the card's: the island draws
        // nothing of its own, so a single overlap is a failure.
        for _ in 0..<3 {
            hud.debugTick(now: CACurrentMediaTime())
        }
        XCTAssertTrue(hud.debugPresenterShowing)
        hud.hide()
        let line = try XCTUnwrap(try log.lines("visualizer.presenter.frames").last)
        let firstCommit = try XCTUnwrap(line["first_commit_ms"] as? Double, "the line has no first commit")
        let firstPresented = try XCTUnwrap(line["first_presented_ms"] as? Double, "the line has no first presented")
        print(
            "PRESENTER-FIELDS commit \(String(format: "%.3f", firstCommit)) ms,"
                + " presented \(String(format: "%.3f", firstPresented)) ms,"
                + " overlap \(line["overlap_frames"] as? Int ?? -1)"
        )
        XCTAssertGreaterThanOrEqual(firstCommit, 0, "the take had no first commit")
        XCTAssertLessThan(firstCommit, 500, "the first commit was reported \(firstCommit) ms after the take began")
        XCTAssertGreaterThanOrEqual(
            firstPresented,
            firstCommit,
            "a frame was reported on screen \(firstPresented) ms in, before the thread committed at \(firstCommit) ms"
        )
        XCTAssertLessThan(firstPresented, 1000, "the first report was \(firstPresented) ms after the take began")
        XCTAssertEqual(line["overlap_frames"] as? Int, 0, "the island drew under a layer the display was reporting")
    }

    /// A take the display never reported a frame of says -1 for its first
    /// presented report, still says when the thread committed, and counts the
    /// frames the island drew under the thread's shown layer.
    func testTheFrameLineSaysWhenNoFrameWasPresented() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: false)
        let presenter = makePresenter(environment(collector: collector, presents: presents))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        hud.debugStopRenderLoop()
        XCTAssertTrue(hud.debugPresenterDrivesTake)
        let epoch = presenter.channel.state.withLock { $0.epoch }
        XCTAssertTrue(
            spinMainRunLoop(upTo: FrameTiming.observationSeconds(2)) {
                presenter.channel.state.withLock { $0.committedEpoch } >= epoch
            },
            "the thread never committed a frame"
        )
        // Three ticks with the thread's layer shown and none of its frames
        // reported on screen: the island draws the take itself, three times.
        for _ in 0..<3 {
            hud.debugTick(now: CACurrentMediaTime())
        }
        XCTAssertEqual(presenter.statistics.current().overlapFrames, 3)
        hud.hide()
        let line = try XCTUnwrap(try log.lines("visualizer.presenter.frames").last)
        let firstCommit = try XCTUnwrap(line["first_commit_ms"] as? Double, "the line has no first commit")
        print(
            "PRESENTER-FIELDS-NONE commit \(String(format: "%.3f", firstCommit)) ms,"
                + " presented \(line["first_presented_ms"] ?? "?") ms,"
                + " overlap \(line["overlap_frames"] as? Int ?? -1)"
        )
        XCTAssertGreaterThanOrEqual(firstCommit, 0, "the take had no first commit")
        XCTAssertEqual(line["first_presented_ms"] as? Double ?? 0, -1, "a take the display never reported said a time")
        XCTAssertEqual(line["overlap_frames"] as? Int, 3)
    }

    /// A take the thread committed nothing for and a take the display did not
    /// show are counted in the same streak: two `no_commit` takes and one
    /// `no_presentation` take stop the thread for the process, and the two
    /// reasons are logged apart.
    func testNoCommitAndNoPresentationShareTheStreak() throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: false)
        let gate = ReaderGate()
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader {
                gate.pass()
                return ScriptedVoice.reading(at: CACurrentMediaTime())
            },
            environment: environment(collector: collector, presents: presents)
        )
        presenters.append(presenter)
        presenter.warmUp()
        // The first take's thread stops inside its first reading of the
        // microphone, so it commits nothing.
        gate.closeNext()
        let hud = makeRecordingHUD(presenter)
        defer {
            gate.open()
            hud.hide()
        }
        XCTAssertTrue(hud.debugPresenterDrivesTake)
        for take in 1...3 {
            if take > 1 {
                if take == 2 {
                    // The second take's thread stops the same way; the third
                    // draws and commits, and only its frames go unseen.
                    gate.open()
                    gate.closeNext()
                } else {
                    gate.open()
                }
                hud.hide()
                spinMainRunLoop(upTo: 0.3)
                hud.showRecording(elapsed: "0:00")
                hud.debugRootView.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(hud.debugPresenterDrivesTake, "take \(take) was not handed to the thread")
            XCTAssertTrue(spinMainRunLoop(upTo: 1.5) { !hud.debugPresenterDrivesTake }, "take \(take) never fell back")
        }
        let lines = try log.lines("visualizer.presenter.fallback")
        print(
            "PRESENTER-STREAK " + lines.map { "\($0["reason"] as? String ?? "?") \($0["consecutive"] as? Int ?? -1)" }
                .joined(separator: ", ")
        )
        XCTAssertEqual(
            lines.compactMap { $0["reason"] as? String },
            ["no_commit", "no_commit", "no_presentation"]
        )
        XCTAssertEqual(lines.compactMap { $0["consecutive"] as? Int }, [1, 2, 3])
        XCTAssertEqual(lines.compactMap { $0["sticky"] as? Bool }, [false, false, true])
        XCTAssertTrue(HUD.debugPresenterDisabled)
    }

    // MARK: - A clock restarted mid-take

    /// A thread whose clock restarts mid-take has to be shown to the island
    /// again: its layer is hidden until the new clock commits and the display
    /// reports one of its frames, so the island draws the take itself until
    /// then, exactly as it does at the start. If it does not, it holds the
    /// frame from before the restart and stops feeding its own meter until
    /// the new clock commits, which freezes the visualizer in the middle of a
    /// take.
    ///
    /// The thread is held inside its reading of the microphone while the new
    /// clock starts, and the display withholds its report, so each window the
    /// island has to draw through is observed rather than raced through.
    ///
    /// - Parameter restart: what restarts the thread's clock.
    private func theIslandDrawsUntilTheRestartedClockIsPresented(
        line: UInt = #line,
        restart: (_ hud: HUD, _ scale: ScaleBox, _ view: LiveVisualizerNSView?) -> Void
    ) throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: true)
        let hold = HoldGate()
        let scale = ScaleBox()
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader {
                hold.pass()
                return ScriptedVoice.reading(at: CACurrentMediaTime())
            },
            environment: environment(
                collector: collector,
                presents: presents,
                scale: { _ in scale.value },
                fallbackDelay: Self.heldWatchdogDelay,
                presentationDelay: Self.heldWatchdogDelay
            )
        )
        presenters.append(presenter)
        presenter.warmUp()
        let hud = makeRecordingHUD(presenter)
        defer {
            hold.release()
            hud.hide()
        }
        hud.debugStopRenderLoop()
        let sink = hud.debugFrameModel.visualizerSink
        // The thread takes the card over.
        var takenOver = false
        for _ in 0..<240 {
            hud.debugTick(now: CACurrentMediaTime())
            if hud.debugPresenterShowing {
                takenOver = true
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertTrue(takenOver, "the thread's frames never took over", line: line)
        XCTAssertTrue(sink.debugLayerIsHidden, line: line)
        let before = presenter.channel.state.withLock { $0.epoch }
        // The display withholds its report and the thread's next reading of the
        // microphone is held, so the new clock cannot commit while the island's
        // ticks are counted.
        presents.isOpen = false
        hold.close()
        restart(hud, scale, findLiveView(in: hud.debugRootView))
        let epoch = presenter.channel.state.withLock { $0.epoch }
        XCTAssertGreaterThan(epoch, before, "the restart did not start a new clock", line: line)
        XCTAssertTrue(hold.waitUntilHeld(seconds: 5), "the thread never reached its next frame", line: line)
        // Ticks while the new clock has committed nothing: the island draws
        // every one of them from its own meter.
        var ticks = 0
        var stalled = 0
        var levels = Set<UInt64>()
        for _ in 0..<8 {
            let pushes = sink.debugPushCount
            hud.debugTick(now: CACurrentMediaTime())
            ticks += 1
            if sink.debugPushCount == pushes { stalled += 1 }
            if let level = sink.latestFrame?.level { levels.insert(level.bitPattern) }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        let committed = presenter.channel.state.withLock { $0.committedEpoch }
        let fallbacks = try log.lines("visualizer.presenter.fallback")
        print(
            "PRESENTER-RESTART epoch \(before) to \(epoch), ticks before the new commit \(ticks),"
                + " ticks with no frame \(stalled), distinct levels \(levels.count),"
                + " committed \(committed), fallbacks \(fallbacks.count)"
        )
        XCTAssertLessThan(committed, epoch, "the new clock committed while its thread was held", line: line)
        XCTAssertEqual(
            stalled,
            0,
            "the island drew no frame on \(stalled) of \(ticks) ticks while the new clock had not committed",
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            levels.count,
            FrameTiming.minimumCount(2),
            "the island's frames did not follow the voice",
            line: line
        )
        // Let the held frame through: the new clock commits, and the display
        // still withholds its report, so the island goes on drawing.
        hold.release()
        var beforeCommit = 0
        var beforeCommitStalled = 0
        while presenter.channel.state.withLock({ $0.committedEpoch }) < epoch, beforeCommit < 240 {
            let pushes = sink.debugPushCount
            hud.debugTick(now: CACurrentMediaTime())
            beforeCommit += 1
            if sink.debugPushCount == pushes { beforeCommitStalled += 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertGreaterThanOrEqual(
            presenter.channel.state.withLock { $0.committedEpoch },
            epoch,
            "the new clock never committed",
            line: line
        )
        XCTAssertEqual(
            beforeCommitStalled,
            0,
            "the island drew no frame on \(beforeCommitStalled) of \(beforeCommit) ticks until the new clock committed",
            line: line
        )
        var afterCommit = 0
        var afterCommitStalled = 0
        for _ in 0..<3 {
            let pushes = sink.debugPushCount
            hud.debugTick(now: CACurrentMediaTime())
            afterCommit += 1
            if sink.debugPushCount == pushes { afterCommitStalled += 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertEqual(
            afterCommitStalled,
            0,
            "the island drew no frame on \(afterCommitStalled) of \(afterCommit) ticks after the new clock committed and before its frames were reported",
            line: line
        )
        // The display reports a frame of the new clock: the thread takes the
        // card over again and the island stops drawing.
        presents.isOpen = true
        var takenAgain = false
        for _ in 0..<240 {
            hud.debugTick(now: CACurrentMediaTime())
            if hud.debugPresenterShowing {
                takenAgain = true
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertTrue(takenAgain, "the new clock's frames never took the card over", line: line)
        XCTAssertTrue(sink.debugLayerIsHidden, line: line)
        let pushes = sink.debugPushCount
        hud.debugTick(now: CACurrentMediaTime())
        XCTAssertEqual(sink.debugPushCount, pushes, "the island drew under a layer the display was reporting", line: line)
    }

    /// The displays sleep and wake in the middle of a take: the thread's clock
    /// restarts, and the island draws the take until its frames are on screen
    /// again.
    func testTheIslandDrawsAgainWhenTheDisplaysSleepAndWakeMidTake() throws {
        try theIslandDrawsUntilTheRestartedClockIsPresented { hud, _, _ in
            hud.debugDisplaysDidSleep()
            hud.debugDisplaysDidWake()
        }
    }

    /// The card changes backing scale in the middle of a take, as it does when
    /// a window moves to a display of another scale: the thread's clock
    /// restarts, and the island draws the take until its frames are on screen
    /// again.
    func testTheIslandDrawsAgainWhenTheBackingScaleChangesMidTake() throws {
        try theIslandDrawsUntilTheRestartedClockIsPresented { _, scale, view in
            scale.value = 1
            view?.viewDidChangeBackingProperties()
        }
    }

    // MARK: - A take that ends after its clock restarted

    /// A take that ends after the thread's clock restarted, before the new
    /// clock has committed anything: the island has been drawing the take from
    /// its own meter since the restart, so the frame the thread hands back is
    /// the one from before the restart. The card must not take it back: if it
    /// does, the shape snaps to the level and phase from before the restart
    /// and the rest of the take settles from there.
    ///
    /// The displays sleep and wake, and the thread is held inside its next
    /// reading of the microphone, so the new clock commits nothing while the
    /// take ends.
    ///
    /// - Parameter end: how the take ends.
    private func theIslandGoesOnFromItsOwnMeterWhenTheTakeEndsAfterARestart(
        line: UInt = #line,
        end: (_ hud: HUD) -> Void
    ) throws {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: true)
        let hold = HoldGate()
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader {
                hold.pass()
                return ScriptedVoice.reading(at: CACurrentMediaTime())
            },
            environment: environment(
                collector: collector,
                presents: presents,
                fallbackDelay: Self.heldWatchdogDelay,
                presentationDelay: Self.heldWatchdogDelay
            )
        )
        presenters.append(presenter)
        presenter.warmUp()
        let hud = makeRecordingHUD(presenter)
        defer {
            hold.release()
            hud.hide()
        }
        hud.debugStopRenderLoop()
        let sink = hud.debugFrameModel.visualizerSink
        // The thread takes the card over.
        var takenOver = false
        for _ in 0..<240 {
            hud.debugTick(now: CACurrentMediaTime())
            if hud.debugPresenterShowing {
                takenOver = true
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertTrue(takenOver, "the thread's frames never took over", line: line)
        let stale = try XCTUnwrap(presenter.channel.state.withLock { $0.publication })
        // The displays sleep and wake: the thread restarts its clock.
        presents.isOpen = false
        hold.close()
        hud.debugDisplaysDidSleep()
        hud.debugDisplaysDidWake()
        let restarted = presenter.channel.state.withLock { $0.epoch }
        XCTAssertGreaterThan(restarted, stale.epoch, "the restart did not start a new clock", line: line)
        XCTAssertTrue(hold.waitUntilHeld(seconds: 5), "the thread never reached its next frame", line: line)
        // The island draws the take from its own meter while the new clock has
        // committed nothing.
        var ownFrames: [VisualizerFrame] = []
        for _ in 0..<8 {
            let pushes = sink.debugPushCount
            hud.debugTick(now: CACurrentMediaTime())
            if sink.debugPushCount != pushes, let frame = sink.latestFrame {
                ownFrames.append(frame)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertEqual(ownFrames.count, 8, "the island did not draw on every tick", line: line)
        let lastOwn = try XCTUnwrap(ownFrames.last)
        XCTAssertFalse(
            visualizerFrameDifferences(lastOwn, stale.frame).isEmpty,
            "the island's own frames did not move on from the frame before the restart",
            line: line
        )
        // The take ends before the new clock has committed.
        end(hud)
        let afterEnd = try XCTUnwrap(sink.latestFrame)
        // The island did not take the frame from before the restart back.
        XCTAssertFalse(
            hud.debugPresenterHandoffPending,
            "the island waited for the take from before the restart",
            line: line
        )
        XCTAssertFalse(
            visualizerFrameDifferences(afterEnd, stale.frame).isEmpty,
            "the island took back the frame from before the restart",
            line: line
        )
        XCTAssertEqual(
            afterEnd.writtenSamples,
            lastOwn.writtenSamples,
            "the island's take did not go on from its own samples",
            line: line
        )
        // The card's values are the ones the island's last own frame drew from.
        XCTAssertEqual(
            hud.debugFrameModel.level,
            lastOwn.level,
            "the card's level jumped to the frame from before the restart",
            line: line
        )
        XCTAssertEqual(
            hud.debugFrameModel.phase,
            lastOwn.phase,
            "the card's phase jumped to the frame from before the restart",
            line: line
        )
        // The frames that settle the take go on from the island's own.
        for _ in 0..<4 {
            hud.debugTick(now: CACurrentMediaTime())
            let frame = try XCTUnwrap(sink.latestFrame)
            XCTAssertEqual(
                frame.writtenSamples,
                lastOwn.writtenSamples,
                "the island's samples went back to the frame before the restart",
                line: line
            )
            XCTAssertEqual(
                frame.phase,
                lastOwn.phase,
                "the card's phase jumped after the take ended",
                line: line
            )
            XCTAssertLessThanOrEqual(
                frame.level,
                lastOwn.level + 1e-9,
                "the card's level jumped after the take ended",
                line: line
            )
            XCTAssertFalse(
                hud.debugPresenterHandoffPending,
                "the island waited for the take from before the restart",
                line: line
            )
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
    }

    /// The card is hidden in the middle of a restarted take: the island keeps
    /// the take it drew itself and settles from its own meter.
    func testTheIslandGoesOnFromItsOwnMeterWhenHiddenAfterARestart() throws {
        try theIslandGoesOnFromItsOwnMeterWhenTheTakeEndsAfterARestart { hud in
            hud.hide()
        }
    }

    /// The card moves on to the transcribing state in the middle of a restarted
    /// take: the island keeps the take it drew itself and settles from its own
    /// meter.
    func testTheIslandGoesOnFromItsOwnMeterWhenTheCardChangesStateAfterARestart() throws {
        try theIslandGoesOnFromItsOwnMeterWhenTheTakeEndsAfterARestart { hud in
            hud.showTranscribing()
        }
    }

    // MARK: - A take that ends after its clock restarted, with no tick

    /// Starts a take whose thread has taken the card over, then restarts the
    /// thread's clock with the thread held inside its next reading of the
    /// microphone, so the new clock commits nothing until the test lets it.
    ///
    /// - Returns: the presenter, the card, the gate that holds the thread, the
    ///   frame the display was showing when the clock restarted, the epoch the
    ///   restart started and the card's meter as it was when the thread took
    ///   the card over.
    private func restartHeld(line: UInt = #line) throws -> HeldRestart {
        let collector = DeliveredFrameCollector()
        let presents = PresentationGate(open: true)
        let hold = HoldGate()
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader {
                hold.pass()
                return ScriptedVoice.reading(at: CACurrentMediaTime())
            },
            environment: environment(
                collector: collector,
                presents: presents,
                fallbackDelay: Self.heldWatchdogDelay,
                presentationDelay: Self.heldWatchdogDelay
            )
        )
        presenters.append(presenter)
        presenter.warmUp()
        let hud = makeRecordingHUD(presenter)
        hud.debugStopRenderLoop()
        var takenOver = false
        for _ in 0..<240 {
            hud.debugTick(now: CACurrentMediaTime())
            if hud.debugPresenterShowing {
                takenOver = true
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertTrue(takenOver, "the thread's frames never took over", line: line)
        let frozen = try XCTUnwrap(cardMeter(hud)?.state, line: line)
        // A few frames of the thread pass before the restart, so the frame it
        // hands back is well ahead of the meter the card stopped feeding.
        let showingSequence = try XCTUnwrap(
            presenter.channel.state.withLock { $0.publication?.sequence },
            line: line
        )
        let advanced = spinMainRunLoop(upTo: 2) {
            presenter.channel.state.withLock { ($0.publication?.sequence ?? 0) >= showingSequence + 10 }
        }
        XCTAssertTrue(advanced, "the thread stopped drawing after it took the card over", line: line)
        let stale = try XCTUnwrap(presenter.channel.state.withLock { $0.publication }, line: line)
        presents.isOpen = false
        hold.close()
        hud.debugDisplaysDidSleep()
        hud.debugDisplaysDidWake()
        let restarted = presenter.channel.state.withLock { $0.epoch }
        XCTAssertGreaterThan(restarted, stale.epoch, "the restart did not start a new clock", line: line)
        XCTAssertTrue(hold.waitUntilHeld(seconds: 5), "the thread never reached its next frame", line: line)
        return HeldRestart(
            presenter: presenter,
            hud: hud,
            hold: hold,
            presents: presents,
            stale: stale,
            restarted: restarted,
            frozen: frozen
        )
    }

    /// The thread restarted its clock and took the card over again with the
    /// new clock, but the card has not ticked since the restart: the frame the
    /// display is showing is the new clock's, so it is the frame the card goes
    /// on from when the take ends.
    func testTheIslandTakesBackTheRestartedClocksFrameWhenTheTakeEndsWithoutATick() throws {
        let restart = try restartHeld()
        let presenter = restart.presenter
        let hud = restart.hud
        defer {
            restart.hold.release()
            hud.hide()
        }
        let sink = hud.debugFrameModel.visualizerSink
        restart.presents.isOpen = true
        restart.hold.release()
        let takenOver = spinMainRunLoop(upTo: 3) {
            let reading = presenter.reading()
            return reading.isShowing && reading.epoch == restart.restarted
                && reading.publication?.epoch == restart.restarted
        }
        XCTAssertTrue(takenOver, "the new clock's frames never took the card over again")
        // Hold the thread at its next frame, so the frame the take ends on is
        // the one the display reported.
        restart.hold.close()
        XCTAssertTrue(restart.hold.waitUntilHeld(seconds: 5), "the thread never reached its next frame")
        XCTAssertTrue(hud.debugPresenterDrivesTake, "the take was not the thread's when it ended")
        let publication = try XCTUnwrap(presenter.reading().publication)
        XCTAssertEqual(publication.epoch, restart.restarted)
        XCTAssertTrue(presenter.reading().isShowing)
        hud.hide()
        let held = try XCTUnwrap(sink.latestFrame)
        XCTAssertEqual(
            visualizerFrameDifferences(held, publication.frame),
            [],
            "the card did not take the frame the new clock published"
        )
        XCTAssertEqual(hud.debugFrameModel.level, publication.values.level)
        XCTAssertEqual(hud.debugFrameModel.phase, publication.values.phase)
        XCTAssertEqual(hud.debugFrameModel.ceiling, publication.values.ceiling)
        XCTAssertEqual(hud.debugFrameModel.speechTop, publication.values.speechTop)
        XCTAssertEqual(hud.debugFrameModel.reveal, publication.values.reveal)
        let frozen = mirroredProperty(hud, "presenterOwnMeterFrozen", as: Bool.self)
        XCTAssertEqual(frozen, false, "the card is still frozen on the meter the thread took")
    }

    /// A take that ends after the thread restarted its clock and before the
    /// card has ticked since: the card has not been feeding its own meter, so
    /// the meter goes on from the newest frame the thread published, not from
    /// the state it stopped feeding when the thread took the card. The layer
    /// is pushed that frame, so layer and meter agree on the next tick.
    ///
    /// - Parameter theNewClockCommits: whether the new clock commits a frame
    ///   before the take ends. When it does not, the newest frame is the one
    ///   the display showed before the restart.
    private func theIslandResyncsToTheNewestPublicationWhenTheTakeEndsWithoutATick(
        line: UInt = #line,
        theNewClockCommits: Bool
    ) throws {
        let restart = try restartHeld(line: line)
        let presenter = restart.presenter
        let hud = restart.hud
        defer {
            restart.hold.release()
            hud.hide()
        }
        let sink = hud.debugFrameModel.visualizerSink
        if theNewClockCommits {
            restart.hold.release()
            let committed = spinMainRunLoop(upTo: 3) {
                presenter.channel.state.withLock { $0.publication?.epoch } == restart.restarted
            }
            XCTAssertTrue(committed, "the new clock never committed a frame", line: line)
            // Hold the thread at its next frame, so the newest publication is
            // one frame of the new clock.
            restart.hold.close()
            XCTAssertTrue(restart.hold.waitUntilHeld(seconds: 5), "the thread never reached its next frame", line: line)
        }
        let publication = try XCTUnwrap(presenter.channel.state.withLock { $0.publication }, line: line)
        XCTAssertEqual(
            publication.epoch == restart.restarted,
            theNewClockCommits,
            "the newest publication is not the one the scenario asked for",
            line: line
        )
        XCTAssertFalse(presenter.reading().isShowing, "the new clock's frames were reported on screen", line: line)
        XCTAssertGreaterThan(
            publication.frame.writtenSamples ?? -1,
            restart.frozen.writtenSamples,
            "the frame was not ahead of the meter the card stopped feeding",
            line: line
        )
        hud.hide()
        let meter = try XCTUnwrap(cardMeter(hud), line: line)
        XCTAssertEqual(meter.writtenSamples, publication.frame.writtenSamples, line: line)
        XCTAssertEqual(meter.phase, publication.frame.phase, line: line)
        XCTAssertEqual(meter.ceiling, publication.frame.ceiling, line: line)
        XCTAssertEqual(meter.speechTop, publication.frame.speechTop, line: line)
        XCTAssertEqual(meter.orderedHistory, publication.frame.history, line: line)
        var speechTops: [Double] = []
        meter.copyOrderedSpeechTops(into: &speechTops)
        XCTAssertEqual(speechTops, publication.frame.speechTops, line: line)
        XCTAssertNotEqual(meter.writtenSamples, restart.frozen.writtenSamples, line: line)
        let pushed = try XCTUnwrap(sink.latestFrame, line: line)
        XCTAssertEqual(pushed.writtenSamples, publication.frame.writtenSamples, line: line)
        XCTAssertEqual(pushed.phase, publication.values.phase, line: line)
        XCTAssertEqual(pushed.ceiling, publication.values.ceiling, line: line)
        XCTAssertEqual(pushed.speechTop, publication.values.speechTop, line: line)
        XCTAssertEqual(pushed.level, publication.values.level, line: line)
        XCTAssertEqual(pushed.history, publication.frame.history, line: line)
        XCTAssertEqual(pushed.speechTops, publication.frame.speechTops, line: line)
        XCTAssertEqual(pushed.windowSpanDB, publication.frame.windowSpanDB, line: line)
        XCTAssertFalse(hud.debugPresenterHandoffPending, line: line)
    }

    /// The new clock committed a frame that the display never reported: the
    /// card goes on from that frame when the take ends.
    func testTheIslandResyncsToTheNewClocksFrameWhenTheTakeEndsWithoutATick() throws {
        try theIslandResyncsToTheNewestPublicationWhenTheTakeEndsWithoutATick(theNewClockCommits: true)
    }

    /// The new clock committed nothing before the take ended: the card goes on
    /// from the last frame the display showed, not from the meter it stopped
    /// feeding when the thread took the card.
    func testTheIslandResyncsToTheLastShownFrameWhenTheTakeEndsWithoutATick() throws {
        try theIslandResyncsToTheNewestPublicationWhenTheTakeEndsWithoutATick(theNewClockCommits: false)
    }

    /// After the card takes its meter back from the thread's publication, the
    /// first frame it draws advances the history by the one record tick the
    /// frame times spent, never by the whole time the meter was frozen.
    func testTheIslandAdvancesOneRecordTickAfterAResync() throws {
        let restart = try restartHeld()
        let presenter = restart.presenter
        let hud = restart.hud
        defer {
            restart.hold.release()
            hud.hide()
        }
        let voice: Double = 0.25
        hud.setLevelProvider { voice }
        restart.hold.release()
        let committed = spinMainRunLoop(upTo: 3) {
            presenter.channel.state.withLock { $0.publication?.epoch } == restart.restarted
        }
        XCTAssertTrue(committed, "the new clock never committed a frame")
        restart.hold.close()
        XCTAssertTrue(restart.hold.waitUntilHeld(seconds: 5), "the thread never reached its next frame")
        let publication = try XCTUnwrap(presenter.channel.state.withLock { $0.publication })
        let meter = try XCTUnwrap(cardMeter(hud))
        // The tick that finds the restart takes the publication up: it writes
        // no history of its own and the card's values become the frame's.
        let resyncNow = CACurrentMediaTime()
        hud.debugTick(now: resyncNow)
        XCTAssertEqual(
            meter.writtenSamples,
            publication.frame.writtenSamples,
            "the tick that took the publication up wrote history of its own"
        )
        XCTAssertEqual(hud.debugFrameModel.writtenSamples, publication.frame.writtenSamples)
        XCTAssertEqual(hud.debugFrameModel.phase, publication.values.phase)
        XCTAssertEqual(hud.debugFrameModel.ceiling, publication.values.ceiling)
        XCTAssertEqual(hud.debugFrameModel.speechTop, publication.values.speechTop)
        XCTAssertEqual(hud.debugFrameModel.level, publication.values.level)
        // The next tick advances the restored meter by one 1/60 s step: one
        // record tick, not the fifteen a quarter second of frozen time writes.
        let restored = meter.state
        let expected = VoiceMeter()
        expected.restore(restored)
        let stepNow = resyncNow + 1.0 / 60
        expected.push(decibels: AudioLevel.decibels(voice), now: stepNow)
        hud.debugTick(now: stepNow)
        XCTAssertEqual(
            meter.writtenSamples,
            restored.writtenSamples + 1,
            "the tick after the resync wrote \(meter.writtenSamples - restored.writtenSamples) samples"
        )
        XCTAssertEqual(meter.writtenSamples, expected.writtenSamples)
        XCTAssertEqual(meter.phase, expected.phase)
        XCTAssertEqual(meter.ceiling, expected.ceiling)
        XCTAssertEqual(meter.speechTop, expected.speechTop)
        XCTAssertEqual(meter.envelope, expected.envelope)
        XCTAssertEqual(hud.debugFrameModel.phase, expected.phase)
        XCTAssertEqual(hud.debugFrameModel.ceiling, expected.ceiling)
        XCTAssertEqual(hud.debugFrameModel.speechTop, expected.speechTop)
        XCTAssertEqual(hud.debugFrameModel.level, expected.envelope)
    }

    /// A clock the thread restarts and never commits on falls back through the
    /// production watchdogs: the card draws every tick the new clock commits
    /// nothing, the take comes back to the card's own thread, and the card
    /// goes on from its meter without a jump.
    func testARestartedClockThatNeverCommitsFallsBack() throws {
        let collector = DeliveredFrameCollector()
        let hold = HoldGate()
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader {
                hold.pass()
                return ScriptedVoice.reading(at: CACurrentMediaTime())
            },
            environment: environment(collector: collector)
        )
        presenters.append(presenter)
        presenter.warmUp()
        let hud = makeRecordingHUD(presenter)
        defer {
            hold.release()
            hud.hide()
        }
        hud.debugStopRenderLoop()
        let sink = hud.debugFrameModel.visualizerSink
        var takenOver = false
        for _ in 0..<240 {
            hud.debugTick(now: CACurrentMediaTime())
            if hud.debugPresenterShowing {
                takenOver = true
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertTrue(takenOver, "the thread's frames never took over; driving \(hud.debugPresenterDrivesTake)")
        let stale = try XCTUnwrap(presenter.channel.state.withLock { $0.publication })
        // The displays sleep and wake with the thread held at its next reading
        // of the microphone: the new clock starts and commits nothing.
        hold.close()
        hud.debugDisplaysDidSleep()
        hud.debugDisplaysDidWake()
        let restarted = presenter.channel.state.withLock { $0.epoch }
        XCTAssertGreaterThan(restarted, stale.epoch, "the restart did not start a new clock")
        var ticksWhileDriving = 0
        var stalled = 0
        let deadline = Date().addingTimeInterval(5)
        while hud.debugPresenterDrivesTake, Date() < deadline {
            let pushes = sink.debugPushCount
            hud.debugTick(now: CACurrentMediaTime())
            ticksWhileDriving += 1
            if sink.debugPushCount == pushes { stalled += 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
        }
        XCTAssertFalse(hud.debugPresenterDrivesTake, "the restarted clock never fell back")
        let lines = try log.lines("visualizer.presenter.fallback")
        XCTAssertEqual(lines.compactMap { $0["reason"] as? String }, ["no_commit"])
        XCTAssertEqual(lines.compactMap { $0["consecutive"] as? Int }, [1])
        XCTAssertEqual(lines.compactMap { $0["sticky"] as? Bool }, [false])
        XCTAssertEqual(HUD.debugNoPresentationStreak, 1)
        XCTAssertFalse(HUD.debugPresenterDisabled)
        XCTAssertLessThan(
            presenter.channel.state.withLock { $0.committedEpoch },
            restarted,
            "the new clock committed a frame"
        )
        XCTAssertGreaterThan(ticksWhileDriving, 0)
        XCTAssertEqual(stalled, 0, "the card drew no frame on \(stalled) of \(ticksWhileDriving) ticks")
        XCTAssertFalse(hud.debugPresenterHandoffPending, "the card waited for a take from before the restart")
        // The card goes on drawing the take from its own meter, where the last
        // frame the display showed left it, and not from before the takeover.
        hud.debugTick(now: CACurrentMediaTime())
        let after = try XCTUnwrap(sink.latestFrame)
        let meter = try XCTUnwrap(cardMeter(hud))
        XCTAssertEqual(after.writtenSamples, meter.writtenSamples)
        XCTAssertGreaterThanOrEqual(after.writtenSamples ?? -1, stale.frame.writtenSamples ?? -1)
    }

    /// A thread that pauses in the middle of a take gives the island's layer
    /// back on the next frame.
    func testAPauseMidTakeGivesTheLayerBackOnTheNextTick() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        let sink = hud.debugFrameModel.visualizerSink
        // The thread hides the island's layer before it publishes the frame,
        // and the island learns it is showing on its next tick: all three
        // have to have happened before the pause means anything.
        XCTAssertTrue(
            spinMainRunLoop(upTo: FrameTiming.observationSeconds(2)) {
                sink.debugLayerIsHidden && hud.debugPresenterShowing && presenter.reading().publication != nil
            },
            "the thread never showed a published frame: hidden \(sink.debugLayerIsHidden),"
                + " seen showing \(hud.debugPresenterShowing), published \(presenter.reading().publication != nil)"
        )
        hud.debugDisplaysDidSleep()
        let before = sink.debugPushCount
        let paused = CACurrentMediaTime()
        hud.debugTick(now: CACurrentMediaTime())
        if FrameTiming.isEnforced {
            XCTAssertEqual(sink.debugPushCount, before + 1, "the island pushed no frame on the tick after the pause")
        } else {
            while sink.debugPushCount == before, (CACurrentMediaTime() - paused) * 1000 < FrameTiming.maximumGapMS {
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 120))
                hud.debugTick(now: CACurrentMediaTime())
            }
            XCTAssertGreaterThan(
                sink.debugPushCount,
                before,
                "the island pushed no frame within \(FrameTiming.maximumGapMS) ms of the pause"
            )
        }
        let published = try XCTUnwrap(presenter.reading().publication)
        XCTAssertTrue(visualizerFrameDifferences(try XCTUnwrap(sink.latestFrame), published.frame).isEmpty)
        XCTAssertTrue(
            spinMainRunLoop(upTo: 1) { !sink.debugLayerIsHidden },
            "the island's layer stayed hidden while the thread was paused"
        )
    }

    /// A thread with no Metal device says so, and the take goes back.
    func testNoMetalDeviceFallsBack() throws {
        let collector = DeliveredFrameCollector()
        let presenter = makePresenter(environment(collector: collector, clock: .displayLink, device: { nil }))
        let hud = makeRecordingHUD(presenter)
        defer { hud.hide() }
        XCTAssertTrue(
            spinMainRunLoop(upTo: 1.5) {
                hud.debugTick(now: CACurrentMediaTime())
                return !hud.debugPresenterDrivesTake
            },
            "it never fell back"
        )
        let lines = try log.lines("visualizer.presenter.fallback")
        XCTAssertEqual(lines.last?["reason"] as? String, "no_metal_device")
        XCTAssertEqual(lines.last?["sticky"] as? Bool, true)
        XCTAssertTrue(HUD.debugPresenterDisabled)
    }

    /// A presenter let go of ends its thread.
    func testAReleasedPresenterEndsItsThread() {
        let collector = DeliveredFrameCollector()
        do {
            let presenter = VisualizerPresenter(
                reader: ScriptedVoice.liveReader,
                environment: environment(collector: collector)
            )
            presenter.warmUp()
            XCTAssertTrue(spinMainRunLoop(upTo: 1) {
                presenter.channel.state.withLock { $0.doorbell != nil }
            })
        }
        XCTAssertTrue(
            spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart },
            "the thread outlived its presenter"
        )
    }
}

/// Whether delivered frames count as shown, switched by the test.
final class PresentationGate: Sendable {
    private let state: OSAllocatedUnfairLock<Bool>

    init(open: Bool) {
        state = OSAllocatedUnfairLock(initialState: open)
    }

    var isOpen: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

/// A take whose thread's clock has restarted and whose new clock is held at
/// its next reading of the microphone, so it commits nothing yet.
private struct HeldRestart {
    let presenter: VisualizerPresenter
    let hud: HUD
    let hold: HoldGate
    /// Whether the display of the new clock's frames is reported.
    let presents: PresentationGate
    /// The frame the thread published last before the restart.
    let stale: VisualizerPresenterPublication
    /// The epoch the restart started.
    let restarted: Int
    /// The card's meter when the thread took the card over.
    let frozen: VoiceMeter.State
}

/// A stored property of an object the test has no accessor for.
private func mirroredProperty<T>(_ object: Any, _ label: String, as type: T.Type = T.self) -> T? {
    var mirror: Mirror? = Mirror(reflecting: object)
    while let current = mirror {
        if let value = current.children.first(where: { $0.label == label })?.value as? T {
            return value
        }
        mirror = current.superclassMirror
    }
    return nil
}

/// The card's own meter, which feeds the take while the visualizer's own thread
/// does not.
private func cardMeter(_ hud: HUD) -> VoiceMeter? {
    mirroredProperty(hud, "meter", as: VoiceMeter.self)
}

/// The backing scale the test's window reports.
@MainActor
private final class ScaleBox {
    var value: CGFloat = 2
}

/// Holds the visualizer's thread inside one reading of the microphone until
/// the test lets it go.
final class ReaderGate: Sendable {
    private struct State {
        var closeNext = false
        var held = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let held = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)

    func closeNext() {
        state.withLock { $0.closeNext = true }
    }

    /// Called by the visualizer's thread.
    func pass() {
        let hold = state.withLock { state -> Bool in
            guard state.closeNext else { return false }
            state.closeNext = false
            state.held = true
            return true
        }
        guard hold else { return }
        held.signal()
        _ = release.wait(timeout: .now() + 2)
    }

    func waitUntilHeld(seconds: TimeInterval) -> Bool {
        held.wait(timeout: .now() + seconds) == .success
    }

    func open() {
        release.signal()
    }
}

/// Holds the visualizer's thread inside every reading of the microphone
/// while the test keeps it closed: the next reading waits until ``release()``,
/// and every reading after it goes straight through.
final class HoldGate: Sendable {
    private let closed = OSAllocatedUnfairLock(initialState: false)
    private let held = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    /// Closes the gate: the thread's next reading of the microphone waits.
    func close() {
        closed.withLock { $0 = true }
    }

    /// Called by the visualizer's thread.
    ///
    /// The wait gives up after a long while so a test that fails before it
    /// releases the gate cannot leave the thread parked for the rest of the
    /// run; every test that closes the gate releases it in a `defer`.
    func pass() {
        guard closed.withLock({ $0 }) else { return }
        held.signal()
        _ = released.wait(timeout: .now() + 30)
    }

    func waitUntilHeld(seconds: TimeInterval) -> Bool {
        held.wait(timeout: .now() + seconds) == .success
    }

    /// Lets the thread through and leaves the gate open.
    func release() {
        closed.withLock { $0 = false }
        released.signal()
    }
}
