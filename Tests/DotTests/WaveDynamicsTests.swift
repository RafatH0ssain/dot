import CoreGraphics
import DotCore
import XCTest
@testable import Dot

/// A seeded generator for the property checks, so a failing case is the same
/// numbers on every run.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextDouble() -> Double {
        Double(next() >> 11) / Double(UInt64(1) << 53)
    }
}

/// The Wave row's own rules: the dB map, the two followers, the tap's 50 ms
/// bins, the per-take mark tracker and the heights and places the row draws.
@MainActor
final class WaveDynamicsTests: XCTestCase {
    /// Whether the test binary runs with assertions (the unoptimised debug
    /// build). Held in a mutable static so the optimiser cannot fold it.
    nonisolated(unsafe) private static var assertionsEnabled = _isDebugAssertConfiguration()

    // MARK: - The dB map

    func testTheMapIsMonotoneAndSilentBeneathTheWindow() {
        var generator = SplitMix64(seed: 1)
        let spans = [WaveDynamicsMap.minimumSpanDB, WaveDynamicsMap.spanDB, WaveDynamicsMap.maximumSpanDB]
        for span in spans {
            for _ in 0..<4000 {
                let bottom = -90 + 60 * generator.nextDouble()
                let level = -120 + 130 * generator.nextDouble()
                let step = 0.0005 + 3 * generator.nextDouble()
                let low = WaveDynamicsMap.share(decibels: level, windowBottomDBFS: bottom, spanDB: span)
                let high = WaveDynamicsMap.share(decibels: level + step, windowBottomDBFS: bottom, spanDB: span)
                XCTAssertGreaterThanOrEqual(high, low)
                XCTAssertGreaterThanOrEqual(low, 0)
                XCTAssertLessThanOrEqual(high, 1)
                if level <= bottom + WaveDynamicsMap.offsetDB {
                    XCTAssertEqual(low, 0)
                }
                if level + step <= bottom + WaveDynamicsMap.offsetDB {
                    XCTAssertEqual(high, 0)
                }
            }
        }

        for bottom in [-90.0, -60.0, -52.0, -45.0, -30.0] {
            XCTAssertEqual(WaveDynamicsMap.share(decibels: bottom + 6, windowBottomDBFS: bottom), 0)
            XCTAssertEqual(WaveDynamicsMap.share(decibels: bottom + 5.999, windowBottomDBFS: bottom), 0)
            XCTAssertEqual(WaveDynamicsMap.share(decibels: -.infinity, windowBottomDBFS: bottom), 0)
            XCTAssertEqual(WaveDynamicsMap.share(decibels: .infinity, windowBottomDBFS: bottom), 0)
            XCTAssertEqual(WaveDynamicsMap.share(decibels: .nan, windowBottomDBFS: bottom), 0)
            let hairline = WaveDynamicsMap.share(decibels: bottom + 6 + 1e-6, windowBottomDBFS: bottom)
            XCTAssertGreaterThan(hairline, 0)
            XCTAssertLessThan(hairline, 1e-12)
            // A level beyond any real signal still never passes one.
            let fullScale = WaveDynamicsMap.share(decibels: 0, windowBottomDBFS: bottom)
            XCTAssertTrue(fullScale.isFinite)
            XCTAssertLessThan(fullScale, 1)
            let beyond = WaveDynamicsMap.share(decibels: 1_000, windowBottomDBFS: bottom)
            XCTAssertGreaterThanOrEqual(beyond, fullScale)
            XCTAssertLessThanOrEqual(beyond, 1)
        }
    }

    func testTheMapHasNoStepsAtItsJoints() {
        let bottom = -52.0
        func share(_ u: Double) -> Double {
            WaveDynamicsMap.share(
                decibels: bottom + WaveDynamicsMap.offsetDB + WaveDynamicsMap.spanDB * u,
                windowBottomDBFS: bottom
            )
        }
        XCTAssertEqual(share(0), 0)
        XCTAssertLessThan(share(1e-7), 1e-12)
        // The toe meets the body at u = 0.1 with the same slope, one.
        let eps = 1e-7
        let toeJump = share(WaveDynamicsMap.toeEnd + eps) - share(WaveDynamicsMap.toeEnd - eps)
        XCTAssertEqual(toeJump, 2 * eps, accuracy: 1e-11)
        // The soft top starts with the body's slope, one.
        let softU = WaveDynamicsMap.softTopStart + WaveDynamicsMap.toeEnd / 2
        let softJump = share(softU + eps) - share(softU - eps)
        XCTAssertEqual(softJump, 2 * eps, accuracy: 1e-11)
        XCTAssertEqual(share(WaveDynamicsMap.toeEnd), 0.05, accuracy: 1e-12)
        XCTAssertEqual(share(softU), 0.8, accuracy: 1e-12)
    }

    func testTheMapSpanFollowsLearnedSpeechAndClamps() {
        XCTAssertEqual(WaveDynamicsMap.spanDB(learnedSpeechDBFS: nil, windowBottomDBFS: -52), 36)
        XCTAssertEqual(WaveDynamicsMap.spanDB(learnedSpeechDBFS: .nan, windowBottomDBFS: -52), 36)
        XCTAssertEqual(WaveDynamicsMap.spanDB(learnedSpeechDBFS: -20, windowBottomDBFS: -52), 36)
        XCTAssertEqual(WaveDynamicsMap.spanDB(learnedSpeechDBFS: -30, windowBottomDBFS: -52), 30)
        XCTAssertEqual(WaveDynamicsMap.spanDB(learnedSpeechDBFS: -60, windowBottomDBFS: -52), 30)
        XCTAssertEqual(WaveDynamicsMap.spanDB(learnedSpeechDBFS: 0, windowBottomDBFS: -52), 50)
        // T = L_s + 10, C = B + 6, S = clamp(T - C, 30, 50), checked against
        // the map's own steps for a span of 40.
        let bottom = -52.0
        let span = 40.0
        XCTAssertEqual(
            WaveDynamicsMap.share(decibels: bottom + 6 + span * 0.1, windowBottomDBFS: bottom, spanDB: span),
            0.05,
            accuracy: 1e-12
        )
        XCTAssertEqual(
            WaveDynamicsMap.share(decibels: bottom + 5.999, windowBottomDBFS: bottom, spanDB: span),
            0
        )
        // A silent level is the hairline on every span.
        for span in [30.0, 36.0, 50.0] {
            XCTAssertEqual(WaveDynamicsMap.share(decibels: -.infinity, windowBottomDBFS: bottom, spanDB: span), 0)
            XCTAssertEqual(WaveDynamicsMap.share(decibels: bottom + 6, windowBottomDBFS: bottom, spanDB: span), 0)
        }
    }

    func testTheSoftTopBendsRatherThanClamps() {
        let bottom = -52.0
        var previous = 0.0
        for decibels in stride(from: bottom + 6, through: 0, by: 0.25) {
            let share = WaveDynamicsMap.share(decibels: decibels, windowBottomDBFS: bottom)
            XCTAssertGreaterThanOrEqual(share, previous)
            previous = share
        }
        let top = WaveDynamicsMap.share(decibels: 0, windowBottomDBFS: bottom)
        XCTAssertGreaterThan(top, 0.9)
        XCTAssertLessThan(top, 1)
    }

    // MARK: - Heights and the grow

    func testTheRowHeightIsOnePlusTwentyThreeShares() {
        XCTAssertEqual(Double(WaveDynamicsRow.height(0)).bitPattern, Double(1.0).bitPattern)
        XCTAssertEqual(Double(WaveDynamicsRow.height(1)), 24, accuracy: 1e-12)
        XCTAssertEqual(Double(WaveDynamicsRow.height(0.5)), 12.5, accuracy: 1e-12)
        XCTAssertEqual(Double(WaveDynamicsRow.height(1.5)), Double(WaveDynamicsRow.height(1)), accuracy: 1e-12)
        XCTAssertEqual(Double(WaveDynamicsRow.height(-1)), Double(WaveDynamicsRow.height(0)), accuracy: 1e-12)
        XCTAssertEqual(HUDWaveform.Stretch.minHeight, 1)
        XCTAssertEqual(HUDWaveform.Stretch.maxHeight, 24)
    }

    func testTheGrowIsCriticallyDampedAndReachesOneAtNinetyMilliseconds() {
        XCTAssertEqual(WaveDynamicsRow.grow(age: 0), 0)
        XCTAssertEqual(WaveDynamicsRow.grow(age: -0.01), 0)
        XCTAssertEqual(WaveDynamicsRow.grow(age: -1), 0)
        XCTAssertEqual(WaveDynamicsRow.grow(age: WaveDynamicsRow.growSeconds), 1)
        XCTAssertEqual(WaveDynamicsRow.grow(age: 0.5), 1)
        // A critically damped rise leaves zero at zero slope: the first
        // tenth of a millisecond is under a tenth of a linear rise's.
        let linear = 1e-4 / WaveDynamicsRow.growSeconds
        XCTAssertLessThan(WaveDynamicsRow.grow(age: 1e-4), linear * 0.1)
        XCTAssertGreaterThan(WaveDynamicsRow.grow(age: 1e-4), 0)

        var previous = 0.0
        var peak = 0.0
        var peakTime = 0.0
        for step in 0...600 {
            let age = WaveDynamicsRow.growSeconds * Double(step) / 600
            let value = WaveDynamicsRow.grow(age: age)
            XCTAssertGreaterThanOrEqual(value, previous, "grow fell at \(age) s")
            XCTAssertLessThanOrEqual(value, 1, "grow overshot at \(age) s")
            if value > peak {
                peak = value
                peakTime = age
            }
            previous = value
        }
        XCTAssertEqual(peak, 1, accuracy: 1e-12)
        XCTAssertEqual(peakTime, WaveDynamicsRow.growSeconds, accuracy: 1e-12)
        XCTAssertEqual(WaveDynamicsRow.growSeconds, 0.09)
    }

    func testSilenceIsDrawnAtExactlyTheHairline() {
        let zeros = [Double](repeating: 0, count: VoiceMeter.historyLength)
        let tick = 300
        let canvas = WaveDynamicsProbe.canvas
        let row = WaveDynamicsRow.bars(
            history: zeros,
            phase: 0.4,
            time: Double(tick) / 60,
            reveal: 1,
            canvas: canvas,
            reduceMotion: false,
            sampleTick: tick
        )
        XCTAssertFalse(row.isEmpty)
        for bar in row {
            XCTAssertEqual(
                Double(bar.height).bitPattern,
                Double(1.0).bitPattern,
                "window \(bar.window)"
            )
            XCTAssertEqual(bar.value, 0)
        }
        let still = WaveDynamicsRow.stillBars(shares: zeros, reveal: 1, canvas: canvas)
        XCTAssertFalse(still.isEmpty)
        for bar in still {
            XCTAssertEqual(
                Double(bar.height).bitPattern,
                Double(1.0).bitPattern,
                "still window \(bar.window)"
            )
        }
        let reduced = WaveDynamicsRow.bars(
            history: zeros,
            phase: 0.4,
            time: Double(tick) / 60,
            reveal: 1,
            canvas: canvas,
            reduceMotion: true,
            sampleTick: tick
        )
        XCTAssertEqual(reduced, still)
        // A silent bin is the hairline on the tracker's contrast too.
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: -52, learnedSpeechDBFS: nil)
        tracker.advance(
            writtenSamples: 1,
            reading: WaveBinReading(
                stream: 1,
                bins: [bin(0, decibels: -.infinity)],
                completedCount: 1
            ),
            now: 0.05
        )
        guard let data = tracker.frame else {
            XCTFail("a tracker with a stream has frame data")
            return
        }
        XCTAssertEqual(data.shares[orderedIndex(0, written: 1)].bitPattern, Double(0).bitPattern)
        XCTAssertEqual(data.ready[orderedIndex(0, written: 1)], 0.05)
        XCTAssertTrue(data.shares[orderedIndex(1, written: 1)].isNaN)
    }

    func testMatureBarsCarryTheirWindowsPeakShare() throws {
        var history = [Double](repeating: 0, count: VoiceMeter.historyLength)
        // The history is ordered oldest first with tick 150 last, so tick t
        // sits at 299 - (150 - t). Window 49 is ticks 145 to 147; its peak is
        // 0.6 on the newest tick.
        history[299 - (150 - 145)] = 0.2
        history[299 - (150 - 146)] = 0.1
        history[299 - (150 - 147)] = 0.6
        let row = WaveDynamicsRow.bars(
            history: history,
            phase: 0,
            time: 2.5,
            reveal: 1,
            canvas: WaveDynamicsProbe.canvas,
            reduceMotion: false,
            sampleTick: 150
        )
        let bar = try XCTUnwrap(row.first(where: { $0.window == 49 }))
        XCTAssertEqual(bar.value, 0.6)
        XCTAssertEqual(Double(bar.height).bitPattern, Double(WaveDynamicsRow.height(0.6)).bitPattern)
    }

    func testEveryBarIsDrawnAtTheHeightOfItsOwnValue() {
        var history = [Double](repeating: 0, count: VoiceMeter.historyLength)
        for index in 0..<history.count {
            let phase = Double(index) / 24
            history[index] = max(0, min(0.95, 0.5 + 0.45 * sin(phase)))
        }
        let row = WaveDynamicsRow.bars(
            history: history,
            phase: 0.3,
            time: 4,
            reveal: 1,
            canvas: WaveDynamicsProbe.canvas,
            reduceMotion: false,
            sampleTick: 240
        )
        XCTAssertFalse(row.isEmpty)
        for bar in row {
            XCTAssertEqual(
                Double(bar.height).bitPattern,
                Double(WaveDynamicsRow.height(bar.value)).bitPattern
            )
            XCTAssertLessThanOrEqual(bar.value, 1 + 1e-12)
            XCTAssertEqual(bar.ink.isFinite, true)
        }
        let still = WaveDynamicsRow.bars(
            history: history,
            phase: 0.3,
            time: 4,
            reveal: 1,
            canvas: WaveDynamicsProbe.canvas,
            reduceMotion: true,
            sampleTick: 240
        )
        XCTAssertEqual(
            still,
            WaveDynamicsRow.stillBars(shares: history, reveal: 1, canvas: WaveDynamicsProbe.canvas)
        )
    }

    func testEveryBarIsSpacedByThePitchAndNoTwoOverlap() {
        var history = [Double](repeating: 0, count: VoiceMeter.historyLength)
        for index in 0..<history.count {
            let phase = Double(index) / 17
            history[index] = max(0, min(0.95, 0.5 + 0.45 * sin(phase)))
        }
        let row = WaveDynamicsRow.bars(
            history: history,
            phase: 0.3,
            time: 4,
            reveal: 1,
            canvas: WaveDynamicsProbe.canvas,
            reduceMotion: false,
            sampleTick: 240
        )
        XCTAssertGreaterThan(row.count, 10)
        let ordered = row.sorted { $0.centre < $1.centre }
        for index in 1..<ordered.count {
            let lead = ordered[index - 1]
            let trail = ordered[index]
            let spacing = trail.centre - lead.centre
            XCTAssertEqual(Double(spacing), Double(HUDWaveform.Stretch.pitch), accuracy: 1e-12)
            XCTAssertLessThanOrEqual(lead.width, HUDWaveform.Stretch.barWidth)
            XCTAssertLessThanOrEqual(trail.width, HUDWaveform.Stretch.barWidth)
            let gap = (trail.centre - trail.width / 2) - (lead.centre + lead.width / 2)
            XCTAssertGreaterThanOrEqual(gap, HUDWaveform.Stretch.gap - 1e-9)
        }
    }

    // MARK: - The follower

    func testTheFollowerConvergesAndAttacksFasterThanItReleases() {
        var rising = WaveDynamicsMap.silenceDBFS
        for _ in 0..<200 {
            rising = WaveDynamicsMap.follower(
                rising,
                toward: -20,
                dt: 0.05,
                attackTau: WaveDynamicsMap.contrastAttackTau,
                releaseTau: WaveDynamicsMap.contrastReleaseTau
            )
        }
        XCTAssertEqual(rising, -20, accuracy: 1e-9)
        var falling = -20.0
        for _ in 0..<200 {
            falling = WaveDynamicsMap.follower(
                falling,
                toward: -60,
                dt: 0.05,
                attackTau: WaveDynamicsMap.contrastAttackTau,
                releaseTau: WaveDynamicsMap.contrastReleaseTau
            )
        }
        XCTAssertEqual(falling, -60, accuracy: 1e-6)
        let up = WaveDynamicsMap.follower(-40, toward: -20, dt: 0.05, attackTau: 0.12, releaseTau: 0.5)
        let down = WaveDynamicsMap.follower(-20, toward: -40, dt: 0.05, attackTau: 0.12, releaseTau: 0.5)
        XCTAssertGreaterThan(up - (-40), (-20) - down)
        XCTAssertEqual(WaveDynamicsMap.follower(-40, toward: 0, dt: 0, attackTau: 0.12, releaseTau: 0.5), -40)
    }

    // MARK: - The bin walk

    func testMeasureAndBinsMatchesTheShippedMeasure() throws {
        var generator = SplitMix64(seed: 0x5DEECE66D)
        let lengths = [16, 17, 1024, 2400, 1023, 5000, 800, 4096]
        for rate in [48_000.0, 16_000.0, 22_050.0] {
            let accumulator = WaveBinAccumulator(sampleRate: rate)
            let binFrames = WaveBinAccumulator.frames(for: rate)
            var stream: [Float] = []
            for (blockIndex, length) in lengths.enumerated() {
                let block: [Float]
                if blockIndex == 3 {
                    block = [Float](repeating: 0, count: length)
                } else {
                    block = (0..<length).map { _ in
                        Float((generator.nextDouble() * 2 - 1) * 0.6)
                    }
                }
                stream.append(contentsOf: block)
                let shipped = AudioSpectrumFrame.measure(mono: block, sampleRate: rate)
                let measured = AudioSpectrumFrame.measureAndBins(
                    mono: block,
                    sampleRate: rate,
                    accumulator: accumulator
                )
                XCTAssertEqual(measured.level.bitPattern, shipped.level.bitPattern, "rate \(rate) block \(blockIndex)")
                XCTAssertEqual(measured.frame.bands.0.bitPattern, shipped.frame.bands.0.bitPattern)
                XCTAssertEqual(measured.frame.bands.1.bitPattern, shipped.frame.bands.1.bitPattern)
                XCTAssertEqual(measured.frame.bands.2.bitPattern, shipped.frame.bands.2.bitPattern)
                XCTAssertEqual(measured.frame.bands.3.bitPattern, shipped.frame.bands.3.bitPattern)
                XCTAssertEqual(measured.frame.bands.4.bitPattern, shipped.frame.bands.4.bitPattern)

                let completed = stream.count / binFrames
                XCTAssertEqual(accumulator.completedCount, completed)
                XCTAssertEqual(accumulator.cursorFrame, stream.count)
                XCTAssertEqual(accumulator.fill, stream.count % binFrames)
                let first = max(0, completed - WaveBinAccumulator.capacity)
                for index in first..<completed {
                    let bin = accumulator.bin(at: index)
                    XCTAssertEqual(bin.index, index)
                    XCTAssertEqual(bin.endFrame, (index + 1) * binFrames)
                    XCTAssertEqual(bin.frames, binFrames)
                    XCTAssertEqual(bin.sampleRate, rate)
                    let start = index * binFrames
                    var sum = 0.0
                    for sample in stream[start..<(start + binFrames)] {
                        let value = Double(sample)
                        sum += value * value
                    }
                    let expected = sum > 0 ? 10 * log10(sum / Double(binFrames)) : -.infinity
                    if expected.isFinite {
                        XCTAssertEqual(bin.decibels.bitPattern, expected.bitPattern, "rate \(rate) bin \(index)")
                    } else {
                        XCTAssertEqual(bin.decibels, -.infinity)
                    }
                }
            }
        }
    }

    func testTheFillingBinCarriesItsSumAcrossBuffers() throws {
        var generator = SplitMix64(seed: 11)
        let rate = 48_000.0
        let accumulator = WaveBinAccumulator(sampleRate: rate)
        func block(_ count: Int) -> [Float] {
            (0..<count).map { _ in Float((generator.nextDouble() * 2 - 1) * 0.4) }
        }
        func sumSquares(_ samples: [Float]) -> Double {
            var sum = 0.0
            for sample in samples {
                let value = Double(sample)
                sum += value * value
            }
            return sum
        }
        let first = block(2400)
        _ = AudioSpectrumFrame.measureAndBins(mono: first, sampleRate: rate, accumulator: accumulator)
        XCTAssertEqual(accumulator.completedCount, 1)
        XCTAssertEqual(accumulator.fill, 0)
        XCTAssertEqual(accumulator.sumSq, 0)
        XCTAssertEqual(accumulator.bin(at: 0).endFrame, 2400)
        let firstBin = 10 * log10(sumSquares(first) / 2400)
        XCTAssertEqual(accumulator.bin(at: 0).decibels.bitPattern, firstBin.bitPattern)

        let half = block(1200)
        _ = AudioSpectrumFrame.measureAndBins(mono: half, sampleRate: rate, accumulator: accumulator)
        XCTAssertEqual(accumulator.completedCount, 1)
        XCTAssertEqual(accumulator.fill, 1200)
        XCTAssertEqual(accumulator.sumSq, sumSquares(half), accuracy: 1e-12)

        let rest = block(1200)
        _ = AudioSpectrumFrame.measureAndBins(mono: rest, sampleRate: rate, accumulator: accumulator)
        XCTAssertEqual(accumulator.completedCount, 2)
        XCTAssertEqual(accumulator.fill, 0)
        XCTAssertEqual(accumulator.sumSq, 0)
        XCTAssertEqual(accumulator.bin(at: 1).endFrame, 4800)

        let second = half + rest
        let secondBin = 10 * log10(sumSquares(second) / 2400)
        XCTAssertEqual(accumulator.bin(at: 1).decibels.bitPattern, secondBin.bitPattern)
    }

    func testATinyBufferIsNotMeasuredOrFoldedIntoBins() {
        let accumulator = WaveBinAccumulator(sampleRate: 48_000)
        let tiny = [Float](repeating: 0.5, count: 15)
        let result = AudioSpectrumFrame.measureAndBins(mono: tiny, sampleRate: 48_000, accumulator: accumulator)
        XCTAssertEqual(result, AudioSpectrumFrame.Measure(level: 0, frame: .zero))
        XCTAssertEqual(accumulator.cursorFrame, 0)
        XCTAssertEqual(accumulator.fill, 0)
        XCTAssertEqual(accumulator.sumSq, 0)
        XCTAssertEqual(accumulator.completedCount, 0)
    }

    func testTheBinWalkAllocatesNothing() throws {
        guard MainThreadAllocations.isAvailable else {
            throw XCTSkip("the allocator's logging hook is not exported")
        }
        // An unoptimised build calls the runtime's generic type metadata lookup
        // once per iteration of a `for ... in` loop, which allocates on the
        // audio thread's behalf without the walk asking for memory. The check
        // needs the optimised release+DEBUG build the cost run uses.
        guard !Self.assertionsEnabled else {
            throw XCTSkip("unoptimised builds allocate in the Swift runtime's for-loop metadata lookup")
        }
        var generator = SplitMix64(seed: 3)
        let block = (0..<1024).map { _ in Float(generator.nextDouble() - 0.5) }
        let accumulator = WaveBinAccumulator(sampleRate: 48_000)
        var sum = 0.0
        func bins() {
            for _ in 0..<100 {
                sum += AudioSpectrumFrame.measureAndBins(
                    mono: block,
                    sampleRate: 48_000,
                    accumulator: accumulator
                ).level
            }
        }
        // The first passes pay the one-off cost of the runtime the closure
        // and the call meet first; the counted pass is warm.
        for _ in 0..<5 { bins() }
        let steady = MainThreadAllocations.count { bins() }
        XCTAssertEqual(steady.allocations, 0, "the bin walk allocated on the audio thread (checksum \(sum))")
    }

    // MARK: - The tracker

    private func bin(
        _ index: Int,
        decibels: Double,
        rate: Double = 48_000
    ) -> WaveRmsBin {
        let frames = WaveBinAccumulator.frames(for: rate)
        return WaveRmsBin(
            index: index,
            decibels: decibels,
            endFrame: (index + 1) * frames,
            frames: frames,
            sampleRate: rate
        )
    }

    /// The ring position of a tick in a tracker's ordered copy.
    private func orderedIndex(_ tick: Int, written: Int) -> Int {
        (tick - written + WaveDynamicsTracker.historyLength) % WaveDynamicsTracker.historyLength
    }

    func testTheTrackerDrawsOnTheSpanItIsGivenAndWaitsForItsStream() {
        let bottom = -52.0
        let learned = 0.0
        let span = WaveDynamicsMap.spanDB(learnedSpeechDBFS: learned, windowBottomDBFS: bottom)
        XCTAssertEqual(span, 50)
        let expected = WaveDynamicsMap.share(decibels: -30, windowBottomDBFS: bottom, spanDB: span)
        let fixed = WaveDynamicsMap.share(decibels: -30, windowBottomDBFS: bottom)
        XCTAssertNotEqual(expected, fixed)

        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: bottom, learnedSpeechDBFS: learned)
        XCTAssertEqual(tracker.mapBottomDBFS, bottom)
        XCTAssertEqual(tracker.mapSpanDB, span)
        XCTAssertNil(tracker.frame)
        XCTAssertNil(tracker.cursor.stream)
        tracker.advance(
            writtenSamples: 1,
            reading: .empty,
            now: 0.01
        )
        XCTAssertNil(tracker.frame)

        tracker.advance(
            writtenSamples: 4,
            reading: WaveBinReading(stream: 1, bins: [bin(0, decibels: -30)], completedCount: 1),
            now: 0.05
        )
        let data = tracker.frame
        XCTAssertEqual(tracker.cursor.stream, 1)
        XCTAssertEqual(tracker.cursor.index, 1)
        XCTAssertEqual(data?.mapBottomDBFS, bottom)
        XCTAssertEqual(data?.mapSpanDB, span)
        XCTAssertEqual(data?.shares[orderedIndex(0, written: 4)].bitPattern, expected.bitPattern)
        XCTAssertTrue(data?.shares[orderedIndex(1, written: 4)].isNaN == true)

        var fixedTracker = WaveDynamicsTracker()
        fixedTracker.begin(windowBottomDBFS: bottom, learnedSpeechDBFS: nil)
        XCTAssertEqual(fixedTracker.mapSpanDB, WaveDynamicsMap.spanDB)
        XCTAssertEqual(fixedTracker.mapSpanDB, 36)
    }

    func testTheTrackerPairsMarksInOrderAndHoldsNothingUntilItsBinArrives() {
        let bottom = -52.0
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: bottom, learnedSpeechDBFS: nil)
        let share0 = WaveDynamicsMap.share(decibels: -30, windowBottomDBFS: bottom)
        let share1 = WaveDynamicsMap.share(decibels: -12, windowBottomDBFS: bottom)
        XCTAssertNotEqual(share0, share1)
        // The second mark carries the contrast against the first mark's level.
        let step = WaveDynamicsMap.follower(
            -30,
            toward: -12,
            dt: 0.05,
            attackTau: WaveDynamicsMap.contrastAttackTau,
            releaseTau: WaveDynamicsMap.contrastReleaseTau
        )
        let contrasted1 = WaveDynamicsMap.share(
            decibels: -12 + WaveDynamicsMap.contrastGain * (-12 - step),
            windowBottomDBFS: bottom
        )
        XCTAssertGreaterThan(contrasted1, share1)

        // Tick 0: window 0 is born and no bin has arrived, so nothing is drawn.
        tracker.advance(writtenSamples: 1, reading: .empty, now: 0)
        XCTAssertNil(tracker.frame)
        var ordered = [Double](repeating: 0, count: WaveDynamicsTracker.historyLength)
        tracker.copyOrderedShares(into: &ordered)
        XCTAssertTrue(ordered.allSatisfy { $0.isNaN })

        // Tick 3: window 1 is born on the frame bin 0 arrives. Window 0 takes
        // bin 0, and window 1 waits with no share of its own.
        tracker.advance(
            writtenSamples: 4,
            reading: WaveBinReading(stream: 1, bins: [bin(0, decibels: -30)], completedCount: 1),
            now: 0.05
        )
        var data = tracker.frame
        XCTAssertEqual(data?.shares[orderedIndex(0, written: 4)].bitPattern, share0.bitPattern)
        XCTAssertEqual(data?.ready[orderedIndex(0, written: 4)], 0.05)
        for tick in 1...3 {
            XCTAssertTrue(data?.shares[orderedIndex(tick, written: 4)].isNaN == true, "tick \(tick)")
            XCTAssertTrue(data?.ready[orderedIndex(tick, written: 4)].isNaN == true, "ready tick \(tick)")
        }

        // Tick 6: bin 1 arrives for window 1, and window 2 is born waiting.
        tracker.advance(
            writtenSamples: 7,
            reading: WaveBinReading(stream: 1, bins: [bin(1, decibels: -12)], completedCount: 2),
            now: 0.10
        )
        data = tracker.frame
        XCTAssertEqual(data?.shares[orderedIndex(0, written: 7)].bitPattern, share0.bitPattern)
        for tick in 1...3 {
            XCTAssertEqual(data?.shares[orderedIndex(tick, written: 7)].bitPattern, contrasted1.bitPattern, "tick \(tick)")
            XCTAssertEqual(data?.ready[orderedIndex(tick, written: 7)], 0.10)
        }
        for tick in 4...6 {
            XCTAssertTrue(data?.shares[orderedIndex(tick, written: 7)].isNaN == true, "pending tick \(tick)")
        }
        XCTAssertEqual(tracker.cursor.index, 2)
    }

    func testTheTrackerDropsLostMarksSoABinStaysOnItsOwnMark() {
        let bottom = -52.0
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: bottom, learnedSpeechDBFS: nil)
        let share0 = WaveDynamicsMap.share(decibels: -30, windowBottomDBFS: bottom)
        let share3 = WaveDynamicsMap.share(decibels: -18, windowBottomDBFS: bottom)
        // Bin 3 is the next bin measured after bin 0, 150 ms later.
        let step3 = WaveDynamicsMap.follower(
            -30,
            toward: -18,
            dt: 0.15,
            attackTau: WaveDynamicsMap.contrastAttackTau,
            releaseTau: WaveDynamicsMap.contrastReleaseTau
        )
        let contrasted3 = WaveDynamicsMap.share(
            decibels: -18 + WaveDynamicsMap.contrastGain * (-18 - step3),
            windowBottomDBFS: bottom
        )
        XCTAssertGreaterThan(contrasted3, share3)
        var ordered = [Double](repeating: 0, count: WaveDynamicsTracker.historyLength)

        tracker.advance(writtenSamples: 1, reading: .empty, now: 0)
        tracker.advance(
            writtenSamples: 4,
            reading: WaveBinReading(stream: 1, bins: [bin(0, decibels: -30)], completedCount: 1),
            now: 0.05
        )
        // Window 2 is born; windows 1 and 2 are waiting.
        tracker.advance(
            writtenSamples: 7,
            reading: WaveBinReading(stream: 1, bins: [], completedCount: 1),
            now: 0.10
        )
        // Bins 1 and 2 never arrived. Bin 3 arrives: both waiting marks are
        // dropped and the bin waits for window 3.
        tracker.advance(
            writtenSamples: 7,
            reading: WaveBinReading(stream: 1, bins: [bin(3, decibels: -18)], completedCount: 4),
            now: 0.15
        )
        tracker.copyOrderedShares(into: &ordered)
        XCTAssertEqual(ordered[orderedIndex(0, written: 7)].bitPattern, share0.bitPattern)
        for tick in 1...6 {
            XCTAssertTrue(ordered[orderedIndex(tick, written: 7)].isNaN == true, "dropped tick \(tick)")
        }
        XCTAssertEqual(tracker.cursor.index, 4)

        // Window 3 is born and takes the waiting bin 3.
        tracker.advance(
            writtenSamples: 10,
            reading: WaveBinReading(stream: 1, bins: [], completedCount: 4),
            now: 0.20
        )
        tracker.copyOrderedShares(into: &ordered)
        for tick in 7...9 {
            XCTAssertEqual(ordered[orderedIndex(tick, written: 10)].bitPattern, contrasted3.bitPattern, "tick \(tick)")
        }
        XCTAssertEqual(ordered[orderedIndex(0, written: 10)].bitPattern, share0.bitPattern)
        for tick in 1...6 {
            XCTAssertTrue(ordered[orderedIndex(tick, written: 10)].isNaN == true, "dropped tick \(tick)")
        }
    }

    func testTheTrackerRestartsPairingOnARebuiltStream() {
        let bottom = -52.0
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: bottom, learnedSpeechDBFS: nil)
        let oldShare = WaveDynamicsMap.share(decibels: -30, windowBottomDBFS: bottom)
        let plainNew = WaveDynamicsMap.share(decibels: -20, windowBottomDBFS: bottom)
        XCTAssertNotEqual(oldShare, plainNew)

        tracker.advance(writtenSamples: 1, reading: .empty, now: 0)
        tracker.advance(
            writtenSamples: 4,
            reading: WaveBinReading(stream: 5, bins: [bin(0, decibels: -30)], completedCount: 1),
            now: 0.05
        )
        // The tap restarts on stream 9 and begins again from bin 0 at a new
        // level. The windows waiting for stream 5 never get a bin and are
        // dropped; the newest bin of the new stream waits for the window born
        // on this frame, and the follower and the fall limit start again with
        // it, so the new stream's first bin is drawn at its own level.
        tracker.advance(
            writtenSamples: 7,
            reading: WaveBinReading(
                stream: 9,
                bins: [bin(0, decibels: -20), bin(1, decibels: -20)],
                completedCount: 2
            ),
            now: 0.10
        )
        var data = tracker.frame
        XCTAssertEqual(tracker.cursor.stream, 9)
        XCTAssertEqual(data?.shares[orderedIndex(0, written: 7)].bitPattern, oldShare.bitPattern)
        for tick in 1...6 {
            XCTAssertTrue(data?.shares[orderedIndex(tick, written: 7)].isNaN == true, "dropped tick \(tick)")
        }

        // Window 3 is born and takes the waiting bin of the new stream.
        tracker.advance(
            writtenSamples: 10,
            reading: WaveBinReading(stream: 9, bins: [], completedCount: 2),
            now: 0.15
        )
        data = tracker.frame
        let newShare = data?.shares[orderedIndex(7, written: 10)] ?? .nan
        XCTAssertTrue(newShare.isFinite)
        XCTAssertEqual(newShare.bitPattern, plainNew.bitPattern, "the new stream's first bin is its own level")
        for tick in 7...9 {
            XCTAssertEqual(data?.shares[orderedIndex(tick, written: 10)].bitPattern, newShare.bitPattern, "tick \(tick)")
        }
        XCTAssertEqual(data?.shares[orderedIndex(0, written: 10)].bitPattern, oldShare.bitPattern)
        for tick in 1...6 {
            XCTAssertTrue(data?.shares[orderedIndex(tick, written: 10)].isNaN == true, "dropped tick \(tick)")
        }
    }

    func testTheTrackerJoiningAStreamTakesItsNewestBin() {
        let bottom = -52.0
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: bottom, learnedSpeechDBFS: nil)
        // A tracker that starts on a take already running draws only the
        // window being born and takes the newest bin of the first reading.
        tracker.advance(
            writtenSamples: 10,
            reading: WaveBinReading(
                stream: 4,
                bins: [bin(0, decibels: -40), bin(1, decibels: -30), bin(2, decibels: -20)],
                completedCount: 3
            ),
            now: 0.25
        )
        let data = tracker.frame
        let expected = WaveDynamicsMap.share(decibels: -20, windowBottomDBFS: bottom)
        for tick in 7...9 {
            XCTAssertEqual(data?.shares[orderedIndex(tick, written: 10)].bitPattern, expected.bitPattern, "tick \(tick)")
        }
        for tick in 0...6 {
            XCTAssertTrue(data?.shares[orderedIndex(tick, written: 10)].isNaN == true, "unborn tick \(tick)")
        }
    }

    func testTheContrastFollowerVanishesOnASteadyLevelAndAnswersSteps() {
        let bottom = -52.0
        let steadyLevels = [Double](repeating: -30, count: 24)
        let steady = trackerShares(levels: steadyLevels, bottom: bottom)
        let plain = WaveDynamicsMap.share(decibels: -30, windowBottomDBFS: bottom)
        for (mark, share) in steady.enumerated() {
            XCTAssertEqual(share.bitPattern, plain.bitPattern, "steady mark \(mark)")
        }
        var rising = [Double](repeating: -40, count: 12)
        rising.append(-20)
        let risingShares = trackerShares(levels: rising, bottom: bottom)
        XCTAssertEqual(risingShares[11], WaveDynamicsMap.share(decibels: -40, windowBottomDBFS: bottom))
        XCTAssertGreaterThan(
            risingShares[12],
            WaveDynamicsMap.share(decibels: -20, windowBottomDBFS: bottom)
        )
        var falling = [Double](repeating: -20, count: 12)
        falling.append(-40)
        let fallingShares = trackerShares(levels: falling, bottom: bottom)
        // A fall is eased by the fall limit and not deepened by the contrast:
        // the bar one bin after -20 dBFS is drawn at -27 dBFS, 7 dB below it.
        XCTAssertEqual(
            fallingShares[12],
            WaveDynamicsMap.share(decibels: -27, windowBottomDBFS: bottom),
            accuracy: 1e-12,
            "a fall is held to the fall limit"
        )
    }

    /// Runs a level series through a fresh tracker, one bin per mark on its
    /// own frame, and returns each mark's drawn share.
    private func trackerShares(levels: [Double], bottom: Double, learned: Double? = nil) -> [Double] {
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: bottom, learnedSpeechDBFS: learned)
        return trackerShares(levels: levels, tracker: &tracker)
    }

    /// Feeds one bin per mark into a tracker already begun, from its first
    /// tick, and returns each mark's drawn share.
    private func trackerShares(levels: [Double], tracker: inout WaveDynamicsTracker) -> [Double] {
        let count = levels.count
        var shares = [Double](repeating: .nan, count: count)
        var buffer = [Double](repeating: 0, count: WaveDynamicsTracker.historyLength)
        let ticks = count * 3
        for tick in 0...ticks {
            let mark = tick / 3
            let delivers = tick % 3 == 0 && mark < count
            let reading = WaveBinReading(
                stream: 1,
                bins: delivers ? [bin(mark, decibels: levels[mark])] : [],
                completedCount: mark + 1
            )
            tracker.advance(writtenSamples: tick + 1, reading: reading, now: Double(tick + 1) / 60)
            if delivers {
                tracker.copyOrderedShares(into: &buffer)
                shares[mark] = buffer[WaveDynamicsTracker.historyLength - 1]
            }
        }
        return shares
    }

    // MARK: - The owner calibration and the contrast's fall limit

    /// The owner's calibration for the trial take: the learned floor of the
    /// AirPods room and the learned speech level of the voice. The meter
    /// window bottom is `LevelScale.gate(floor: -54.29)` = -50.29 dBFS and the
    /// map spans 36.41 dB, so the level drawn at share 0.05, the threshold
    /// these tests take for the hairline, sits at -40.649 dBFS.
    private static let ownerFloor = -54.29
    private static let ownerSpeech = -17.88

    private var ownerBottom: Double { LevelScale.gate(floor: Self.ownerFloor) }
    private var ownerSpan: Double {
        WaveDynamicsMap.spanDB(learnedSpeechDBFS: Self.ownerSpeech, windowBottomDBFS: ownerBottom)
    }

    private func ownerShare(_ decibels: Double) -> Double {
        WaveDynamicsMap.share(decibels: decibels, windowBottomDBFS: ownerBottom, spanDB: ownerSpan)
    }

    /// A dip of `depth` decibels and `bins` marks into steady speech at the
    /// owner's speech level, after twelve marks of that speech.
    private func dipLevels(depth: Double, bins: Int) -> (levels: [Double], dip: Range<Int>) {
        var levels = [Double](repeating: Self.ownerSpeech, count: 12)
        let start = levels.count
        levels.append(contentsOf: [Double](repeating: Self.ownerSpeech - depth, count: bins))
        levels.append(contentsOf: [Double](repeating: Self.ownerSpeech, count: 6))
        return (levels, start..<(start + bins))
    }

    /// The known-bad case of the shipped two-sided contrast on the owner's
    /// calibration: a 100 ms dip 20 dB deep into steady speech was drawn at
    /// share 0.000, a hairline bar between taller bars, because the contrast
    /// took half the distance below the follower off the level. A 15 dB dip of
    /// the same length stood above share 0.05 at 0.076990 and 0.094727. With
    /// the contrast lifting only and the fall limit easing the way down, both
    /// dips draw the fall limit's own bars, 0.483095 and 0.290840, and stay
    /// above share 0.05.
    func testAShortDipInsideSteadySpeechDrawsNoHairlineBar() {
        XCTAssertEqual(ownerBottom, -50.29, accuracy: 1e-9, "the owner window bottom")
        XCTAssertEqual(ownerSpan, 36.41, accuracy: 1e-9, "the owner span")
        for depth in [15.0, 20.0] {
            for bins in [2, 4] {
                let series = dipLevels(depth: depth, bins: bins)
                let shares = trackerShares(levels: series.levels, bottom: ownerBottom, learned: Self.ownerSpeech)
                let dip = series.dip.map { shares[$0] }
                print(String(
                    format: "WAVE-DIP depth %.0f dB bins %d shares %@",
                    depth, bins, dip.map { String(format: "%.6f", $0) }.joined(separator: " ")
                ))
                for (offset, share) in dip.enumerated() {
                    XCTAssertGreaterThanOrEqual(
                        share, 0.05,
                        "a \(bins * 50) ms dip \(Int(depth)) dB deep drew \(share) at dip bin \(offset)"
                    )
                }
            }
        }
        // The 100 ms, 20 dB dip draws the fall limit's own levels: the last
        // speech bar at -17.88 dBFS, less 7 dB for the first dip bar and 14 dB
        // for the second.
        let series = dipLevels(depth: 20, bins: 2)
        let shares = trackerShares(levels: series.levels, bottom: ownerBottom, learned: Self.ownerSpeech)
        XCTAssertEqual(shares[12], ownerShare(Self.ownerSpeech - 7), accuracy: 1e-12, "first dip bar")
        XCTAssertEqual(shares[13], ownerShare(Self.ownerSpeech - 14), accuracy: 1e-12, "second dip bar")
    }

    /// A 400 ms silence after speech reaches share 0.05 within 200 ms and
    /// leaves at least 80 percent of its interior bars there.
    ///
    /// A voice falls into a pause, so the last marks before the silence are a
    /// decay. A hard cut from full level into the same silence still reaches
    /// share 0.05 at 200 ms, because the level falls 22.8 dB from speech to
    /// the 0.05-share level at 7 dB a bar, and four of its six interior bars
    /// are then below 0.05; that is the limit of the rule, not a pass.
    func testAFourHundredMillisecondPauseReachesTheHairlineWithinTwoHundredMilliseconds() {
        let speech = Self.ownerSpeech
        let silence = WaveDynamicsMap.silenceDBFS
        var levels = [Double](repeating: speech, count: 12)
        levels.append(contentsOf: [-28.0, -36.0, -44.0])
        let pauseStart = levels.count
        levels.append(contentsOf: [Double](repeating: silence, count: 8))
        let shares = trackerShares(levels: levels, bottom: ownerBottom, learned: speech)
        let pause = Array(shares[pauseStart..<(pauseStart + 8)])
        let latency = pause.firstIndex { $0 < 0.05 }.map { Double($0 + 1) * 50 } ?? .infinity
        let interior = pause[1..<(pause.count - 1)]
        let interiorHair = interior.filter { $0 < 0.05 }.count
        let interiorFraction = Double(interiorHair) / Double(interior.count)
        print(String(
            format: "WAVE-PAUSE decay latency %.0f ms interior %d of %d %.1f%% shares %@",
            latency, interiorHair, interior.count, interiorFraction * 100,
            pause.map { String(format: "%.4f", $0) }.joined(separator: " ")
        ))
        XCTAssertLessThanOrEqual(latency, 200, "the pause reached the hairline in \(latency) ms")
        XCTAssertGreaterThanOrEqual(
            interiorFraction, 0.80,
            "the pause kept \(interiorHair) of \(interior.count) interior bars at the hairline"
        )

        var cut = [Double](repeating: speech, count: 12)
        let cutStart = cut.count
        cut.append(contentsOf: [Double](repeating: silence, count: 8))
        let cutShares = trackerShares(levels: cut, bottom: ownerBottom, learned: speech)
        let cutPause = Array(cutShares[cutStart..<(cutStart + 8)])
        let cutLatency = cutPause.firstIndex { $0 < 0.05 }.map { Double($0 + 1) * 50 } ?? .infinity
        let cutInterior = cutPause[1..<(cutPause.count - 1)]
        let cutHair = cutInterior.filter { $0 < 0.05 }.count
        print(String(
            format: "WAVE-PAUSE cut latency %.0f ms interior %d of %d shares %@",
            cutLatency, cutHair, cutInterior.count,
            cutPause.map { String(format: "%.4f", $0) }.joined(separator: " ")
        ))
        XCTAssertLessThanOrEqual(cutLatency, 200, "a cut from full level reached the hairline in \(cutLatency) ms")
        XCTAssertEqual(cutHair, 4, "the hard cut's hairline interior bars")
        XCTAssertEqual(
            cutPause[0], ownerShare(speech - WaveDynamicsMap.fallLimitDBPerBin), accuracy: 1e-12,
            "the first bar of a hard cut"
        )
    }

    /// The fall limit scales with the time since the last bin, the same step
    /// the follower takes, so a skipped bin allows a longer fall.
    func testTheFallLimitScalesWithTheElapsedBinTime() {
        let speech = Self.ownerSpeech
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: ownerBottom, learnedSpeechDBFS: speech)
        var buffer = [Double](repeating: 0, count: WaveDynamicsTracker.historyLength)
        var shares: [Int: Double] = [:]
        for tick in 0...12 {
            let mark = tick / 3
            var bins: [WaveRmsBin] = []
            if tick == 0 { bins = [bin(0, decibels: speech)] }
            if tick == 9 { bins = [bin(3, decibels: -50)] }
            let reading = WaveBinReading(stream: 1, bins: bins, completedCount: mark + 1)
            tracker.advance(writtenSamples: tick + 1, reading: reading, now: Double(tick + 1) / 60)
            if tick == 0 || tick == 9 {
                tracker.copyOrderedShares(into: &buffer)
                shares[mark] = buffer[WaveDynamicsTracker.historyLength - 1]
            }
        }
        XCTAssertEqual(shares[0] ?? .nan, ownerShare(speech), accuracy: 1e-12, "the first bin")
        // Bins 1 and 2 never arrived: bin 3 comes 150 ms after bin 0, so three
        // bins of fall are allowed, 21 dB, and the bar lands at -38.88 dBFS.
        XCTAssertEqual(
            shares[3] ?? .nan, ownerShare(speech - 3 * WaveDynamicsMap.fallLimitDBPerBin), accuracy: 1e-12,
            "the bar three bins on"
        )
    }

    /// Room noise at the owner's floor and 3 dB above it draws no bar at or
    /// above share 0.05, at 48 kHz and at 16 kHz.
    func testRoomNoiseAtTheOwnerFloorDrawsNoBarAboveTheHairline() throws {
        for (label, level) in [("floor", Self.ownerFloor), ("floor+3", Self.ownerFloor + 3)] {
            for rate in [48_000.0, 16_000.0] {
                let seed = 0xA4A4_0000_0000_0000 ^ UInt64(rate) ^ (label == "floor" ? 1 : 2)
                let audio = WaveDynamicsFixture.pinkNoise(
                    sampleRate: rate, seconds: 4, rmsDBFS: level, seed: seed
                )
                let calibration = MicrophoneCalibration(
                    noiseFloorDBFS: level,
                    peakDBFS: -3,
                    observedSamples: 1,
                    updatedAt: Date(timeIntervalSince1970: 0),
                    speechDBFS: Self.ownerSpeech
                )
                let simulation = WaveTakeSimulation(
                    audio: audio, sampleRate: rate, blockFrames: 1024, calibration: calibration
                )
                var last: WaveFrameData?
                try simulation.run { _, frame in
                    if let wave = frame.wave { last = wave }
                }
                let data = try XCTUnwrap(last, "\(label) \(rate) carried no mark series")
                XCTAssertEqual(data.mapBottomDBFS, LevelScale.gate(floor: level), accuracy: 1e-9)
                let finite = data.shares.filter { $0.isFinite }
                let above = finite.filter { $0 >= 0.05 }.count
                let maxShare = finite.max() ?? 0
                print(String(
                    format: "WAVE-FLOOR %@ %.0f Hz ticks %d maxShare %.6f aboveHairline %d",
                    label, rate, finite.count, maxShare, above
                ))
                XCTAssertGreaterThan(finite.count, 0, "\(label) \(rate) drew no ticks")
                XCTAssertEqual(
                    above, 0,
                    "\(label) \(rate) drew \(above) bars at or above the hairline, highest share \(maxShare)"
                )
            }
        }
    }

    /// At or above the slow follower and not falling, the upward-only contrast
    /// is the old two-sided contrast and the fall limit never binds, so the
    /// share is the old formula's to within 1e-12.
    func testAtOrAboveTheFollowerTheShareIsTheOldContrasts() {
        let levels: [Double] = [-44, -38, -33, -29, -26, -24, -23, -22.5, -22.5, -22, -22, -21.5, -21.5, -21]
        let shares = trackerShares(levels: levels, bottom: ownerBottom, learned: Self.ownerSpeech)
        let limit = WaveDynamicsMap.fallLimitDBPerBin * 0.05 / WaveDynamicsMap.fallLimitBinSeconds
        var slow: Double?
        var previousOld: Double?
        for (index, level) in levels.enumerated() {
            let oldContrast: Double
            if let previous = slow {
                let stepped = WaveDynamicsMap.follower(
                    previous,
                    toward: level,
                    dt: 0.05,
                    attackTau: WaveDynamicsMap.contrastAttackTau,
                    releaseTau: WaveDynamicsMap.contrastReleaseTau
                )
                slow = stepped
                oldContrast = level + WaveDynamicsMap.contrastGain * (level - stepped)
            } else {
                slow = level
                oldContrast = level
            }
            XCTAssertGreaterThanOrEqual(
                level, (slow ?? level) - 1e-12, "bin \(index) at \(level) dBFS is below the follower"
            )
            if let previous = previousOld {
                XCTAssertGreaterThanOrEqual(
                    oldContrast, previous - limit, "bin \(index) falls faster than the limit"
                )
            }
            previousOld = oldContrast
            XCTAssertEqual(
                shares[index], ownerShare(oldContrast), accuracy: 1e-12,
                "bin \(index) at \(level) dBFS"
            )
        }
    }

    /// A second take on the same tracker starts with no carried follower and no
    /// carried fall limit, however loud or quiet the first take was.
    func testASecondTakeStartsWithNoCarriedFollowerOrFallLimit() {
        let speech = Self.ownerSpeech
        // A loud first take, then a take whose first bar is far below it: a
        // carried fall limit would hold that bar up at -17 dBFS.
        var loud = WaveDynamicsTracker()
        loud.begin(windowBottomDBFS: ownerBottom, learnedSpeechDBFS: speech)
        _ = trackerShares(levels: [Double](repeating: -10, count: 12), tracker: &loud)
        loud.begin(windowBottomDBFS: ownerBottom, learnedSpeechDBFS: speech)
        let afterLoud = trackerShares(levels: [-30, -30, -30], tracker: &loud)
        XCTAssertEqual(afterLoud[0], ownerShare(-30), accuracy: 1e-12, "the second take's first bar")

        // A quiet first take, then a take whose first bar is far above it: a
        // carried follower would lift that bar against the old take's level.
        var quiet = WaveDynamicsTracker()
        quiet.begin(windowBottomDBFS: ownerBottom, learnedSpeechDBFS: speech)
        _ = trackerShares(levels: [Double](repeating: -40, count: 12), tracker: &quiet)
        quiet.begin(windowBottomDBFS: ownerBottom, learnedSpeechDBFS: speech)
        let afterQuiet = trackerShares(levels: [-20, -20, -20], tracker: &quiet)
        XCTAssertEqual(afterQuiet[0], ownerShare(-20), accuracy: 1e-12, "the second take's first bar")
    }

    // MARK: - The row over the tracker

    func testTheRowDrawsNoBarForAPendingWindowAndGrowsAMarkInOnce() throws {
        let bottom = -52.0
        let share = WaveDynamicsMap.share(decibels: -24, windowBottomDBFS: bottom)
        XCTAssertGreaterThan(share, 0.1)
        let canvas = WaveDynamicsProbe.canvas
        let tick = 3
        var shares = [Double](repeating: .nan, count: VoiceMeter.historyLength)
        var ready = [Double](repeating: .nan, count: VoiceMeter.historyLength)
        for slot in 1...3 {
            let index = shares.count - 1 - (tick - slot)
            shares[index] = share
            ready[index] = 0.05
        }
        let data = WaveFrameData(shares: shares, ready: ready, mapBottomDBFS: bottom, mapSpanDB: 36)

        func bar(at time: Double) throws -> HUDWaveform.Stretch.Bar {
            let row = WaveDynamicsRow.bars(
                data,
                phase: 0,
                time: time,
                reveal: 1,
                canvas: canvas,
                reduceMotion: false,
                sampleTick: tick
            )
            XCTAssertEqual(row.count, 1, "window 2 is pending and draws no bar")
            return try XCTUnwrap(row.first)
        }

        // Window 1 is ticks 1 to 3; at tick 3 it is the bar at rank 0.
        let start = try bar(at: 0.05)
        XCTAssertEqual(start.window, 1)
        XCTAssertEqual(start.centre, HUDWaveform.Stretch.centre(rank: 0, progress: 0, canvas: canvas))
        XCTAssertEqual(Double(start.height).bitPattern, Double(1.0).bitPattern)
        XCTAssertEqual(start.value, 0)

        var previous = Double(start.height)
        let framesToGrow = Int((WaveDynamicsRow.growSeconds * 60).rounded(.up))
        for frame in 1...framesToGrow {
            let age = Double(frame) / 60
            let height = Double(try bar(at: 0.05 + age).height)
            XCTAssertGreaterThanOrEqual(height, previous, "grow fell at \(age) s")
            XCTAssertLessThanOrEqual(height, Double(WaveDynamicsRow.height(share)) + 1e-12)
            let shown = WaveDynamicsRow.shown(share, reveal: 1)
            let expected = Double(WaveDynamicsRow.height(shown * WaveDynamicsRow.grow(age: age)))
            XCTAssertEqual(height, expected, accuracy: 1e-12, "frame \(frame)")
            previous = height
        }
        for age in [0.2, 0.25, 1.0, 10.0] {
            let held = try bar(at: 0.05 + age)
            XCTAssertEqual(
                Double(held.height).bitPattern,
                Double(WaveDynamicsRow.height(share)).bitPattern,
                "window 1 at \(age) s"
            )
            XCTAssertEqual(held.value, share)
        }
    }

    func testAMarkIsDrawnOnlyAfterItsBinArrivesAndAtItsOwnPlace() throws {
        let bottom = -52.0
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: bottom, learnedSpeechDBFS: nil)
        let plain = { (decibels: Double) in WaveDynamicsMap.share(decibels: decibels, windowBottomDBFS: bottom) }
        let canvas = WaveDynamicsProbe.canvas
        func row(of data: WaveFrameData, tick: Int, time: Double) -> [HUDWaveform.Stretch.Bar] {
            WaveDynamicsRow.bars(
                data,
                phase: 0,
                time: time,
                reveal: 1,
                canvas: canvas,
                reduceMotion: false,
                sampleTick: tick
            )
        }

        tracker.advance(writtenSamples: 1, reading: .empty, now: 0)
        tracker.advance(
            writtenSamples: 4,
            reading: WaveBinReading(stream: 1, bins: [bin(0, decibels: -30)], completedCount: 1),
            now: 0.05
        )
        let data = try XCTUnwrap(tracker.frame)
        let share0 = data.shares[orderedIndex(0, written: 4)]
        XCTAssertEqual(share0.bitPattern, plain(-30).bitPattern)
        // At tick 3 the window born on this frame (window 2, ticks 4 to 6) is
        // pending, so rank 0 draws nothing and window 0 draws one pitch back.
        let early = row(of: data, tick: 3, time: 0.30)
        XCTAssertEqual(early.map(\.window), [0])
        let first = try XCTUnwrap(early.first)
        XCTAssertEqual(first.centre, HUDWaveform.Stretch.centre(rank: 1, progress: 0, canvas: canvas))
        XCTAssertEqual(Double(first.height).bitPattern, Double(WaveDynamicsRow.height(share0)).bitPattern)

        tracker.advance(
            writtenSamples: 7,
            reading: WaveBinReading(stream: 1, bins: [bin(1, decibels: -12)], completedCount: 2),
            now: 0.10
        )
        let later = try XCTUnwrap(tracker.frame)
        // The contrast tilts the second mark above the plain level.
        let share1 = later.shares[orderedIndex(3, written: 7)]
        XCTAssertTrue(share1.isFinite)
        XCTAssertGreaterThan(share1, plain(-12))
        let grown = row(of: later, tick: 6, time: 0.35)
        XCTAssertEqual(grown.map(\.window), [1, 0])
        XCTAssertEqual(grown[0].centre, HUDWaveform.Stretch.centre(rank: 1, progress: 0, canvas: canvas))
        XCTAssertEqual(grown[1].centre, HUDWaveform.Stretch.centre(rank: 2, progress: 0, canvas: canvas))
        XCTAssertEqual(Double(grown[0].height).bitPattern, Double(WaveDynamicsRow.height(share1)).bitPattern)
        XCTAssertEqual(Double(grown[1].height).bitPattern, Double(WaveDynamicsRow.height(share0)).bitPattern)
    }

    func testStillRowsHoldThePeaksAndDrawNoPendingWindowOrGrow() {
        let canvas = WaveDynamicsProbe.canvas
        let tick = 6
        var shares = [Double](repeating: .nan, count: VoiceMeter.historyLength)
        var ready = [Double](repeating: .nan, count: VoiceMeter.historyLength)
        // Window 1 is ticks 1 to 3 at 0.4 and window 2 is ticks 4 to 6 at 0.8.
        for slot in 1...3 {
            let index = shares.count - 1 - (tick - slot)
            shares[index] = 0.4
            ready[index] = 0.02
        }
        for slot in 4...6 {
            let index = shares.count - 1 - (tick - slot)
            shares[index] = 0.8
            ready[index] = 0.10
        }
        let data = WaveFrameData(shares: shares, ready: ready, mapBottomDBFS: -52, mapSpanDB: 36)

        let still = WaveDynamicsRow.bars(
            data,
            phase: 0.4,
            time: 100,
            reveal: 1,
            canvas: canvas,
            reduceMotion: true,
            sampleTick: tick
        )
        XCTAssertEqual(still, WaveDynamicsRow.stillBars(shares: shares, reveal: 1, canvas: canvas))
        XCTAssertEqual(
            still,
            WaveDynamicsRow.bars(
                data,
                phase: 0,
                time: 0.01,
                reveal: 1,
                canvas: canvas,
                reduceMotion: true,
                sampleTick: 2
            )
        )
        XCTAssertEqual(still.map(\.window), [0, 1])
        XCTAssertEqual(still[0].centre, HUDWaveform.Stretch.centre(rank: 0, progress: 0, canvas: canvas))
        XCTAssertEqual(still[1].centre, HUDWaveform.Stretch.centre(rank: 1, progress: 0, canvas: canvas))
        XCTAssertEqual(Double(still[0].height).bitPattern, Double(WaveDynamicsRow.height(0.8)).bitPattern)
        XCTAssertEqual(Double(still[1].height).bitPattern, Double(WaveDynamicsRow.height(0.4)).bitPattern)
        // A still row has no grow: a ready time in the future changes nothing.
        var future = data
        for index in ready.indices where ready[index].isFinite {
            future.ready[index] = 1_000
        }
        let futureStill = WaveDynamicsRow.bars(
            future,
            phase: 0.4,
            time: 0,
            reveal: 1,
            canvas: canvas,
            reduceMotion: true,
            sampleTick: tick
        )
        XCTAssertEqual(futureStill, still)

        // The moving row draws the two marks and no pending window, and its
        // heights are the shares grown in.
        let moving = WaveDynamicsRow.bars(
            data,
            phase: 0,
            time: 0.35,
            reveal: 1,
            canvas: canvas,
            reduceMotion: false,
            sampleTick: tick
        )
        XCTAssertEqual(moving.map(\.window), [2, 1])
        XCTAssertEqual(Double(moving[0].height).bitPattern, Double(WaveDynamicsRow.height(0.8)).bitPattern)
        XCTAssertEqual(Double(moving[1].height).bitPattern, Double(WaveDynamicsRow.height(0.4)).bitPattern)
        XCTAssertEqual(moving[0].centre, HUDWaveform.Stretch.centre(rank: 0, progress: 0, canvas: canvas))
        XCTAssertEqual(moving[1].centre, HUDWaveform.Stretch.centre(rank: 1, progress: 0, canvas: canvas))

        let revealed = WaveDynamicsRow.bars(
            data,
            phase: 0,
            time: 0.35,
            reveal: 0.5,
            canvas: canvas,
            reduceMotion: false,
            sampleTick: tick
        )
        XCTAssertEqual(
            Double(revealed[0].height).bitPattern,
            Double(WaveDynamicsRow.height(WaveDynamicsRow.shown(0.8, reveal: 0.5))).bitPattern
        )
        XCTAssertEqual(
            Double(revealed[1].height).bitPattern,
            Double(WaveDynamicsRow.height(WaveDynamicsRow.shown(0.4, reveal: 0.5))).bitPattern
        )
    }

    func testARowWithNoTapReadsItsHistoryAsMarksAlreadyGrownIn() {
        var history = [Double](repeating: 0, count: VoiceMeter.historyLength)
        for index in history.indices {
            history[index] = max(0, min(1, 0.2 + 0.7 * Double(index) / Double(history.count)))
        }
        let data = WaveDynamicsRow.shares(fromHistory: history)
        XCTAssertEqual(data.shares, history)
        XCTAssertEqual(data.ready.count, history.count)
        XCTAssertTrue(data.ready.allSatisfy { $0 == -.infinity })
        XCTAssertEqual(data.mapBottomDBFS, LevelScale.fixedWindow.bottomDBFS)
        XCTAssertEqual(data.mapSpanDB, WaveDynamicsMap.spanDB)
        let canvas = WaveDynamicsProbe.canvas
        let fromHistory = WaveDynamicsRow.bars(
            history: history,
            phase: 0.3,
            time: 4,
            reveal: 1,
            canvas: canvas,
            reduceMotion: false,
            sampleTick: 240
        )
        let fromData = WaveDynamicsRow.bars(
            data,
            phase: 0.3,
            time: 4,
            reveal: 1,
            canvas: canvas,
            reduceMotion: false,
            sampleTick: 240
        )
        XCTAssertEqual(fromHistory, fromData)
        XCTAssertFalse(fromHistory.isEmpty)
        for bar in fromHistory {
            XCTAssertFalse(bar.value.isNaN)
            XCTAssertEqual(Double(bar.height), Double(WaveDynamicsRow.height(bar.value)), accuracy: 1e-12)
            XCTAssertLessThanOrEqual(bar.value, 1)
        }
    }

    // MARK: - End to end properties

    func testLouderSteadyInputNeverDrawsShorter() {
        var generator = SplitMix64(seed: 21)
        for _ in 0..<500 {
            let bottom = -90 + 60 * generator.nextDouble()
            let start = bottom + WaveDynamicsMap.offsetDB - 4
            let levels = (0..<8).map { start + Double($0) * 4 }
            var heights: [Double] = []
            for level in levels {
                let share = WaveDynamicsMap.share(decibels: level, windowBottomDBFS: bottom)
                heights.append(WaveDynamicsProbe.height(share: share))
            }
            for index in 1..<heights.count {
                XCTAssertGreaterThanOrEqual(heights[index], heights[index - 1])
            }
        }
    }

    func testAnAllZeroTakeDrawsOnlyTheHairline() throws {
        let rate = 48_000.0
        let silence = [Float](repeating: 0, count: Int(rate * 0.5))
        let simulation = WaveTakeSimulation(audio: silence, sampleRate: rate, blockFrames: 1024)
        var observed = 0
        var drawn = 0
        try simulation.run { _, frame in
            observed += 1
            XCTAssertTrue(frame.history.allSatisfy { $0 == 0 })
            for bar in WaveDynamicsProbe.row(of: frame) {
                drawn += 1
                XCTAssertEqual(
                    Double(bar.height).bitPattern,
                    Double(1.0).bitPattern,
                    "window \(bar.window) at frame \(observed)"
                )
            }
            if let data = frame.wave {
                XCTAssertTrue(data.shares.allSatisfy { $0.isNaN || $0 == 0 }, "a mark carried a share in silence")
                XCTAssertTrue(data.mapSpanDB == WaveDynamicsMap.spanDB)
            }
        }
        XCTAssertGreaterThan(observed, 0)
        XCTAssertGreaterThan(drawn, 0, "the silent take drew no bar at all")
    }
}
