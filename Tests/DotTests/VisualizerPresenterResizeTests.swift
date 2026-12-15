import AppKit
import DotCore
import Metal
import os
import QuartzCore
import XCTest
@testable import Dot

/// The recording card springs wider when live text arrives and back when it
/// leaves, and the live visualizer's view is resized with it.
@MainActor
final class VisualizerPresenterResizeTests: XCTestCase {
    private var log: TemporaryLog!

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        log = try TemporaryLog()
    }

    override func tearDown() async throws {
        log.remove()
        try await super.tearDown()
    }

    private func findLiveView(in view: NSView) -> LiveVisualizerNSView? {
        if let live = view as? LiveVisualizerNSView { return live }
        for subview in view.subviews {
            if let found = findLiveView(in: subview) { return found }
        }
        return nil
    }

    /// The visualizer view's size through the card's spring, from the
    /// recording card to the live card and back, sampled every 4 ms of real
    /// time while the main run loop runs the card's animation.
    private func springSizes() throws -> (settled: CGSize, widening: [CGSize], narrowing: [CGSize]) {
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.visualizer = .stretch
        hud.debugSetReduceMotion(false)
        hud.showRecording(elapsed: "0:00")
        func sample(for seconds: TimeInterval) -> [CGSize] {
            var sizes: [CGSize] = []
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.004))
                hud.debugRootView.layoutSubtreeIfNeeded()
                if let size = findLiveView(in: hud.debugRootView)?.frame.size { sizes.append(size) }
            }
            return sizes
        }
        _ = sample(for: 0.8)
        hud.debugRootView.layoutSubtreeIfNeeded()
        let settled = try XCTUnwrap(findLiveView(in: hud.debugRootView)?.frame.size)
        hud.showLiveText("The words arrive while the take goes on")
        let widening = sample(for: 1.2)
        hud.showLiveText("")
        let narrowing = sample(for: 1.2)
        return (settled, widening, narrowing)
    }

    func testTheVisualizerViewIsResizedOnEveryFrameOfTheSpring() throws {
        let (settled, widening, narrowing) = try springSizes()
        func changes(_ sizes: [CGSize]) -> Int {
            zip(sizes, sizes.dropFirst()).filter { $0 != $1 }.count
        }
        let widths = (widening + narrowing).map(\.width)
        let heights = Set((widening + narrowing).map(\.height))
        print(
            "PRESENTER-SPRING settled \(settled) widening changes \(changes(widening)) of \(widening.count)"
                + " narrowing changes \(changes(narrowing)) of \(narrowing.count)"
                + " width min \(widths.min() ?? 0) max \(widths.max() ?? 0) heights \(heights.sorted())"
                + " widening widths \(widening.map(\.width).reduce(into: [CGFloat]()) { if $0.last != $1 { $0.append($1) } }.prefix(40))"
                + " max drawable width \(VisualizerRasterGeometry.maximumSize.width)"
        )
        XCTAssertGreaterThanOrEqual(
            changes(widening),
            FrameTiming.minimumCount(11),
            "the spring did not resize the view frame by frame"
        )
        XCTAssertEqual(heights, [HUDTheme.waveformHeight], "the visualizer's height changed with the card")
        XCTAssertLessThanOrEqual(widths.max() ?? 0, VisualizerRasterGeometry.maximumSize.width)
    }

    /// Whether Core Animation changes a Metal layer's drawable size when the
    /// main thread sets its frame or its scale.
    func testTheMainThreadNeverRewritesTheDrawableSize() throws {
        let device = try requirePresenterTestDevice()
        let window = OffscreenWindow(size: CGSize(width: 600, height: 80))
        defer { window.close() }
        let view = LiveVisualizerNSView(frame: CGRect(x: 10, y: 10, width: 316, height: 26))
        window.contentView?.addSubview(view)
        let layer = VisualizerPresenter.makeLayer()
        layer.device = device
        view.layer?.addSublayer(layer)
        layer.frame = view.bounds
        layer.contentsScale = 2
        layer.drawableSize = CGSize(width: 1056, height: 52)
        CATransaction.flush()
        var readings: [String] = []
        layer.frame = CGRect(x: 0, y: 0, width: 420, height: 26)
        CATransaction.flush()
        readings.append("frame 420: \(layer.drawableSize)")
        let afterFrame = layer.drawableSize
        layer.contentsScale = 1
        CATransaction.flush()
        readings.append("scale 1: \(layer.drawableSize)")
        let afterScale = layer.drawableSize
        print("PRESENTER-DRAWABLE " + readings.joined(separator: ", "))
        XCTAssertEqual(afterFrame, CGSize(width: 1056, height: 52))
        XCTAssertEqual(afterScale, CGSize(width: 1056, height: 52))
    }

    /// A resize is drawn from the next frame on: it neither restarts the
    /// thread's clock nor invalidates the frame being drawn.
    func testAResizeDropsNoFrame() throws {
        let log = DeliveredFrameCollector()
        var environment = VisualizerPresenter.Environment()
        environment.clock = .timer(interval: 1.0 / 120)
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 120 }
        environment.backingScale = { _ in 2 }
        environment.delivery = log.delivery
        environment.reportsPresentation = { true }
        let presenter = VisualizerPresenter(reader: ScriptedVoice.liveReader, environment: environment)
        defer { presenter.shutdown() }
        presenter.warmUp()
        let window = OffscreenWindow(size: CGSize(width: 600, height: 80))
        defer { window.close() }
        let view = LiveVisualizerNSView(frame: CGRect(x: 10, y: 10, width: 316, height: 26))
        window.contentView?.addSubview(view)
        presenter.beginTake(calibration: nil)
        presenter.update { config in
            config.visualizer = .matrix
            config.visible = true
            config.isRecording = true
            config.revealTarget = 1
        }
        presenter.show(on: view)
        XCTAssertTrue(spinMainRunLoop(upTo: 1) { log.count >= 5 })
        let (_, widening, narrowing) = try springSizes()
        let generation = presenter.currentConfig.generation
        let epoch = presenter.channel.state.withLock { $0.epoch }
        let skippedBefore = presenter.statistics.current().skipped
        for size in widening + narrowing {
            view.setFrameSize(size)
            presenter.show(on: view)
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 120))
        }
        let skipped = presenter.statistics.current().skipped - skippedBefore
        let widths = Set(log.all.map(\.width))
        print("PRESENTER-RESIZE resizes \(widening.count + narrowing.count), skipped \(skipped), distinct widths drawn \(widths.count)")
        XCTAssertEqual(presenter.currentConfig.generation, generation, "a resize invalidated the frames being drawn")
        XCTAssertEqual(presenter.channel.state.withLock { $0.epoch }, epoch, "a resize restarted the thread's clock")
        XCTAssertEqual(skipped, 0)
        XCTAssertGreaterThanOrEqual(widths.count, FrameTiming.minimumCount(11))
    }

    /// R3: every frame of the spring is drawn and shown, and inside the
    /// width of its moment it is the bytes the live layer draws at that width.
    func testEveryFrameOfTheSpringIsPresentedAtItsWidth() throws {
        let (settled, widening, narrowing) = try springSizes()
        let sizes = [settled] + widening + narrowing
        let device = presenterTestDevice()
        for style in [HUDVisualizer.matrix, .stretch] {
            let channel = VisualizerPresenterChannel()
            let collected = SpringFrames()
            let worker = VisualizerPresenterWorker(
                channel: channel,
                reader: VisualizerAudioReader { ScriptedVoice.reading(at: collected.now) },
                options: VisualizerWorkerOptions(
                    clock: .manual,
                    delivery: collected.append,
                    reportsPresentation: { true },
                    makeDevice: { device }
                )
            )
            var config = VisualizerPresenterConfig()
            config.generation = 1
            config.boundsSize = settled
            config.backingScale = 2
            config.visualizer = style
            config.visible = true
            config.isRecording = true
            config.revealTarget = 1
            config.take = 1
            let initial = config
            channel.state.withLock { state in
                state.config = initial
                state.running = true
                state.epoch = 1
            }
            XCTAssertTrue(worker.reconcile())
            channel.statistics.beginTake(take: initial.take)

            let reference = StoreCaptureLayer()
            reference.isGeometryFlipped = true
            reference.isOpaque = false
            reference.contentsScale = 2
            var drawn = 0
            var mismatched: [String] = []
            for (index, size) in sizes.enumerated() {
                collected.now = 700 + Double(index) / 120
                channel.state.withLock { $0.config.boundsSize = size }
                if worker.step(timestamp: collected.now, deadline: nil, drawable: nil) == .drawn { drawn += 1 }
                guard let frame = collected.last else { continue }
                reference.bounds = CGRect(origin: .zero, size: size)
                reference.live.bounds = CGRect(origin: .zero, size: size)
                reference.live.enqueue(frame.frame)
                reference.setNeedsDisplay()
                reference.display()
                if reference.pixels != frame.pixels {
                    mismatched.append("\(style.rawValue) step \(index) width \(size.width)")
                }
            }
            let summary = channel.statistics.current()
            print(
                "PRESENTER-SPRING-FRAMES \(style.rawValue) steps \(sizes.count) drawn \(drawn)"
                    + " presented \(summary.presented) skipped \(summary.skipped) mismatched \(mismatched.count)"
            )
            XCTAssertEqual(drawn, sizes.count)
            XCTAssertEqual(summary.presented, sizes.count)
            XCTAssertEqual(summary.skipped, 0)
            XCTAssertTrue(mismatched.isEmpty, "\(mismatched.prefix(5))")
        }
    }
}

/// The frames a manual worker delivered in the spring test.
private final class SpringFrames: Sendable {
    private struct State {
        var now: Double = 0
        var last: VisualizerDeliveredFrame?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The time of the next step. Setting it forgets the last frame.
    var now: Double {
        get { state.withLock { $0.now } }
        set { state.withLock { $0 = State(now: newValue, last: nil) } }
    }

    var last: VisualizerDeliveredFrame? { state.withLock { $0.last } }

    var append: @Sendable (VisualizerDeliveredFrame) -> Void {
        { [state] frame in state.withLock { $0.last = frame } }
    }
}
