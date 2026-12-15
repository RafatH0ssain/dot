import AppKit
import DotCore
import ImageIO
import Metal
import os
import QuartzCore
import UniformTypeIdentifiers
import XCTest
@testable import Dot

/// What the window server would show: the visualizer's thread's Metal layer
/// and the island's own live layer, each composited by Core Animation from the
/// layer tree the card uses, off every display.
@MainActor
final class VisualizerPresenterCompositeTests: XCTestCase {
    private var log: TemporaryLog!
    private var windows: [NSWindow] = []
    private var presenters: [VisualizerPresenter] = []

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        log = try TemporaryLog()
    }

    override func tearDown() async throws {
        presenters.forEach { $0.shutdown() }
        presenters.removeAll()
        windows.forEach { $0.close() }
        windows.removeAll()
        log.remove()
        try await super.tearDown()
    }

    /// A flipped, layer-backed container, as the card's hosting view is.
    private final class FlippedContainer: NSView {
        override var isFlipped: Bool { true }
    }

    private static let visualizerFrame = CGRect(x: 24, y: 30, width: 316, height: 26)
    private static let windowSize = CGSize(width: 364, height: 86)

    /// A live view inside a flipped container in a window kept off every
    /// display.
    private func makeTree() -> (window: NSWindow, view: LiveVisualizerNSView) {
        let window = OffscreenWindow(size: Self.windowSize, styleMask: [.borderless])
        windows.append(window)
        let container = FlippedContainer(frame: CGRect(origin: .zero, size: Self.windowSize))
        container.wantsLayer = true
        window.contentView = container
        let view = LiveVisualizerNSView(frame: Self.visualizerFrame)
        container.addSubview(view)
        container.layoutSubtreeIfNeeded()
        return (window, view)
    }

    /// A voice whose left and right halves of the trace differ (it rises over
    /// the take) and whose top and bottom bands differ (the top row is loud).
    nonisolated private static func asymmetricReading(step: Int) -> VisualizerAudioReading {
        let rise = min(1, Double(step) / 90)
        return VisualizerAudioReading(
            level: 0.002 + 0.35 * rise * rise,
            spectrum: AudioSpectrumFrame(bands: (0.95 * rise, 0.55 * rise, 0.25 * rise, 0.08, 0.02))
        )
    }

    private struct Readback {
        let width: Int
        let height: Int
        /// BGRA, premultiplied, top row first.
        let bytes: [UInt8]

        func pixel(_ x: Int, _ y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
            let index = (y * width + x) * 4
            return (bytes[index], bytes[index + 1], bytes[index + 2], bytes[index + 3])
        }

        var nonTransparent: Int { stride(from: 3, to: bytes.count, by: 4).filter { bytes[$0] > 0 }.count }

        /// The column and row of the brightest pixel, by premultiplied luma.
        var brightest: (x: Int, y: Int, luma: Double) {
            var best = (x: 0, y: 0, luma: -1.0)
            for y in 0..<height {
                for x in 0..<width {
                    let p = pixel(x, y)
                    let luma = 0.2126 * Double(p.r) + 0.7152 * Double(p.g) + 0.0722 * Double(p.b)
                    if luma > best.luma { best = (x, y, luma) }
                }
            }
            return best
        }

        /// Luma summed over each half, to say which way the shape leans.
        func halves() -> (left: Double, right: Double, top: Double, bottom: Double) {
            var sums = (left: 0.0, right: 0.0, top: 0.0, bottom: 0.0)
            for y in 0..<height {
                for x in 0..<width {
                    let p = pixel(x, y)
                    let luma = 0.2126 * Double(p.r) + 0.7152 * Double(p.g) + 0.0722 * Double(p.b)
                    if x < width / 2 { sums.left += luma } else { sums.right += luma }
                    if y < height / 2 { sums.top += luma } else { sums.bottom += luma }
                }
            }
            return sums
        }
    }

    /// Composites a layer tree into a texture with Core Animation's own
    /// renderer and reads the pixels back.
    private func composite(_ root: CALayer, device: any MTLDevice, scale: CGFloat) throws -> Readback {
        let width = Int((root.bounds.width * scale).rounded())
        let height = Int((root.bounds.height * scale).rounded())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = CARenderer(
            mtlTexture: texture,
            options: [
                kCARendererColorSpace: VisualizerRasterizer.colorSpace,
                kCARendererMetalCommandQueue: queue,
            ]
        )
        // The renderer maps one point to one pixel and draws the root's
        // bounds only, so for the composite the root is made `scale` times as
        // large and its sublayers are scaled by `scale` about its origin, which
        // is its anchor. Both trees get the same transform, so every store
        // lands pixel for pixel.
        XCTAssertEqual(root.anchorPoint, .zero)
        let savedBounds = root.bounds
        let savedTransform = root.sublayerTransform
        defer {
            root.bounds = savedBounds
            root.sublayerTransform = savedTransform
            CATransaction.flush()
        }
        root.bounds = CGRect(x: 0, y: 0, width: savedBounds.width * scale, height: savedBounds.height * scale)
        root.sublayerTransform = CATransform3DMakeScale(scale, scale, 1)
        renderer.layer = root
        renderer.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        // The tree has to be committed into the renderer's context before a
        // frame of it can be drawn; without this the texture stays empty.
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        let fence = try XCTUnwrap(queue.makeCommandBuffer())
        fence.commit()
        fence.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(
            &bytes,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        // The renderer writes the bottom of the layer space to the first row;
        // the readback is turned so its first row is the top of the screen.
        let rowBytes = width * 4
        var topFirst = [UInt8](repeating: 0, count: bytes.count)
        for row in 0..<height {
            let source = (height - 1 - row) * rowBytes
            topFirst.replaceSubrange(row * rowBytes..<(row + 1) * rowBytes, with: bytes[source..<source + rowBytes])
        }
        return Readback(width: width, height: height, bytes: topFirst)
    }

    private func savePNG(_ readback: Readback, name: String) throws -> String? {
        guard let directory = ProcessInfo.processInfo.environment["DOT_COMPOSITE_PNG_DIR"] else { return nil }
        let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
        let data = Data(readback.bytes) as CFData
        let provider = try XCTUnwrap(CGDataProvider(data: data))
        let image = try XCTUnwrap(CGImage(
            width: readback.width,
            height: readback.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: readback.width * 4,
            space: VisualizerRasterizer.colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: VisualizerRasterizer.bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url.path
    }

    func testThePresentedLayerCompositesLikeTheLiveLayer() throws {
        let device = try requirePresenterTestDevice()
        for style in [HUDVisualizer.matrix, .stretch] {
            try compareComposites(style: style, device: device)
        }
    }

    private func compareComposites(style: HUDVisualizer, device: any MTLDevice) throws {
        let steps = 90

        // The visualizer's thread: the presenter places its Metal layer over
        // the live view as the card does; a worker on this thread, on the
        // manual clock, draws the frames and presents the last one in a
        // drawable of that layer.
        let presented = makeTree()
        var environment = VisualizerPresenter.Environment()
        environment.clock = .manual
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 120 }
        environment.fallbackDelay = 60
        let presenter = VisualizerPresenter(reader: VisualizerAudioReader { .silence }, environment: environment)
        presenters.append(presenter)
        presenter.warmUp()
        presenter.show(on: presented.view)
        let metalLayer = try XCTUnwrap(presenter.debugMetalLayer)
        let scale = metalLayer.contentsScale

        let step = StepBox()
        let channel = VisualizerPresenterChannel()
        let frames = FrameLog()
        let worker = VisualizerPresenterWorker(
            channel: channel,
            reader: VisualizerAudioReader { Self.asymmetricReading(step: step.value) },
            options: VisualizerWorkerOptions(
                clock: .manual,
                delivery: frames.append,
                reportsPresentation: { false },
                makeDevice: { device }
            )
        )
        var config = VisualizerPresenterConfig()
        config.generation = 1
        config.boundsSize = Self.visualizerFrame.size
        config.backingScale = scale
        config.visualizer = style
        config.material = .black
        config.visible = true
        config.isRecording = true
        config.revealTarget = 1
        config.take = 1
        let initial = config
        let handle = VisualizerMetalLayerHandle(metalLayer, sinkLayer: presented.view.drawingLayer)
        channel.state.withLock { state in
            state.config = initial
            state.running = true
            state.epoch = 1
            state.layer = handle
        }
        XCTAssertTrue(worker.reconcile())
        for index in 0..<(steps - 1) {
            step.value = index
            XCTAssertEqual(worker.step(timestamp: 80 + Double(index) / 60, deadline: nil, drawable: nil), .drawn)
        }
        let canvas = VisualizerRasterGeometry.canvas(scale: scale)
        XCTAssertEqual(metalLayer.drawableSize, CGSize(width: canvas.width, height: canvas.height))
        let drawable = try XCTUnwrap(metalLayer.nextDrawable(), "the Metal layer vended no drawable")
        step.value = steps - 1
        XCTAssertEqual(
            worker.step(timestamp: 80 + Double(steps - 1) / 60, deadline: nil, drawable: drawable),
            .drawn
        )
        let last = try XCTUnwrap(channel.state.withLock { $0.publication?.frame })
        CATransaction.flush()
        spinMainRunLoop(upTo: 0.2)

        // The island's own path, in the same tree: the sink pushes every frame
        // to the live layer, which draws it as it does today.
        let reference = makeTree()
        // The first frame goes in as the view's initial frame, so the live
        // layer draws exactly the sequence the thread drew.
        let sequence = frames.all + [last]
        XCTAssertEqual(sequence.count, steps)
        let sink = VisualizerFrameSink()
        reference.view.bind(sink: sink, makeInitialFrame: { sequence[0] })
        let liveLayer = reference.view.drawingLayer
        XCTAssertEqual(liveLayer.contentsScale, scale)
        liveLayer.displayIfNeeded()
        for frame in sequence.dropFirst() {
            sink.push(frame)
            liveLayer.displayIfNeeded()
        }
        CATransaction.flush()

        let presentedRoot = try XCTUnwrap(presented.window.contentView?.layer)
        let referenceRoot = try XCTUnwrap(reference.window.contentView?.layer)
        let presentedPixels = try composite(presentedRoot, device: device, scale: scale)
        let referencePixels = try composite(referenceRoot, device: device, scale: scale)
        let presentedPath = try savePNG(presentedPixels, name: "composite-\(style.rawValue)-presenter.png")
        let referencePath = try savePNG(referencePixels, name: "composite-\(style.rawValue)-live-layer.png")

        var colourOverOne = 0
        var alphaDiffers = 0
        var largest = 0
        for index in stride(from: 0, to: presentedPixels.bytes.count, by: 4) {
            for channel in 0..<3 {
                let delta = abs(Int(presentedPixels.bytes[index + channel]) - Int(referencePixels.bytes[index + channel]))
                largest = max(largest, delta)
                if delta > 1 { colourOverOne += 1 }
            }
            if presentedPixels.bytes[index + 3] != referencePixels.bytes[index + 3] { alphaDiffers += 1 }
        }
        let brightP = presentedPixels.brightest
        let brightR = referencePixels.brightest
        let halvesP = presentedPixels.halves()
        let halvesR = referencePixels.halves()
        do {
            var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
            for y in 0..<referencePixels.height { for x in 0..<referencePixels.width where referencePixels.pixel(x, y).a > 0 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            } }
            print("PRESENTER-COMPOSITE-BBOX live \(minX),\(minY) - \(maxX),\(maxY)")
        }
        print(
            "PRESENTER-COMPOSITE \(style.rawValue) texture \(presentedPixels.width)x\(presentedPixels.height)"
                + " visible presenter \(presentedPixels.nonTransparent) live \(referencePixels.nonTransparent)"
                + " brightest presenter (col \(brightP.x), row \(brightP.y), luma \(Int(brightP.luma)))"
                + " live (col \(brightR.x), row \(brightR.y), luma \(Int(brightR.luma)))"
                + " halves presenter L/R \(Int(halvesP.left))/\(Int(halvesP.right)) T/B \(Int(halvesP.top))/\(Int(halvesP.bottom))"
                + " live L/R \(Int(halvesR.left))/\(Int(halvesR.right)) T/B \(Int(halvesR.top))/\(Int(halvesR.bottom))"
                + " colour>1 \(colourOverOne) max delta \(largest) alpha differs \(alphaDiffers)"
                + " png \(presentedPath ?? "-") \(referencePath ?? "-")"
        )
        XCTAssertGreaterThan(presentedPixels.nonTransparent, 0, "Core Animation composited the Metal layer blank")
        XCTAssertGreaterThan(referencePixels.nonTransparent, 0, "the live layer composited blank")
        XCTAssertEqual(brightP.x, brightR.x)
        XCTAssertEqual(brightP.y, brightR.y)
        XCTAssertEqual(colourOverOne, 0)
        XCTAssertEqual(alphaDiffers, 0)
    }

    // MARK: - The switch between the two layers

    /// The largest difference of any channel between two composites, and
    /// how many pixels differ in alpha.
    private func difference(_ a: Readback, _ b: Readback) -> (maxDelta: Int, alphaDiffers: Int) {
        var maxDelta = 0
        var alphaDiffers = 0
        for index in stride(from: 0, to: min(a.bytes.count, b.bytes.count), by: 4) {
            for channel in 0..<4 {
                maxDelta = max(maxDelta, abs(Int(a.bytes[index + channel]) - Int(b.bytes[index + channel])))
            }
            if a.bytes[index + 3] != b.bytes[index + 3] { alphaDiffers += 1 }
        }
        return (maxDelta, alphaDiffers)
    }

    /// A card mid-take: the island's layer shows the frames the island
    /// mirrored, the presenter's Metal layer sits beside it, and a worker on
    /// this thread draws and commits; a second tree draws the same frames on
    /// the island's path alone, as the reference.
    private struct HandoverRig {
        let presented: (window: NSWindow, view: LiveVisualizerNSView)
        let reference: (window: NSWindow, view: LiveVisualizerNSView)
        let presentedSink: VisualizerFrameSink
        let referenceSink: VisualizerFrameSink
        let metalLayer: CAMetalLayer
        let channel: VisualizerPresenterChannel
        let worker: VisualizerPresenterWorker
        let frames: FrameLog
        let step: StepBox
        let scale: CGFloat
    }

    private func makeHandoverRig(style: HUDVisualizer, device: any MTLDevice) throws -> HandoverRig {
        let presented = makeTree()
        let reference = makeTree()
        var environment = VisualizerPresenter.Environment()
        environment.clock = .manual
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 120 }
        environment.fallbackDelay = 60
        let presenter = VisualizerPresenter(reader: VisualizerAudioReader { .silence }, environment: environment)
        presenters.append(presenter)
        presenter.warmUp()
        presenter.show(on: presented.view)
        let metalLayer = try XCTUnwrap(presenter.debugMetalLayer)
        XCTAssertTrue(metalLayer.isHidden, "the Metal layer was visible before any commit")
        let step = StepBox()
        let frames = FrameLog()
        let channel = VisualizerPresenterChannel()
        let worker = VisualizerPresenterWorker(
            channel: channel,
            reader: VisualizerAudioReader { Self.asymmetricReading(step: step.value) },
            options: VisualizerWorkerOptions(
                clock: .manual,
                delivery: frames.append,
                reportsPresentation: { false },
                makeDevice: { device }
            )
        )
        var config = VisualizerPresenterConfig()
        config.generation = 1
        config.boundsSize = Self.visualizerFrame.size
        config.backingScale = metalLayer.contentsScale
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
        let presentedSink = VisualizerFrameSink()
        let referenceSink = VisualizerFrameSink()
        return HandoverRig(
            presented: presented,
            reference: reference,
            presentedSink: presentedSink,
            referenceSink: referenceSink,
            metalLayer: metalLayer,
            channel: channel,
            worker: worker,
            frames: frames,
            step: step,
            scale: metalLayer.contentsScale
        )
    }

    /// Pushes a frame through a sink and draws it at once.
    private func draw(_ frame: VisualizerFrame, sink: VisualizerFrameSink, view: LiveVisualizerNSView) {
        if sink.latestFrame == nil {
            view.bind(sink: sink, makeInitialFrame: { frame })
        } else {
            sink.push(frame)
        }
        view.drawingLayer.displayIfNeeded()
    }

    /// Steps the worker into a drawable of the Metal layer.
    private func present(_ rig: HandoverRig, index: Int) throws -> VisualizerFrame {
        let drawable = try XCTUnwrap(rig.metalLayer.nextDrawable(), "no drawable at step \(index)")
        rig.step.value = index
        XCTAssertEqual(
            rig.worker.step(timestamp: 80 + Double(index) / 60, deadline: nil, drawable: drawable),
            .drawn,
            "step \(index)"
        )
        // The copy into the drawable runs on the GPU; the composite reads the
        // layer only once it has finished, which a slow runner shows.
        let deadline = CACurrentMediaTime() + FrameTiming.observationSeconds(2)
        while rig.worker.debugPool.claims.claimedCount > 0, CACurrentMediaTime() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertEqual(rig.worker.debugPool.claims.claimedCount, 0, "the GPU never finished the copy of step \(index)")
        CATransaction.flush()
        return try XCTUnwrap(rig.channel.state.withLock { $0.publication?.frame })
    }

    /// R5: at the first commit of an epoch both layers are shown, and once the
    /// display reports a frame of it on screen the card shows the thread's
    /// frame alone; while the island's thread is blocked the composites show only
    /// the thread's frames moving; a pause shows the island's layer and no
    /// stale Metal frame, and a resume shows none until its first commit.
    func testTheLayersSwitchAtTheFirstCommitAndBackOnAPause() throws {
        let device = try requirePresenterTestDevice()
        let rig = try makeHandoverRig(style: .matrix, device: device)
        let preRoll = 60
        // Before the thread has a layer, the island mirrors its frames into
        // its own layer, as it does while no frame of the thread is shown.
        for index in 0..<preRoll {
            rig.step.value = index
            XCTAssertEqual(rig.worker.step(timestamp: 80 + Double(index) / 60, deadline: nil, drawable: nil), .drawn)
            let frame = try XCTUnwrap(rig.frames.all.last)
            draw(frame, sink: rig.presentedSink, view: rig.presented.view)
            draw(frame, sink: rig.referenceSink, view: rig.reference.view)
        }
        // The presenter's layer arrives with a new clock.
        let handle = VisualizerMetalLayerHandle(rig.metalLayer, sinkLayer: rig.presented.view.drawingLayer)
        rig.channel.state.withLock { state in
            state.config.generation += 1
            state.epoch = 2
            state.layer = handle
        }
        XCTAssertTrue(rig.worker.reconcile())
        let presentedRoot = try XCTUnwrap(rig.presented.window.contentView?.layer)
        let referenceRoot = try XCTUnwrap(rig.reference.window.contentView?.layer)

        // First commit of the epoch. Off every display no drawable is ever
        // reported presented, so the display's report is made here: until it
        // comes the island's layer stays shown under the Metal layer, which
        // is shown so that its drawables can be presented at all.
        let first = try present(rig, index: preRoll)
        XCTAssertFalse(rig.metalLayer.isHidden, "the Metal layer was hidden at its first commit")
        XCTAssertFalse(
            rig.presented.view.drawingLayer.isHidden,
            "the island's layer was hidden before any frame of the thread was reported on screen"
        )
        XCTAssertTrue(rig.channel.notePresented(epoch: 2))
        XCTAssertTrue(rig.worker.reconcile())
        CATransaction.flush()
        draw(first, sink: rig.referenceSink, view: rig.reference.view)
        let atCommit = difference(
            try composite(presentedRoot, device: device, scale: rig.scale),
            try composite(referenceRoot, device: device, scale: rig.scale)
        )
        XCTAssertFalse(rig.metalLayer.isHidden)
        XCTAssertTrue(rig.presented.view.drawingLayer.isHidden)

        // The island's thread is blocked: nothing is mirrored, the thread
        // goes on committing. Off every display a Metal layer's contents
        // follow only its first few drawables (measured: four on a Mac with a
        // display, three on a hosted runner; after that every present leaves
        // the contents as they were, and none is ever reported presented), so
        // the composites cover the first commit and two more; the commits
        // after those check which layer is shown.
        var blocked: [Int] = []
        var advanced: [Int] = []
        var previous = try composite(presentedRoot, device: device, scale: rig.scale)
        for index in (preRoll + 1)...(preRoll + 2) {
            let frame = try present(rig, index: index)
            draw(frame, sink: rig.referenceSink, view: rig.reference.view)
            let shown = try composite(presentedRoot, device: device, scale: rig.scale)
            let delta = difference(shown, try composite(referenceRoot, device: device, scale: rig.scale))
            blocked.append(delta.maxDelta)
            advanced.append(difference(shown, previous).maxDelta)
            previous = shown
        }
        var islandShown = 0
        for index in (preRoll + 3)...(preRoll + 12) {
            _ = try present(rig, index: index)
            if !rig.presented.view.drawingLayer.isHidden || rig.metalLayer.isHidden { islandShown += 1 }
        }

        // A pause: the island's layer is shown again, the Metal layer adds
        // nothing to the card.
        rig.channel.state.withLock { state in
            state.running = false
            state.config.generation += 1
        }
        XCTAssertTrue(rig.worker.reconcile())
        CATransaction.flush()
        let paused = try composite(presentedRoot, device: device, scale: rig.scale)
        // A resume: a new clock, nothing committed yet.
        rig.channel.state.withLock { state in
            state.running = true
            state.epoch = 3
        }
        XCTAssertTrue(rig.worker.reconcile())
        CATransaction.flush()
        let resumed = try composite(presentedRoot, device: device, scale: rig.scale)
        XCTAssertTrue(rig.metalLayer.isHidden, "a drawable of the old clock was visible after the resume")
        // The island's layer on its own, for comparison.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rig.metalLayer.removeFromSuperlayer()
        CATransaction.commit()
        CATransaction.flush()
        let islandOnly = try composite(presentedRoot, device: device, scale: rig.scale)
        let pausedDelta = difference(paused, islandOnly)
        let resumedDelta = difference(resumed, islandOnly)

        let transactions = rig.channel.statistics.handoverTimes
        print(
            "PRESENTER-HANDOVER first commit max delta \(atCommit.maxDelta) alpha differs \(atCommit.alphaDiffers);"
                + " blocked frames max delta \(blocked), change from the frame before \(advanced),"
                + " later commits showing the island \(islandShown);"
                + " paused vs island-only \(pausedDelta.maxDelta);"
                + " resumed vs island-only \(resumedDelta.maxDelta);"
                + " switch transactions \(transactions.map { String(format: "%.3f", $0) })"
        )
        XCTAssertEqual(
            atCommit.maxDelta,
            0,
            "once the display reported the first commit's frame the card did not show the thread's frame alone"
        )
        XCTAssertEqual(atCommit.alphaDiffers, 0)
        XCTAssertEqual(blocked, Array(repeating: 0, count: 2), "a blocked island showed its stale frame")
        XCTAssertEqual(islandShown, 0, "a later commit showed the island's layer")
        XCTAssertTrue(advanced.allSatisfy { $0 > 0 }, "the thread's frames did not move while the island was blocked")
        XCTAssertEqual(pausedDelta.maxDelta, 0, "a stale Metal frame was visible after a pause")
        XCTAssertEqual(resumedDelta.maxDelta, 0, "a stale Metal frame was visible after a resume")
    }

    /// The card itself, with its main thread blocked for 150 ms from the
    /// moment the thread's first frame is let through: the composite taken
    /// before the main thread runs again has none of the island's last frame
    /// in it, because the thread hid that layer when it committed.
    func testABlockedMainThreadNeverShowsTheIslandsLastFrame() throws {
        let device = try requirePresenterTestDevice()
        HUD.debugResetPresenterFallback()
        defer { HUD.debugResetPresenterFallback() }
        let gate = ReaderGate()
        let delivered = DeliveredFrameCollector()
        var environment = VisualizerPresenter.Environment()
        environment.clock = .timer(interval: 1.0 / 120)
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 120 }
        environment.backingScale = { _ in 2 }
        environment.delivery = delivered.delivery
        environment.reportsPresentation = { true }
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
        gate.closeNext()
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.visualizer = .matrix
        hud.material = .black
        hud.debugSetReduceMotion(false)
        hud.setLevelProvider { ScriptedVoice.reading(at: CACurrentMediaTime()).level }
        hud.setSpectrumProvider { ScriptedVoice.reading(at: CACurrentMediaTime()).spectrum }
        hud.debugInstallVisualizerPresenter(presenter)
        hud.showRecording(elapsed: "0:00")
        hud.debugRootView.layoutSubtreeIfNeeded()
        XCTAssertTrue(gate.waitUntilHeld(seconds: 1), "the thread never reached its first frame")
        // The island draws the take on its own layer while the thread waits.
        spinMainRunLoop(upTo: 0.6)
        let view = try XCTUnwrap(Self.liveView(in: hud.debugRootView))
        let container = try XCTUnwrap(view.layer)
        CATransaction.flush()
        let before = try composite(container, device: device, scale: 2)

        gate.open()
        // The main thread is blocked from here on: first until the thread
        // commits its first frame, however long a slow runner takes, then for
        // 150 ms more. It never runs a frame of its own in between, so the
        // switch is the thread's alone.
        let epoch = presenter.channel.state.withLock { $0.epoch }
        let commitDeadline = CACurrentMediaTime() + FrameTiming.observationSeconds(2)
        while presenter.channel.state.withLock({ $0.committedEpoch }) < epoch, CACurrentMediaTime() < commitDeadline {
            burnThreadCPU(milliseconds: 1)
        }
        let committed = presenter.channel.state.withLock { $0.committedEpoch } >= epoch
        let blockStarted = CACurrentMediaTime()
        while (CACurrentMediaTime() - blockStarted) * 1000 < 150 {
            burnThreadCPU(milliseconds: 1)
        }
        let blockedFor = (CACurrentMediaTime() - blockStarted) * 1000
        let framesDuringBlock = delivered.all.filter { $0.timestamp >= blockStarted }.count
        let islandHidden = view.drawingLayer.isHidden
        let during = try composite(container, device: device, scale: 2)
        print(
            "PRESENTER-BLOCKED-COMPOSITE island before \(before.nonTransparent) px;"
                + " blocked \(String(format: "%.1f", blockedFor)) ms, thread frames \(framesDuringBlock),"
                + " island layer hidden \(islandHidden), island pixels in the composite \(during.nonTransparent)"
        )
        XCTAssertGreaterThan(before.nonTransparent, 0, "the island drew nothing, so the check cannot fail")
        XCTAssertTrue(committed, "the thread never committed its first frame while the main thread was blocked")
        XCTAssertGreaterThanOrEqual(
            framesDuringBlock,
            FrameTiming.minimumCount(6),
            "the thread did not draw while the main thread was blocked"
        )
        XCTAssertTrue(islandHidden)
        XCTAssertEqual(during.nonTransparent, 0, "the island's last frame showed under the thread's frames")
    }

    private static func liveView(in view: NSView) -> LiveVisualizerNSView? {
        if let live = view as? LiveVisualizerNSView { return live }
        for subview in view.subviews {
            if let found = liveView(in: subview) { return found }
        }
        return nil
    }

    /// The live view's drawing moved from its backing layer to a sublayer:
    /// a swatch composites to the same pixels as a view whose backing layer
    /// draws, as the view did before.
    func testTheDrawingSublayerCompositesLikeTheBackingLayerDid() throws {
        let device = try requirePresenterTestDevice()
        final class BackingLayerView: NSView {
            override var isFlipped: Bool { true }
            override func makeBackingLayer() -> CALayer { LiveVisualizerLayer() }
        }
        var worst = 0
        for style in [HUDVisualizer.stretch, .filament, .silk, .matrix, .haloEdge] {
            let before = OffscreenWindow(size: Self.windowSize, styleMask: [.borderless])
            let after = OffscreenWindow(size: Self.windowSize, styleMask: [.borderless])
            windows.append(before)
            windows.append(after)
            let beforeContainer = FlippedContainer(frame: CGRect(origin: .zero, size: Self.windowSize))
            beforeContainer.wantsLayer = true
            before.contentView = beforeContainer
            let legacy = BackingLayerView(frame: Self.visualizerFrame)
            legacy.wantsLayer = true
            legacy.layerContentsRedrawPolicy = .onSetNeedsDisplay
            beforeContainer.addSubview(legacy)
            let afterContainer = FlippedContainer(frame: CGRect(origin: .zero, size: Self.windowSize))
            afterContainer.wantsLayer = true
            after.contentView = afterContainer
            let current = LiveVisualizerNSView(frame: Self.visualizerFrame)
            afterContainer.addSubview(current)
            let legacyLayer = try XCTUnwrap(legacy.layer as? LiveVisualizerLayer)
            legacyLayer.contentsScale = current.drawingLayer.contentsScale

            let sink = VisualizerFrameSink()
            let feed = (0..<40).map { Self.asymmetricReading(step: $0 * 2) }
            let meter = VoiceMeter()
            var spectrum = VisualizerSpectrum()
            var frame = VisualizerFrame()
            for (index, reading) in feed.enumerated() {
                meter.push(decibels: AudioLevel.decibels(reading.level), now: 10 + Double(index) / 30)
                spectrum.advance(target: reading.spectrum, writtenSamples: meter.writtenSamples, dt: 1.0 / 30)
                var history: [Double] = []
                meter.copyOrderedHistory(into: &history)
                var ring: [AudioSpectrumFrame] = []
                spectrum.copyOrderedRing(into: &ring)
                frame = VisualizerFrame(
                    visualizer: style,
                    history: history,
                    spectrumHistory: ring,
                    time: 10 + Double(index) / 30,
                    level: meter.envelope,
                    phase: meter.phase,
                    writtenSamples: meter.writtenSamples,
                    reveal: 1
                )
                if index == 0 {
                    let initial = frame
                    current.bind(sink: sink, makeInitialFrame: { initial })
                } else {
                    sink.push(frame)
                }
                current.drawingLayer.displayIfNeeded()
                legacyLayer.enqueue(frame)
                legacyLayer.displayIfNeeded()
            }
            CATransaction.flush()
            let scale = current.drawingLayer.contentsScale
            let beforePixels = try composite(try XCTUnwrap(beforeContainer.layer), device: device, scale: scale)
            let afterPixels = try composite(try XCTUnwrap(afterContainer.layer), device: device, scale: scale)
            let delta = difference(beforePixels, afterPixels)
            XCTAssertGreaterThan(afterPixels.nonTransparent, 0, "\(style.rawValue) drew nothing")
            worst = max(worst, delta.maxDelta)
            print("PRESENTER-SWATCH \(style.rawValue) visible \(afterPixels.nonTransparent) max delta \(delta.maxDelta)")
        }
        XCTAssertEqual(worst, 0)
    }
}

private final class StepBox: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: 0)
    var value: Int {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

private final class FrameLog: Sendable {
    private let frames = OSAllocatedUnfairLock(initialState: [VisualizerFrame]())
    var all: [VisualizerFrame] { frames.withLock { $0 } }
    var append: @Sendable (VisualizerDeliveredFrame) -> Void {
        { [frames] delivered in frames.withLock { $0.append(delivered.frame) } }
    }
}
