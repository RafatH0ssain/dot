import Foundation

/// Wall-clock frame budgets are enforced on this Mac, in `scripts/install.sh`
/// and `scripts/fluidity-gate.sh`. Hosted CI runners miss them by 2-5x for
/// reasons unrelated to the code, so the CI gate sets `DOT_FRAME_TIMING=report`:
/// the numbers are still printed, every structural check still runs, and rate
/// and gap checks are scaled by that factor instead of dropped.
enum FrameTiming {
    static let isEnforced = ProcessInfo.processInfo.environment["DOT_FRAME_TIMING"] != "report"

    /// How much slower than this Mac a hosted runner may be.
    static let reportSlowdown = 5.0

    /// The count a rate check requires: `local` when budgets are enforced,
    /// otherwise `local` scaled by ``reportSlowdown`` and never below two, so
    /// an animation that draws once and freezes still fails.
    static func minimumCount(_ local: Int) -> Int {
        isEnforced ? local : max(2, Int((Double(local) / reportSlowdown).rounded(.up)))
    }

    /// The longest an animation may go without drawing: 100 ms here, 250 ms
    /// on a hosted runner, whose swatch intervals reach a p95 of about 105 ms.
    /// Watched over ``observationSeconds(_:)``, either fails a swatch that
    /// stops drawing. On a hosted runner this is a liveness check on draw
    /// callbacks (about 4 fps passes); no check here compares rendered pixels.
    static var maximumGapMS: Double { isEnforced ? 100 : 250 }

    /// How long an animation is watched: `local` here, three times that on a
    /// hosted runner, so a freeze outlasts ``maximumGapMS`` by a wide margin
    /// instead of hiding in the tail of a window barely longer than the gap.
    static func observationSeconds(_ local: Double) -> Double {
        isEnforced ? local : local * 3
    }

    /// The longest stretch of `start...end` with no draw, counting the lead
    /// before the first draw and the tail after the last, in milliseconds.
    static func longestGapMS(draws: [CFTimeInterval], start: CFTimeInterval, end: CFTimeInterval) -> Double {
        var previous = start
        var longest = 0.0
        for draw in draws.sorted() where draw >= start {
            longest = max(longest, draw - previous)
            previous = draw
        }
        longest = max(longest, end - previous)
        return longest * 1000
    }

    /// The History scroll p95 on a hosted runner, as a multiple of the row
    /// layout reference timed beside it
    /// (``AnimationFluidityTests/historyRowReferenceMS``), the same thread CPU
    /// clock on the same thread.
    ///
    /// The scroll is judged in milliseconds on this Mac, where its p95 was 5.4
    /// to 19.2 ms over 33 runs at natural load and 5.4 to 40.5 ms with three
    /// more runs under a load of 24 to 32. On a hosted runner a millisecond
    /// ceiling measures the runner: the last ten CI runs on main measured a p95
    /// of 12.1 ms to 95.8 ms. The ratio to the reference stayed at 5.2 to 11.1
    /// over all 36 runs on this Mac.
    ///
    /// The ceiling is 14.6, 2.13 times the median ratio over the 33 runs at
    /// natural load (14.6 / 6.842 = 2.13) and 1.31 times the highest ratio,
    /// 11.146. A regression in the row has to raise the scroll's cost by about
    /// 2.1 times to fail: 30 ms injected into every scroll step measured a
    /// ratio of 24.9 to 26.5 at natural load and 15.2 to 17.8 under a load of
    /// 24, where a healthy run stayed at 8.0 to 10.0.
    ///
    /// The ratio only sees work the History rows do that the reference does
    /// not. A regression in what the two share, a `DotTheme` or `DotType`
    /// change, SwiftUI text or shape layout, or the Core Animation commit,
    /// slows both sides and is absorbed here; the enforced 15 ms gate on this
    /// Mac (scripts/fluidity-gate.sh) still catches it.
    static let historyScrollReferenceRatioCeiling = 14.6
}
