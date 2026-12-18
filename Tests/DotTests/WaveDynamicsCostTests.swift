import CoreGraphics
import Darwin
import DotCore
import XCTest
@testable import Dot

/// Instruction and allocation cost of the shipped Wave row.
///
/// Skips unless `WAVE_DYNAMICS_COST` names the build being measured. The draw
/// cost is the shipped rasterizer drawing one captured frame of the speech take
/// against the shipped row's cost measured on the same take at `origin/main` in
/// the same release+DEBUG test build. The audio-callback cost is the tap's
/// measurement of two hundred real blocks of the take with and without the
/// 50 ms bins.
@MainActor
final class WaveDynamicsCostTests: XCTestCase {
    /// Whether the test binary runs with assertions (the unoptimised debug
    /// build). Held in a mutable static so the optimiser cannot fold it.
    nonisolated(unsafe) private static var assertionsEnabled = _isDebugAssertConfiguration()
    private let countedDraws = 300
    private let countedBlocks = 200
    private let pairs = 5

    /// What the origin/main Wave row spent drawing the same take in the same
    /// release+DEBUG test build: instructions per frame with its minimum and
    /// maximum round, and buffers allocated per frame.
    struct Baseline {
        let instructions: Double
        let minimum: Double
        let maximum: Double
        let allocations: Double
    }

    static let baselines: [Double: Baseline] = [
        323.5: Baseline(instructions: 2_751_934, minimum: 2_751_782, maximum: 2_753_117, allocations: 18.0),
        119.5: Baseline(instructions: 1_034_038, minimum: 1_033_869, maximum: 1_034_255, allocations: 18.0)
    ]

    private func retiredInstructions() -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_instructions : 0
    }

    private func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    // MARK: - Draw

    func testTheDrawCostStaysWithinTwoPercentOfTheShippedRow() throws {
        guard let label = ProcessInfo.processInfo.environment["WAVE_DYNAMICS_COST"] else {
            throw XCTSkip("set WAVE_DYNAMICS_COST to the build being measured")
        }
        let decoded = try WaveDynamicsFixture.decodeSpeech()
        let speech = try WaveDynamicsFixture.resampled(
            decoded.samples,
            from: decoded.sampleRate,
            to: 48_000
        )
        var captured: VisualizerFrame?
        let simulation = WaveTakeSimulation(audio: speech, sampleRate: 48_000, blockFrames: 1024)
        _ = try simulation.run { index, frame in
            if index == 600 { captured = frame }
        }
        let frame = try XCTUnwrap(captured, "the speech take did not reach tick 600")
        let data = try XCTUnwrap(frame.wave, "the frame carried no Wave mark series")
        XCTAssertEqual(data.shares.count, VoiceMeter.historyLength)

        for width in [323.5, 119.5] {
            let baseline = try XCTUnwrap(Self.baselines[width])
            let geometry = VisualizerRasterGeometry(size: CGSize(width: width, height: 26), scale: 2)
            let context = try XCTUnwrap(VisualizerRasterizer.makeContext(data: nil, geometry: geometry))
            let rasterizer = VisualizerRasterizer()
            for _ in 0..<150 {
                rasterizer.render(frame, into: context, geometry: geometry)
            }
            var candidate: [Double] = []
            for _ in 0..<pairs {
                let before = retiredInstructions()
                for _ in 0..<countedDraws {
                    rasterizer.render(frame, into: context, geometry: geometry)
                }
                candidate.append(Double(retiredInstructions() &- before) / Double(countedDraws))
            }
            let candidateMedian = median(candidate)
            let delta = (candidateMedian - baseline.instructions) / baseline.instructions * 100
            print(String(
                format: "WAVE-COST draw %@ width %.1f candidate instructions %.0f (min %.0f max %.0f) baseline %.0f (min %.0f max %.0f) delta median %+.3f%%",
                label, width,
                candidateMedian, candidate.min() ?? 0, candidate.max() ?? 0,
                baseline.instructions, baseline.minimum, baseline.maximum,
                delta
            ))
            XCTAssertLessThanOrEqual(
                delta,
                2.0,
                "the Wave row at \(width) pt drew \(candidateMedian) instructions per frame against the shipped row's \(baseline.instructions)"
            )

            if MainThreadAllocations.isAvailable {
                for _ in 0..<10 {
                    rasterizer.render(frame, into: context, geometry: geometry)
                }
                let counted = MainThreadAllocations.count {
                    for _ in 0..<50 {
                        rasterizer.render(frame, into: context, geometry: geometry)
                    }
                }
                let perFrame = Double(counted.allocations) / 50
                print(String(
                    format: "WAVE-COST draw-alloc %@ width %.1f allocations/frame %.1f baseline %.1f",
                    label, width, perFrame, baseline.allocations
                ))
                if !Self.assertionsEnabled {
                    XCTAssertLessThanOrEqual(
                        perFrame,
                        baseline.allocations,
                        "the Wave row at \(width) pt allocated \(perFrame) buffers per frame against the shipped row's \(baseline.allocations)"
                    )
                }
            }
        }
    }

    // MARK: - Audio callback

    func testTheAudioCallbackCostWithBins() throws {
        guard let label = ProcessInfo.processInfo.environment["WAVE_DYNAMICS_COST"] else {
            throw XCTSkip("set WAVE_DYNAMICS_COST to the build being measured")
        }
        let decoded = try WaveDynamicsFixture.decodeSpeech()
        let speech = try WaveDynamicsFixture.resampled(
            decoded.samples,
            from: decoded.sampleRate,
            to: 48_000
        )
        let blockFrames = 1024
        let start = 48_000 * 2
        var blocks: [[Float]] = []
        blocks.reserveCapacity(countedBlocks)
        for index in 0..<countedBlocks {
            let offset = start + index * blockFrames
            blocks.append(Array(speech[offset..<(offset + blockFrames)]))
        }
        let accumulator = WaveBinAccumulator(sampleRate: 48_000)
        var beforeSink = 0.0
        var afterSink = 0.0
        func measureBefore() {
            for block in blocks {
                beforeSink += AudioSpectrumFrame.measure(mono: block, sampleRate: 48_000).level
            }
        }
        func measureAfter() {
            for block in blocks {
                afterSink += AudioSpectrumFrame.measureAndBins(
                    mono: block,
                    sampleRate: 48_000,
                    accumulator: accumulator
                ).level
            }
        }
        measureBefore()
        measureAfter()

        var before: [Double] = []
        var after: [Double] = []
        for round in 0..<pairs {
            let order: [Bool] = round % 2 == 0 ? [false, true] : [true, false]
            for withBins in order {
                let beforeCount = retiredInstructions()
                if withBins { measureAfter() } else { measureBefore() }
                let spent = Double(retiredInstructions() &- beforeCount) / Double(countedBlocks)
                if withBins {
                    after.append(spent)
                } else {
                    before.append(spent)
                }
            }
        }
        let baseMedian = median(before)
        let binsMedian = median(after)
        let paired = zip(after, before).map { ($0 - $1) / $1 * 100 }
        print(String(
            format: "WAVE-COST tap %@ measure instructions/buffer %.0f (min %.0f max %.0f) measureAndBins %.0f (min %.0f max %.0f) delta median %+.3f%% (min %+.3f%% max %+.3f%%) blocks %d frames %d bins %d",
            label,
            baseMedian, before.min() ?? 0, before.max() ?? 0,
            binsMedian, after.min() ?? 0, after.max() ?? 0,
            median(paired), paired.min() ?? 0, paired.max() ?? 0,
            countedBlocks, blockFrames, accumulator.completedCount
        ))
        XCTAssertNotEqual(beforeSink, 0)
        XCTAssertNotEqual(afterSink, 0)

        if MainThreadAllocations.isAvailable {
            // Both loops are warm; count one more of each.
            let base = MainThreadAllocations.count {
                for block in blocks {
                    beforeSink += AudioSpectrumFrame.measure(mono: block, sampleRate: 48_000).level
                }
            }
            let bins = MainThreadAllocations.count {
                for block in blocks {
                    afterSink += AudioSpectrumFrame.measureAndBins(
                        mono: block,
                        sampleRate: 48_000,
                        accumulator: accumulator
                    ).level
                }
            }
            print(String(
                format: "WAVE-COST tap-alloc %@ measure allocations/buffer %.3f measureAndBins %.3f",
                label,
                Double(base.allocations) / Double(countedBlocks),
                Double(bins.allocations) / Double(countedBlocks)
            ))
            if Self.assertionsEnabled {
                print("WAVE-COST tap-alloc-note \(label) unoptimised build allocates in the Swift runtime's for-loop metadata lookup; the zero-allocation check runs in the release+DEBUG build")
            } else {
                XCTAssertEqual(bins.allocations, 0, "the bin walk allocated on the audio thread")
            }
        }
        XCTAssertNotEqual(beforeSink, 0)
        XCTAssertNotEqual(afterSink, 0)
    }
}
