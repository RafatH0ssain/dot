import AppKit
import Combine
import DotCore
import os
import QuartzCore
import SwiftUI
import XCTest

@testable import Dot

/// A row shaped like a History transcript row, drawn by SwiftUI for the scroll
/// gate's reference workload. It holds no HistoryView code, so a regression in
/// the real row moves the scroll measurement and not this.
private struct HistoryReferenceRow: View {
    let text: String

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(text)
                .font(DotTheme.bodyFont)
                .lineSpacing(2)
                .foregroundStyle(DotTheme.ink)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "doc.on.doc")
                .font(DotType.font(11, .semibold))
                .foregroundStyle(DotTheme.ink3)
                .frame(width: 27, height: 27)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(DotTheme.keycapFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(DotTheme.keycapBorder, lineWidth: 1)
                )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(DotTheme.cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(DotTheme.cardBorder, lineWidth: 1)
        )
    }
}

/// One screen of the reference rows, laid out in a hosting view.
private struct HistoryReferenceList: View {
    let texts: [String]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(texts.indices, id: \.self) { index in
                HistoryReferenceRow(text: texts[index])
            }
        }
        .padding(.horizontal, DotTheme.windowPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DotTheme.paper)
    }
}

@MainActor
final class AnimationFluidityTests: XCTestCase {
    private final class VisibleOffscreenWindow: OffscreenWindow {
        override var occlusionState: NSWindow.OcclusionState { .visible }
    }

    private struct DrawSample: Sendable {
        let timestamp: CFTimeInterval
        let durationMS: Double
    }

    private final class DrawCollector: Sendable {
        private let samplesLock = OSAllocatedUnfairLock<[DrawSample]>(initialState: [])

        func record(now: CFTimeInterval, durationMS: Double) {
            samplesLock.withLock { $0.append(DrawSample(timestamp: now, durationMS: durationMS)) }
        }

        func snapshot() -> [DrawSample] {
            samplesLock.withLock { $0 }
        }

        func reset() {
            samplesLock.withLock { $0.removeAll(keepingCapacity: true) }
        }
    }

    override func setUp() {
        super.setUp()
        FontFixture.register()
        MainActor.assumeIsolated {
            DotScrollInteraction.debugReset()
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            DotScrollInteraction.debugReset()
        }
        super.tearDown()
    }

    private func pumpRunLoop(seconds: TimeInterval, slice: TimeInterval = 1.0 / 60.0) {
        let deadline = CFAbsoluteTimeGetCurrent() + seconds
        while CFAbsoluteTimeGetCurrent() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(slice))
            CATransaction.flush()
        }
    }

    /// Pumps until the card's opening has come to rest, and one tick past it,
    /// so the one-time sync of the rested appearance into the model happens
    /// before a steady-state window starts counting.
    private func pumpUntilAppearanceRests(_ hud: HUD, context: String, timeout: TimeInterval = 3) {
        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        while CFAbsoluteTimeGetCurrent() < deadline, !hud.debugAppearanceAtRest {
            pumpRunLoop(seconds: 1.0 / 60.0)
        }
        XCTAssertTrue(hud.debugAppearanceAtRest, "\(context): the card's appearance never came to rest")
        pumpRunLoop(seconds: 0.05)
    }

    private static func percentile95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, Int((Double(sorted.count - 1) * 0.95).rounded(.up)))
        return sorted[index]
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
    }

    func testHUDRecordingAndExpandedLiveFluidityAcrossAllFiveVisualizers() {
        BodyEvalProbe.captures = true
        FrameLeafProbe.captures = true
        defer {
            BodyEvalProbe.captures = false
            FrameLeafProbe.captures = false
        }

        for visualizer in HUDVisualizer.allCases {
            let hud = HUD(offscreen: true)
            defer { hud.hide() }

            hud.visualizer = visualizer
            hud.material = .black
            hud.debugSetReduceMotion(false)

            var speechPhase = 0.0
            hud.setLevelProvider {
                speechPhase += 0.09
                return 0.15 + 0.75 * (0.5 + 0.5 * sin(speechPhase))
            }
            hud.setSpectrumProvider {
                let wave = 0.5 + 0.5 * sin(speechPhase * 1.1)
                return AudioSpectrumFrame(bands: (
                    0.18 + 0.72 * wave,
                    0.16 + 0.65 * (0.5 + 0.5 * cos(speechPhase * 0.8)),
                    0.15 + 0.58 * wave,
                    0.14 + 0.62 * (0.5 + 0.5 * sin(speechPhase * 1.4)),
                    0.12 + 0.45 * wave
                ))
            }

            let stats = hud.debugFrameStatistics
            hud.showRecording(elapsed: "0:00")
            hud.debugFrameModel.visualizerSink.onLayerDraw = { [weak stats] now, durationMS in
                stats?.recordCanvasDraw(now: now, durationMS: durationMS)
            }

            pumpRunLoop(seconds: 0.25)
            pumpUntilAppearanceRests(hud, context: "\(visualizer.rawValue) recording")

            var invalidations = 0
            let observer = hud.debugModel.objectWillChange.sink { _ in invalidations += 1 }
            BodyEvalProbe.reset()
            FrameLeafProbe.reset()

            let compactStartTime = hud.debugFrameModel.time
            pumpRunLoop(seconds: 0.40)
            let compactEndTime = hud.debugFrameModel.time

            let compactInvalidations = invalidations
            let compactBodyEvals = BodyEvalProbe.count
            let compactLiveDotLeaves = FrameLeafProbe.liveDotBodies

            XCTAssertEqual(compactInvalidations, 0, "\(visualizer.rawValue) steady compact recording invalidated HUDModel")
            XCTAssertEqual(compactBodyEvals, 0, "\(visualizer.rawValue) steady compact recording evaluated HUD body")
            XCTAssertEqual(compactLiveDotLeaves, 0, "\(visualizer.rawValue) steady compact recording evaluated LiveDot SwiftUI leaf")
            XCTAssertGreaterThan(compactEndTime, compactStartTime, "\(visualizer.rawValue) frame time stalled in compact mode")

            hud.showLiveText("Testing fluid live expansion across all five visualizers without frame drops.")
            XCTAssertEqual(hud.debugModel.cardSize, HUDState.liveCard.size)

            // Allow one RunLoop turn + flush for the mode/size transition before measuring steady expanded live ticks.
            pumpRunLoop(seconds: 0.08)
            pumpUntilAppearanceRests(hud, context: "\(visualizer.rawValue) live")

            invalidations = 0
            BodyEvalProbe.reset()
            FrameLeafProbe.reset()

            let liveStartTime = hud.debugFrameModel.time
            let beforeLive = hud.debugFrameStatistics.current()
            pumpRunLoop(seconds: FrameTiming.observationSeconds(0.45))
            let liveEndTime = hud.debugFrameModel.time

            let liveInvalidations = invalidations
            let liveBodyEvals = BodyEvalProbe.count
            let liveDotLeaves = FrameLeafProbe.liveDotBodies
            withExtendedLifetime(observer) {}

            let summary = hud.debugFrameStatistics.current()
            let drawBudgetMS: Double = switch visualizer {
            case .stretch, .silk, .haloEdge: 7.0
            case .matrix: 10.0
            case .filament: 18.0
            }

            print(String(
                format: "FLUIDITY-HUD %@: frames=%d draws=%d interval_p50=%.3fms interval_p95=%.3fms tick_p95=%.3fms draw_p95=%.3fms over33=%d",
                visualizer.rawValue,
                summary.frames,
                summary.canvasDraws,
                summary.intervalP50,
                summary.intervalP95,
                summary.tickP95,
                summary.canvasDrawP95,
                summary.over33ms
            ))

            XCTAssertEqual(liveInvalidations, 0, "\(visualizer.rawValue) steady expanded live invalidated HUDModel")
            XCTAssertEqual(liveBodyEvals, 0, "\(visualizer.rawValue) steady expanded live evaluated HUD body")
            XCTAssertEqual(liveDotLeaves, 0, "\(visualizer.rawValue) steady expanded live evaluated LiveDot SwiftUI leaf")
            let liveTicks = summary.frames - beforeLive.frames
            let liveDraws = summary.canvasDraws - beforeLive.canvasDraws
            // 0.45 s at 60 Hz is 27 ticks; dropped frames are judged by over33 below.
            XCTAssertGreaterThanOrEqual(liveTicks, FrameTiming.minimumCount(22), "\(visualizer.rawValue) produced too few ticks in expanded live: \(liveTicks)")
            XCTAssertGreaterThanOrEqual(liveDraws, FrameTiming.minimumCount(15), "\(visualizer.rawValue) produced too few layer draws in expanded live: \(liveDraws)")
            if FrameTiming.isEnforced {
                XCTAssertLessThanOrEqual(summary.intervalP50, 20.0, "\(visualizer.rawValue) interval_p50 exceeded 20 ms: \(summary.intervalP50)")
                XCTAssertLessThanOrEqual(summary.intervalP95, 32.0, "\(visualizer.rawValue) interval_p95 exceeded 32 ms: \(summary.intervalP95)")
                XCTAssertLessThanOrEqual(summary.tickP95, 4.0, "\(visualizer.rawValue) tick_p95 exceeded 4 ms: \(summary.tickP95)")
                XCTAssertLessThanOrEqual(summary.over33ms, 2, "\(visualizer.rawValue) exceeded over33 budget: \(summary.over33ms)")
                XCTAssertLessThanOrEqual(summary.canvasDrawP95, drawBudgetMS, "\(visualizer.rawValue) draw_p95 exceeded \(drawBudgetMS) ms: \(summary.canvasDrawP95)")
            }
            XCTAssertGreaterThan(liveEndTime, liveStartTime, "\(visualizer.rawValue) frame time stalled in expanded live mode")
            XCTAssertGreaterThan(hud.debugFrameModel.history.max() ?? 0, 0.2, "\(visualizer.rawValue) live history remained flat")

            hud.hide()
        }
    }

    func testHUDPreviewDemoFluidityAndImmediateDismissalStopsRenderLoop() {
        let hud = HUD(offscreen: true)
        defer { hud.hide() }

        for visualizer in [HUDVisualizer.stretch, .silk] {
            hud.previewVisualizer(visualizer)
            pumpRunLoop(seconds: 0.08)

            var invalidations = 0
            let observer = hud.debugModel.objectWillChange.sink { _ in invalidations += 1 }
            let startTicks = hud.debugTickCount
            pumpRunLoop(seconds: 0.25)
            withExtendedLifetime(observer) {}

            let deltaTicks = hud.debugTickCount - startTicks
            XCTAssertGreaterThanOrEqual(deltaTicks, FrameTiming.minimumCount(8), "\(visualizer.rawValue) preview advanced only \(deltaTicks) ticks")
            XCTAssertEqual(invalidations, 0, "\(visualizer.rawValue) steady preview invalidated HUDModel")

            let history = hud.debugFrameModel.history
            XCTAssertGreaterThan(history.max() ?? 0, 0.15, "\(visualizer.rawValue) preview history stayed flat")
            XCTAssertGreaterThan(Set(history.map { Int(($0 * 1000).rounded()) }).count, 5, "\(visualizer.rawValue) preview lacked dynamic variation")

            hud.dismissPreview()
            XCTAssertFalse(hud.isPreviewing)
            XCTAssertFalse(hud.isVisible)

            // Wait for the smooth 0.22 s exit fade / escape handler to complete cleanly.
            pumpRunLoop(seconds: FrameTiming.observationSeconds(0.40))
            XCTAssertFalse(hud.debugRenderLoop.isRunning, "\(visualizer.rawValue) preview render loop stayed active after exit")
            XCTAssertFalse(hud.debugPanelVisible, "\(visualizer.rawValue) panel stayed visible after preview exit")

            let ticksAfterSettled = hud.debugTickCount
            pumpRunLoop(seconds: 0.25)
            XCTAssertEqual(hud.debugTickCount, ticksAfterSettled, "\(visualizer.rawValue) preview leaked ticks after exit settled")
        }

        hud.previewMaterial(.glass)
        let materialStartTicks = hud.debugTickCount
        pumpRunLoop(seconds: 0.25)
        XCTAssertGreaterThanOrEqual(hud.debugTickCount - materialStartTicks, FrameTiming.minimumCount(8))
        XCTAssertTrue(hud.isPreviewing)

        hud.dismissPreview()
        XCTAssertFalse(hud.isPreviewing)
        XCTAssertFalse(hud.isVisible)

        pumpRunLoop(seconds: FrameTiming.observationSeconds(0.40))
        XCTAssertFalse(hud.debugRenderLoop.isRunning, "material preview render loop stayed active after exit")
        XCTAssertFalse(hud.debugPanelVisible, "material panel stayed visible after preview exit")

        let materialDismissTicks = hud.debugTickCount
        pumpRunLoop(seconds: 0.25)
        XCTAssertEqual(hud.debugTickCount, materialDismissTicks, "material preview leaked ticks after exit settled")
    }

    /// Ten seconds of live stardust, drawn frame by frame through the renderer
    /// the island uses at the island's size and two pixels a point: the first
    /// five seconds an energetic take, the last five loud speech held 6 dB
    /// above the speaker's loud level, the densest dust the design draws. Two
    /// frames are drawn per sample, as a 120 Hz screen does. No frame may take
    /// longer than one 60 Hz frame.
    func testStardustLiveDrawNeverDropsAFrameOverTenSeconds() throws {
        let size = CGSize(width: 322, height: 26)
        let scale = 2
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: Int(size.width) * scale,
            height: Int(size.height) * scale,
            bitsPerComponent: 8,
            bytesPerRow: Int(size.width) * scale * 4,
            space: space,
            bitmapInfo: bitmapInfo
        ))
        ctx.translateBy(x: 0, y: size.height * CGFloat(scale))
        ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))

        let meter = VoiceMeter()
        meter.setCalibration(nil)
        let loudDBFS = meter.speechReferenceDBFS + 6
        let scratch = VisualizerRenderScratch()
        var history: [Double] = []
        var speechTops: [Double] = []
        var spectrum: [AudioSpectrumFrame] = []
        var durations: [Double] = []
        var cpu: [Double] = []
        let samples = Int(10 * Waveform.sampleRate)
        for sample in 0..<samples {
            let t = Double(sample) / Waveform.sampleRate
            let decibels: Double
            if t < 5 {
                let syllable = max(0, sin(2 * .pi * 3.1 * t)) * (0.6 + 0.4 * sin(2 * .pi * 0.37 * t))
                decibels = -58 + 50 * syllable
            } else {
                decibels = loudDBFS
            }
            meter.push(decibels: decibels, now: t)
            meter.copyOrderedHistory(into: &history)
            meter.copyOrderedSpeechTops(into: &speechTops)
            let shape = meter.shape
            spectrum.append(AudioSpectrumFrame(bands: (shape, 0.8 * shape, 0.6 * shape, 0.5 * shape, 0.4 * shape)))
            if spectrum.count > history.count { spectrum.removeFirst(spectrum.count - history.count) }
            for half in [0.0, 0.5] {
                let frame = VisualizerFrame(
                    visualizer: .silk,
                    material: .black,
                    history: history,
                    spectrumHistory: spectrum,
                    time: t,
                    level: history.last ?? 0,
                    phase: half,
                    speechTop: meter.speechTop,
                    speechTops: speechTops,
                    writtenSamples: meter.writtenSamples,
                    windowSpanDB: meter.windowSpanDB,
                    reveal: 1
                )
                let start = CFAbsoluteTimeGetCurrent()
                let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                VisualizerCGRenderer.draw(frame, in: ctx, size: size, scratch: scratch)
                cpu.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6)
                durations.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
        }
        // Thread CPU time leaves out time the thread spent waiting for a core,
        // which separates the draw's own cost from load on the machine.
        let cpuSorted = cpu.dropFirst(2).sorted()
        func cpuPercentile(_ p: Double) -> Double { cpuSorted[min(cpuSorted.count - 1, Int((Double(cpuSorted.count - 1) * p).rounded(.up)))] }
        print(String(
            format: "FLUIDITY-STARDUST-LONG-CPU cpu_p50=%.3fms cpu_p95=%.3fms cpu_p99=%.3fms cpu_max=%.3fms",
            cpuPercentile(0.5), cpuPercentile(0.95), cpuPercentile(0.99), cpuSorted.last ?? 0
        ))
        // The first frame of a take replays the whole history once.
        let steady = Array(durations.dropFirst(2))
        let sorted = steady.sorted()
        func percentile(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded(.up)))] }
        let over = steady.filter { $0 > 1000.0 / 60.0 }.count
        print(String(
            format: "FLUIDITY-STARDUST-LONG frames=%d draw_p50=%.3fms draw_p95=%.3fms draw_p99=%.3fms draw_max=%.3fms over16=%d first=%.3fms replays=%d",
            steady.count, percentile(0.5), percentile(0.95), percentile(0.99), sorted.last ?? 0, over, durations.first ?? 0,
            scratch.stardustRecord.replays
        ))
        XCTAssertEqual(scratch.stardustRecord.replays, 1, "the live take replayed its record mid-take")
        XCTAssertEqual(steady.count, 2 * samples - 2)
        if FrameTiming.isEnforced {
            XCTAssertLessThanOrEqual(percentile(0.95), 7.0, "stardust draw_p95 exceeded 7 ms")
            XCTAssertLessThanOrEqual(percentile(0.99), 10.0, "stardust draw_p99 exceeded 10 ms")
            XCTAssertEqual(over, 0, "\(over) stardust frames took longer than one 60 Hz frame")
        }
    }

    /// The island in expanded live mode, drawing stardust for three seconds of
    /// loud, changing speech: every tick arrives on time and no frame is lost.
    func testHUDStardustLongLiveRunHasNoDroppedFrames() {
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.visualizer = .silk
        hud.material = .black
        hud.debugSetReduceMotion(false)
        var speechPhase = 0.0
        hud.setLevelProvider {
            speechPhase += 0.07
            return 0.55 + 0.42 * (0.5 + 0.5 * sin(speechPhase))
        }
        hud.setSpectrumProvider {
            let wave = 0.5 + 0.5 * sin(speechPhase * 1.3)
            return AudioSpectrumFrame(bands: (0.2 + 0.7 * wave, 0.6, 0.5 * wave, 0.4, 0.3 * wave))
        }
        let stats = hud.debugFrameStatistics
        hud.showRecording(elapsed: "0:00")
        hud.debugFrameModel.visualizerSink.onLayerDraw = { [weak stats] now, durationMS in
            stats?.recordCanvasDraw(now: now, durationMS: durationMS)
        }
        pumpRunLoop(seconds: 0.25)
        hud.showLiveText("Holding the island open on loud speech to watch every frame of the stardust.")
        pumpRunLoop(seconds: 0.08)
        pumpUntilAppearanceRests(hud, context: "stardust long live")

        let before = stats.current()
        pumpRunLoop(seconds: FrameTiming.observationSeconds(3.0))
        let summary = stats.current()
        let ticks = summary.frames - before.frames
        let draws = summary.canvasDraws - before.canvasDraws
        print(String(
            format: "FLUIDITY-HUD-STARDUST-LONG: ticks=%d draws=%d interval_p50=%.3fms interval_p95=%.3fms tick_p95=%.3fms draw_p95=%.3fms over25=%d over33=%d",
            ticks, draws, summary.intervalP50, summary.intervalP95, summary.tickP95, summary.canvasDrawP95,
            summary.over25ms - before.over25ms, summary.over33ms - before.over33ms
        ))
        XCTAssertGreaterThanOrEqual(ticks, FrameTiming.minimumCount(160), "too few ticks in three seconds: \(ticks)")
        XCTAssertGreaterThanOrEqual(draws, FrameTiming.minimumCount(150), "too few stardust draws in three seconds: \(draws)")
        XCTAssertGreaterThan(hud.debugFrameModel.writtenSamples ?? 0, 0, "the island never handed the stardust its sample count")
        if FrameTiming.isEnforced {
            XCTAssertLessThanOrEqual(summary.intervalP50, 18.0, "interval_p50 \(summary.intervalP50) ms")
            XCTAssertLessThanOrEqual(summary.intervalP95, 25.0, "interval_p95 \(summary.intervalP95) ms")
            XCTAssertLessThanOrEqual(summary.tickP95, 4.0, "tick_p95 \(summary.tickP95) ms")
            XCTAssertLessThanOrEqual(summary.canvasDrawP95, 7.0, "draw_p95 \(summary.canvasDrawP95) ms")
            XCTAssertEqual(summary.over33ms - before.over33ms, 0, "a frame was dropped (over 33 ms)")
        }
    }

    func testHUDActionFeedbackTransitionAndSettleWithoutRunawayTicks() {
        let hud = HUD(offscreen: true)
        defer { hud.hide() }

        hud.showTranscript(text: "Fluid feedback check.", delivery: .pasted, elapsed: "0:03")
        for _ in 0..<45 {
            hud.debugAdvanceAppearance(by: 1.0 / 60.0)
        }
        XCTAssertTrue(hud.debugAppearanceAtRest, "transcript appearance did not settle to rest")
        hud.debugStopRenderLoop()
        XCTAssertFalse(hud.debugRenderLoop.isRunning)
        let ticksBeforeFeedback = hud.debugTickCount

        hud.showActionFeedback(for: .copy, outcome: .copied)
        let firstID = hud.debugModel.actionFeedback?.id
        XCTAssertEqual(hud.debugModel.actionFeedback?.action, .copy)
        XCTAssertEqual(hud.debugModel.actionFeedback?.outcome, .copied)

        hud.showActionFeedback(for: .copy, outcome: .copied)
        let secondID = hud.debugModel.actionFeedback?.id
        XCTAssertNotNil(firstID)
        XCTAssertNotNil(secondID)
        XCTAssertNotEqual(firstID, secondID)

        hud.showActionFeedback(for: .paste, outcome: .pasted)
        XCTAssertEqual(hud.debugModel.actionFeedback?.action, .paste)
        XCTAssertEqual(hud.debugModel.actionFeedback?.outcome, .pasted)

        hud.showActionFeedback(for: .paste, outcome: .fallbackCopied)
        XCTAssertEqual(hud.debugModel.actionFeedback?.action, .paste)
        XCTAssertEqual(hud.debugModel.actionFeedback?.outcome, .fallbackCopied)

        pumpRunLoop(seconds: 0.15)
        XCTAssertFalse(hud.debugRenderLoop.isRunning, "action feedback unexpectedly woke HUD render loop")
        XCTAssertEqual(hud.debugTickCount, ticksBeforeFeedback, "action feedback triggered unexpected HUD ticks")

        hud.showActionFeedback(for: .history, outcome: .triggered)
        XCTAssertEqual(hud.debugModel.actionFeedback?.outcome, .triggered)
        let deadline = CFAbsoluteTimeGetCurrent() + 0.80
        while hud.debugModel.actionFeedback != nil && CFAbsoluteTimeGetCurrent() < deadline {
            pumpRunLoop(seconds: 0.05)
        }
        XCTAssertNil(hud.debugModel.actionFeedback, "short .triggered feedback did not auto-clear")

        hud.showActionFeedback(for: .copy, outcome: .copied)
        XCTAssertNotNil(hud.debugModel.actionFeedback)
        hud.hide()
        XCTAssertNil(hud.debugModel.actionFeedback)
    }

    func testSettingsAppearanceSwatchAnimationFluidityAcrossAllVisualizers() {
        let driver = VisualizerSwatchDriver()
        let window = VisibleOffscreenWindow(size: CGSize(width: 120, height: 60), styleMask: [.borderless])
        let swatchView = LiveVisualizerNSView(frame: NSRect(x: 0, y: 0, width: 64, height: 22))
        window.contentView = swatchView
        window.orderFrontRegardless()

        let collector = DrawCollector()
        driver.frameSink.onLayerDraw = { now, durationMS in
            collector.record(now: now, durationMS: durationMS)
        }

        var driverClosed = false
        defer {
            driver.stop()
            if !driverClosed {
                window.close()
            }
        }

        for visualizer in HUDVisualizer.allCases {
            collector.reset()
            var invalidations = 0
            let observer = driver.objectWillChange.sink { _ in invalidations += 1 }

            driver.configure(activeVisualizer: visualizer, isRunning: true, headless: false)
            driver.attach(hostView: swatchView)
            swatchView.bind(sink: driver.frameSink) {
                driver.currentFrame(visualizer: visualizer, material: .black)
            }
            let startTime = driver.time

            let observedFrom = CACurrentMediaTime()
            pumpRunLoop(seconds: FrameTiming.observationSeconds(0.35))
            let observedTo = CACurrentMediaTime()
            withExtendedLifetime(observer) {}

            let samples = collector.snapshot()
            let longestGap = FrameTiming.longestGapMS(draws: samples.map(\.timestamp), start: observedFrom, end: observedTo)
            var intervalsMS: [Double] = []
            if samples.count > 1 {
                intervalsMS.reserveCapacity(samples.count - 1)
                for idx in 1..<samples.count {
                    intervalsMS.append((samples[idx].timestamp - samples[idx - 1].timestamp) * 1000)
                }
            }
            let drawDurations = samples.map(\.durationMS)
            let intervalP95 = Self.percentile95(intervalsMS)
            let drawP95 = Self.percentile95(drawDurations)
            let over33 = intervalsMS.filter { $0 > 33.0 }.count

            print(String(
                format: "FLUIDITY-SWATCH %@: draws=%d interval_p95=%.3fms draw_p95=%.3fms over33=%d",
                visualizer.rawValue,
                samples.count,
                intervalP95,
                drawP95,
                over33
            ))

            XCTAssertEqual(invalidations, 0, "\(visualizer.rawValue) swatch driver emitted ObservableObject invalidations")
            XCTAssertGreaterThan(driver.time, startTime, "\(visualizer.rawValue) swatch time did not advance")
            XCTAssertGreaterThanOrEqual(samples.count, FrameTiming.minimumCount(12), "\(visualizer.rawValue) swatch produced only \(samples.count) draws")
            XCTAssertLessThanOrEqual(longestGap, FrameTiming.maximumGapMS, "\(visualizer.rawValue) swatch went \(longestGap) ms without drawing")
            if FrameTiming.isEnforced {
                XCTAssertLessThanOrEqual(drawP95, 8.0, "\(visualizer.rawValue) swatch draw_p95 exceeded 8 ms: \(drawP95)")
                XCTAssertLessThanOrEqual(intervalP95, 30.0, "\(visualizer.rawValue) swatch interval_p95 exceeded 30 ms: \(intervalP95)")
                XCTAssertLessThanOrEqual(over33, 2, "\(visualizer.rawValue) swatch over33 count exceeded 2: \(over33)")
            }
        }

        window.close()
        driverClosed = true
        pumpRunLoop(seconds: 0.05)
        collector.reset()
        pumpRunLoop(seconds: 0.20)

        XCTAssertEqual(driver.debugActiveClockCount, 0, "swatch clock remained active after window closed")
        XCTAssertEqual(collector.snapshot().count, 0, "swatch layer continued drawing after window closed")
    }

    func testSettingsPageSwitchingFluidityAndTabContainerReuse() {
        var config = DotConfig()
        config.assistant.rewrite.enabled = true
        let store = ConfigStore(config: config)
        let providers = MenuBuilder.providerRows(config: config) { _ in false }

        func makeView(tab: Int) -> AnyView {
            AnyView(
                SettingsView(
                    store: store,
                    providers: providers,
                    tab: tab,
                    onChange: {},
                    onSetAPIKey: { _, _, _ in nil },
                    onChangeShortcut: {}
                )
                .environment(\.settingsHeadless, true)
                .environment(\.assistantKeyedProviders, [])
            )
        }

        let size = CGSize(width: 820, height: 640)
        let window = OffscreenWindow(size: size, styleMask: [.borderless])
        let host = NSHostingView(rootView: makeView(tab: 0))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        func collectCachedContainers(in root: NSView, result: inout [NSView]) {
            let typeName = String(reflecting: type(of: root))
            if typeName.contains("SettingsCachedTab") && typeName.hasSuffix(".ContainerView") {
                result.append(root)
            }
            for subview in root.subviews {
                collectCachedContainers(in: subview, result: &result)
            }
        }

        func switchTo(tab: Int) -> Double {
            let started = CACurrentMediaTime()
            host.rootView = makeView(tab: tab)
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()
            return (CACurrentMediaTime() - started) * 1000
        }

        // Warm all 6 sidebar pages once before measuring warm switching fluidity.
        for tab in [0, 1, 2, 3, 5, 4] {
            _ = switchTo(tab: tab)
        }

        for tab in [0, 1, 2, 3, 5, 4, 3, 0] {
            let switchMS = switchTo(tab: tab)
            print(String(format: "FLUIDITY-SETTINGS-SWITCH tab=%d: %.3fms", tab, switchMS))
            // One wall-clock sample per switch: on a hosted runner it measures
            // the runner, so like the frame budgets it is enforced on a Mac only.
            if FrameTiming.isEnforced {
                XCTAssertLessThan(switchMS, 150.0, "warm switch to tab \(tab) took \(switchMS) ms")
            }

            var containers: [NSView] = []
            collectCachedContainers(in: host, result: &containers)
            XCTAssertLessThanOrEqual(
                containers.count,
                SettingsView.Page.sidebarPages.count,
                "tab \(tab) leaked duplicate cached containers: \(containers.count)")
            let visibleCount = containers.filter { !$0.isHidden }.count
            XCTAssertLessThanOrEqual(visibleCount, 1, "tab \(tab) left \(visibleCount) cached containers visible simultaneously")
        }
    }

    func testStretchAndStardustMotionContinuityAndMonotonicResponse() {
        var previousStretch = -1.0
        var previousOpening = -1.0
        let dust = HUDWaveform.Stardust.self
        let top = VoiceMeter.defaultSpeechTop

        let stretchFloor = HUDWaveform.Stretch.minHeight
        let stretchTop = HUDWaveform.Stretch.maxHeight - stretchFloor
        for step in 0...50 {
            let level = Double(step) / 50.0
            // The row's height rule is `1 + 23 s`: its answer over the share, from
            // the hairline to the top of the range, is the curve this checks.
            let stretchValue = Double((HUDWaveform.Stretch.height(level) - stretchFloor) / stretchTop)
            XCTAssertTrue(stretchValue.isFinite)
            XCTAssertGreaterThanOrEqual(stretchValue, 0)
            XCTAssertLessThanOrEqual(stretchValue, 1)
            XCTAssertGreaterThanOrEqual(stretchValue, previousStretch)
            previousStretch = stretchValue

            // 24 dB below loud speech to 6 dB above it, in 0.6 dB steps.
            let decibels = -24 + 30 * Double(step) / 50.0
            let opening = dust.opening(position: top + decibels / dust.defaultSpanDB, speechTop: top)
            XCTAssertTrue(opening.isFinite)
            XCTAssertGreaterThanOrEqual(opening, 0)
            XCTAssertLessThanOrEqual(opening, 1)
            if step > 0 { XCTAssertGreaterThan(opening, previousOpening, "\(decibels) dB") }
            previousOpening = opening
        }

        XCTAssertEqual(HUDWaveform.Stretch.height(0), HUDWaveform.Stretch.minHeight, accuracy: 1e-12)
        XCTAssertEqual(HUDWaveform.Stretch.height(1), HUDWaveform.Stretch.maxHeight, accuracy: 1e-12)

        let canvasSize = CGSize(width: 520, height: 44)
        var history = [Double](repeating: 0, count: Waveform.historyLength)
        var spectrum = [AudioSpectrumFrame](repeating: .zero, count: Waveform.historyLength)
        var previousBarHeights: [Int: CGFloat] = [:]
        var maxBarJump: CGFloat = 0
        var record = dust.Record()
        var grains: [HUDWaveform.Stardust.Grain] = []
        var previousGrains: [Int: HUDWaveform.Stardust.Grain] = [:]
        var maxGrainDX = 0.0
        var maxSettledDY = 0.0
        var maxYoungDY = 0.0
        var maxDYChange = 0.0
        var previousDY: [Int: Double] = [:]
        var followed = 0

        for tick in 0..<120 {
            let phase = Double(tick) / 119.0
            let speechLevel = 0.90 * sin(phase * .pi)
            history.removeFirst()
            history.append(speechLevel)
            // Alternate a hissed and a voiced spectrum so the dust's timbre, and
            // with it the centre a tick's grains open around, keeps changing.
            let hissed = (tick / 13) % 2 == 0
            spectrum.removeFirst()
            spectrum.append(AudioSpectrumFrame(bands: hissed
                ? (0.9 * speechLevel, 0.6 * speechLevel, 0.3 * speechLevel, 0.2 * speechLevel, 0.1 * speechLevel)
                : (0.1 * speechLevel, 0.2 * speechLevel, 0.4 * speechLevel, 0.7 * speechLevel, 0.9 * speechLevel)))

            let time = 3.0 + Double(tick) / Waveform.sampleRate
            let bars = WaveDynamicsRow.bars(
                history: history,
                phase: 0,
                time: time,
                reveal: 1,
                canvas: canvasSize.width,
                reduceMotion: false,
                sampleTick: nil
            )
            XCTAssertFalse(bars.isEmpty)

            var currentHeights: [Int: CGFloat] = [:]
            for bar in bars {
                XCTAssertTrue(bar.centre.isFinite)
                XCTAssertTrue(bar.width.isFinite)
                XCTAssertTrue(bar.height.isFinite)
                currentHeights[bar.window] = bar.height
                if let prior = previousBarHeights[bar.window] {
                    maxBarJump = max(maxBarJump, abs(bar.height - prior))
                }
            }
            previousBarHeights = currentHeights

            dust.update(
                history: history,
                speechTops: [],
                speechTop: top,
                spectrum: spectrum,
                written: Waveform.historyLength + tick,
                into: &record
            )
            // Two display frames a tick, as a 120 Hz screen draws them.
            for half in [0.0, 0.5] {
                dust.grains(record: record, width: canvasSize.width, height: canvasSize.height, phase: half, into: &grains)
                var current: [Int: HUDWaveform.Stardust.Grain] = [:]
                var currentDY: [Int: Double] = [:]
                let newestTick = record.written - 1
                for grain in grains {
                    XCTAssertTrue(grain.x.isFinite && grain.y.isFinite && grain.intensity.isFinite)
                    let id = grain.tick * 64 + grain.index
                    current[id] = grain
                    if let prior = previousGrains[id], prior.intensity >= 0.05 {
                        maxGrainDX = max(maxGrainDX, abs(grain.x - prior.x))
                        let dy = grain.y - prior.y
                        currentDY[id] = dy
                        // A grain opens out from the birth point quickly and
                        // smoothly (time constant 0.14 s); once open it drifts slowly.
                        let ageSeconds = (Double(newestTick - grain.tick) + half) / Waveform.sampleRate
                        if ageSeconds > 0.5 {
                            maxSettledDY = max(maxSettledDY, abs(dy))
                        } else {
                            maxYoungDY = max(maxYoungDY, abs(dy))
                        }
                        if let priorDY = previousDY[id] { maxDYChange = max(maxDYChange, abs(dy - priorDY)) }
                        followed += 1
                    }
                }
                previousGrains = current
                previousDY = currentDY
            }
        }

        XCTAssertLessThan(maxBarJump, 8.0, "Stretch bar height jumped sharply across closed windows: \(maxBarJump)")
        print(String(format: "STARDUST frame-to-frame grain step: dx %.3f pt, settled dy %.3f pt, young dy %.3f pt, dy change %.3f pt over %d grains", maxGrainDX, maxSettledDY, maxYoungDY, maxDYChange, followed))
        XCTAssertGreaterThan(followed, 1000, "too few grains were followed between frames")
        XCTAssertLessThanOrEqual(maxGrainDX, 0.5 * dust.step * 1.06 + 1e-9, "a grain jumped \(maxGrainDX) pt along the record in one frame")
        // Opening at most the dust's reach with time constant 0.14 s, a grain
        // can move no faster than reach / 0.14 s, plus a little wander.
        let youngCeiling = dust.reach(forHeight: canvasSize.height) * (0.5 / Waveform.sampleRate) / 0.14 + 0.2
        XCTAssertLessThanOrEqual(maxYoungDY, youngCeiling, "a young grain moved \(maxYoungDY) pt in one frame, faster than it opens")
        XCTAssertLessThan(maxSettledDY, 0.6, "an open grain moved \(maxSettledDY) pt across the record in one frame")
        XCTAssertLessThan(maxDYChange, 0.1, "a grain's vertical step changed by \(maxDYChange) pt between frames, a jump")
    }

    private func findViews<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        if let typed = root as? T {
            result.append(typed)
        }
        for subview in root.subviews {
            result.append(contentsOf: findViews(of: type, in: subview))
        }
        return result
    }

    private func firstVisiblePageScrollView(in root: NSView) -> DotPageScrollView? {
        for view in findViews(of: DotPageScrollView.self, in: root) {
            var cursor: NSView? = view
            var visible = true
            while let current = cursor {
                if current.isHidden {
                    visible = false
                    break
                }
                cursor = current.superview
            }
            if visible {
                return view
            }
        }
        return nil
    }

    func testSettingsScrollFramePacingZeroBodyChurnAndCleanLiveScroll() {
        var config = DotConfig()
        config.assistant.rewrite.enabled = true
        let store = ConfigStore(config: config)
        let providers = MenuBuilder.providerRows(config: config) { _ in false }

        func makeView(tab: Int) -> AnyView {
            AnyView(
                SettingsView(
                    store: store,
                    providers: providers,
                    tab: tab,
                    onChange: {},
                    onSetAPIKey: { _, _, _ in nil },
                    onChangeShortcut: {}
                )
                .environment(\.settingsHeadless, true)
                .environment(\.assistantKeyedProviders, [])
            )
        }

        let size = CGSize(width: 820, height: 600)
        let window = OffscreenWindow(size: size, styleMask: [.borderless])
        let host = NSHostingView(rootView: makeView(tab: 0))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        for tab in [0, 1, 2, 3, 5, 4] {
            host.rootView = makeView(tab: tab)
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()

            guard let scrollView = firstVisiblePageScrollView(in: host) else {
                XCTFail("tab \(tab) did not expose a visible DotPageScrollView")
                return
            }
            XCTAssertFalse(scrollView.mouseDownCanMoveWindow, "tab \(tab) scroll view allows window background drag")
            XCTAssertEqual(scrollView.horizontalScrollElasticity, .none, "tab \(tab) allows horizontal bounce")

            let pocketViews = findViews(of: NSView.self, in: scrollView).filter {
                String(reflecting: type(of: $0)).contains("ScrollPocket")
            }
            XCTAssertTrue(pocketViews.isEmpty, "tab \(tab) unexpectedly created NSScrollPocket")

            let documentFrameChanges = OSAllocatedUnfairLock<Int>(initialState: 0)
            let token: NSObjectProtocol? = scrollView.documentView.map { doc in
                doc.postsFrameChangedNotifications = true
                return NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification,
                    object: doc,
                    queue: .main
                ) { _ in
                    documentFrameChanges.withLock { $0 += 1 }
                }
            }
            defer {
                if let token { NotificationCenter.default.removeObserver(token) }
            }

            let docH = scrollView.documentView?.frame.height ?? 0
            let clipH = scrollView.contentView.bounds.height
            let maxY = max(0, docH - clipH)
            var stepTimesMS: [Double] = []
            stepTimesMS.reserveCapacity(60)

            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
            XCTAssertTrue(DotScrollInteraction.isScrolling, "tab \(tab) live scroll did not engage scroll interaction gate")

            for step in 0..<60 {
                let progress = step < 30 ? Double(step) / 29.0 : Double(59 - step) / 29.0
                let targetY = maxY * progress
                let started = CACurrentMediaTime()
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                host.layoutSubtreeIfNeeded()
                CATransaction.flush()
                stepTimesMS.append((CACurrentMediaTime() - started) * 1000)
            }

            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
            XCTAssertFalse(DotScrollInteraction.isLiveScrolling, "tab \(tab) live scroll remained stuck active")

            let p95 = Self.percentile95(stepTimesMS)
            let over33 = stepTimesMS.filter { $0 > 33.0 }.count
            print(String(format: "FLUIDITY-SCROLL tab=%d: maxY=%.1f step_p95=%.3fms over33=%d", tab, maxY, p95, over33))
            if FrameTiming.isEnforced {
                XCTAssertLessThan(p95, 8.0, "tab \(tab) scroll step p95 exceeded 8 ms: \(p95)")
                XCTAssertEqual(over33, 0, "tab \(tab) had \(over33) scroll steps over 33 ms")
            }
            XCTAssertEqual(documentFrameChanges.withLock { $0 }, 0, "tab \(tab) churned document frame during scroll")
        }

        // The Appearance swatch keeps animating through a live scroll (owner, 2026-11-25:
        // a demo that freezes while the page scrolls and resumes on release is a defect).
        let driver = VisualizerSwatchDriver()
        let swatchWindow = VisibleOffscreenWindow(size: CGSize(width: 120, height: 60), styleMask: [.borderless])
        let swatchView = LiveVisualizerNSView(frame: NSRect(x: 0, y: 0, width: 64, height: 22))
        swatchWindow.contentView = swatchView
        swatchWindow.orderFrontRegardless()
        let collector = DrawCollector()
        driver.frameSink.onLayerDraw = { now, durationMS in
            collector.record(now: now, durationMS: durationMS)
        }
        driver.configure(activeVisualizer: .filament, isRunning: true, headless: false)
        driver.attach(hostView: swatchView)
        swatchView.bind(sink: driver.frameSink) {
            driver.currentFrame(visualizer: .filament, material: .black)
        }
        defer {
            driver.stop()
            swatchWindow.close()
        }

        pumpRunLoop(seconds: 0.12)
        DotScrollInteraction.beginLiveScroll()
        collector.reset()
        // Both halves of the scroll have to draw, and no stretch of it may go
        // without a draw, so a swatch that draws and then freezes fails even
        // where frame budgets are scaled for a hosted runner.
        let observedFrom = CACurrentMediaTime()
        let clockAtStart = driver.time
        pumpRunLoop(seconds: FrameTiming.observationSeconds(0.15))
        let firstHalf = collector.snapshot().count
        let clockAtMiddle = driver.time
        pumpRunLoop(seconds: FrameTiming.observationSeconds(0.15))
        let observedTo = CACurrentMediaTime()
        XCTAssertGreaterThan(clockAtMiddle, clockAtStart, "the swatch clock stood still in the first half of an active scroll")
        XCTAssertGreaterThan(driver.time, clockAtMiddle, "the swatch clock stood still in the second half of an active scroll")
        let duringScroll = collector.snapshot()
        let secondHalf = duringScroll.count - firstHalf
        let longestGap = FrameTiming.longestGapMS(draws: duringScroll.map(\.timestamp), start: observedFrom, end: observedTo)
        XCTAssertLessThanOrEqual(longestGap, FrameTiming.maximumGapMS, "swatch went \(longestGap) ms without drawing during an active scroll")
        XCTAssertGreaterThanOrEqual(firstHalf + secondHalf, FrameTiming.minimumCount(7), "swatch froze during an active scroll")
        XCTAssertGreaterThan(firstHalf, 0, "swatch did not draw in the first half of an active scroll")
        XCTAssertGreaterThan(secondHalf, 0, "swatch froze in the second half of an active scroll")

        DotScrollInteraction.endLiveScroll()
        collector.reset()
        let resumedFrom = CACurrentMediaTime()
        pumpRunLoop(seconds: FrameTiming.observationSeconds(0.18))
        let resumedTo = CACurrentMediaTime()
        let afterScroll = collector.snapshot()
        XCTAssertGreaterThanOrEqual(afterScroll.count, FrameTiming.minimumCount(4), "swatch stopped after the scroll ended")
        let gapAfterScroll = FrameTiming.longestGapMS(draws: afterScroll.map(\.timestamp), start: resumedFrom, end: resumedTo)
        XCTAssertLessThanOrEqual(gapAfterScroll, FrameTiming.maximumGapMS, "swatch went \(gapAfterScroll) ms without drawing after the scroll ended")
    }

    /// The stall check counts the stretch after the last draw, so an
    /// animation that draws a few frames and freezes fails it.
    func testTheLongestGapCountsTheLeadAndTheTail() {
        XCTAssertEqual(FrameTiming.longestGapMS(draws: [0.01, 0.02, 0.03], start: 0, end: 0.35), 320, accuracy: 1e-6)
        XCTAssertEqual(FrameTiming.longestGapMS(draws: [0.25, 0.26], start: 0, end: 0.27), 250, accuracy: 1e-6)
        XCTAssertEqual(FrameTiming.longestGapMS(draws: [], start: 0, end: 0.3), 300, accuracy: 1e-6)
        let steady = (1...20).map { Double($0) / 60 }
        XCTAssertLessThan(FrameTiming.longestGapMS(draws: steady, start: 0, end: 0.35), 20)
        XCTAssertGreaterThanOrEqual(FrameTiming.minimumCount(12), 2)
        XCTAssertGreaterThanOrEqual(FrameTiming.minimumCount(1), 1)
    }

    func testScrollEdgesHardStopAcrossDynamicHeightChanges() throws {
        let hostHeight: CGFloat = 500
        var currentHeight: CGFloat = 1400

        struct DynamicTestView: View {
            let height: CGFloat
            var body: some View {
                Color.clear.frame(height: height)
            }
        }

        let scrollHost = DotPageScrollHostView(rootView: AnyView(DynamicTestView(height: currentHeight)))
        let window = OffscreenWindow(size: CGSize(width: 820, height: hostHeight), styleMask: [.borderless])
        scrollHost.frame = NSRect(origin: .zero, size: CGSize(width: 820, height: hostHeight))
        window.contentView = scrollHost
        window.orderFrontRegardless()
        scrollHost.layoutSubtreeIfNeeded()
        defer { window.close() }

        let pageScroll = scrollHost.scrollView
        XCTAssertEqual(pageScroll.verticalScrollElasticity, .none, "a tall page must stop at its edges, not rubber-band")
        XCTAssertEqual(pageScroll.horizontalScrollElasticity, .none)
        XCTAssertFalse(pageScroll.mouseDownCanMoveWindow)
        XCTAssertGreaterThan(scrollHost.bottomFadeView.debugOpacity, 0.9)

        let maxY = (pageScroll.documentView?.frame.height ?? 0) - pageScroll.contentView.bounds.height
        pageScroll.contentView.scroll(to: NSPoint(x: 0, y: maxY))
        pageScroll.reflectScrolledClipView(pageScroll.contentView)
        scrollHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(scrollHost.bottomFadeView.debugOpacity, 0, accuracy: 0.01, "bottom fade remained sticky at bottom limit")

        pageScroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
        pageScroll.reflectScrolledClipView(pageScroll.contentView)

        // Grow content taller: preserve current scroll origin and elasticity.
        currentHeight = 1700
        scrollHost.hostingView.rootView = AnyView(DynamicTestView(height: currentHeight))
        scrollHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(pageScroll.contentView.bounds.origin.y, 200, accuracy: 0.5)
        XCTAssertEqual(pageScroll.verticalScrollElasticity, .none)

        // Shrink content below viewport: clamp origin back to 0 and disable elasticity.
        currentHeight = 180
        scrollHost.hostingView.rootView = AnyView(DynamicTestView(height: currentHeight))
        scrollHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(pageScroll.contentView.bounds.origin.y, 0, accuracy: 0.5)
        XCTAssertEqual(pageScroll.verticalScrollElasticity, .none, "short page must disable vertical bounce")
        XCTAssertEqual(scrollHost.bottomFadeView.debugOpacity, 0, accuracy: 0.01)

        // Verify short non-overflowing HistoryView disables vertical bounce too.
        let historyWindow = OffscreenWindow(size: CGSize(width: 620, height: 560), styleMask: [.borderless])
        let historyHost = NSHostingView(
            rootView: HistoryView(
                history: ["Short first entry", "Short second entry"],
                onCopy: { _ in },
                onClear: {},
                onClose: {}
            )
            .environment(\.historyHeadless, true)
        )
        historyHost.frame = NSRect(origin: .zero, size: CGSize(width: 620, height: 560))
        historyWindow.contentView = historyHost
        historyWindow.orderFrontRegardless()
        historyHost.layoutSubtreeIfNeeded()
        pumpRunLoop(seconds: 0.05)
        defer { historyWindow.close() }

        let historyScroll = try XCTUnwrap(findViews(of: NSScrollView.self, in: historyHost).first)
        XCTAssertEqual(historyScroll.verticalScrollElasticity, NSScrollView.Elasticity.none)
    }

    func testBottomFadeUsesPaperColorForEachColorScheme() throws {
        func luminance(_ color: CGColor?) throws -> CGFloat {
            let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let converted = try XCTUnwrap(color?.converted(to: srgb, intent: .defaultIntent, options: nil))
            let c = try XCTUnwrap(converted.components)
            XCTAssertGreaterThanOrEqual(c.count, 3)
            return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
        }

        let fade = DotBottomFadeOverlayView(frame: NSRect(x: 0, y: 0, width: 400, height: DotBottomFadeOverlayView.fadeHeight))
        fade.setColorScheme(.light)
        let light = try luminance(fade.debugOpaqueColor)
        fade.setColorScheme(.dark)
        let dark = try luminance(fade.debugOpaqueColor)
        XCTAssertGreaterThan(light, 0.8, "light fade is not light paper: \(light)")
        XCTAssertLessThan(dark, 0.25, "dark fade is not dark paper: \(dark)")

        fade.setRemaining(11)
        XCTAssertEqual(fade.debugOpacity, 0.5, accuracy: 0.001)
        fade.setRemaining(0.5)
        XCTAssertEqual(fade.debugOpacity, 0)
        fade.setRemaining(0.6)
        XCTAssertGreaterThan(fade.debugOpacity, 0, "fade did not reappear after reaching zero")
        fade.setRemaining(0.02)
        XCTAssertEqual(fade.debugOpacity, 0, "fade kept a residue at the bottom limit")
        fade.setRemaining(0.4)
        XCTAssertEqual(fade.debugOpacity, 0, "sub-threshold overflow showed a fade")
    }

    func testReleasingPageScrollViewMidScrollBalancesScrollInteraction() {
        weak var released: DotPageScrollView?
        autoreleasepool {
            let scroll = DotPageScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            released = scroll
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            XCTAssertTrue(DotScrollInteraction.isLiveScrolling, "live scroll did not engage")
        }
        XCTAssertNil(released, "scroll view leaked")
        pumpRunLoop(seconds: FrameTiming.observationSeconds(0.2))
        XCTAssertFalse(DotScrollInteraction.isLiveScrolling, "released scroll view left a live scroll open")
        XCTAssertFalse(DotScrollInteraction.isScrolling, "scroll gate did not settle after release")
    }

    /// How many rows one History scroll reference iteration lays out: one
    /// screen of the list, the rows a scroll step exposes at the 620 by 560
    /// window the scroll test uses.
    private static let historyRowReferenceRows = 9

    /// How many screens the reference prepares for one call: the warm-ups and
    /// the measured iterations together, each iteration taking its own screen
    /// from the test's distinct entries.
    ///
    /// Two calls do repeat strings: the discarded `iterations: 0` warm-up lays
    /// out screens 0 to 2, and the post-scroll call repeats every screen the
    /// pre-scroll one laid out. A string the text system has laid out before
    /// can only lay out faster, which shrinks the reference and so raises the
    /// ratio: the repetition errs on the strict side of the gate.
    private static let historyRowReferenceScreens = 18

    /// The History scroll reference: one screen of row-shaped views, laid out
    /// and committed by SwiftUI, timed in the same thread CPU clock and on the
    /// same main thread as a scroll step.
    ///
    /// A hosted runner's scroll p95 is read against this reference instead of
    /// in milliseconds, so a slower runner or a busier machine, which slows both
    /// by the same factor, is not read as a regression in Dot
    /// (Tests/DotTests/FrameTiming.swift,
    /// ``FrameTiming/historyScrollReferenceRatioCeiling``). The reference holds
    /// what a scroll step spends its time on when rows come into view, the
    /// SwiftUI layout of a row's text and shapes and the Core Animation commit,
    /// in ``HistoryReferenceRow``, which has no HistoryView code, so a
    /// regression in the real row moves only the scroll side of the ratio.
    ///
    /// The Core Text layout of the same rows into a bitmap was measured as a
    /// reference first and rejected: it leaves out the view graph and the Core
    /// Animation commit that a scroll step pays, and its ratio to the scroll
    /// followed the machine less closely than this one (correlation with the
    /// scroll p95 0.89 against 0.92, ratio CV 20.9% against 16.9% over the same
    /// 32 runs).
    ///
    /// - Returns: the thread-CPU milliseconds of each of ``iterations`` measured
    ///   iterations; the first ``warmup`` are discarded so the hosting view, the
    ///   glyph cache and the Core Animation state are warm.
    private static func historyRowReferenceMS(
        entries: [String],
        iterations: Int = 15,
        warmup: Int = 3
    ) -> [Double] {
        let rows = historyRowReferenceRows
        let pool = Array(entries.prefix(rows * historyRowReferenceScreens))
        guard pool.count >= rows * (warmup + iterations) else { return [] }
        let hosting = NSHostingView(rootView: HistoryReferenceList(texts: Array(pool[0..<rows])))
        hosting.frame = NSRect(x: 0, y: 0, width: 620, height: 560)
        let window = OffscreenWindow(size: CGSize(width: 620, height: 560), styleMask: [.borderless])
        window.contentView = hosting
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for iteration in 0..<(warmup + iterations) {
            let start = iteration * rows
            let texts = Array(pool[start..<(start + rows)])
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            hosting.rootView = HistoryReferenceList(texts: texts)
            hosting.layoutSubtreeIfNeeded()
            CATransaction.flush()
            let spent = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000
            if iteration >= warmup { samples.append(spent) }
        }
        window.contentView = nil
        window.orderOut(nil)
        return samples
    }

    func testHistoryViewLargeListScrollFluidityAndIsolatedHover() throws {
        let entries = (0..<250).map { "Transcript line \($0): Testing smooth scrolling performance without frame drops." }
        let size = CGSize(width: 620, height: 560)
        let window = OffscreenWindow(size: size, styleMask: [.borderless])
        let host = NSHostingView(
            rootView: HistoryView(
                history: entries,
                onCopy: { _ in },
                onClear: {},
                onClose: {}
            )
            .environment(\.historyHeadless, true)
        )
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        pumpRunLoop(seconds: 0.05)
        defer { window.close() }

        let table = try XCTUnwrap(findViews(of: HistoryTranscriptTableView.self, in: host).first)
        let scrollView = try XCTUnwrap(table.enclosingScrollView)
        XCTAssertEqual(scrollView.verticalScrollElasticity, .none, "History must stop at its edges, not rubber-band")
        XCTAssertEqual(scrollView.horizontalScrollElasticity, .none)

        let docH = scrollView.documentView?.frame.height ?? 0
        let clipH = scrollView.contentView.bounds.height
        let maxY = max(0, docH - clipH)
        var stepTimesMS: [Double] = []
        var wallTimesMS: [Double] = []
        stepTimesMS.reserveCapacity(60)
        wallTimesMS.reserveCapacity(60)

        // A reference workload timed in the scroll's own clock and on the same
        // thread, immediately before (and after) it: a slower runner moves both
        // together. One discarded call first: the first HistoryReferenceList in
        // the process pays SwiftUI's one-time setup of its view types, which
        // would otherwise land in the pre-scroll measurement only.
        _ = Self.historyRowReferenceMS(entries: entries, iterations: 0)
        let referenceBefore = Self.historyRowReferenceMS(entries: entries)

        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        XCTAssertTrue(DotScrollInteraction.isScrolling)

        XCTAssertGreaterThan(maxY, 1000, "the History list must overflow to be a scroll benchmark")
        var maxTravel: CGFloat = 0
        for step in 0..<60 {
            let progress = step < 30 ? Double(step) / 29.0 : Double(59 - step) / 29.0
            let targetY = maxY * progress
            let started = CACurrentMediaTime()
            let startedCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()
            // Thread CPU time, so preemption by other processes on a loaded
            // machine does not count as work done by the scroll step.
            stepTimesMS.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startedCPU) / 1_000_000)
            wallTimesMS.append((CACurrentMediaTime() - started) * 1000)
            let origin = scrollView.contentView.bounds.origin.y
            XCTAssertEqual(origin, targetY, accuracy: 1, "step \(step) did not scroll")
            maxTravel = max(maxTravel, origin)
        }

        let referenceAfter = Self.historyRowReferenceMS(entries: entries)

        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        XCTAssertFalse(DotScrollInteraction.isLiveScrolling)
        XCTAssertEqual(maxTravel, maxY, accuracy: 1)

        let p95 = Self.percentile95(stepTimesMS)
        let over33 = stepTimesMS.filter { $0 > 33.0 }.count
        let referenceMedian = Self.median(referenceBefore + referenceAfter)
        let ratio = referenceMedian > 0 ? p95 / referenceMedian : .infinity
        print(String(
            format: "FLUIDITY-HISTORY-SCROLL: docH=%.1f step_cpu_p95=%.3fms over33=%d wall_p95=%.3fms ref_median_ms=%.3f ratio=%.3f ref_before_ms=%.3f ref_after_ms=%.3f",
            docH, p95, over33, Self.percentile95(wallTimesMS),
            referenceMedian, ratio, Self.median(referenceBefore), Self.median(referenceAfter)
        ))
        // Thread CPU time, so it holds a ceiling even where wall-clock budgets
        // are only reported; hosted runners measured 32 ms against 15 ms here.
        // On a hosted runner the scroll is read against the reference row
        // layout timed beside it rather than in milliseconds, because a slower
        // runner moves both together: the same tree measured a p95 of 26 ms on
        // one runner and 96 ms on another.
        if FrameTiming.isEnforced {
            XCTAssertLessThan(p95, 15.0, "History scroll p95 exceeded 15 ms: \(p95)")
            XCTAssertEqual(over33, 0, "History scroll had \(over33) steps over 33 ms")
        } else {
            XCTAssertLessThan(
                ratio,
                FrameTiming.historyScrollReferenceRatioCeiling,
                "History scroll p95 was \(p95) ms, \(ratio) times the \(referenceMedian) ms reference row layout, over the \(FrameTiming.historyScrollReferenceRatioCeiling) ceiling"
            )
        }
    }

    func testDotPaperCachesRasterLayerAcrossScrollFrames() {
        DotPaperNSView.debugResetRenderCount()

        struct PaperTestView: View {
            let scheme: ColorScheme
            var body: some View {
                DotPaper().environment(\.colorScheme, scheme)
            }
        }

        let size = CGSize(width: 820, height: 600)
        let window = OffscreenWindow(size: size, styleMask: [.borderless])
        let host = NSHostingView(rootView: PaperTestView(scheme: .light))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        defer { window.close() }

        XCTAssertEqual(DotPaperNSView.debugRenderCount, 1, "DotPaper should render once for initial layout")

        let hit = window.contentView?.hitTest(NSPoint(x: 410, y: 560))
        XCTAssertFalse(hit is DotPaperNSView, "paper backing must not swallow clicks")
        XCTAssertNotNil(hit)
        XCTAssertTrue(hit?.mouseDownCanMoveWindow ?? false, "a click on bare paper must still drag the window")

        for _ in 0..<60 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        XCTAssertEqual(DotPaperNSView.debugRenderCount, 1, "DotPaper re-rendered unexpectedly across idle/scroll cycles")

        host.rootView = PaperTestView(scheme: .dark)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertEqual(DotPaperNSView.debugRenderCount, 2, "DotPaper did not re-render on appearance change")

        let resized = CGSize(width: 820, height: 640)
        host.frame = NSRect(origin: .zero, size: resized)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertEqual(DotPaperNSView.debugRenderCount, 3, "DotPaper did not re-render on size change")
    }

    func testAllFiveVisualizersBroadDynamicRangeAndFilamentThermalPhysics() throws {
        var stretchHeights: [CGFloat] = []
        var filamentHeats: [Double] = []
        var dustOpenings: [Double] = []
        var matrixDisplays: [Double] = []
        var haloRadii: [CGFloat] = []
        var haloKicks: [Double] = []

        for decibels in [-40.0, -30.0, -20.0, -10.0, 0.0] {
            let meter = VoiceMeter()
            meter.setCalibration(nil)
            var history: [Double] = []
            var spectrum: [AudioSpectrumFrame] = []
            for step in 0...Int(3.5 * Waveform.sampleRate) {
                meter.push(decibels: decibels, now: Double(step) / Waveform.sampleRate)
                meter.copyOrderedHistory(into: &history)
                let shape = meter.shape
                spectrum.append(AudioSpectrumFrame(bands: (shape, shape, shape, shape, shape)))
            }
            let level = try XCTUnwrap(history.last)
            let stretch = HUDWaveform.Stretch.height(WaveDynamicsRow.bars(
                history: history,
                phase: 0,
                time: 4.0,
                reveal: 1,
                canvas: 520,
                reduceMotion: true,
                sampleTick: nil
            ).first?.value ?? level)
            stretchHeights.append(stretch)

            let heat = HUDWaveform.Filament.heatProfile(
                history: history,
                spectrum: spectrum,
                reveal: 1,
                reduceMotion: false
            ).max() ?? 0
            filamentHeats.append(heat)

            var speechTops: [Double] = []
            meter.copyOrderedSpeechTops(into: &speechTops)
            var dustRecord = HUDWaveform.Stardust.Record()
            HUDWaveform.Stardust.update(
                history: history,
                speechTops: speechTops,
                speechTop: meter.speechTop,
                spectrum: spectrum,
                written: nil,
                spanDB: meter.windowSpanDB,
                into: &dustRecord
            )
            dustOpenings.append(dustRecord.open.last ?? 0)
            matrixDisplays.append(pow(level, HUDWaveform.MatrixLattice.displayExponent))
            haloRadii.append(HUDWaveform.Halo.radius(ring: 0, width: 102, energy: level))
            haloKicks.append(HUDWaveform.Halo.kickEnergy(ring: 0, offset: 0, history: history))
        }

        print("FIL-UNCAL " + zip([-40, -30, -20, -10, 0], filamentHeats)
            .map { String(format: "%d dBFS %.4f", $0, $1) }.joined(separator: ", "))
        for idx in 1..<5 {
            XCTAssertGreaterThan(stretchHeights[idx], stretchHeights[idx - 1])
            // The wire saturates at the speaker's loud speech, so only levels
            // below that point must keep heating.
            XCTAssertGreaterThanOrEqual(filamentHeats[idx], filamentHeats[idx - 1])
            if filamentHeats[idx - 1] < 0.99 {
                XCTAssertGreaterThan(filamentHeats[idx], filamentHeats[idx - 1])
            }
            XCTAssertGreaterThanOrEqual(dustOpenings[idx], dustOpenings[idx - 1])
            if dustOpenings[idx - 1] < 0.99 {
                XCTAssertGreaterThan(dustOpenings[idx], dustOpenings[idx - 1])
            }
            XCTAssertGreaterThan(matrixDisplays[idx], matrixDisplays[idx - 1])
            XCTAssertGreaterThan(haloRadii[idx], haloRadii[idx - 1])
            XCTAssertGreaterThan(haloKicks[idx], haloKicks[idx - 1])
        }

        // The height rule is `1 + 23 s`, drawn straight from the meter's level:
        // -30 dBFS reads 12.70 pt, well clear of the 24 pt top, and full scale
        // stays above 20 pt.
        XCTAssertLessThan(stretchHeights[1], 16.0)
        XCTAssertGreaterThan(stretchHeights[4], 20.0)
        XCTAssertLessThan(filamentHeats[0], HUDWaveform.Filament.coreOnset)
        XCTAssertGreaterThanOrEqual(filamentHeats[1], 0.55, "ordinary speech (-30 dBFS) is still a dull red")
        XCTAssertGreaterThanOrEqual(filamentHeats[2], HUDWaveform.Filament.coreOnset)
        XCTAssertGreaterThanOrEqual(filamentHeats[4], 0.97)
        // The stardust opens in decibels against the speaker's loud speech
        // (-26 dBFS uncalibrated): a whisper (-40) stays mostly closed,
        // ordinary speech (-30) opens part way, and only speech well above
        // loud speech fills the slot.
        print("STARDUST-UNCAL " + zip([-40, -30, -20, -10, 0], dustOpenings)
            .map { String(format: "%d dBFS %.4f", $0, $1) }.joined(separator: ", "))
        XCTAssertLessThanOrEqual(dustOpenings[0], 0.35)
        XCTAssertTrue((0.40...0.80).contains(dustOpenings[1]), "ordinary speech opened the dust to \(dustOpenings[1])")
        XCTAssertGreaterThanOrEqual(dustOpenings[4], 0.99)
        XCTAssertLessThan(matrixDisplays[1], 0.35)
        XCTAssertLessThanOrEqual(matrixDisplays[2], 0.55)
        XCTAssertGreaterThan(matrixDisplays[4], 0.85)
        XCTAssertLessThan(haloKicks[2], 0.80)
        XCTAssertGreaterThanOrEqual(haloKicks[4], 0.97)

        // Filament blackbody: quiet speech is a red glow without a core; loud
        // speech on an unheard microphone (-20 dBFS) and full scale light it.
        let redGlow = HUDWaveform.Filament.components(heat: filamentHeats[0], material: .black)
        XCTAssertGreaterThan(redGlow.red, 0.50, "quiet speech lacked red luminance: \(redGlow)")
        XCTAssertGreaterThan(redGlow.red, redGlow.green * 2.0, "quiet speech is already orange: \(redGlow)")

        let shape = HUDWaveform.Filament.geometry(for: CGSize(width: 102, height: 26))
        func coreIsLit(_ heat: Double) -> Bool {
            let profile = [Double](repeating: heat, count: HUDWaveform.Filament.heatSamples)
            return !HUDWaveform.Filament.corePieces(HUDWaveform.Filament.coil(
                in: shape, heat: profile, time: 1.0, reduceMotion: true
            )).isEmpty
        }
        XCTAssertFalse(coreIsLit(filamentHeats[0]), "white-hot core lit by quiet speech at -40 dBFS")
        XCTAssertTrue(coreIsLit(filamentHeats[2]), "white-hot core missing for loud speech at -20 dBFS")
        XCTAssertTrue(coreIsLit(filamentHeats[4]), "white-hot core missing at 0 dBFS")
    }
}
