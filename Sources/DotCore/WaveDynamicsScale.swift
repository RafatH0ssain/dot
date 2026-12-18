import Foundation

/// The map the Wave row draws a level in dBFS through.
///
/// A bar's height is a share of the row's reach on this map of a level in
/// dBFS above the bottom of the meter's own window. The map is absolute: it
/// reads dBFS, so the same voice on the same window draws the same height on
/// every take, and the window's bottom is the meter's, so a quiet headset's
/// room is still the floor the voice is drawn above.
public enum WaveDynamicsMap {
    /// How far above the window's bottom the map's zero sits, in decibels.
    ///
    /// The bottom of the scale is the room, and a room is not a voice: the six
    /// decibels above it are the hairline, so a fan the floor tracker has not
    /// learned yet is drawn at rest instead of as a voice.
    public static let offsetDB: Double = 6
    /// How many decibels the map's body spans when no speech level is known.
    public static let spanDB: Double = 36
    /// How far above the learned speech level the map's top sits, in decibels.
    public static let speechHeadroomDB: Double = 10
    /// The narrowest span a learned speech level may ask for, in decibels.
    public static let minimumSpanDB: Double = 30
    /// The widest span a learned speech level may ask for, in decibels.
    public static let maximumSpanDB: Double = 50
    /// Where the squared toe ends, as a share of the span.
    public static let toeEnd: Double = 0.1
    /// The decibels a silent bin is given before it reaches the map.
    public static let silenceDBFS: Double = LevelScale.silenceDBFS
    /// Where the soft top starts bending, in share.
    public static let softTopStart: Double = 0.8
    /// How far the soft top may rise above that, in share.
    public static let softTopRange: Double = 0.2

    /// A level in dBFS that is safe to put through the map or a follower.
    public static func finite(_ decibels: Double) -> Double {
        decibels.isFinite ? decibels : silenceDBFS
    }

    /// The span a take is drawn over, from the input's learned speech level.
    ///
    /// With `L_s` the speech level the calibration book learned for the input,
    /// `B` the bottom of the meter's window for the take, and `T = L_s + 10`
    /// the map's top: `S = clamp(T - (B + 6), 30, 50)`. An input with no
    /// learned speech level keeps the fixed span, ``spanDB``.
    public static func spanDB(learnedSpeechDBFS: Double?, windowBottomDBFS: Double) -> Double {
        guard let speech = learnedSpeechDBFS, speech.isFinite, windowBottomDBFS.isFinite else {
            return spanDB
        }
        let top = speech + speechHeadroomDB
        return min(max(top - (windowBottomDBFS + offsetDB), minimumSpanDB), maximumSpanDB)
    }

    /// The share of the row's reach a level draws, from `0` to nearly `1`.
    ///
    /// With `B` the bottom of the meter's window, `S` the map's span and `L`
    /// the level in dBFS:
    ///
    ///     u = (L - (B + 6)) / S
    ///
    /// `u <= 0` is the hairline and the share is zero. Below `u = 0.1` the
    /// toe squares in, `s = u^2 / 0.2`, so a whisper just above the room rises
    /// out of the hairline without a step. Above it the body is straight in
    /// decibels, `s = u - 0.05`, which is `0.64 pt/dB` on the 24 pt row with
    /// the fixed 36 dB span. Above `s = 0.8` the soft top bends as
    /// `0.8 + 0.2 tanh((s - 0.8) / 0.2)`, which approaches one and never
    /// clamps: a louder level is always drawn taller, and no level is
    /// flattened against a ceiling.
    ///
    /// - Parameters:
    ///   - decibels: the level in dBFS.
    ///   - windowBottomDBFS: the bottom of the meter's window for the take.
    ///   - spanDB: the map's span in decibels; ``spanDB`` when no learned
    ///     speech level sets it.
    public static func share(
        decibels: Double,
        windowBottomDBFS: Double,
        spanDB: Double = WaveDynamicsMap.spanDB
    ) -> Double {
        let level = finite(decibels)
        let span = spanDB.isFinite && spanDB > 0 ? spanDB : WaveDynamicsMap.spanDB
        let u = (level - (windowBottomDBFS + offsetDB)) / span
        guard u > 0 else { return 0 }
        var s: Double
        if u < toeEnd {
            s = u * u / (2 * toeEnd)
        } else {
            s = u - toeEnd / 2
        }
        if s > softTopStart {
            s = softTopStart + softTopRange * tanh((s - softTopStart) / softTopRange)
        }
        return s
    }

    /// How fast the contrast follower follows a rise, in seconds.
    public static let contrastAttackTau: TimeInterval = 0.120
    /// How fast the contrast follower lets go, in seconds.
    public static let contrastReleaseTau: TimeInterval = 0.500
    /// How much of the distance a level stands above the slow follower is
    /// added back to it, in dB.
    public static let contrastGain: Double = 0.5
    /// How fast the drawn level may fall, in decibels per 50 ms bin.
    ///
    /// The contrast only lifts: a level below the follower is drawn at its own
    /// level, so a dip is no longer deepened, and this limit is what eases a
    /// fall. Its value sits between two bounds that come from the distance a
    /// level falls from the speech level to the level drawn at share 0.05,
    /// `u = 0.1`, which is `B + 6 + 0.1 S` dBFS and `0.9 S - 10` dB below the
    /// speech level (about 23 dB on a 36.41 dB span). A pause reaches share
    /// 0.05 within 200 ms only if four bins of fall cover that distance,
    /// which needs r above about 5.7 dB per bin. A dip of three bins (150 ms)
    /// stays above share 0.05 only if three bins of fall stay short of it,
    /// which needs r below 7.6 dB per bin. On that span, with the bar before
    /// the dip drawn at the speech level, seven keeps a 150 ms dip above
    /// share 0.05 at every depth, and still draws a pause at the hairline,
    /// share zero, within 200 ms. Both bounds move with the input: the speech
    /// level sits `S - 10` dB above the hairline when the span is not
    /// clamped and less when it is clamped up to 30, so an input whose speech
    /// sits 23 dB above its floor (S = 30, 13 dB above the hairline) can
    /// draw a 100 ms dip at the hairline, and a wider span takes longer to
    /// draw a pause there. A dip that starts from a bar below the speech
    /// level can also reach the hairline.
    public static let fallLimitDBPerBin: Double = 7
    /// The bin length the fall limit is stated over, in seconds.
    public static let fallLimitBinSeconds: TimeInterval = 0.05

    /// One pole over a level series in decibels.
    ///
    /// It is the row's contrast: a level is lifted by half the distance it
    /// stands above the slow follower, `L + 0.5 max(0, L - slow)`, so a
    /// syllable stands above the voice it sits on and a sustained vowel
    /// settles back into the map instead of riding its top. A level below the
    /// follower is left at its own level, never pushed further down, and the
    /// fall limit ``fallLimitDBPerBin`` eases the way down.
    ///
    /// - Parameters:
    ///   - value: the follower's state, in dBFS.
    ///   - target: the new level, in dBFS.
    ///   - dt: how much of the series one step covers, in seconds.
    ///   - attackTau: the time constant when the level is rising, in seconds.
    ///   - releaseTau: the time constant when the level is falling, in seconds.
    /// - Returns: the follower after the step.
    public static func follower(
        _ value: Double,
        toward target: Double,
        dt: Double,
        attackTau: Double,
        releaseTau: Double
    ) -> Double {
        guard dt > 0 else { return value }
        let tau = target > value ? attackTau : releaseTau
        let coefficient = 1 - exp(-dt / tau)
        return value + (target - value) * coefficient
    }
}
