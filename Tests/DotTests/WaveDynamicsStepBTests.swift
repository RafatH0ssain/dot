import CoreGraphics
import DotCore
import Foundation
import XCTest
@testable import Dot

/// Step B measurements on the spoken take: the drawn row must hold every mark
/// at one height after its grow-in, never overlap, and report how the right
/// edge moved per frame against the shipped Current row.
@MainActor
final class WaveDynamicsStepBTests: XCTestCase {
    struct ProbeBar: Equatable {
        let window: Int
        let centre: CGFloat
        let width: CGFloat
        let height: Double
    }

    struct MarkTrace {
        var firstFrame = -1
        var lastFrame = -1
        var heights: [Double] = []
    }

    struct Analysis {
        let label: String
        let marks: Int
        let heightMin: Double
        let heightMax: Double
        let marksChangedAfterFirst: Int
        let maxChangeAfterFirst: Double
        let p95ChangeAfterFirst: Double
        let maxPerMarkChange: Double
        let p95PerMarkChange: Double
        let maxFramesUntilFinal: Double
        let p95FramesUntilFinal: Double
        let medianFramesUntilFinal: Double
        let settledMarks: Int
        let maxFramesUntilFinalSettled: Double
        let p95FramesUntilFinalSettled: Double
        let openingMarks: Int
        let openingMaxFramesUntilFinal: Double
        let within100msSettled: Int
        let within100msOpening: Int
        let firstDiffers: Int
        let maxFirstDiff: Double
        let maxRight6Change: Double
        let p95Right6Change: Double
        let maxRight6ChangeAfterHoldSettled: Double
        let maxRight6ChangeAfterHoldOpening: Double
        let marksChangingAfterHoldSettled: Int
        let marksChangingAfterHoldOpening: Int
        let maxChangeAfterHoldSettled: Double
        let maxChangeAfterHoldOpening: Double
        let monotoneViolations: Int
        let overshootViolations: Int
        let decreasingBarDeltas: Int
        let framesWithMixedSigns: Int
        let maxBarsInMotion: Int
        let maxBarsInMotionSettled: Int
        let framesWithMultipleStarts: Int
        let maxStartsOnAFrame: Int
        let maxCrossFrameChange: Double
        let minGap: Double
        let framesGapBelowPitch: Int
        let framesOverlap: Int
        let maxOverlapBars: Int
        let latencyMedian: Double
        let latencyP95: Double
        let latencyMax: Double
        let latencyMin: Double
        let latencyToFinalMedian: Double
        let latencyToFinalP95: Double
        let latencyToFinalMax: Double
        let settledFrame: Int
    }

    /// A grow-in is over once the frame clock passes `growSeconds`; at 60 Hz
    /// that is six frames after the mark first appears.
    static var holdFrames: Int {
        Int((WaveDynamicsRow.growSeconds * 60).rounded(.up))
    }

    static func p95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let position = Double(sorted.count - 1) * 0.95
        let lower = Int(position.rounded(.down))
        let upper = min(sorted.count - 1, lower + 1)
        let t = position - Double(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * t
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    static func currentBars(_ frame: VisualizerFrame) -> [ProbeBar] {
        WaveCurrentRow.bars(
            history: frame.history,
            phase: frame.phase,
            time: frame.effectiveTime,
            reveal: frame.shownReveal,
            canvas: WaveDynamicsProbe.canvas,
            reduceMotion: frame.reduceMotion,
            sampleTick: frame.spectrumHistory.last?.sample
        ).map { bar in
            ProbeBar(window: bar.window, centre: bar.centre, width: bar.width, height: Double(bar.height))
        }
    }

    static func newBars(_ frame: VisualizerFrame) -> [ProbeBar] {
        WaveDynamicsProbe.row(of: frame).map { bar in
            ProbeBar(window: bar.window, centre: bar.centre, width: bar.width, height: Double(bar.height))
        }
    }

    static func analyze(barsPerFrame: [[ProbeBar]], reveals: [Double], label: String) -> Analysis {
        var marks: [Int: MarkTrace] = [:]
        for (frameIndex, bars) in barsPerFrame.enumerated() {
            for bar in bars {
                var trace = marks[bar.window] ?? MarkTrace()
                if trace.firstFrame < 0 { trace.firstFrame = frameIndex }
                trace.lastFrame = frameIndex
                trace.heights.append(bar.height)
                marks[bar.window] = trace
            }
        }
        let settledFrame = reveals.firstIndex { $0 >= 1 - 1e-12 } ?? reveals.count
        func isSettled(_ frameIndex: Int) -> Bool { frameIndex > settledFrame }
        var heightByFrame: [Int: [Int: Double]] = [:]
        for (frameIndex, bars) in barsPerFrame.enumerated() {
            var map: [Int: Double] = [:]
            for bar in bars { map[bar.window] = bar.height }
            heightByFrame[frameIndex] = map
        }

        var changedMarks = 0
        var allChangesAfterFirst: [Double] = []
        var perMarkMaxChangeAfterFirst: [Double] = []
        var allFramesUntilFinal: [Double] = []
        var settledFramesUntilFinal: [Double] = []
        var openingFramesUntilFinal: [Double] = []
        var openingMarks = 0
        var settledMarks = 0
        var within100msSettled = 0
        var within100msOpening = 0
        var firstHeightDiffers: [Double] = []
        var latencies: [Double] = []
        var latenciesToFinal: [Double] = []
        var marksChangingAfterHoldSettled = 0
        var marksChangingAfterHoldOpening = 0
        var maxChangeAfterHoldSettled = 0.0
        var maxChangeAfterHoldOpening = 0.0
        var monotoneViolations = 0
        var overshootViolations = 0
        var startsByFrame: [Int: Int] = [:]

        let real = marks.filter { $0.key >= 0 }.sorted { $0.key < $1.key }
        for (window, trace) in real {
            guard trace.firstFrame >= 0, trace.heights.count == trace.lastFrame - trace.firstFrame + 1 else {
                print("WAVE-STEPB \(label) window \(window) irregular \(trace.heights.count) frames \(trace.firstFrame)...\(trace.lastFrame)")
                continue
            }
            startsByFrame[trace.firstFrame, default: 0] += 1
            let first = trace.heights[0]
            let final = trace.heights.last ?? first
            var changed = false
            var markMax = 0.0
            var settledAfterHold = false
            var openingAfterHold = false
            for index in 1..<trace.heights.count {
                let delta = abs(trace.heights[index] - trace.heights[index - 1])
                if delta > 1e-12 {
                    changed = true
                    allChangesAfterFirst.append(delta)
                    markMax = max(markMax, delta)
                    let frameIndex = trace.firstFrame + index
                    if frameIndex > trace.firstFrame + holdFrames {
                        if isSettled(frameIndex) {
                            settledAfterHold = true
                            maxChangeAfterHoldSettled = max(maxChangeAfterHoldSettled, delta)
                        } else {
                            openingAfterHold = true
                            maxChangeAfterHoldOpening = max(maxChangeAfterHoldOpening, delta)
                        }
                    }
                }
                if trace.heights[index] < trace.heights[index - 1] - 1e-12 {
                    monotoneViolations += 1
                }
                if trace.heights[index] > final + 1e-12 {
                    overshootViolations += 1
                }
            }
            if changed { changedMarks += 1 }
            if settledAfterHold { marksChangingAfterHoldSettled += 1 }
            if openingAfterHold { marksChangingAfterHoldOpening += 1 }
            perMarkMaxChangeAfterFirst.append(markMax)
            var lastNonFinal = trace.firstFrame - 1
            for index in 0..<trace.heights.count where abs(trace.heights[index] - final) > 1e-12 {
                lastNonFinal = trace.firstFrame + index
            }
            let framesUntilFinal = Double(lastNonFinal + 1 - trace.firstFrame)
            allFramesUntilFinal.append(framesUntilFinal)
            let at100ms = trace.heights[min(holdFrames, trace.heights.count - 1)]
            let within100 = abs(at100ms - final) <= 0.01
            if trace.firstFrame >= settledFrame {
                settledMarks += 1
                settledFramesUntilFinal.append(framesUntilFinal)
                if within100 { within100msSettled += 1 }
            } else {
                openingMarks += 1
                openingFramesUntilFinal.append(framesUntilFinal)
                if within100 { within100msOpening += 1 }
            }
            if abs(first - final) > 1e-12 { firstHeightDiffers.append(abs(first - final)) }
            let audioEnd = Double(window + 1) * 0.05
            let shown = Double(trace.firstFrame + 1) / 60.0
            latencies.append(shown - audioEnd)
            let finalFrame = min(trace.lastFrame, lastNonFinal + 1)
            let finalShown = Double(finalFrame + 1) / 60.0
            latenciesToFinal.append(finalShown - audioEnd)
        }

        var maxRight6Change = 0.0
        var right6Changes: [Double] = []
        var maxRight6ChangeAfterHoldSettled = 0.0
        var maxRight6ChangeAfterHoldOpening = 0.0
        var crossFrameChanges: [Double] = []
        var decreasingBarDeltas = 0
        var framesWithMixedSigns = 0
        var maxBarsInMotion = 0
        var maxBarsInMotionSettled = 0
        for (frameIndex, bars) in barsPerFrame.enumerated() where frameIndex > 0 {
            let previous = heightByFrame[frameIndex - 1] ?? [:]
            let rightmost = bars.sorted { $0.centre > $1.centre }.prefix(6)
            for bar in rightmost {
                guard let old = previous[bar.window] else { continue }
                let delta = abs(bar.height - old)
                right6Changes.append(delta)
                maxRight6Change = max(maxRight6Change, delta)
                if let trace = marks[bar.window], frameIndex > trace.firstFrame + holdFrames {
                    if isSettled(frameIndex) {
                        maxRight6ChangeAfterHoldSettled = max(maxRight6ChangeAfterHoldSettled, delta)
                    } else {
                        maxRight6ChangeAfterHoldOpening = max(maxRight6ChangeAfterHoldOpening, delta)
                    }
                }
            }
            var rose = false
            var fell = false
            var inMotion = 0
            for bar in bars {
                guard let old = previous[bar.window] else { continue }
                let signed = bar.height - old
                let delta = abs(signed)
                if delta > 1e-9 {
                    inMotion += 1
                    crossFrameChanges.append(delta)
                }
                if signed < -1e-9 {
                    fell = true
                    decreasingBarDeltas += 1
                } else if signed > 1e-9 {
                    rose = true
                }
            }
            if rose && fell { framesWithMixedSigns += 1 }
            maxBarsInMotion = max(maxBarsInMotion, inMotion)
            if isSettled(frameIndex) { maxBarsInMotionSettled = max(maxBarsInMotionSettled, inMotion) }
        }
        _ = framesWithMixedSigns

        var minGap = Double.greatestFiniteMagnitude
        var framesWithGapBelowPitch = 0
        var framesWithOverlap = 0
        var maxOverlapBars = 0
        let pitch = Double(HUDWaveform.Stretch.pitch)
        for bars in barsPerFrame {
            let ordered = bars.sorted { $0.centre < $1.centre }
            guard ordered.count > 1 else { continue }
            var frameMinGap = Double.greatestFiniteMagnitude
            var overlapping = 0
            var gapViolations = 0
            for index in 1..<ordered.count {
                let left = ordered[index - 1]
                let right = ordered[index]
                let gap = Double(right.centre - left.centre)
                frameMinGap = min(frameMinGap, gap)
                if gap < pitch - 1e-6 { gapViolations += 1 }
                if Double(right.centre - right.width / 2) < Double(left.centre + left.width / 2) + 1e-9 {
                    overlapping += 1
                }
            }
            minGap = min(minGap, frameMinGap)
            if gapViolations > 0 { framesWithGapBelowPitch += 1 }
            if overlapping > 0 {
                framesWithOverlap += 1
                maxOverlapBars = max(maxOverlapBars, overlapping)
            }
        }

        let heights = real.map { $0.value.heights.last ?? 0 }
        let result = Analysis(
            label: label,
            marks: real.count,
            heightMin: heights.min() ?? 0,
            heightMax: heights.max() ?? 0,
            marksChangedAfterFirst: changedMarks,
            maxChangeAfterFirst: allChangesAfterFirst.max() ?? 0,
            p95ChangeAfterFirst: p95(allChangesAfterFirst),
            maxPerMarkChange: perMarkMaxChangeAfterFirst.max() ?? 0,
            p95PerMarkChange: p95(perMarkMaxChangeAfterFirst),
            maxFramesUntilFinal: allFramesUntilFinal.max() ?? 0,
            p95FramesUntilFinal: p95(allFramesUntilFinal),
            medianFramesUntilFinal: median(allFramesUntilFinal),
            settledMarks: settledMarks,
            maxFramesUntilFinalSettled: settledFramesUntilFinal.max() ?? 0,
            p95FramesUntilFinalSettled: p95(settledFramesUntilFinal),
            openingMarks: openingMarks,
            openingMaxFramesUntilFinal: openingFramesUntilFinal.max() ?? 0,
            within100msSettled: within100msSettled,
            within100msOpening: within100msOpening,
            firstDiffers: firstHeightDiffers.count,
            maxFirstDiff: firstHeightDiffers.max() ?? 0,
            maxRight6Change: maxRight6Change,
            p95Right6Change: p95(right6Changes),
            maxRight6ChangeAfterHoldSettled: maxRight6ChangeAfterHoldSettled,
            maxRight6ChangeAfterHoldOpening: maxRight6ChangeAfterHoldOpening,
            marksChangingAfterHoldSettled: marksChangingAfterHoldSettled,
            marksChangingAfterHoldOpening: marksChangingAfterHoldOpening,
            maxChangeAfterHoldSettled: maxChangeAfterHoldSettled,
            maxChangeAfterHoldOpening: maxChangeAfterHoldOpening,
            monotoneViolations: monotoneViolations,
            overshootViolations: overshootViolations,
            decreasingBarDeltas: decreasingBarDeltas,
            framesWithMixedSigns: framesWithMixedSigns,
            maxBarsInMotion: maxBarsInMotion,
            maxBarsInMotionSettled: maxBarsInMotionSettled,
            framesWithMultipleStarts: startsByFrame.values.filter { $0 >= 2 }.count,
            maxStartsOnAFrame: startsByFrame.values.max() ?? 0,
            maxCrossFrameChange: crossFrameChanges.max() ?? 0,
            minGap: minGap == .greatestFiniteMagnitude ? 0 : minGap,
            framesGapBelowPitch: framesWithGapBelowPitch,
            framesOverlap: framesWithOverlap,
            maxOverlapBars: maxOverlapBars,
            latencyMedian: median(latencies),
            latencyP95: p95(latencies),
            latencyMax: latencies.max() ?? 0,
            latencyMin: latencies.min() ?? 0,
            latencyToFinalMedian: median(latenciesToFinal),
            latencyToFinalP95: p95(latenciesToFinal),
            latencyToFinalMax: latenciesToFinal.max() ?? 0,
            settledFrame: settledFrame
        )
        print(String(
            format: "WAVE-STEPB %@ marks %d heightMin %.3f heightMax %.3f changedAfterFirst %d maxChangeAfterFirst %.6f p95ChangeAfterFirst %.6f maxPerMarkChange %.6f p95PerMarkChange %.6f maxFramesUntilFinal %.0f p95FramesUntilFinal %.2f medianFramesUntilFinal %.1f settledFrame %d settledMarks %d maxFramesUntilFinalSettled %.0f p95FramesUntilFinalSettled %.2f openingMarks %d openingMaxFramesUntilFinal %.0f within100msSettled %d within100msOpening %d firstDiffers %d maxFirstDiff %.6f maxRight6Change %.6f p95Right6Change %.6f maxRight6AfterHoldSettled %.6f maxRight6AfterHoldOpening %.6f marksAfterHoldSettled %d marksAfterHoldOpening %d maxChangeAfterHoldSettled %.6f maxChangeAfterHoldOpening %.6f monotone %d overshoot %d decreases %d mixedSignFrames %d maxBarsInMotion %d maxBarsInMotionSettled %d framesWithMultipleStarts %d maxStartsOnAFrame %d maxCrossFrameChange %.6f minGap %.4f pitch %.4f framesGapBelowPitch %d framesOverlap %d maxOverlapBars %d latencyMedianMs %.3f latencyP95Ms %.3f latencyMaxMs %.3f latencyMinMs %.3f latencyToFinalMedianMs %.3f latencyToFinalP95Ms %.3f latencyToFinalMaxMs %.3f",
            result.label, result.marks, result.heightMin, result.heightMax,
            result.marksChangedAfterFirst, result.maxChangeAfterFirst, result.p95ChangeAfterFirst,
            result.maxPerMarkChange, result.p95PerMarkChange,
            result.maxFramesUntilFinal, result.p95FramesUntilFinal, result.medianFramesUntilFinal,
            result.settledFrame, result.settledMarks, result.maxFramesUntilFinalSettled, result.p95FramesUntilFinalSettled,
            result.openingMarks, result.openingMaxFramesUntilFinal,
            result.within100msSettled, result.within100msOpening,
            result.firstDiffers, result.maxFirstDiff,
            result.maxRight6Change, result.p95Right6Change,
            result.maxRight6ChangeAfterHoldSettled, result.maxRight6ChangeAfterHoldOpening,
            result.marksChangingAfterHoldSettled, result.marksChangingAfterHoldOpening,
            result.maxChangeAfterHoldSettled, result.maxChangeAfterHoldOpening,
            result.monotoneViolations, result.overshootViolations,
            result.decreasingBarDeltas, result.framesWithMixedSigns,
            result.maxBarsInMotion, result.maxBarsInMotionSettled,
            result.framesWithMultipleStarts, result.maxStartsOnAFrame,
            result.maxCrossFrameChange, result.minGap, pitch,
            result.framesGapBelowPitch, result.framesOverlap, result.maxOverlapBars,
            result.latencyMedian * 1000, result.latencyP95 * 1000,
            result.latencyMax * 1000, result.latencyMin * 1000,
            result.latencyToFinalMedian * 1000, result.latencyToFinalP95 * 1000,
            result.latencyToFinalMax * 1000
        ))
        return result
    }

    struct Case {
        let name: String
        let audio: [Float]
        let sampleRate: Double
        let blockFrames: Int
        let calibration: MicrophoneCalibration?
    }

    func runStepB(_ entry: Case) throws -> (current: Analysis, next: Analysis) {
        let simulation = WaveTakeSimulation(
            audio: entry.audio,
            sampleRate: entry.sampleRate,
            blockFrames: entry.blockFrames,
            calibration: entry.calibration
        )
        var currentRows: [[ProbeBar]] = []
        var nextRows: [[ProbeBar]] = []
        var reveals: [Double] = []
        currentRows.reserveCapacity(simulation.frames)
        nextRows.reserveCapacity(simulation.frames)
        reveals.reserveCapacity(simulation.frames)
        let outcome = try simulation.run { _, frame in
            currentRows.append(Self.currentBars(frame))
            nextRows.append(Self.newBars(frame))
            reveals.append(frame.shownReveal)
        }
        print("WAVE-STEPB-CASE \(entry.name) frames \(outcome.frames) bins \(outcome.completedBins) mapBottom \(outcome.mapBottomDBFS ?? .nan) mapSpan \(outcome.mapSpanDB ?? .nan)")
        let current = Self.analyze(barsPerFrame: currentRows, reveals: reveals, label: "\(entry.name)-current")
        let next = Self.analyze(barsPerFrame: nextRows, reveals: reveals, label: "\(entry.name)-new")
        return (current, next)
    }

    func testTheRightEdgeGrowsInOnceAndNeverChangesAgain() throws {
        // The owner's speech fixture lives outside the repository. On a
        // machine without it, a deterministic synthesized take of the same
        // length runs the same invariants.
        let decoded: WaveDynamicsFixture.Decoded
        if FileManager.default.fileExists(atPath: WaveDynamicsFixture.speechPath) {
            decoded = try WaveDynamicsFixture.decodeSpeech()
            print("WAVE-STEPB-AUDIO speech \(decoded.sampleRate) Hz \(decoded.samples.count) samples")
        } else {
            decoded = WaveDynamicsFixture.syntheticSpeech()
            print("WAVE-STEPB-AUDIO synthetic \(decoded.sampleRate) Hz \(decoded.samples.count) samples")
        }
        let speech48 = try WaveDynamicsFixture.resampled(decoded.samples, from: decoded.sampleRate, to: 48_000)
        let speech16 = try WaveDynamicsFixture.resampled(decoded.samples, from: decoded.sampleRate, to: 16_000)
        let learned48 = try WaveDynamicsFixture.learnedCalibration(audio: speech48, sampleRate: 48_000, blockFrames: 1024)
        let learned16 = try WaveDynamicsFixture.learnedCalibration(audio: speech16, sampleRate: 16_000, blockFrames: 1024)
        let cases = [
            Case(name: "48k1024-learned", audio: speech48, sampleRate: 48_000, blockFrames: 1024, calibration: learned48.calibration),
            Case(name: "16k1024-learned", audio: speech16, sampleRate: 16_000, blockFrames: 1024, calibration: learned16.calibration),
        ]
        let hold = Self.holdFrames
        for entry in cases {
            let (current, next) = try runStepB(entry)
            let pitch = Double(HUDWaveform.Stretch.pitch)

            // A mark appears with the 1 pt hairline and reaches its height in
            // six frames; after that nothing moves it once the card's reveal
            // has settled.
            XCTAssertEqual(next.monotoneViolations, 0, "\(entry.name) grow-in must be monotone")
            XCTAssertEqual(next.overshootViolations, 0, "\(entry.name) grow-in must not overshoot")
            XCTAssertEqual(next.decreasingBarDeltas, 0, "\(entry.name) no bar may reverse")
            XCTAssertEqual(next.framesWithMixedSigns, 0, "\(entry.name) no frame may mix rising and falling bars")
            XCTAssertEqual(next.marksChangingAfterHoldSettled, 0, "\(entry.name) no mark may change after its grow-in")
            XCTAssertEqual(next.marksChangingAfterHoldOpening, 0, "\(entry.name) no opening mark may change after its grow-in")
            XCTAssertEqual(next.maxChangeAfterHoldSettled, 0, "\(entry.name) height is held after grow-in")
            XCTAssertEqual(next.maxChangeAfterHoldOpening, 0, "\(entry.name) opening height is held after grow-in")
            XCTAssertEqual(next.maxRight6ChangeAfterHoldSettled, 0, "\(entry.name) the right edge holds after grow-in")
            XCTAssertLessThanOrEqual(next.maxFramesUntilFinal, Double(hold), "\(entry.name) grow-in settles within six frames at 60 Hz")
            XCTAssertEqual(next.within100msSettled, next.settledMarks, "\(entry.name) a settled mark is within 0.01 pt of its height 100 ms after it appears")
            XCTAssertEqual(next.within100msOpening, next.openingMarks, "\(entry.name) an opening mark is within 0.01 pt of its height 100 ms after it appears")
            XCTAssertEqual(next.framesOverlap, 0, "\(entry.name) no bar may overlap another")
            XCTAssertEqual(next.framesGapBelowPitch, 0, "\(entry.name) no bar may sit closer than the pitch")
            XCTAssertGreaterThanOrEqual(next.minGap, pitch - 1e-9, "\(entry.name) bars keep the pitch apart")
            XCTAssertGreaterThanOrEqual(next.latencyMin, -1e-9, "\(entry.name) a mark is drawn no earlier than its own audio ends")

            // Current is the shipped row: it moves bars after they appear.
            XCTAssertGreaterThan(current.marksChangedAfterFirst, 0, "\(entry.name) Current changes bars after first appearance")

            print(String(
                format: "WAVE-STEPB-EDGE %@ rightmost6 new max %.6f p95 %.6f vs current max %.6f p95 %.6f; held new %.6f current %.6f; barsInMotion new max %d (settled %d) current max %d; starts max %d on %d frames new, current max %d on %d frames",
                entry.name,
                next.maxRight6Change, next.p95Right6Change,
                current.maxRight6Change, current.p95Right6Change,
                next.maxRight6ChangeAfterHoldSettled, current.maxRight6ChangeAfterHoldSettled,
                next.maxBarsInMotion, next.maxBarsInMotionSettled, current.maxBarsInMotion,
                next.maxStartsOnAFrame, next.framesWithMultipleStarts,
                current.maxStartsOnAFrame, current.framesWithMultipleStarts
            ))
            print(String(
                format: "WAVE-STEPB-LATENCY %@ toFirstVisible current medianMs %.3f p95Ms %.3f maxMs %.3f minMs %.3f | new medianMs %.3f p95Ms %.3f maxMs %.3f minMs %.3f; toFinal current medianMs %.3f p95Ms %.3f maxMs %.3f | new medianMs %.3f p95Ms %.3f maxMs %.3f",
                entry.name,
                current.latencyMedian * 1000, current.latencyP95 * 1000,
                current.latencyMax * 1000, current.latencyMin * 1000,
                next.latencyMedian * 1000, next.latencyP95 * 1000,
                next.latencyMax * 1000, next.latencyMin * 1000,
                current.latencyToFinalMedian * 1000, current.latencyToFinalP95 * 1000, current.latencyToFinalMax * 1000,
                next.latencyToFinalMedian * 1000, next.latencyToFinalP95 * 1000, next.latencyToFinalMax * 1000
            ))
        }
    }
}
