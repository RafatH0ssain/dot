import DotCore
import Foundation
import os

/// One completed 50 ms RMS bin of the audio tap's stream.
struct WaveRmsBin: Sendable, Equatable {
    /// The bin's index on its tap stream's clock, counted from the stream's
    /// first frame.
    var index: Int
    /// The bin's RMS, in dBFS.
    var decibels: Double
    /// The stream frame just past the bin's last frame.
    var endFrame: Int
    /// How many frames the bin covers.
    var frames: Int
    /// The device rate the frames were measured at.
    var sampleRate: Double

    /// How long the bin covers, in seconds.
    var duration: Double { Double(frames) / max(sampleRate, 1) }
}

/// What the tap publishes about its 50 ms RMS bins for one read.
struct WaveBinReading: Sendable, Equatable {
    /// Which tap stream the bins belong to, or `0` when no tap is running.
    ///
    /// Every accumulator has its own number, so a reader can tell a rebuilt
    /// tap from bins of the stream it has already paired.
    var stream: Int = 0
    /// The bins completed, oldest first.
    var bins: [WaveRmsBin] = []
    /// How many 50 ms bins the stream has completed so far.
    var completedCount: Int = 0

    static let empty = WaveBinReading()
}

/// The tap's 50 ms RMS bins, accumulated inside the sample walk.
///
/// The accumulator is confined to the audio thread of the tap processor that
/// owns it. It receives the same sum of squares the level measurement already
/// computes for every frame, so the bins cost no second pass over the samples;
/// its storage is allocated once when the processor is built and nothing in
/// ``AudioSpectrumFrame/measureAndBins(mono:sampleRate:accumulator:)``
/// allocates or takes a lock.
final class WaveBinAccumulator: @unchecked Sendable {
    /// How many completed bins the ring holds: 1.6 s of audio at twenty bins a
    /// second.
    static let capacity = 32
    /// How long one bin is, in seconds.
    static let binSeconds: Double = 0.05

    /// The number no stream uses, so a reading without a tap is never a stream.
    private static let streamNumbers = OSAllocatedUnfairLock(initialState: 0)

    /// This stream's number, unique across the process's tap streams.
    let stream: Int

    private let indices: UnsafeMutablePointer<Int>
    private let decibels: UnsafeMutablePointer<Double>
    private let endFrames: UnsafeMutablePointer<Int>
    private let frames: UnsafeMutablePointer<Int>
    private let rates: UnsafeMutablePointer<Double>

    /// The device rate the bins are measured at.
    private var rate: Double = 0
    /// How many frames one bin covers at ``rate``.
    private(set) var binFrames: Int = 1
    /// Frames in the filling bin.
    private(set) var fill = 0
    /// Sum of squares in the filling bin.
    private(set) var sumSq: Double = 0
    /// Frames seen so far on the stream.
    private(set) var cursorFrame = 0
    /// Bins completed so far on the stream.
    private(set) var completedCount = 0

    /// Creates an accumulator for a device rate.
    init(sampleRate: Double) {
        stream = Self.streamNumbers.withLock { next in
            next += 1
            return next
        }
        indices = .allocate(capacity: Self.capacity)
        decibels = .allocate(capacity: Self.capacity)
        endFrames = .allocate(capacity: Self.capacity)
        frames = .allocate(capacity: Self.capacity)
        rates = .allocate(capacity: Self.capacity)
        rate = sampleRate
        binFrames = Self.frames(for: sampleRate)
    }

    deinit {
        indices.deallocate()
        decibels.deallocate()
        endFrames.deallocate()
        frames.deallocate()
        rates.deallocate()
    }

    /// How many frames one 50 ms bin covers at a rate.
    static func frames(for sampleRate: Double) -> Int {
        max(1, Int((binSeconds * sampleRate).rounded()))
    }

    /// Fixes the bin length from the first buffer of a stream.
    func prepare(sampleRate: Double) {
        guard cursorFrame == 0, sampleRate != rate else { return }
        rate = sampleRate
        binFrames = Self.frames(for: sampleRate)
    }

    /// Adds one completed bin to the ring.
    func complete(sumSq: Double, endFrame: Int) {
        let slot = completedCount % Self.capacity
        let level = Self.decibels(sumSq: sumSq, frames: binFrames)
        indices[slot] = completedCount
        decibels[slot] = level
        endFrames[slot] = endFrame
        frames[slot] = binFrames
        rates[slot] = rate
        completedCount += 1
    }

    /// The bin at a completed index, while the ring still holds it.
    func bin(at index: Int) -> WaveRmsBin {
        let slot = index % Self.capacity
        return WaveRmsBin(
            index: indices[slot],
            decibels: decibels[slot],
            endFrame: endFrames[slot],
            frames: frames[slot],
            sampleRate: rates[slot]
        )
    }

    /// A sum of squares as dBFS.
    static func decibels(sumSq: Double, frames: Int) -> Double {
        guard frames > 0, sumSq > 0 else { return -.infinity }
        return 10 * log10(sumSq / Double(frames))
    }
}

extension WaveBinAccumulator {
    /// Keeps the filling bin's working state the sample walk carried in its
    /// own locals, so the walk touches no property on every frame.
    func store(fill: Int, sumSq: Double, cursorFrame: Int) {
        self.fill = fill
        self.sumSq = sumSq
        self.cursorFrame = cursorFrame
    }
}

extension AudioSpectrumFrame {
    /// Measures the level and the bands of one buffer exactly as
    /// ``measure(mono:sampleRate:)`` does, and folds the same samples into the
    /// 50 ms RMS bins of the Wave row in the same pass.
    ///
    /// Every accumulator and the order of every addition are the shipped
    /// measurement's, so the level and the bands are the same numbers to the
    /// bit. The bins are the only addition: each frame's square joins the
    /// frame's bin, a full bin is handed to `accumulator`, and the partial bin
    /// carries across buffers on the accumulator. The two walks are held
    /// bit-equal by the Wave tests; the shipped `measure` stays as it is so
    /// every other style keeps its own measurement untouched.
    ///
    /// - Parameters:
    ///   - mono: the down-mixed samples of one buffer.
    ///   - sampleRate: the rate the samples were recorded at.
    ///   - accumulator: the tap's bin accumulator, owned by this stream.
    /// - Returns: the level and the bands, the same measure `measure` gives.
    static func measureAndBins(
        mono: [Float],
        sampleRate: Double,
        accumulator: WaveBinAccumulator
    ) -> Measure {
        let n = mono.count
        // A buffer under sixteen frames never reaches the tap and the shipped
        // measure gives up on it before the walk; the bins do not see it.
        guard n >= 16 else { return Measure(level: 0, frame: .zero) }
        accumulator.prepare(sampleRate: sampleRate)
        let binFrames = accumulator.binFrames
        var fill = accumulator.fill
        var binSum = accumulator.sumSq
        var cursor = accumulator.cursorFrame

        var sumSq: Double = 0
        var lowState: Double = 0
        var midLowState: Double = 0
        var lowSq: Double = 0
        var midLowSq: Double = 0
        var midHighSq: Double = 0
        var highSq: Double = 0
        var zeroCrossings = 0
        var prevSample = Double(mono[0])

        let dt = 1.0 / max(8000.0, sampleRate)
        let alphaLow = min(0.85, max(0.02, (2.0 * .pi * 280.0 * dt) / (1.0 + 2.0 * .pi * 280.0 * dt)))
        let alphaMid = min(0.92, max(0.05, (2.0 * .pi * 850.0 * dt) / (1.0 + 2.0 * .pi * 850.0 * dt)))

        for i in 0..<n {
            let x = Double(mono[i])
            let square = x * x
            sumSq += square

            lowState += alphaLow * (x - lowState)
            midLowState += alphaMid * (x - midLowState)

            let bandChest = lowState
            let bandVowel = midLowState - lowState
            let bandFormant = x - midLowState
            let diff1 = x - prevSample

            lowSq += bandChest * bandChest
            midLowSq += bandVowel * bandVowel
            midHighSq += bandFormant * bandFormant
            highSq += diff1 * diff1

            if (x >= 0 && prevSample < 0) || (x < 0 && prevSample >= 0) {
                zeroCrossings += 1
            }
            prevSample = x

            binSum += square
            fill += 1
            cursor += 1
            if fill == binFrames {
                accumulator.complete(sumSq: binSum, endFrame: cursor)
                fill = 0
                binSum = 0
            }
        }
        accumulator.store(fill: fill, sumSq: binSum, cursorFrame: cursor)

        let invN = 1.0 / Double(n)
        let totalRMS = sqrt(sumSq * invN)
        guard totalRMS > 0.0008 else { return Measure(level: totalRMS, frame: .zero) }

        func mapBand(_ rms: Double, gain: Double) -> Double {
            let boosted = rms * gain
            guard boosted > 0.00005 else { return 0 }
            let db = 20.0 * log10(boosted)
            let norm = (db - (-60.0)) / (0.0 - (-60.0))
            return min(1.0, max(0.0, norm))
        }

        let zcr = Double(zeroCrossings) * invN * (sampleRate / 16000.0)
        let sibilanceBoost = min(1.6, max(0.8, zcr * 2.2))

        let b0 = mapBand(sqrt(highSq * invN), gain: 1.5 * sibilanceBoost)
        let b1 = mapBand(sqrt(midHighSq * invN), gain: 1.25)
        let b2 = mapBand(sqrt((midLowSq + midHighSq) * 0.6 * invN), gain: 1.05)
        let b3 = mapBand(sqrt(midLowSq * invN), gain: 1.15)
        let b4 = mapBand(sqrt(lowSq * invN), gain: 1.0)

        return Measure(
            level: totalRMS,
            frame: AudioSpectrumFrame(bands: (b0, b1, b2, b3, b4))
        )
    }
}
