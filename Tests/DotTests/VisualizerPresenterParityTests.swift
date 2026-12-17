import AppKit
import DotCore
import Metal
import os
import QuartzCore
import XCTest
@testable import Dot

/// The visualizer's own thread draws what the island's main thread draws: the
/// same frames for the same voice at the same moments, and the same pixels for
/// the same frame.
@MainActor
final class VisualizerPresenterParityTests: XCTestCase {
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

    /// A1: for every style, at widths that round and widths that do not, at
    /// both backing scales, every frame of a 1.5 s take is the same bytes on
    /// the visualizer's thread as in the store Core Animation gives the live
    /// layer. Frames are drawn in order on both sides, so the styles that keep
    /// state between frames keep the same state.
    func testTheThreadDrawsTheBytesTheLiveLayerDraws() throws {
        let device = presenterTestDevice()
        let styles: [HUDVisualizer] = [.stretch, .filament, .silk, .matrix, .haloEdge]
        let widths: [CGFloat] = [316, 316.5, 520]
        let scales: [CGFloat] = [1, 2]
        let height: CGFloat = 26
        let steps = 90
        let checkpoints: Set<Int> = [29, 59, 89]
        var compared = 0
        var checkpointCompared = 0
        var mismatchedFrames: [String] = []
        var mismatchedBytes = 0

        for style in styles {
            for width in widths {
                for scale in scales {
                    let size = CGSize(width: width, height: height)
                    let geometry = VisualizerRasterGeometry(size: size, scale: scale)
                    let delivered = DeliveredFrames()
                    let channel = VisualizerPresenterChannel()
                    let worker = VisualizerPresenterWorker(
                        channel: channel,
                        reader: VisualizerAudioReader { ScriptedVoice.reading(at: delivered.now) },
                        options: VisualizerWorkerOptions(
                            clock: .manual,
                            delivery: delivered.append,
                            reportsPresentation: { false },
                            makeDevice: { device }
                        )
                    )
                    var config = VisualizerPresenterConfig()
                    config.generation = 1
                    config.boundsSize = size
                    config.backingScale = scale
                    config.visualizer = style
                    config.material = .black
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

                    let reference = StoreCaptureLayer()
                    reference.isGeometryFlipped = true
                    reference.isOpaque = false
                    reference.contentsScale = scale
                    reference.bounds = CGRect(origin: .zero, size: size)
                    reference.live.bounds = CGRect(origin: .zero, size: size)

                    for index in 0..<steps {
                        let now = 50 + Double(index) / 60
                        delivered.now = now
                        let outcome = worker.step(timestamp: now, deadline: nil, drawable: nil)
                        XCTAssertEqual(outcome, .drawn, "\(style) \(width)x\(scale) step \(index)")
                        guard let frame = delivered.last else { continue }
                        reference.live.enqueue(frame.frame)
                        reference.setNeedsDisplay()
                        reference.display()

                        XCTAssertEqual(reference.storeWidth, geometry.width)
                        XCTAssertEqual(reference.storeHeight, geometry.height)
                        XCTAssertEqual(frame.geometry, geometry)
                        compared += 1
                        if checkpoints.contains(index) { checkpointCompared += 1 }
                        if reference.pixels != frame.pixels {
                            let differing = zip(reference.pixels, frame.pixels).filter { $0 != $1 }.count
                                + abs(reference.pixels.count - frame.pixels.count)
                            mismatchedBytes += differing
                            mismatchedFrames.append("\(style.rawValue) w\(width) s\(scale) step\(index): \(differing) bytes")
                        }
                    }
                    if style == .stretch, width == 316.5, scale == 1 {
                        print(
                            "PRESENTER-PARITY store \(reference.storeWidth)x\(reference.storeHeight)"
                                + " space \(reference.storeColorSpace ?? "nil")"
                                + " info \(reference.storeBitmapInfo)"
                                + " ctm \(reference.storeTransform)"
                        )
                        XCTAssertEqual(reference.storeColorSpace, CGColorSpace.sRGB as String)
                        XCTAssertEqual(reference.storeBitmapInfo, VisualizerRasterizer.bitmapInfo)
                    }
                    XCTAssertEqual(worker.debugPool.claims.claimedCount, 0, "a surface was never released")
                }
            }
        }
        print(
            "PRESENTER-PARITY frames compared \(compared), checkpoints \(checkpointCompared),"
                + " mismatched frames \(mismatchedFrames.count), mismatched bytes \(mismatchedBytes),"
                + " metal-backed \(device != nil)"
        )
        XCTAssertEqual(compared, styles.count * widths.count * scales.count * steps)
        XCTAssertEqual(checkpointCompared, styles.count * widths.count * scales.count * checkpoints.count)
        XCTAssertTrue(mismatchedFrames.isEmpty, "frames differ: \(mismatchedFrames.prefix(10))")
    }

    /// A2: six hundred frames of the island's main thread and of the producer
    /// the visualizer's thread runs, fed the same voice at the same moments,
    /// through a take, the settle after it, and a second take, are the same
    /// frames field by field and bit by bit, and are pushed on the same frames.
    func testTheProducerMakesTheFramesTheIslandMakes() throws {
        for calibrated in [false, true] {
            try compareFrameSequences(calibrated: calibrated)
        }
    }

    private func compareFrameSequences(calibrated: Bool) throws {
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.visualizer = .matrix
        hud.material = .black
        hud.debugSetReduceMotion(false)
        let calibration: MicrophoneCalibration? = calibrated
            ? MicrophoneCalibration(
                noiseFloorDBFS: -52.5,
                peakDBFS: -9.25,
                observedSamples: 3,
                updatedAt: Date(timeIntervalSince1970: 0)
            )
            : nil
        hud.setCalibration(calibration)

        var reading = VisualizerAudioReading.silence
        hud.setLevelProvider { reading.level }
        hud.setSpectrumProvider { reading.spectrum }
        let sink = hud.debugFrameModel.visualizerSink
        let producer = VisualizerFrameProducer()
        var config = VisualizerPresenterConfig()
        config.visualizer = .matrix
        config.material = .black
        config.calibration = calibration?.clamped

        // Presenting a card starts the island's frame clock afresh, and the
        // visualizer's thread starts a new timebase whenever it is shown, so
        // the producer's timebase is reset where the island's is.
        //
        // Two takes and the settle between them, with the frame gaps a real
        // clock has: a 120 Hz run, a 60 Hz run, and one stall past the clamp.
        enum Phase { case recording(take: Int), settling }
        var schedule: [(Phase, Double)] = []
        var now = 300.0
        for index in 0..<250 {
            now += index == 140 ? 0.25 : (index < 100 ? 1.0 / 120 : 1.0 / 60)
            schedule.append((.recording(take: 1), now))
        }
        for _ in 0..<100 {
            now += 1.0 / 60
            schedule.append((.settling, now))
        }
        for index in 0..<250 {
            now += index % 7 == 3 ? 1.0 / 30 : 1.0 / 60
            schedule.append((.recording(take: 2), now))
        }
        XCTAssertEqual(schedule.count, 600)

        var currentTake = 0
        var pushes = 0
        var mismatches: [String] = []
        for (index, (phase, time)) in schedule.enumerated() {
            switch phase {
            case .recording(let take):
                if take != currentTake {
                    currentTake = take
                    hud.showRecording(elapsed: "0:00")
                    producer.resetTimebase()
                    config.take = take
                }
                config.isRecording = true
            case .settling:
                if currentTake != 0, config.isRecording {
                    hud.showTranscribing()
                    producer.resetTimebase()
                }
                config.isRecording = false
            }
            config.visible = hud.debugModel.isVisible
            config.revealTarget = config.isRecording && config.visible ? 1 : 0

            reading = ScriptedVoice.reading(at: time)
            let before = sink.debugPushCount
            hud.debugTick(now: time)
            let pushed = sink.debugPushCount != before
            let produced = producer.step(
                now: time,
                config: config,
                read: { reading },
                readBins: { _, _ in .empty }
            )

            switch (pushed, produced) {
            case (false, nil):
                continue
            case (true, let produced?):
                pushes += 1
                let island = try XCTUnwrap(sink.latestFrame)
                let differences = visualizerFrameDifferences(island, produced)
                if !differences.isEmpty {
                    mismatches.append("step \(index): \(differences.joined(separator: ","))")
                }
            default:
                mismatches.append("step \(index): island pushed \(pushed), producer made \(produced != nil)")
            }
        }
        print(
            "PRESENTER-SEQUENCE calibrated \(calibrated): steps \(schedule.count),"
                + " frames compared \(pushes), mismatches \(mismatches.count)"
        )
        XCTAssertGreaterThan(pushes, 500, "too few frames were compared")
        XCTAssertTrue(mismatches.isEmpty, "frames differ: \(mismatches.prefix(10))")
    }
}

/// The frames a manual-clock worker delivered, with the time the test is
/// stepping it at.
private final class DeliveredFrames: Sendable {
    private struct State {
        var now: Double = 0
        var last: VisualizerDeliveredFrame?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The time of the next step. Setting it forgets the last frame, so a step
    /// that delivers nothing is never read as the frame before it.
    var now: Double {
        get { state.withLock { $0.now } }
        set { state.withLock { $0 = State(now: newValue, last: nil) } }
    }

    var last: VisualizerDeliveredFrame? { state.withLock { $0.last } }

    var append: @Sendable (VisualizerDeliveredFrame) -> Void {
        { [state] frame in state.withLock { $0.last = frame } }
    }
}
