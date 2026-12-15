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
        device: @escaping @Sendable () -> (any MTLDevice)? = { presenterTestDevice() }
    ) -> VisualizerPresenter.Environment {
        var environment = VisualizerPresenter.Environment()
        environment.clock = clock
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 120 }
        environment.backingScale = scale
        environment.delivery = collector.delivery
        environment.reportsPresentation = { presents.isOpen }
        environment.makeDevice = device
        return environment
    }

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

    /// No frame on screen within 0.35 s hands that take back and logs why;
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
