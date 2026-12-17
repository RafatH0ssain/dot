import DotCore
import Foundation
import QuartzCore

/// What the visualizer's thread read from the microphone for one frame.
struct VisualizerAudioReading: Sendable, Equatable {
    /// The RMS of the last block of audio, from `0` to `1`.
    var level: Double
    /// The bands of the last block of audio, on the recorder's own scale.
    var spectrum: AudioSpectrumFrame

    static let silence = VisualizerAudioReading(level: 0, spectrum: .zero)
}

/// How the visualizer's own thread reads the microphone.
///
/// The recorder publishes the level and the bands of its last block under a
/// lock of its own, and this reads that publication directly. It never goes
/// through the main thread, so a frame drawn while the main thread is busy
/// still carries the voice of that moment.
struct VisualizerAudioReader: Sendable {
    let read: @Sendable () -> VisualizerAudioReading
    /// The tap's completed 50 ms RMS bins, from the stream and bin index the
    /// Wave row's tracker asks after.
    let waveBins: @Sendable (Int?, Int?) -> WaveBinReading

    init(
        read: @escaping @Sendable () -> VisualizerAudioReading,
        waveBins: @escaping @Sendable (Int?, Int?) -> WaveBinReading = { _, _ in .empty }
    ) {
        self.read = read
        self.waveBins = waveBins
    }
}

/// Everything the main thread tells the visualizer's thread, as one value.
///
/// The main thread writes it under one lock when one of its inputs changes, and
/// the visualizer's thread reads it once per frame. It is versioned twice:
/// ``generation`` changes whenever a surface drawn before the change must not
/// be shown any more (a new size, a new scale, a pause), and ``take`` changes
/// when a new recording starts, which is when the meter starts from zero.
struct VisualizerPresenterConfig: Sendable, Equatable {
    /// Changes whenever what is already drawn stops being valid.
    var generation = 0
    /// The size of the visualizer, in points.
    var boundsSize: CGSize = .zero
    /// The pixels per point of the display the visualizer is on.
    var backingScale: CGFloat = 2
    /// The fastest the display refreshes, in frames per second.
    var maximumFramesPerSecond = 120
    var visualizer: HUDVisualizer = .stretch
    var material: HUDMaterial = .black
    var reduceMotion = false
    var highlight = true
    /// Whether the card is on screen, as the island's model says.
    var visible = false
    /// Whether the card shows the recording state.
    var isRecording = false
    /// Whether the transcript card is animating a rewrite.
    var isTranscriptAnimating = false
    /// Where the shape is going: `1` while a take is drawn, `0` while it settles.
    var revealTarget: Double = 0
    /// Which recording the meter belongs to.
    var take = 0
    /// What Dot learned about the microphone of the take, already clamped.
    var calibration: MicrophoneCalibration?
    /// Counts changes of ``calibration`` inside one take.
    var calibrationRevision = 0
}

/// The values a card shows from the frame the visualizer's thread drew last.
struct VisualizerPresenterValues: Sendable, Equatable {
    var level: Double
    var reveal: Double
    var phase: Double
    var ceiling: Double
    var speechTop: Double
}

/// A take, as the visualizer's thread hands it back to the main thread.
///
/// It is the whole of ``VisualizerFrameProducer`` at the frame it was taken
/// on: the meter, the spectrum and every value the island keeps in
/// `HUDFrameModel`. The main thread restores its own meter and spectrum from it
/// and goes on from exactly that frame, so the frames it draws after a take
/// carry the history the last frame of the take was drawn from.
struct VisualizerHandoff: Sendable {
    var take: Int
    var meter: VoiceMeter.State
    var spectrum: VisualizerSpectrum
    var level: Double
    var reveal: Double
    var shownReveal: Double
    var lastPublishedWrittenSamples: Int
    var historyBuffer: [Double]
    var speechTopBuffer: [Double]
    var spectrumBuffer: [AudioSpectrumFrame]
    var history: [Double]
    var speechTops: [Double]
    var writtenSamples: Int?
    var windowSpanDB: Double
    var spectrumHistory: [AudioSpectrumFrame]
    var phase: Double
    var ceiling: Double
    var speechTop: Double
    var time: Double
    var pulse: Double
    /// The Wave row's pairing of the meter's marks with the tap's bins, so the
    /// main thread goes on from exactly the marks the thread's frame drew.
    var wave: WaveDynamicsTracker

    var values: VisualizerPresenterValues {
        VisualizerPresenterValues(
            level: level,
            reveal: shownReveal,
            phase: phase,
            ceiling: ceiling,
            speechTop: speechTop
        )
    }
}

/// The live visualizer's motion, advanced one frame at a time.
///
/// It is the part of `HUD.tick` that feeds ``VisualizerFrame``, ported line for
/// line: the meter and the spectrum fed from the microphone, the level the card
/// draws, the reveal that grows the shape out of its axis, the history copied
/// once per new sample, and the clocks of the styles. For the same readings at
/// the same timestamps it yields the frames the island's main thread yields, to
/// the bit, which `VisualizerPresenterParityTests` holds it to.
///
/// An instance is confined to the thread that drives it: the visualizer's own
/// thread in the app, the test thread in the tests. Nothing in it takes a lock.
final class VisualizerFrameProducer {
    private let meter = VoiceMeter()
    private var spectrum = VisualizerSpectrum()
    /// The Wave row's per-take pairing of marks and the tap's bins.
    private var wave = WaveDynamicsTracker()
    private var take = 0
    private var calibrationRevision = 0
    private var lastTick: CFTimeInterval?
    private var reveal: Double = 0
    private var historyBuffer: [Double] = []
    private var speechTopBuffer: [Double] = []
    private var spectrumBuffer: [AudioSpectrumFrame] = []
    private var lastPublishedWrittenSamples = -1

    // The values the island keeps in `HUDFrameModel`, with the same defaults.
    private var level: Double = 0
    private var shownReveal: Double = 0
    private var history: [Double] = []
    private var speechTops: [Double] = []
    private var writtenSamples: Int?
    private var windowSpanDB: Double = HUDWaveform.Stardust.defaultSpanDB
    private var spectrumHistory: [AudioSpectrumFrame] = []
    private var phase: Double = 0
    private var ceiling: Double = 1
    private var speechTop: Double = VoiceMeter.defaultSpeechTop
    private var time: Double = 0
    private var pulse: Double = 0

    /// The take as it was at the last frame committed: every scalar, and
    /// the frame itself, which carries the rings oldest first.
    private struct Committed {
        let take: Int
        let meter: VoiceMeter.State
        let spectrum: VisualizerSpectrum.Checkpoint
        /// The Wave row's tracker as the committed frame left it.
        let wave: WaveDynamicsTracker
        let level: Double
        let reveal: Double
        let shownReveal: Double
        let lastPublishedWrittenSamples: Int
        let windowSpanDB: Double
        let phase: Double
        let ceiling: Double
        let speechTop: Double
        let time: Double
        let pulse: Double
        let frame: VisualizerFrame
    }

    private var committed: Committed?

    /// Forgets when the last frame was, so the next frame moves nothing.
    ///
    /// A presentation that was paused resumes on a new clock: the time the
    /// display slept or the card was away is not time the shape spent moving.
    func resetTimebase() {
        lastTick = nil
    }

    /// The values the card shows from the last frame, without the rings.
    var values: VisualizerPresenterValues {
        VisualizerPresenterValues(
            level: level,
            reveal: shownReveal,
            phase: phase,
            ceiling: ceiling,
            speechTop: speechTop
        )
    }

    /// The meter as it was at the last frame, without its rings.
    ///
    /// A publication carries it beside the frame, whose rings complete it, so
    /// a thread that takes a frame up goes on from the meter that drew it.
    var meterScalars: VoiceMeter.State { meter.scalars }

    /// The Wave row's tracker as the last frame left it.
    var waveState: WaveDynamicsTracker { wave }

    /// Marks a frame this producer made as the one committed last.
    ///
    /// Only scalars are kept besides the frame, which already holds the
    /// rings, so committing copies nothing when the next sample is written.
    func commit(_ frame: VisualizerFrame) {
        committed = Committed(
            take: take,
            meter: meter.scalars,
            spectrum: spectrum.checkpoint,
            wave: wave,
            level: level,
            reveal: reveal,
            shownReveal: shownReveal,
            lastPublishedWrittenSamples: lastPublishedWrittenSamples,
            windowSpanDB: windowSpanDB,
            phase: phase,
            ceiling: ceiling,
            speechTop: speechTop,
            time: time,
            pulse: pulse,
            frame: frame
        )
    }

    /// The take as the main thread goes on from it: as of the last frame
    /// committed.
    ///
    /// A frame the thread drew after that one, and the samples it wrote, were
    /// never committed, so they are not handed back: the waveform the card
    /// freezes on is the one the person saw. Before any frame of the take was
    /// shown, the take is handed back as it is.
    var handoff: VisualizerHandoff {
        if let committed, committed.take == take,
           let meterState = VoiceMeter.State(
               scalars: committed.meter,
               orderedHistory: committed.frame.history,
               orderedSpeechTops: committed.frame.speechTops
           ),
           let spectrumState = VisualizerSpectrum(
               checkpoint: committed.spectrum,
               orderedRing: committed.frame.spectrumHistory
           ) {
            let frame = committed.frame
            return VisualizerHandoff(
                take: committed.take,
                meter: meterState,
                spectrum: spectrumState,
                level: committed.level,
                reveal: committed.reveal,
                shownReveal: committed.shownReveal,
                lastPublishedWrittenSamples: committed.lastPublishedWrittenSamples,
                historyBuffer: frame.history,
                speechTopBuffer: frame.speechTops,
                spectrumBuffer: frame.spectrumHistory,
                history: frame.history,
                speechTops: frame.speechTops,
                writtenSamples: frame.writtenSamples,
                windowSpanDB: committed.windowSpanDB,
                spectrumHistory: frame.spectrumHistory,
                phase: committed.phase,
                ceiling: committed.ceiling,
                speechTop: committed.speechTop,
                time: committed.time,
                pulse: committed.pulse,
                wave: committed.wave
            )
        }
        return liveHandoff
    }

    /// The take as it is now, including anything not yet on screen.
    var liveHandoff: VisualizerHandoff {
        VisualizerHandoff(
            take: take,
            meter: meter.state,
            spectrum: spectrum,
            level: level,
            reveal: reveal,
            shownReveal: shownReveal,
            lastPublishedWrittenSamples: lastPublishedWrittenSamples,
            historyBuffer: historyBuffer,
            speechTopBuffer: speechTopBuffer,
            spectrumBuffer: spectrumBuffer,
            history: history,
            speechTops: speechTops,
            writtenSamples: writtenSamples,
            windowSpanDB: windowSpanDB,
            spectrumHistory: spectrumHistory,
            phase: phase,
            ceiling: ceiling,
            speechTop: speechTop,
            time: time,
            pulse: pulse,
            wave: wave
        )
    }

    /// Advances the visualizer by one frame.
    ///
    /// - Parameters:
    ///   - now: the frame's timestamp, on the media clock, in seconds.
    ///   - config: what the main thread last published.
    ///   - read: reads the microphone; called once, and only while a take is live.
    ///   - readBins: reads the tap's completed 50 ms RMS bins from the stream
    ///     and index the Wave row's tracker asks after; called once alongside
    ///     `read`, and only while a take is live.
    /// - Returns: the frame to draw, or `nil` when the island would push none.
    func step(
        now: CFTimeInterval,
        config: VisualizerPresenterConfig,
        read: () -> VisualizerAudioReading,
        readBins: (Int?, Int?) -> WaveBinReading
    ) -> VisualizerFrame? {
        if config.take != take {
            begin(config)
        } else if config.calibrationRevision != calibrationRevision {
            calibrationRevision = config.calibrationRevision
            meter.setCalibration(config.calibration)
        }

        let dt = lastTick.map { min(max(now - $0, 0), 0.1) } ?? 0
        lastTick = now

        let nextLevel: Double
        if config.isRecording, config.visible {
            let reading = read()
            meter.push(decibels: AudioLevel.decibels(reading.level), now: now)
            nextLevel = meter.envelope
            spectrum.advance(target: reading.spectrum, writtenSamples: meter.writtenSamples, dt: dt)
            let cursor = wave.cursor
            wave.advance(
                writtenSamples: meter.writtenSamples,
                reading: readBins(cursor.stream, cursor.index),
                now: now
            )
        } else {
            nextLevel = max(0, level - dt * 3)
        }
        level = nextLevel

        let revealTarget = config.revealTarget
        let revealTau = revealTarget > reveal ? 0.10 : 0.22
        reveal += (revealTarget - reveal) * (1 - exp(-dt / revealTau))
        if abs(revealTarget - reveal) < 0.002 { reveal = revealTarget }
        shownReveal = config.reduceMotion ? revealTarget : reveal

        let isRecording = config.isRecording
        let written = meter.writtenSamples
        if written != lastPublishedWrittenSamples || history.isEmpty || spectrumHistory.isEmpty {
            lastPublishedWrittenSamples = written
            if isRecording || reveal > 0 || !historyBuffer.isEmpty {
                meter.copyOrderedHistory(into: &historyBuffer)
                history = historyBuffer
                meter.copyOrderedSpeechTops(into: &speechTopBuffer)
                speechTops = speechTopBuffer
                writtenSamples = written
                windowSpanDB = meter.windowSpanDB
            }
            if isRecording || reveal > 0 || !spectrumBuffer.isEmpty {
                spectrum.copyOrderedRing(into: &spectrumBuffer)
                spectrumHistory = spectrumBuffer
            }
        }

        phase = meter.phase
        ceiling = meter.ceiling
        speechTop = meter.speechTop
        if isRecording || config.isTranscriptAnimating || shownReveal > 0 {
            time = config.reduceMotion ? 1.8 : now
        }
        if isRecording {
            pulse = config.reduceMotion ? 0 : now.truncatingRemainder(dividingBy: 1.1) / 1.1
        } else {
            pulse = 0
        }
        guard isRecording || shownReveal > 0 else { return nil }
        var frame = VisualizerFrame(
            visualizer: config.visualizer,
            material: config.material,
            history: history,
            spectrumHistory: spectrumHistory,
            time: time,
            level: level,
            phase: phase,
            pulse: pulse,
            ceiling: ceiling,
            speechTop: speechTop,
            speechTops: speechTops,
            writtenSamples: writtenSamples,
            windowSpanDB: windowSpanDB,
            reveal: shownReveal,
            reduceMotion: config.reduceMotion,
            highlight: config.highlight
        )
        frame.wave = wave.frame
        return frame
    }

    /// Starts a take the way the island opens its recording card: the meter
    /// from zero on the microphone's learned window and floor, the spectrum and
    /// the reveal empty. The level and the frame values are left as they are,
    /// as the island leaves them.
    private func begin(_ config: VisualizerPresenterConfig) {
        take = config.take
        calibrationRevision = config.calibrationRevision
        meter.reset()
        meter.setCalibration(config.calibration)
        meter.seed(floor: config.calibration?.noiseFloorDBFS)
        wave.begin(
            windowBottomDBFS: meter.waveWindowBottomDBFS,
            learnedSpeechDBFS: config.calibration?.speechDBFS
        )
        spectrum.reset()
        spectrumBuffer.removeAll(keepingCapacity: true)
        historyBuffer.removeAll(keepingCapacity: true)
        speechTopBuffer.removeAll(keepingCapacity: true)
        lastPublishedWrittenSamples = -1
        reveal = 0
        shownReveal = 0
        committed = nil
    }
}
