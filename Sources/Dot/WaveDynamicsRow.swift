import CoreGraphics
import DotCore
import Foundation

/// The Wave row's per-frame series: every mark's share and the moment it
/// became final, on the meter's tick grid.
struct WaveFrameData: Sendable {
    /// Each tick's share, oldest first, with `NaN` for a window whose bin has
    /// not arrived.
    var shares: [Double] = []
    /// Each tick's ready time, oldest first, with `NaN` for a pending window.
    var ready: [Double] = []
    /// The bottom `B` of the map the take was drawn on, in dBFS.
    ///
    /// It is read once when the take starts and stays fixed for the take.
    var mapBottomDBFS: Double = LevelScale.fixedWindow.bottomDBFS
    /// The span `S` of the map the take was drawn on, in decibels.
    ///
    /// It comes from the input's learned speech level, read once when the
    /// take starts; it is 36 when the input has none.
    var mapSpanDB: Double = WaveDynamicsMap.spanDB
}

/// The Wave row: bars on the meter's tick grid, drawn once their own 50 ms of
/// audio is measured.
///
/// It is the shipped row's geometry, age and ink over the tracker's per-tick
/// series and its height, `1 + 23 s` pt. A window whose bin has not arrived
/// yet is not drawn at all; when it arrives its bar is placed at the audio's
/// own place on the row and grows from the hairline to its height over 90 ms,
/// without overshoot. Tint and shine read the same share as the height, so a
/// taller bar is never dimmer than a shorter one.
enum WaveDynamicsRow {
    typealias Stretch = HUDWaveform.Stretch
    typealias Bar = HUDWaveform.Stretch.Bar

    /// How long a bar takes to grow from the hairline to its height, in seconds.
    static let growSeconds: TimeInterval = 0.09

    /// How sharply the critically damped grow settles.
    ///
    /// The rise is `1 - (1 + k x) e^(-k x)` over `x = age / growSeconds`, held
    /// to reach one at `x = 1`: it leaves zero at zero velocity, rises without
    /// overshoot, and is at its height at 90 ms, where it stays.
    static let growRate: Double = 6.6

    /// How far along its grow a bar of this age is, from `0` to `1`.
    ///
    /// A mark that has not started growing is the hairline, and one that has
    /// finished, or that carries no ready time, is exactly one.
    static func grow(age: TimeInterval) -> Double {
        guard age > 0 else { return 0 }
        guard age < growSeconds else { return 1 }
        let x = age / growSeconds
        let decay = exp(-growRate * x)
        return (1 - (1 + growRate * x) * decay) / (1 - (1 + growRate) * exp(-growRate))
    }

    /// The series a frame with no tap draws: its history read as marks that
    /// have already grown in.
    static func shares(fromHistory history: [Double]) -> WaveFrameData {
        WaveFrameData(
            shares: history,
            ready: [Double](repeating: -.infinity, count: history.count)
        )
    }

    /// The share a mark draws after the reveal, from `0` to `1`.
    ///
    /// The door `reveal` opens the shape the way it opens the rest of the card:
    /// the share is scaled by the reveal and held inside its range.
    static func shown(_ share: Double, reveal: Double) -> Double {
        min(1, max(0, VisualizerMath.displayEnergy(share) * min(max(reveal, 0), 1)))
    }

    /// How tall a bar of this share is drawn, in points.
    static func height(_ share: Double) -> CGFloat {
        Stretch.height(share)
    }

    /// The bars one frame draws, newest first.
    ///
    /// A window whose bin has not arrived yet carries `NaN` on its ticks and
    /// draws no bar: a mark appears only once its own 50 ms of audio is
    /// measured, at the place on the row its audio holds. It then grows in from
    /// the hairline over ``growSeconds``, and once it is at its height it never
    /// changes again.
    ///
    /// - Parameters:
    ///   - data: the per-tick shares and ready times.
    ///   - phase: where inside the newest sample the frame sits.
    ///   - time: unwrapped elapsed seconds, on the clock the marks became ready.
    ///   - reveal: how much of the shape has arrived, from `0` to `1`.
    ///   - canvas: the width of the canvas, in points.
    ///   - reduceMotion: whether the row is drawn without its motion.
    ///   - sampleTick: the meter's newest sample number, when a frame carries
    ///     one.
    static func bars(
        _ data: WaveFrameData,
        phase: Double,
        time: Double,
        reveal: Double,
        canvas: CGFloat,
        reduceMotion: Bool,
        sampleTick: Int?
    ) -> [Bar] {
        let shares = data.shares
        let ready = data.ready
        guard canvas > 0, !shares.isEmpty, shares.count == ready.count else { return [] }
        if reduceMotion {
            return stillBars(shares: shares, reveal: reveal, canvas: canvas)
        }
        let tick = sampleTick ?? Stretch.newestSample(at: time, phase: phase)
        let filled = Stretch.arrived(tick)
        let closed = Stretch.closedWindows(tick)
        let scroll = Stretch.progress(tick: tick, phase: phase)

        var row: [Bar] = []
        row.reserveCapacity(Int(canvas / Stretch.pitch) + 1)
        var rank = 0
        while true {
            let x = Stretch.centre(rank: rank, progress: scroll, canvas: canvas)
            guard Stretch.isVisible(centre: x) else { break }
            if let mark = mark(offset: filled + rank * Stretch.windowTicks, shares: shares, ready: ready) {
                let value = shown(mark.share, reveal: reveal) * grow(age: time - mark.ready)
                row.append(bar(closed - rank, at: x, level: value, canvas: canvas))
            }
            rank += 1
        }
        return row
    }

    /// The bars of a frame with no tap, read from its history.
    static func bars(
        history: [Double],
        phase: Double,
        time: Double,
        reveal: Double,
        canvas: CGFloat,
        reduceMotion: Bool,
        sampleTick: Int?
    ) -> [Bar] {
        bars(
            shares(fromHistory: history),
            phase: phase,
            time: time,
            reveal: reveal,
            canvas: canvas,
            reduceMotion: reduceMotion,
            sampleTick: sampleTick
        )
    }

    /// A still row: the held voice, at rest on the grid, with no grow.
    ///
    /// A row drawn without motion must not depend on the clock, or the shape
    /// would move on a card that was asked not to. Its bars stand where a
    /// window stands when it has just closed and each bar is the loudest it has
    /// been over the windows to its left, so a still of a dictation keeps the
    /// peaks of the phrase rather than one frame of them. A window whose bin
    /// has not arrived is not drawn.
    static func stillBars(shares: [Double], reveal: Double, canvas: CGFloat) -> [Bar] {
        var ranks: [Int] = []
        var levels: [Double] = []
        var rank = 0
        while Stretch.isVisible(centre: Stretch.centre(rank: rank, progress: 0, canvas: canvas)) {
            if let share = windowShare(offset: rank * Stretch.windowTicks, shares: shares) {
                ranks.append(rank)
                levels.append(shown(share, reveal: reveal))
            }
            rank += 1
        }
        let held = VisualizerMath.peakHold(levels, ticks: Stretch.stillHold)
        return ranks.indices.map { index in
            bar(
                ranks[index],
                at: Stretch.centre(rank: ranks[index], progress: 0, canvas: canvas),
                level: held[index],
                canvas: canvas
            )
        }
    }

    /// The strongest share of a window's three ticks, or `nil` while they are
    /// pending or off the history.
    private static func windowShare(offset: Int, shares: [Double]) -> Double? {
        let newest = shares.count - 1
        var peak: Double?
        for tap in 0..<Stretch.windowTicks {
            let index = newest - (max(0, offset) + tap)
            guard index >= 0, index < shares.count else { continue }
            let share = shares[index]
            guard share.isFinite else { continue }
            let clamped = min(1, max(0, share))
            peak = max(peak ?? clamped, clamped)
        }
        return peak
    }

    /// One mark of the row: its share and the moment it became final.
    private static func mark(
        offset: Int,
        shares: [Double],
        ready: [Double]
    ) -> (share: Double, ready: Double)? {
        let newest = shares.count - 1
        var found: (share: Double, ready: Double)?
        for tap in 0..<Stretch.windowTicks {
            let index = newest - (max(0, offset) + tap)
            guard index >= 0, index < shares.count else { continue }
            let share = shares[index]
            guard share.isFinite else { continue }
            let clamped = min(1, max(0, share))
            if found == nil || clamped > found!.share {
                found = (clamped, ready[index])
            }
        }
        return found
    }

    /// One bar of the row at a place, measured against the canvas.
    private static func bar(_ window: Int, at centre: CGFloat, level: Double, canvas: CGFloat) -> Bar {
        let crossed = Stretch.age(centre: centre, canvas: canvas)
        return Bar(
            window: window,
            centre: centre,
            width: Stretch.barWidth * Stretch.widthShare(age: crossed),
            height: Stretch.height(level),
            ink: Stretch.ink(age: crossed),
            value: level
        )
    }
}
