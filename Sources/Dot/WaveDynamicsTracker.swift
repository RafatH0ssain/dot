import DotCore
import Foundation

/// Pairs the meter's marks with the tap's 50 ms RMS bins and holds the share
/// the Wave row draws each mark at.
///
/// The visualizer's thread owns one tracker per take. Once per frame it is
/// told how many ticks the meter has written, the bins the tap completed and
/// the frame's clock. It writes each mark's share into the three ticks the row
/// reads a mark from, so the row draws with its own offset rules.
///
/// A mark is the window the row numbers `k`: the three ticks `3k-2`, `3k-1`
/// and `3k`, which the row first reads when tick `3k` is written
/// (`HUDWaveform.Stretch.closedWindows`). It is born on the frame tick `3k` is
/// written and takes the next completed bin in arrival order. In a steady
/// stream window `k` takes bin `k`, the 50 ms of audio from `50k` to `50k+50`
/// ms.
///
/// A mark is held as pending until its bin arrives: its three ticks carry
/// `NaN`, the row draws no bar for them, and when the bin pairs the share and
/// the moment it became final are written on all three ticks. The share is
/// frozen with the map the take was given at its first frame, so a floor that
/// rises later never resizes a mark and no map value adapts within a take.
///
/// The level a mark's share is read from goes through two steps before the
/// map. The contrast lifts a level that stands above the slow follower and
/// never lowers one below it, so a dip keeps its own level. The fall limit then
/// holds a fall to ``WaveDynamicsMap/fallLimitDBPerBin`` decibels per 50 ms
/// bin, scaled by the time since the last paired bin, and lets a rise through
/// unchanged. Both steps live here, before the map: the row draws the share it
/// is given and knows nothing of either.
///
/// Mapping decisions:
///
/// - Marks and bins pair strictly first-in, first-out. A mark that closes
///   before its bin has been delivered waits for it. A bin that completes
///   before its mark has closed waits for it, which is what happens to the
///   bins of a burst of buffers.
/// - A bin index that skips ahead means bins completed that no frame saw, and
///   as many of the oldest waiting marks are dropped so the bins that did
///   arrive stay on their own marks.
/// - Every tap stream has its own number. A reading that names another stream
///   is a rebuilt tap: the marks still waiting for the old stream never get a
///   bin and are dropped, and pairing starts again on the new stream's bins.
///   A tracker that joins a stream already running takes the newest bin of
///   the first reading, the one that belongs to the window being born.
struct WaveDynamicsTracker: Sendable {
    /// The ring length: the meter's history length, five seconds of ticks.
    static let historyLength = VoiceMeter.historyLength
    /// How many born marks may wait for a bin.
    private static let maximumPendingWindows = 24
    /// How many bins may wait for a mark.
    private static let maximumPendingBins = 4

    /// The bottom `B` of the map the take is drawn on, in dBFS.
    private(set) var mapBottomDBFS: Double = LevelScale.fixedWindow.bottomDBFS
    /// The span `S` of the map the take is drawn on, in decibels.
    private(set) var mapSpanDB: Double = WaveDynamicsMap.spanDB

    /// Each mark's share, written on its three ticks; `NaN` while pending.
    private var shareRing = [Double](repeating: .nan, count: WaveDynamicsTracker.historyLength)
    /// The moment each mark's bin paired, written on its three ticks.
    private var readyRing = [Double](repeating: .nan, count: WaveDynamicsTracker.historyLength)
    /// Marks that closed without a bin yet, oldest first.
    private var pendingWindows: [Int] = []
    /// Bins that arrived before their mark closed, oldest first.
    private var pendingBins: [WaveRmsBin] = []
    /// The last mark that was born.
    private var lastBornWindow = -1
    /// How many ticks the meter had written at the last ``advance``.
    private(set) var writtenTicks = 0
    /// The tap stream the tracker pairs from.
    private var stream: Int?
    /// The next bin index expected in the current tap stream.
    private var expectedBinIndex: Int?
    /// The slow follower of the contrast, in dBFS.
    private var slowDBFS: Double?
    /// The end frame and rate of the last paired bin, so the follower and the
    /// fall limit both step by the time since it.
    private var slowEndFrame: Int?
    private var slowRate: Double = 0
    /// The level the last paired bin was drawn at, in dBFS, for the fall limit.
    private var displayedDBFS: Double?
    /// Counts writes into the rings, so a frame knows to take a fresh copy.
    private(set) var revision = 0

    /// The series the last ``frameData`` copied, kept until the rings move.
    private var copied: WaveFrameData?
    private var copiedWritten = -1
    private var copiedRevision = -1
    private var shareBuffer: [Double] = []
    private var readyBuffer: [Double] = []

    /// Starts a take on the meter's window and the input's learned speech level.
    ///
    /// The map is read once, here, and kept for the whole take: a calibration
    /// change mid-take moves the meter's window but never this map.
    ///
    /// - Parameters:
    ///   - windowBottomDBFS: the bottom of the meter's window, in dBFS.
    ///   - learnedSpeechDBFS: the speech level the calibration book learned for
    ///     the input, or `nil` when it has none.
    mutating func begin(windowBottomDBFS: Double, learnedSpeechDBFS: Double?) {
        mapBottomDBFS = windowBottomDBFS
        mapSpanDB = WaveDynamicsMap.spanDB(
            learnedSpeechDBFS: learnedSpeechDBFS,
            windowBottomDBFS: windowBottomDBFS
        )
        for index in shareRing.indices {
            shareRing[index] = .nan
            readyRing[index] = .nan
        }
        pendingWindows.removeAll(keepingCapacity: true)
        pendingBins.removeAll(keepingCapacity: true)
        lastBornWindow = -1
        writtenTicks = 0
        stream = nil
        expectedBinIndex = nil
        resetContrast()
        revision = 0
        copied = nil
        copiedWritten = -1
        copiedRevision = -1
    }

    /// The tap stream the tracker pairs from and the next bin it has not
    /// paired, which is what it asks the tap after.
    var cursor: (stream: Int?, index: Int?) { (stream, expectedBinIndex) }

    /// Advances one frame.
    ///
    /// - Parameters:
    ///   - writtenSamples: how many ticks the meter has written so far.
    ///   - reading: the tap's completed bins for the frame.
    ///   - now: the frame's timestamp, on the clock the row draws with.
    mutating func advance(writtenSamples: Int, reading: WaveBinReading, now: TimeInterval) {
        writtenTicks = max(0, writtenSamples)
        let ticks = HUDWaveform.Stretch.windowTicks
        let born = writtenTicks == 0 ? -1 : (writtenTicks - 1) / ticks
        // A tracker that starts on a take already running draws the window the
        // meter is on now and not the hundred before it: a mark older than its
        // own audio is never drawn.
        if lastBornWindow == -1, born > 0 {
            lastBornWindow = born - 1
        }
        while lastBornWindow < born {
            lastBornWindow += 1
            let window = lastBornWindow
            Self.write(&shareRing, window: window, value: .nan)
            Self.write(&readyRing, window: window, value: .nan)
            pendingWindows.append(window)
            if pendingWindows.count > Self.maximumPendingWindows {
                pendingWindows.removeFirst(pendingWindows.count - Self.maximumPendingWindows)
            }
            revision += 1
        }
        receive(reading)
        match(now: now)
        if stream != nil, copied == nil || writtenTicks != copiedWritten || revision != copiedRevision {
            copyOrdered(shareRing, into: &shareBuffer)
            copyOrdered(readyRing, into: &readyBuffer)
            copied = WaveFrameData(
                shares: shareBuffer,
                ready: readyBuffer,
                mapBottomDBFS: mapBottomDBFS,
                mapSpanDB: mapSpanDB
            )
            copiedWritten = writtenTicks
            copiedRevision = revision
        }
    }

    /// The series the row draws, or `nil` before the tap has named a stream.
    var frame: WaveFrameData? {
        guard stream != nil else { return nil }
        if let copied, copiedWritten == writtenTicks, copiedRevision == revision {
            return copied
        }
        var shares: [Double] = []
        var ready: [Double] = []
        copyOrdered(shareRing, into: &shares)
        copyOrdered(readyRing, into: &ready)
        return WaveFrameData(
            shares: shares,
            ready: ready,
            mapBottomDBFS: mapBottomDBFS,
            mapSpanDB: mapSpanDB
        )
    }

    /// Takes the bins a frame's reading delivered.
    private mutating func receive(_ reading: WaveBinReading) {
        guard reading.stream != 0 else { return }
        if stream != reading.stream {
            // A rebuilt tap, or a tracker joining a stream already running:
            // the marks waiting for the old stream never get a bin and the
            // pairing starts on this stream's bins. The follower and the fall
            // limit start again with the stream's first bin, so nothing from
            // the old stream's levels carries into the new one.
            if stream != nil {
                pendingBins.removeAll(keepingCapacity: true)
                pendingWindows.removeAll(keepingCapacity: true)
                resetContrast()
            }
            stream = reading.stream
            expectedBinIndex = nil
        }
        // The first bins of a stream: a take that has only just started takes
        // them in order, and one that joins a stream already running takes the
        // newest bin, the one that belongs to the window being born.
        let bins: [WaveRmsBin]
        if expectedBinIndex == nil {
            if writtenTicks > HUDWaveform.Stretch.windowTicks {
                bins = reading.bins.last.map { [$0] } ?? []
            } else {
                bins = reading.bins
            }
        } else {
            bins = reading.bins
        }
        for bin in bins {
            if let expected = expectedBinIndex {
                if bin.index < expected {
                    continue
                }
                if bin.index > expected {
                    // Bins completed that no frame saw: drop as many of the
                    // oldest waiting marks so a bin stays on its own mark.
                    let lost = min(bin.index - expected, pendingWindows.count)
                    if lost > 0 { pendingWindows.removeFirst(lost) }
                }
            }
            expectedBinIndex = bin.index + 1
            pendingBins.append(bin)
            if pendingBins.count > Self.maximumPendingBins {
                pendingBins.removeFirst(pendingBins.count - Self.maximumPendingBins)
            }
        }
        if expectedBinIndex == nil {
            expectedBinIndex = reading.completedCount
        }
    }

    /// Gives each waiting mark the next waiting bin, in order.
    ///
    /// A bin's level goes through the contrast and then the fall limit before
    /// the map, and the share is read from the level that comes out.
    private mutating func match(now: TimeInterval) {
        while let window = pendingWindows.first, let bin = pendingBins.first {
            pendingWindows.removeFirst()
            pendingBins.removeFirst()
            let level = WaveDynamicsMap.finite(bin.decibels)
            // The step is read from the state the last paired bin left, before
            // the contrast moves it, and the fall limit takes the same step.
            let dt = Self.stepDuration(for: bin, afterEndFrame: slowEndFrame, rate: slowRate)
            let contrasted = contrastLevel(level: level, dt: dt, bin: bin)
            let displayed = displayedLevel(contrasted: contrasted, dt: dt)
            let share = WaveDynamicsMap.share(
                decibels: displayed,
                windowBottomDBFS: mapBottomDBFS,
                spanDB: mapSpanDB
            )
            Self.write(&shareRing, window: window, value: share)
            Self.write(&readyRing, window: window, value: now)
            revision += 1
        }
    }

    /// How far the stream has moved since the last paired bin, in seconds: the
    /// frames between the two bins when they come from one rate, so a bin that
    /// skipped stretches both the follower's step and the fall limit's
    /// allowance, and the bin's own length on the first bin or after a change.
    ///
    /// The end frame and rate are passed in rather than read from the tracker,
    /// so the step cannot be taken after the contrast has moved them.
    private static func stepDuration(for bin: WaveRmsBin, afterEndFrame end: Int?, rate: Double) -> Double {
        if rate == bin.sampleRate, let end, bin.endFrame > end {
            return Double(bin.endFrame - end) / bin.sampleRate
        }
        return bin.duration
    }

    /// The contrast level of one mark: the level lifted by half the distance it
    /// stands above the slow follower. A level below the follower is left at
    /// its own level, so a dip is never pushed further down.
    private mutating func contrastLevel(level: Double, dt: Double, bin: WaveRmsBin) -> Double {
        guard let previous = slowDBFS else {
            slowDBFS = level
            slowEndFrame = bin.endFrame
            slowRate = bin.sampleRate
            return level
        }
        let stepped = WaveDynamicsMap.follower(
            previous,
            toward: level,
            dt: dt,
            attackTau: WaveDynamicsMap.contrastAttackTau,
            releaseTau: WaveDynamicsMap.contrastReleaseTau
        )
        slowDBFS = stepped
        slowEndFrame = bin.endFrame
        slowRate = bin.sampleRate
        return level + WaveDynamicsMap.contrastGain * max(0, level - stepped)
    }

    /// The level the map draws: the contrast level, or the last drawn level
    /// less the fall limit's allowance when a fall would be faster than the
    /// limit allows. A rise passes unchanged.
    private mutating func displayedLevel(contrasted: Double, dt: Double) -> Double {
        guard let previous = displayedDBFS else {
            displayedDBFS = contrasted
            return contrasted
        }
        let allowance = WaveDynamicsMap.fallLimitDBPerBin
            * max(0, dt) / WaveDynamicsMap.fallLimitBinSeconds
        let displayed = max(contrasted, previous - allowance)
        displayedDBFS = displayed
        return displayed
    }

    /// Forgets the follower and the fall limit, so the next paired bin is a
    /// first bin.
    private mutating func resetContrast() {
        slowDBFS = nil
        slowEndFrame = nil
        slowRate = 0
        displayedDBFS = nil
    }

    /// Writes a mark's value on the three ticks the row reads it from.
    private static func write(_ ring: inout [Double], window: Int, value: Double) {
        let ticks = HUDWaveform.Stretch.windowTicks
        let newest = window * ticks
        let oldest = max(0, newest - ticks + 1)
        guard oldest <= newest else { return }
        for tick in oldest...newest {
            ring[tick % Self.historyLength] = value
        }
    }

    /// Copies a ring, oldest first, into a buffer the caller owns.
    ///
    /// The copy has the shape of the meter's history: three hundred ticks with
    /// the newest last, so the row reads a mark's share with the same offsets
    /// as the shipped window.
    func copyOrderedShares(into buffer: inout [Double]) {
        copyOrdered(shareRing, into: &buffer)
    }

    /// Copies the moments the marks became final, oldest first.
    func copyOrderedReady(into buffer: inout [Double]) {
        copyOrdered(readyRing, into: &buffer)
    }

    private func copyOrdered(_ ring: [Double], into buffer: inout [Double]) {
        if buffer.count != Self.historyLength {
            buffer = [Double](repeating: .nan, count: Self.historyLength)
        }
        let offset = writtenTicks % Self.historyLength
        for position in 0..<Self.historyLength {
            buffer[position] = ring[(offset + position) % Self.historyLength]
        }
    }
}
