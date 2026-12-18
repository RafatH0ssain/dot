import AVFoundation
import CoreGraphics
import DotCore
import Foundation
import XCTest
@testable import Dot

/// The audio a simulated take is fed with.
enum WaveDynamicsFixture {
    /// Where the speech take the evidence is measured on lives.
    static let speechPath = "/Users/anandlo/Developer/dot-r17/notes/wave-creative/dynamics/wave-speech.aiff"

    struct Decoded {
        let samples: [Float]
        let sampleRate: Double
    }

    /// Decodes the speech file to mono float samples at its own rate.
    static func decodeSpeech(_ path: String = speechPath) throws -> Decoded {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        let length = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length) else {
            throw NSError(domain: "WaveDynamicsFixture", code: 1)
        }
        try file.read(into: buffer)
        let frames = Int(buffer.frameLength)
        let channels = Int(format.channelCount)
        var mono = [Float](repeating: 0, count: frames)
        if let data = buffer.floatChannelData {
            if channels == 1 {
                mono.withUnsafeMutableBufferPointer { destination in
                    destination.baseAddress?.update(from: data[0], count: frames)
                }
            } else {
                for channel in 0..<channels {
                    for frame in 0..<frames {
                        mono[frame] += data[channel][frame] / Float(channels)
                    }
                }
            }
        }
        return Decoded(samples: mono, sampleRate: format.sampleRate)
    }

    /// The input block's buffer and fed flag. `AVAudioConverter` calls the
    /// block synchronously on the calling thread during `convert`, so the
    /// state never crosses threads and `@unchecked Sendable` is safe.
    private final class ResamplerInput: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        var fed = false

        init(buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }
    }

    /// Resamples mono float samples to another rate with `AVAudioConverter`.
    static func resampled(_ samples: [Float], from sourceRate: Double, to targetRate: Double) throws -> [Float] {
        guard sourceRate != targetRate else { return samples }
        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceRate,
            channels: 1,
            interleaved: false
        ), let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw NSError(
                domain: "WaveDynamicsFixture",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "cannot convert \(sourceRate) Hz to \(targetRate) Hz"]
            )
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let inputChannel = input.floatChannelData?[0] else {
            throw NSError(domain: "WaveDynamicsFixture", code: 3)
        }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                inputChannel.update(from: base, count: samples.count)
            }
        }
        let state = ResamplerInput(buffer: input)
        var output: [Float] = []
        output.reserveCapacity(Int(Double(samples.count) * targetRate / sourceRate) + 4096)
        var calls = 0
        while calls < 10_000 {
            calls += 1
            guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 16_384) else { break }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, outStatus in
                if state.fed {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                state.fed = true
                outStatus.pointee = .haveData
                return state.buffer
            }
            if status == .error {
                throw error ?? NSError(domain: "WaveDynamicsFixture", code: 4)
            }
            if out.frameLength > 0, let channel = out.floatChannelData?[0] {
                output.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
            }
            if status == .endOfStream { break }
            if status == .inputRanDry, out.frameLength == 0 { break }
            if status == .haveData, out.frameLength == 0 { break }
        }
        return output
    }

    /// Applies a digital gain and clips to full scale.
    static func gained(_ samples: [Float], decibels: Double) -> [Float] {
        guard decibels != 0 else { return samples }
        let gain = Float(pow(10, decibels / 20))
        return samples.map { max(-1, min(1, $0 * gain)) }
    }

    /// What the recorder's own path measures and the calibration book learns
    /// from one simulated take.
    struct LearnedCalibration {
        let observation: MicrophoneObservation
        let calibration: MicrophoneCalibration
        let samples: Int
        let peakDBFS: Double
    }

    /// Runs a simulated take through the recorder's 16 kHz resampler, its
    /// peak measure and the real calibration observation and folding.
    static func learnedCalibration(
        audio: [Float],
        sampleRate: Double,
        blockFrames: Int,
        deviceUID: String = "simulated-input"
    ) throws -> LearnedCalibration {
        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(
                domain: "WaveDynamicsFixture",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "cannot build an input format at \(sampleRate) Hz"]
            )
        }
        let resampler = try Resampler(inputFormat: inputFormat)
        var samples: [Int16] = []
        samples.reserveCapacity(Int(Double(audio.count) * 16_000 / sampleRate) + 4096)
        var index = 0
        while index < audio.count {
            let end = min(index + blockFrames, audio.count)
            samples.append(contentsOf: try resampler.convert(
                monoSamples: Array(audio[index..<end]),
                sampleRate: sampleRate
            ))
            index = end
        }
        samples.append(contentsOf: try resampler.flush())
        let peak = AudioLevel.peakDBFS(samples: samples)
        guard let learned = stopCalibrationLearning(
            samples: samples,
            peakDBFS: peak,
            deviceUID: deviceUID,
            book: [:],
            at: Date(timeIntervalSince1970: 0)
        ), let entry = MicrophoneCalibrationBook.calibration(for: deviceUID, in: learned.book) else {
            throw NSError(
                domain: "WaveDynamicsFixture",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "the calibration code learned nothing from the simulated take"]
            )
        }
        return LearnedCalibration(
            observation: learned.observation,
            calibration: entry,
            samples: samples.count,
            peakDBFS: peak
        )
    }

    /// The bottom of the meter's window as the app computes it for a take:
    /// the meter set to the take's calibration and seeded with its floor.
    static func appWindowBottom(calibration: MicrophoneCalibration?) -> Double {
        let meter = VoiceMeter()
        meter.setCalibration(calibration)
        meter.seed(floor: calibration?.noiseFloorDBFS)
        return meter.waveWindowBottomDBFS
    }

    /// The per-take map the row draws on, from the app's own bottom computation
    /// and the input's learned speech level.
    static func mapSummary(
        calibration: MicrophoneCalibration?,
        takeFloorDBFS: Double? = nil
    ) -> WaveMapSummary {
        let bottom = appWindowBottom(calibration: calibration)
        let speech = calibration?.speechDBFS
        return WaveMapSummary(
            learnedSpeechDBFS: speech,
            windowBottomDBFS: bottom,
            topDBFS: speech.map { $0 + WaveDynamicsMap.speechHeadroomDB },
            spanDB: WaveDynamicsMap.spanDB(learnedSpeechDBFS: speech, windowBottomDBFS: bottom),
            takeFloorDBFS: takeFloorDBFS,
            calibration: calibration
        )
    }

    /// A steady sine.
    static func steadyTone(
        sampleRate: Double,
        seconds: Double,
        rmsDBFS: Double,
        frequency: Double = 1000
    ) -> [Float] {
        let amplitude = sqrt(2) * pow(10, rmsDBFS / 20)
        let count = Int((seconds * sampleRate).rounded())
        return (0..<count).map { index in
            Float(amplitude * sin(2 * .pi * frequency * Double(index) / sampleRate))
        }
    }

    /// A room tone: pink noise from Paul Kellet's seven poles over a SplitMix64
    /// white stream, scaled so its RMS over the array is `rmsDBFS`. The same
    /// seed gives the same samples on every run.
    static func pinkNoise(
        sampleRate: Double,
        seconds: Double,
        rmsDBFS: Double,
        seed: UInt64
    ) -> [Float] {
        let count = Int((seconds * sampleRate).rounded())
        var generator = SplitMix64(seed: seed)
        var b0 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0, b4 = 0.0, b5 = 0.0, b6 = 0.0
        var out = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let white = generator.nextDouble() * 2 - 1
            b0 = 0.99886 * b0 + white * 0.0555179
            b1 = 0.99332 * b1 + white * 0.0750759
            b2 = 0.96900 * b2 + white * 0.1538520
            b3 = 0.86650 * b3 + white * 0.3104856
            b4 = 0.55000 * b4 + white * 0.5329522
            b5 = -0.7616 * b5 - white * 0.0168980
            let pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362
            b6 = white * 0.115926
            out[index] = Float(pink)
        }
        var sum = 0.0
        for value in out {
            let v = Double(value)
            sum += v * v
        }
        let rms = (sum / Double(max(count, 1))).squareRoot()
        let gain = rms > 0 ? pow(10, rmsDBFS / 20) / rms : 0
        return out.map { Float(Double($0) * gain) }
    }

    /// A sine whose amplitude swings at `modulationHz` from full scale to
    /// zero, its peak RMS at `peakRMSDBFS`.
    static func amplitudeModulatedTone(
        sampleRate: Double,
        seconds: Double,
        peakRMSDBFS: Double,
        modulationHz: Double = 4,
        carrier: Double = 1000
    ) -> [Float] {
        let amplitude = sqrt(2) * pow(10, peakRMSDBFS / 20)
        let count = Int((seconds * sampleRate).rounded())
        return (0..<count).map { index in
            let t = Double(index) / sampleRate
            let envelope = 0.5 + 0.5 * cos(2 * .pi * modulationHz * t)
            return Float(amplitude * envelope * sin(2 * .pi * carrier * t))
        }
    }

    /// One phrase of the synthesized Step B take.
    private struct SyntheticPhrase {
        let start: Double
        let duration: Double
        let frequency: Double
        let modulationHz: Double
        let peakRMSDBFS: Double
    }

    /// A deterministic speech-like take of the owner speech's length, for the
    /// Step B test on machines without the owner's audio fixture: ten harmonic
    /// phrases with syllable-rate envelope swings at varied levels over a
    /// -58 dBFS white-noise bed. Every value is fixed by the code.
    static func syntheticSpeech(sampleRate: Double = 48_000, seconds: Double = 27.65) -> Decoded {
        let count = Int((seconds * sampleRate).rounded())
        var samples = [Float](repeating: 0, count: count)
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        let bedAmplitude = pow(10, -58.0 / 20) * sqrt(3)
        for index in 0..<count {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let unit = Double(seed >> 11) / 9_007_199_254_740_992.0
            samples[index] = Float((unit * 2 - 1) * bedAmplitude)
        }
        let phrases: [SyntheticPhrase] = [
            SyntheticPhrase(start: 0.90, duration: 1.60, frequency: 140, modulationHz: 4.1, peakRMSDBFS: -15.0),
            SyntheticPhrase(start: 2.90, duration: 2.40, frequency: 165, modulationHz: 4.6, peakRMSDBFS: -17.0),
            SyntheticPhrase(start: 5.65, duration: 1.10, frequency: 185, modulationHz: 5.0, peakRMSDBFS: -14.5),
            SyntheticPhrase(start: 7.55, duration: 2.80, frequency: 150, modulationHz: 4.3, peakRMSDBFS: -18.0),
            SyntheticPhrase(start: 10.65, duration: 1.70, frequency: 175, modulationHz: 4.8, peakRMSDBFS: -16.0),
            SyntheticPhrase(start: 13.00, duration: 2.20, frequency: 130, modulationHz: 4.0, peakRMSDBFS: -19.0),
            SyntheticPhrase(start: 15.65, duration: 1.90, frequency: 160, modulationHz: 4.5, peakRMSDBFS: -15.5),
            SyntheticPhrase(start: 18.15, duration: 3.00, frequency: 195, modulationHz: 5.2, peakRMSDBFS: -14.0),
            SyntheticPhrase(start: 21.55, duration: 2.00, frequency: 145, modulationHz: 4.2, peakRMSDBFS: -17.5),
            SyntheticPhrase(start: 24.05, duration: 2.60, frequency: 170, modulationHz: 4.9, peakRMSDBFS: -16.5),
        ]
        // The three-harmonic carrier has RMS sqrt(1.3125 / 2) before scaling.
        let harmonicScale = sqrt(2.0 / 1.3125)
        for phrase in phrases {
            let first = max(0, Int((phrase.start * sampleRate).rounded()))
            let last = min(count, Int(((phrase.start + phrase.duration) * sampleRate).rounded()))
            guard first < last else { continue }
            let level = pow(10, phrase.peakRMSDBFS / 20)
            for index in first..<last {
                let t = Double(index - first) / sampleRate
                let swing = 0.5 + 0.5 * sin(2 * .pi * phrase.modulationHz * t - .pi / 2)
                let envelope = 0.15 + 0.85 * swing
                let phase = 2 * .pi * phrase.frequency * t
                let carrier = sin(phase) + 0.5 * sin(2 * phase) + 0.25 * sin(3 * phase)
                samples[index] += Float(level * envelope * harmonicScale * carrier)
            }
        }
        return Decoded(samples: samples, sampleRate: sampleRate)
    }

    /// The reference 50 ms bins of the ungained audio: RMS in dBFS and whether
    /// every frame is exactly zero.
    static func referenceBins(
        _ audio: [Float],
        sampleRate: Double,
        count: Int
    ) -> (decibels: [Double], silent: [Bool]) {
        let binFrames = WaveBinAccumulator.frames(for: sampleRate)
        var decibels: [Double] = []
        var silent: [Bool] = []
        decibels.reserveCapacity(count)
        silent.reserveCapacity(count)
        for bin in 0..<count {
            let start = bin * binFrames
            guard start < audio.count else {
                decibels.append(-.infinity)
                silent.append(true)
                continue
            }
            let end = min(start + binFrames, audio.count)
            var sum: Double = 0
            var allZero = true
            for index in start..<end {
                let sample = audio[index]
                let value = Double(sample)
                sum += value * value
                if sample != 0 { allZero = false }
            }
            let frames = end - start
            decibels.append(frames > 0 && sum > 0 ? 10 * log10(sum / Double(frames)) : -.infinity)
            silent.append(allZero)
        }
        return (decibels, silent)
    }
}

/// What one simulated take produced.
struct WaveTakeOutcome {
    let frames: Int
    let blocksDelivered: Int
    let completedBins: Int
    /// The measured RMS of every completed bin, in dBFS, in the order the
    /// accumulator completed them.
    let measuredDBFS: [Double]
    /// The map bottom the frames carried in their frame data.
    let mapBottomDBFS: Double?
    /// The map span the frames carried in their frame data.
    let mapSpanDB: Double?
}

/// Drives the real `VisualizerFrameProducer` at 60 Hz over a simulated tap
/// stream.
///
/// Audio is cut into blocks of `blockFrames` at the device rate and each block
/// is handed to `AudioSpectrumFrame.measureAndBins` with the real bin
/// accumulator at the frame time its last frame's audio has arrived. The
/// reading a frame sees is the latest block's level and bands; the bins are
/// served from the accumulator's ring through the same stream and cursor rule
/// `Recorder.visualizerReader` hands the producer for a real tap.
struct WaveTakeSimulation {
    let audio: [Float]
    let sampleRate: Double
    let blockFrames: Int
    let frames: Int
    /// The calibration book entry the take's input has, or `nil` for a first
    /// take on an uncalibrated input.
    let calibration: MicrophoneCalibration?

    init(
        audio: [Float],
        sampleRate: Double,
        blockFrames: Int,
        calibration: MicrophoneCalibration? = nil
    ) {
        self.audio = audio
        self.sampleRate = sampleRate
        self.blockFrames = blockFrames
        self.calibration = calibration
        self.frames = Int((Double(audio.count) / sampleRate + 1e-9) * 60)
    }

    /// The bins a reader is owed from a stream cursor, exactly as
    /// `Recorder.CapturePublication.takeWaveBins` answers it.
    static func takeWaveBins(
        from accumulator: WaveBinAccumulator,
        stream: Int?,
        after index: Int?
    ) -> WaveBinReading {
        let completed = accumulator.completedCount
        let oldest = max(0, completed - WaveBinAccumulator.capacity)
        let first: Int
        if stream == accumulator.stream, let index {
            first = max(index, oldest)
        } else {
            first = oldest
        }
        guard first < completed else {
            return WaveBinReading(stream: accumulator.stream, bins: [], completedCount: completed)
        }
        var bins: [WaveRmsBin] = []
        bins.reserveCapacity(completed - first)
        for index in first..<completed {
            bins.append(accumulator.bin(at: index))
        }
        return WaveBinReading(stream: accumulator.stream, bins: bins, completedCount: completed)
    }

    @discardableResult
    func run(observe: (Int, VisualizerFrame) throws -> Void) throws -> WaveTakeOutcome {
        var config = VisualizerPresenterConfig()
        config.take = 1
        config.boundsSize = CGSize(width: 323.5, height: 26)
        config.backingScale = 2
        config.visualizer = .stretch
        config.material = .black
        config.visible = true
        config.isRecording = true
        config.revealTarget = 1
        config.highlight = true
        config.calibration = calibration

        let producer = VisualizerFrameProducer()
        let accumulator = WaveBinAccumulator(sampleRate: sampleRate)
        var latestLevel = 0.0
        var latestSpectrum = AudioSpectrumFrame.zero
        var blockIndex = 0
        let totalFrames = audio.count
        let totalBlocks = (totalFrames + blockFrames - 1) / blockFrames
        var measuredDBFS: [Double] = []
        var mapBottomDBFS: Double?
        var mapSpanDB: Double?

        for frameIndex in 0..<frames {
            let now = Double(frameIndex + 1) / 60.0
            while blockIndex < totalBlocks {
                let endFrame = min((blockIndex + 1) * blockFrames, totalFrames)
                let endTime = Double(endFrame) / sampleRate
                if endTime > now + 1e-9 { break }
                let start = blockIndex * blockFrames
                let block = Array(audio[start..<endFrame])
                let before = accumulator.completedCount
                let measure = AudioSpectrumFrame.measureAndBins(
                    mono: block,
                    sampleRate: sampleRate,
                    accumulator: accumulator
                )
                latestLevel = measure.level
                latestSpectrum = measure.frame
                if accumulator.completedCount > before {
                    for index in before..<accumulator.completedCount {
                        measuredDBFS.append(accumulator.bin(at: index).decibels)
                    }
                }
                blockIndex += 1
            }
            let reading = VisualizerAudioReading(level: latestLevel, spectrum: latestSpectrum)
            guard let frame = producer.step(
                now: now,
                config: config,
                read: { reading },
                readBins: { stream, index in
                    Self.takeWaveBins(from: accumulator, stream: stream, after: index)
                }
            ) else {
                throw NSError(domain: "WaveTakeSimulation", code: 1)
            }
            if let data = frame.wave {
                mapBottomDBFS = data.mapBottomDBFS
                mapSpanDB = data.mapSpanDB
            }
            try observe(frameIndex, frame)
        }
        return WaveTakeOutcome(
            frames: frames,
            blocksDelivered: blockIndex,
            completedBins: accumulator.completedCount,
            measuredDBFS: measuredDBFS,
            mapBottomDBFS: mapBottomDBFS,
            mapSpanDB: mapSpanDB
        )
    }
}

/// The row functions a measurement reads, called as the renderer calls them.
enum WaveDynamicsProbe {
    static let canvas: CGFloat = 323.5
    /// The 24 pt reach minus the 1 pt hairline: height = 1 + 23 share.
    static let reach: Double = 23

    /// The bars one frame draws, read the way `VisualizerCGRenderer.drawStretch`
    /// reads them: the frame's mark series when the take had a tap, its history
    /// otherwise.
    static func row(of frame: VisualizerFrame, canvas: CGFloat = canvas) -> [HUDWaveform.Stretch.Bar] {
        WaveDynamicsRow.bars(
            frame.wave ?? WaveDynamicsRow.shares(fromHistory: frame.history),
            phase: frame.phase,
            time: frame.effectiveTime,
            reveal: frame.shownReveal,
            canvas: canvas,
            reduceMotion: frame.reduceMotion,
            sampleTick: frame.spectrumHistory.last?.sample
        )
    }

    /// The drawn height, in points, of a final share.
    static func height(share: Double) -> Double {
        Double(WaveDynamicsRow.height(share))
    }

    /// The share a drawn height stands for: `(height - 1) / 23`.
    static func share(fromHeight height: Double) -> Double {
        (height - 1) / reach
    }

    /// The dBFS at which the shipped meter's level first passes 0.03 on the
    /// fixed window: the speech floor every take's marks are classified by.
    static let speechThresholdDBFS: Double = {
        var low = -70.0
        var high = 0.0
        for _ in 0..<80 {
            let mid = (low + high) / 2
            if LevelScale.level(decibels: mid, window: LevelScale.fixedWindow) > 0.03 {
                high = mid
            } else {
                low = mid
            }
        }
        return high
    }()
}

/// The origin/main Wave row, kept in the tests as the Current baseline the new
/// row is measured against.
///
/// It is the shipped algorithm of `origin/main` verbatim, with a bar type of
/// its own so no app code can reach it: the response curve, the 24-tick edge
/// spring over `edgeOffset`, the live edge bar and the rank-zero settle.
enum WaveCurrentRow {
    struct Bar: Equatable {
        let window: Int
        let centre: CGFloat
        let width: CGFloat
        let height: CGFloat
        let ink: Double
        let value: Double
        let isLive: Bool
    }

    static let windowTicks = 3
    static let springTicks = 24
    static let springFrequency: Double = 6.0
    static let springDamping: Double = 0.62
    static let springSubSteps = 12
    static let springCeiling: Double = 1.06
    static let stillHold = 12
    static let boundaryTolerance = 1e-9
    static let barWidth: CGFloat = 2.0
    static let gap: CGFloat = 1.6
    static let pitch: CGFloat = barWidth + gap
    static let rightInset: CGFloat = 2.0
    static let minHeight: CGFloat = 1.0
    static let maxHeight: CGFloat = 24.0
    static let responseExponent: Double = 1.70
    static let fadeStart: Double = 0
    static let fadeEnd: Double = 0.55
    static let floorInk: Double = 0.16
    static let floorWidthShare: CGFloat = 0.70
    static let tipInk: Double = 0.85

    static func newestSample(at time: Double, phase: Double) -> Int {
        Int((time * VisualizerMath.sampleRate - min(max(phase, 0), 1) + boundaryTolerance).rounded(.down))
    }

    static func arrived(_ tick: Int) -> Int {
        let remainder = tick % windowTicks
        return remainder < 0 ? remainder + windowTicks : remainder
    }

    static func closedWindows(_ tick: Int) -> Int {
        Int((Double(tick) / Double(windowTicks)).rounded(.down))
    }

    static func progress(tick: Int, phase: Double) -> Double {
        (Double(arrived(tick)) + min(max(phase, 0), 1)) / Double(windowTicks)
    }

    static func edgeOffset(back: Int, arrived: Int) -> Int {
        let shift = (arrived - back % windowTicks) % windowTicks
        return back + (shift < 0 ? shift + windowTicks : shift)
    }

    static func centre(rank: Int, progress: Double, canvas: CGFloat) -> CGFloat {
        (canvas - rightInset) - (CGFloat(rank) + 1 + CGFloat(progress)) * pitch
    }

    static func isVisible(centre: CGFloat) -> Bool {
        centre > -barWidth
    }

    static func age(centre: CGFloat, canvas: CGFloat) -> Double {
        guard canvas > 0 else { return 1 }
        return min(max(Double(centre / canvas), 0), 1)
    }

    static func ink(age: Double) -> Double {
        floorInk + (1 - floorInk) * MeterRamp.smoothstep(fadeStart, fadeEnd, age)
    }

    static func widthShare(age: Double) -> CGFloat {
        floorWidthShare + (1 - floorWidthShare) * CGFloat(MeterRamp.smoothstep(fadeStart, fadeEnd, age))
    }

    /// The origin/main response curve over the meter's level.
    static func responseCurve(_ level: Double) -> Double {
        let clamped = min(1, max(0, level))
        return pow(clamped, responseExponent)
    }

    static func height(_ level: Double) -> CGFloat {
        let clamped = min(max(level, 0), springCeiling)
        let curved = clamped <= 1 ? responseCurve(clamped) : clamped
        return minHeight + (maxHeight - minHeight) * CGFloat(curved)
    }

    static func windowLevel(offset: Int, history: [Double], reveal: Double) -> Double {
        let start = max(0, offset)
        var peak = 0.0
        for tap in 0..<windowTicks {
            peak = max(peak, VisualizerBars.sample(history: history, offsetFromNewest: start + tap))
        }
        return normalised(peak, reveal: reveal)
    }

    static func liveLevel(history: [Double], reveal: Double, arrived: Int) -> Double {
        var peak = 0.0
        for offset in 0..<max(1, arrived) {
            peak = max(peak, VisualizerBars.sample(history: history, offsetFromNewest: offset))
        }
        return normalised(peak, reveal: reveal)
    }

    private static func normalised(_ peak: Double, reveal: Double) -> Double {
        let shown = VisualizerMath.displayEnergy(peak) * min(max(reveal, 0), 1)
        return min(1, max(0, shown))
    }

    static func spring(_ levels: [Double]) -> [Double] {
        guard let start = levels.first else { return [] }
        let omega = 2 * Double.pi * springFrequency
        let step = 1 / (VisualizerMath.sampleRate * Double(springSubSteps))
        var displaced = start
        var velocity = 0.0
        var answer: [Double] = [min(max(start, 0), springCeiling)]
        answer.reserveCapacity(levels.count)
        for target in levels.dropFirst() {
            for _ in 0..<springSubSteps {
                let acceleration = omega * omega * (target - displaced) - 2 * springDamping * omega * velocity
                velocity += acceleration * step
                displaced += velocity * step
            }
            answer.append(min(max(displaced, 0), springCeiling))
        }
        return answer
    }

    static func springValue(_ levels: [Double]) -> Double {
        spring(levels).last ?? 0
    }

    static func bars(
        history: [Double],
        phase: Double,
        time: Double,
        reveal: Double,
        canvas: CGFloat,
        reduceMotion: Bool,
        sampleTick: Int? = nil
    ) -> [Bar] {
        guard canvas > 0, !history.isEmpty else { return [] }
        if reduceMotion {
            return stillBars(history: history, reveal: reveal, canvas: canvas)
        }
        let tick = sampleTick ?? newestSample(at: time, phase: phase)
        let filled = arrived(tick)
        let closed = closedWindows(tick)
        let scroll = progress(tick: tick, phase: phase)

        let trail = (0..<springTicks).reversed().map { back in
            windowLevel(
                offset: edgeOffset(back: back, arrived: filled),
                history: history,
                reveal: reveal
            )
        }
        let closedLevel = springValue(trail)
        let rawClosed = windowLevel(offset: filled, history: history, reveal: reveal)
        let settle = MeterRamp.smoothstep(0, 1, scroll)
        let rankZeroLevel = closedLevel + (rawClosed - closedLevel) * settle

        var liveTrail = trail
        liveTrail[liveTrail.count - 1] = liveLevel(
            history: history,
            reveal: reveal,
            arrived: filled
        )
        let liveEdge = springValue(liveTrail)

        var row: [Bar] = []
        row.reserveCapacity(Int(canvas / pitch) + 3)
        let liveCentre = centre(rank: -1, progress: scroll, canvas: canvas)
        if isVisible(centre: liveCentre) {
            row.append(bar(closed + 1, at: liveCentre, level: liveEdge, canvas: canvas, isLive: true))
        }
        var rank = 0
        while true {
            let x = centre(rank: rank, progress: scroll, canvas: canvas)
            guard isVisible(centre: x) else { break }
            let held = rank == 0
                ? rankZeroLevel
                : windowLevel(
                    offset: filled + rank * windowTicks,
                    history: history,
                    reveal: reveal
                )
            row.append(bar(closed - rank, at: x, level: held, canvas: canvas, isLive: false))
            rank += 1
        }
        return row
    }

    static func stillBars(history: [Double], reveal: Double, canvas: CGFloat) -> [Bar] {
        var levels: [Double] = []
        while isVisible(centre: centre(rank: levels.count, progress: 0, canvas: canvas)) {
            levels.append(windowLevel(
                offset: levels.count * windowTicks,
                history: history,
                reveal: reveal
            ))
        }
        let held = VisualizerMath.peakHold(levels, ticks: stillHold)
        return levels.indices.map { rank in
            bar(
                rank,
                at: centre(rank: rank, progress: 0, canvas: canvas),
                level: held[rank],
                canvas: canvas,
                isLive: false
            )
        }
    }

    private static func bar(
        _ window: Int,
        at centre: CGFloat,
        level: Double,
        canvas: CGFloat,
        isLive: Bool
    ) -> Bar {
        let crossed = age(centre: centre, canvas: canvas)
        return Bar(
            window: window,
            centre: centre,
            width: barWidth * widthShare(age: crossed),
            height: height(level),
            ink: ink(age: crossed),
            value: level,
            isLive: isLive
        )
    }
}

/// The dB map one take is drawn on, resolved as the app resolves it.
struct WaveMapSummary: Equatable {
    /// The input's learned speech level `L_s`, or `nil` when it has none.
    var learnedSpeechDBFS: Double?
    /// The bottom `B` of the meter's window for the take, in dBFS.
    var windowBottomDBFS: Double
    /// The map's top `T = L_s + 10`, or `nil` when `L_s` is `nil`.
    var topDBFS: Double?
    /// The map's span `S`, in decibels.
    var spanDB: Double
    /// The floor the take itself measured, before the book clamps it.
    var takeFloorDBFS: Double?
    /// The calibration entry the take's input has.
    var calibration: MicrophoneCalibration?

    var jsonObject: [String: Any] {
        var object: [String: Any] = [
            "windowBottomDBFS": windowBottomDBFS,
            "spanDB": spanDB,
            "learnedSpeechDBFS": learnedSpeechDBFS.map { $0 as Any } ?? NSNull(),
            "topDBFS": topDBFS.map { $0 as Any } ?? NSNull(),
            "takeFloorDBFS": takeFloorDBFS.map { $0 as Any } ?? NSNull()
        ]
        if let calibration {
            object["calibration"] = [
                "noiseFloorDBFS": calibration.noiseFloorDBFS,
                "peakDBFS": calibration.peakDBFS,
                "speechDBFS": calibration.speechDBFS.map { $0 as Any } ?? NSNull(),
                "observedSamples": calibration.observedSamples
            ]
        } else {
            object["calibration"] = NSNull()
        }
        return object
    }
}

/// One take's per-mark measurements.
struct WaveCaseResult {
    struct Series {
        var share: [Double]
        var height: [Double]
    }

    let name: String
    let sampleRate: Double
    let blockFrames: Int
    let gainDB: Double
    let ticks: Int
    let referenceDBFS: [Double]
    /// The measured RMS of each mark's bin, in dBFS, after the case's gain
    /// and clipping.
    let measuredDBFS: [Double]
    var speech: [Bool]
    let silence: [Bool]
    var marks: [String: Series] = [:]
    var map: WaveMapSummary?
}

/// Collects the per-mark series of one simulated take.
final class WaveCaseCollector {
    let ticks: Int
    let markCapacity: Int
    private var markShares: [Double]

    init(ticks: Int) {
        self.ticks = ticks
        markCapacity = ticks / 3 + 6
        markShares = [Double](repeating: .nan, count: markCapacity)
    }

    func observe(frameIndex: Int, frame: VisualizerFrame) {
        guard frameIndex < ticks, let data = frame.wave else { return }
        let written = frame.writtenSamples ?? frame.spectrumHistory.last?.sample.map { $0 + 1 } ?? 0
        guard written > 0 else { return }
        let newestTick = written - 1
        let lastMark = min(markCapacity - 1, newestTick / HUDWaveform.Stretch.windowTicks)
        guard lastMark >= 0 else { return }
        for mark in 0...lastMark {
            let tick = mark * HUDWaveform.Stretch.windowTicks
            let back = newestTick - tick
            guard back >= 0, back < data.shares.count else { continue }
            let share = data.shares[data.shares.count - 1 - back]
            guard share.isFinite else { continue }
            markShares[mark] = min(1, max(0, share))
        }
    }

    /// The marks with a bin: the number of marks born before the take ended
    /// that have their bin completed in the run.
    func result(
        name: String,
        sampleRate: Double,
        blockFrames: Int,
        gainDB: Double,
        completedBins: Int,
        referenceDBFS: [Double],
        measuredDBFS: [Double],
        silent: [Bool],
        map: WaveMapSummary? = nil
    ) -> WaveCaseResult {
        let windowTicks = HUDWaveform.Stretch.windowTicks
        let born = ticks == 0 ? 0 : (ticks - 1) / windowTicks + 1
        let markCount = min(completedBins, born)
        var result = WaveCaseResult(
            name: name,
            sampleRate: sampleRate,
            blockFrames: blockFrames,
            gainDB: gainDB,
            ticks: ticks,
            referenceDBFS: Array(referenceDBFS.prefix(markCount)),
            measuredDBFS: Array(measuredDBFS.prefix(markCount)),
            speech: [],
            silence: Array(silent.prefix(markCount)),
            map: map
        )
        var shares: [Double] = []
        var heights: [Double] = []
        shares.reserveCapacity(markCount)
        heights.reserveCapacity(markCount)
        var unfinished = 0
        for mark in 0..<markCount {
            let share = markShares[mark].isFinite ? markShares[mark] : 0
            if !markShares[mark].isFinite { unfinished += 1 }
            shares.append(share)
            heights.append(WaveDynamicsProbe.height(share: share))
            let reference = referenceDBFS[mark]
            result.speech.append((reference.isFinite ? reference : -.infinity) > WaveDynamicsProbe.speechThresholdDBFS)
        }
        if unfinished > 0 {
            print("WAVE-COLLECTOR \(name) marks \(markCount) finished \(markCount - unfinished) unfinished \(unfinished)")
        }
        result.marks["V3"] = WaveCaseResult.Series(share: shares, height: heights)
        return result
    }
}

/// Renders one frame's strip into the pixels the live layer draws, at 323.5
/// by 26 points and two pixels per point.
final class WaveStripRenderer {
    static let geometry = VisualizerRasterGeometry(size: CGSize(width: 323.5, height: 26), scale: 2)
    private let rasterizer = VisualizerRasterizer()
    private let context: CGContext?

    init() {
        context = VisualizerRasterizer.makeContext(data: nil, geometry: Self.geometry)
    }

    /// The PNG bytes of one frame drawn as `material`.
    func png(_ frame: VisualizerFrame, material: HUDMaterial) -> Data? {
        guard let context else { return nil }
        var drawn = frame
        drawn.material = material
        rasterizer.render(drawn, into: context, geometry: Self.geometry)
        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}

/// Writes a case result as the JSON the numbers script reads.
enum WaveDynamicsEvidenceJSON {
    static func object(for result: WaveCaseResult) -> [String: Any] {
        var root: [String: Any] = [
            "name": result.name,
            "sampleRate": result.sampleRate,
            "blockFrames": result.blockFrames,
            "gainDB": result.gainDB,
            "ticks": result.ticks,
            "speechThresholdDBFS": WaveDynamicsProbe.speechThresholdDBFS
        ]
        root["referenceDBFS"] = result.referenceDBFS.map { value -> Any in
            value.isFinite ? value : NSNull()
        }
        root["measuredDBFS"] = result.measuredDBFS.map { value -> Any in
            value.isFinite ? value : NSNull()
        }
        root["speech"] = result.speech
        root["silence"] = result.silence
        var marks: [String: Any] = [:]
        for (name, series) in result.marks {
            marks[name] = ["share": series.share, "height": series.height]
        }
        root["marks"] = marks
        if let map = result.map {
            root["map"] = map.jsonObject
        }
        return root
    }

    static func write(_ object: Any, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url)
    }
}
