import CoreGraphics
import Foundation

/// A quantity with its first two derivatives in time, per millisecond and per
/// millisecond squared.
///
/// The row icons' stories are written in these, so every channel of a pose
/// carries its exact velocity: a play cut short settles from the pose and the
/// velocity it was drawn with, and the beats are checked against their own
/// derivatives rather than against differences of samples.
struct AboutJet: Equatable, Sendable {
    var value: Double
    var rate: Double
    var acceleration: Double

    init(_ value: Double, rate: Double = 0, acceleration: Double = 0) {
        self.value = value
        self.rate = rate
        self.acceleration = acceleration
    }

    static func + (a: AboutJet, b: AboutJet) -> AboutJet {
        AboutJet(a.value + b.value, rate: a.rate + b.rate, acceleration: a.acceleration + b.acceleration)
    }

    static func - (a: AboutJet, b: AboutJet) -> AboutJet {
        AboutJet(a.value - b.value, rate: a.rate - b.rate, acceleration: a.acceleration - b.acceleration)
    }

    static func * (a: AboutJet, b: AboutJet) -> AboutJet {
        AboutJet(
            a.value * b.value,
            rate: a.rate * b.value + a.value * b.rate,
            acceleration: a.acceleration * b.value + 2 * a.rate * b.rate + a.value * b.acceleration
        )
    }

    static func * (k: Double, a: AboutJet) -> AboutJet {
        AboutJet(k * a.value, rate: k * a.rate, acceleration: k * a.acceleration)
    }

    static func + (k: Double, a: AboutJet) -> AboutJet {
        AboutJet(k + a.value, rate: a.rate, acceleration: a.acceleration)
    }

    static func - (k: Double, a: AboutJet) -> AboutJet {
        AboutJet(k - a.value, rate: -a.rate, acceleration: -a.acceleration)
    }

    static func + (a: AboutJet, k: Double) -> AboutJet {
        AboutJet(a.value + k, rate: a.rate, acceleration: a.acceleration)
    }

    static func - (a: AboutJet, k: Double) -> AboutJet {
        AboutJet(a.value - k, rate: a.rate, acceleration: a.acceleration)
    }

    static func sin(_ a: AboutJet) -> AboutJet {
        let s = Foundation.sin(a.value)
        let c = Foundation.cos(a.value)
        return AboutJet(s, rate: c * a.rate, acceleration: c * a.acceleration - s * a.rate * a.rate)
    }

    static func cos(_ a: AboutJet) -> AboutJet {
        let s = Foundation.sin(a.value)
        let c = Foundation.cos(a.value)
        return AboutJet(c, rate: -s * a.rate, acceleration: -s * a.acceleration - c * a.rate * a.rate)
    }

    /// The quintic smoothstep `10u^3 - 15u^4 + 6u^5` from 0 at `start` to 1 at
    /// `end`: it leaves and arrives with no velocity and no acceleration, so
    /// beats placed end to end join without a kink.
    static func ease(_ t: Double, from start: Double, to end: Double) -> AboutJet {
        guard t > start else { return AboutJet(0) }
        guard t < end else { return AboutJet(1) }
        let length = end - start
        let u = (t - start) / length
        let w = 1 - u
        return AboutJet(
            u * u * u * (u * (6 * u - 15) + 10),
            rate: 30 * u * u * w * w / length,
            acceleration: 60 * u * w * (w - u) / (length * length)
        )
    }

    /// The cubic ease-in `u^3` from 0 at `start` to 1 at `end`: it leaves with
    /// no velocity and arrives at full speed, as a falling cup lands.
    static func easeIn(_ t: Double, from start: Double, to end: Double) -> AboutJet {
        guard t > start else { return AboutJet(0) }
        guard t < end else { return AboutJet(1) }
        let length = end - start
        let u = (t - start) / length
        return AboutJet(u * u * u, rate: 3 * u * u / length, acceleration: 6 * u / (length * length))
    }
}

/// A damped spring, `S(response, damping)`: a mass on a spring whose undamped
/// period is `response` milliseconds, with the damping ratio `damping`.
struct AboutIconSpring: Sendable {
    /// The undamped angular frequency, radians per millisecond.
    let frequency: Double
    let damping: Double

    init(response: Double, damping: Double) {
        frequency = 2 * .pi / response
        self.damping = damping
    }

    var dampedFrequency: Double { frequency * (1 - damping * damping).squareRoot() }

    /// The fraction of a release the spring swings past rest:
    /// `exp(-pi zeta / sqrt(1 - zeta^2))`.
    var overshoot: Double { exp(-.pi * damping / (1 - damping * damping).squareRoot()) }

    /// The spring's free motion toward zero, `tau` ms after it was at
    /// `displacement` moving at `velocity` per ms.
    func motion(_ tau: Double, displacement x0: Double, velocity v0: Double) -> AboutJet {
        let decay = damping * frequency
        let wd = dampedFrequency
        let a = x0
        let b = (v0 + decay * x0) / wd
        let envelope = exp(-decay * tau)
        let c = cos(wd * tau)
        let s = sin(wd * tau)
        let x = envelope * (a * c + b * s)
        let v = envelope * ((b * wd - decay * a) * c - (a * wd + decay * b) * s)
        return AboutJet(x, rate: v, acceleration: -frequency * frequency * x - 2 * decay * v)
    }

    /// How far the spring travels from rest after a kick of one unit per ms,
    /// in ms: the peak of `motion(_, displacement: 0, velocity: 1)`.
    var kickReach: Double {
        let decay = damping * frequency
        let wd = dampedFrequency
        let peak = atan2(wd, decay) / wd
        return exp(-decay * peak) * sin(wd * peak) / wd
    }
}

/// An icon's parts at one instant: up to eight channels, each a displacement
/// from the glyph in the channel's own unit (points, degrees or a fraction).
/// Zero in every channel is the glyph at rest.
struct AboutIconPose: Equatable, Sendable {
    var channels: SIMD8<Double>

    init(_ channels: SIMD8<Double> = .zero) {
        self.channels = channels
    }

    static let rest = AboutIconPose()

    subscript(channel: Int) -> Double { channels[channel] }
}

/// An icon's pose and the velocity of each channel, per ms.
struct AboutIconMotion: Equatable, Sendable {
    var pose = AboutIconPose.rest
    var rate = SIMD8<Double>.zero

    subscript(channel: Int) -> AboutJet {
        get { AboutJet(pose.channels[channel], rate: rate[channel]) }
        set {
            pose.channels[channel] = newValue.value
            rate[channel] = newValue.rate
        }
    }
}

/// The settle of a play that was cut short: each channel runs from the pose
/// and the velocity it had when the pointer left, along a cubic Hermite, to
/// its rest, which it reaches with no velocity.
///
/// Starting from the drawn velocity keeps the motion's speed continuous at the
/// cut, so the parts carry on for a moment and come home instead of stopping
/// dead. The excursion this allows is bounded: a channel moving at `v` away
/// from rest travels at most `4/27 * duration * |v|` further before it turns.
/// A channel whose rest repeats (a half turn of the globe or the slash) goes
/// to the repeat nearest to where a constant deceleration would stop it.
struct AboutIconSettle: Equatable, Sendable {
    let start: Double
    let duration: Double
    let origin: SIMD8<Double>
    let velocity: SIMD8<Double>
    let target: SIMD8<Double>

    init(start: Double, duration: Double, from motion: AboutIconMotion, periods: SIMD8<Double>) {
        self.start = start
        self.duration = duration
        origin = motion.pose.channels
        velocity = motion.rate
        var target = SIMD8<Double>.zero
        for channel in 0..<8 where periods[channel] > 0 {
            let period = periods[channel]
            let coast = origin[channel] + duration * velocity[channel] / 2
            target[channel] = period * (coast / period).rounded()
        }
        self.target = target
    }

    var end: Double { start + duration }

    private func progress(_ time: Double) -> Double {
        guard duration > 0 else { return 1 }
        return min(max((time - start) / duration, 0), 1)
    }

    func pose(at time: Double) -> AboutIconPose {
        let s = progress(time)
        let s2 = s * s
        let s3 = s2 * s
        let h00 = 2 * s3 - 3 * s2 + 1
        let h10 = s3 - 2 * s2 + s
        let h01 = 3 * s2 - 2 * s3
        return AboutIconPose(origin * h00 + velocity * (duration * h10) + target * h01)
    }

    /// The velocity of each channel at `time`, per ms.
    func rate(at time: Double) -> SIMD8<Double> {
        guard duration > 0 else { return .zero }
        let s = progress(time)
        let s2 = s * s
        let d00 = 6 * s2 - 6 * s
        let d10 = 3 * s2 - 4 * s + 1
        let d01 = 6 * s - 6 * s2
        return (origin * d00 + target * d01) / duration + velocity * d10
    }
}

/// Each row icon acts out what it stands for once per hover.
///
/// Times are milliseconds after the dwell. Every beat is a quintic smoothstep
/// unless it is written as a spring `S(response, damping)` or a cubic ease-in,
/// and every spring's tail is blended to exactly zero over its last 100 ms, so
/// a story ends on the glyph's own rest paths and the row swaps nothing when
/// the play is over.
extension AboutRowIcon {
    /// How long the story runs, from the end of the dwell to the rest frame.
    var storyDuration: Double {
        switch self {
        case .globe: 1_080
        case .code: 1_080
        case .issue: 1_100
        case .support: 1_120
        case .licence: 1_080
        case .welcome: 1_020
        case .log: 1_140
        }
    }

    /// The longest story; a hover never plays for longer.
    static let longestStory: Double = allCases.map(\.storyDuration).max() ?? 0

    /// For each channel whose rest repeats, the period, in the channel's unit:
    /// the globe's meridians and the code slash look the same after half a
    /// turn, and a wisp of steam that has lived its life is drawn as one not
    /// yet born. Zero for a channel whose only rest is zero.
    var channelPeriods: SIMD8<Double> {
        switch self {
        case .globe: SIMD8(180, 0, 0, 0, 0, 0, 0, 0)
        case .code: SIMD8(0, 0, 180, 0, 0, 0, 0, 0)
        case .support: SIMD8(0, 0, 0, 1, 1, 0, 0, 0)
        default: .zero
        }
    }

    /// The number of channels the icon's story moves.
    var channelCount: Int {
        switch self {
        case .globe: 1
        case .code: 3
        case .issue: 6
        case .support: 7
        case .licence: 4
        case .welcome: 6
        case .log: 3
        }
    }

    /// The pose with each repeating channel brought within half a period of
    /// zero; the pose the parts are drawn from.
    func reduced(_ pose: AboutIconPose) -> AboutIconPose {
        let periods = channelPeriods
        var channels = pose.channels
        for channel in 0..<8 where periods[channel] > 0 {
            let period = periods[channel]
            channels[channel] -= period * (channels[channel] / period).rounded()
        }
        return AboutIconPose(channels)
    }

    /// The pose and velocity `t` ms into the story.
    func story(at t: Double) -> AboutIconMotion {
        var motion = AboutIconMotion()
        guard t > 0 else { return motion }
        switch self {
        case .globe:
            // A wind-up the other way, a roll of the front meridians past half
            // a turn, and the unwind onto the half turn, which draws the rest.
            motion[0] = -8 * ease(t, 0, 140)
                + 192 * ease(t, 140, 800)
                - 4 * ease(t, 800, 1_080)

        case .code:
            // The brackets part to make room, the slash spins past half a turn
            // and unwinds, and the brackets snap shut one after the other.
            let spring = AboutIconSpring(response: 230, damping: 0.56)
            let parted = ease(t, 0, 190)
            let tail = 1 - ease(t, 980, 1_080)
            func bracket(closingAt close: Double) -> AboutJet {
                guard t >= close else { return Self.bracketSpread * parted }
                return Self.bracketSpread * (spring.motion(t - close, displacement: 1, velocity: 0) * tail)
            }
            motion[0] = bracket(closingAt: 690)
            motion[1] = bracket(closingAt: 725)
            motion[2] = 184 * ease(t, 150, 680) - 4 * ease(t, 680, 800)

        case .issue:
            // The bubble crouches, springs up tall (narrowing as it stretches,
            // so its area holds) and wobbles back down; its tail wags after it,
            // 50 ms behind. The mark crouches with it, jumps three points into
            // the room the bubble makes, lands squashed, hops once more and
            // settles; the dot leaves 40 ms after the stem and lands 20 ms
            // after it, so it never catches the falling stem.
            let shell = AboutIconSpring(response: 300, damping: 0.45)
            let crouch = Self.issueCrouch
            let stretch: AboutJet
            if t < 80 {
                stretch = -crouch * ease(t, 0, 80)
            } else if t < Self.issueRelease {
                stretch = -crouch + (1 + crouch) * ease(t, 80, 240)
            } else {
                stretch = shell.motion(t - Self.issueRelease, displacement: 1, velocity: 0) * (1 - ease(t, 900, 1_000))
            }
            motion[0] = Self.issueStretch * stretch
            // 12 deg, back to -9, out to 3.75 and home: the weights sum to
            // exactly zero in binary, so the tail ends exactly at rest.
            motion[1] = Self.issueWag * (ease(t, 130, 290) - 1.75 * ease(t, 390, 530)
                + 1.0625 * ease(t, 560, 700) - 0.3125 * ease(t, 700, 820))
            let hops = Self.issueHops
            let fade = 1 - ease(t, 1_000, 1_100)
            motion[2] = Self.hop(t, hops.stem.0, height: Self.issueJump) + Self.hop(t, hops.stem.1, height: Self.issueHop)
            var squash = Self.issueStemCrouch * (ease(t, 0, hops.stem.0.launch) - ease(t, hops.stem.0.launch, hops.stem.0.launch + 50))
            let stemSpring = Self.issueStemSpring
            if t > hops.stem.0.land {
                let speed = Self.landingSpeed(hops.stem.0, height: Self.issueJump)
                squash = squash + stemSpring.motion(t - hops.stem.0.land, displacement: 0, velocity: speed) * fade
            }
            if t > hops.stem.1.land {
                let speed = Self.landingSpeed(hops.stem.1, height: Self.issueHop)
                squash = squash + stemSpring.motion(t - hops.stem.1.land, displacement: 0, velocity: speed) * fade
            }
            motion[3] = squash
            motion[4] = Self.hop(t, hops.dot.0, height: Self.issueJump) + Self.hop(t, hops.dot.1, height: Self.issueHop)
            let dotSpring = AboutIconSpring(response: 150, damping: 0.5)
            var flatten = AboutJet(0)
            if t > hops.dot.0.land {
                flatten = flatten + (Self.issueSquash / dotSpring.kickReach)
                    * (dotSpring.motion(t - hops.dot.0.land, displacement: 0, velocity: 1) * fade)
            }
            if t > hops.dot.1.land {
                let ratio = Self.landingSpeed(hops.dot.1, height: Self.issueHop) / Self.landingSpeed(hops.dot.0, height: Self.issueJump)
                flatten = flatten + (Self.issueSquash * ratio / dotSpring.kickReach)
                    * (dotSpring.motion(t - hops.dot.1.land, displacement: 0, velocity: 1) * fade)
            }
            motion[5] = flatten

        case .support:
            // The cup is picked up on an arc and tipped, two wisps of steam
            // rise from it 80 ms apart, drawing on and fading as they go, and
            // the cup is set down: it falls the last of the way and the cup
            // and saucer give under it and rock. A wisp's age runs from 0 to
            // 1 over its life; 1 is a wisp that has gone, drawn as nothing,
            // so the age's rest repeats like the globe's half turn.
            let lift: AboutJet
            if t < 620 {
                lift = ease(t, 0, 300)
            } else if t < 825 {
                lift = 1 - AboutJet.easeIn(t, from: 620, to: 825)
            } else {
                lift = AboutJet(0)
            }
            motion[0] = Self.cupRise * lift
            motion[1] = -Self.cupSway * (lift * lift)
            motion[2] = Self.cupTilt * lift
            motion[3] = ease(t, Self.wispBirths.0, Self.wispBirths.0 + Self.wispLife)
            motion[4] = ease(t, Self.wispBirths.1, Self.wispBirths.1 + Self.wispLife)
            if t >= 825 {
                let spring = AboutIconSpring(response: 220, damping: 0.62)
                let tail = 1 - ease(t, 1_020, 1_120)
                let kick = spring.motion(t - 825, displacement: 0, velocity: 1) * tail
                motion[5] = (Self.landingDip / spring.kickReach) * kick
                motion[6] = (-Self.landingRock / spring.kickReach) * kick
            }

        case .licence:
            // The lines fade to guides and are written over again, left to
            // right, each pen stroke running a little long and drawing back;
            // the corner of the page flexes once the lower line is done. Once
            // the guides are whole again the written lengths return to zero,
            // which draws nothing new: a line at full ink looks the same
            // whatever part of it counts as written.
            let length = Self.licenceLineLength
            let overrun = Self.licenceOverrun
            motion[0] = Self.licenceGuideFade * (ease(t, 0, 130) - ease(t, 945, 1_010))
            let reset = ease(t, 1_010, 1_080)
            func written(from start: Double, to end: Double) -> AboutJet {
                let write = ease(t, start, end)
                let back = ease(t, end, end + 60)
                return length * (write - reset) + overrun * (write - back)
            }
            motion[1] = written(from: 130, to: 490)
            motion[2] = written(from: 525, to: 885)
            let spring = AboutIconSpring(response: 180, damping: 0.55)
            motion[3] = t < 960
                ? Self.creaseFlex * ease(t, 895, 960)
                : Self.creaseFlex * (spring.motion(t - 960, displacement: 1, velocity: 0)
                    * (1 - ease(t, 1_000, 1_080)))

        case .welcome:
            // Each star gathers itself, then opens and turns, and springs
            // home: the medium one first, the main one, then the tiny one.
            let spring = AboutIconSpring(response: 240, damping: 0.60)
            let tail = 1 - ease(t, 920, 1_020)
            func star(start: Double, open: Double, turn: Double) -> (AboutJet, AboutJet) {
                let peak = start + 240
                guard t >= peak else {
                    let tuck = ease(t, start, start + 100)
                    let opening = ease(t, start + 100, peak)
                    return (-0.10 * tuck + (0.10 + open) * opening, turn * opening)
                }
                let release = spring.motion(t - peak, displacement: 1, velocity: 0) * tail
                return (open * release, turn * release)
            }
            (motion[0], motion[1]) = star(start: 0, open: 0.12, turn: 18)
            (motion[2], motion[3]) = star(start: 250, open: 0.12, turn: -18)
            (motion[4], motion[5]) = star(start: 520, open: 0.20, turn: 18)

        case .log:
            // The lens lifts off its corner, reads the top line left to right,
            // turns down and reads the next line back, and swings home past
            // its corner before it settles there.
            let lens = Self.lensTravel(at: t)
            motion[0] = lens.x
            motion[1] = lens.y
            motion[2] = Self.handleTrail(lens)
        }
        return motion
    }

    // MARK: Story constants

    /// How far each code bracket steps out, in points.
    static let bracketSpread = 2.2
    /// The cup's rise, its sideways sway at the top of the arc, both in
    /// points, and its tilt in degrees, anticlockwise.
    static let cupRise = 2.2
    static let cupSway = 0.8
    static let cupTilt = 11.0
    /// The cup and saucer's dip and rock at the landing, points and degrees.
    static let landingDip = 0.5
    static let landingRock = 3.0
    /// The bubble's stretch at its tallest (a fraction of its height; its
    /// width narrows by the same factor), how far it crouches first (a
    /// fraction of that stretch), when it is let go, and how far its tail
    /// wags, in degrees.
    static let issueStretch = 0.165
    static let issueCrouch = 0.25
    static let issueRelease = 340.0
    static let issueWag = 12.0
    /// The mark's jump and its second hop, in points; how far the stem's top
    /// drops as it crouches, in points; and how much the stem and the dot
    /// squash as they land, as a fraction of their height.
    static let issueJump = 3.0
    static let issueHop = 1.0
    static let issueStemCrouch = 0.3
    static let issueSquash = 0.15
    /// The stem's length at rest.
    static let issueStemLength = 8.7971 - 4.7921

    /// When the stem and the dot take off and land, for the jump and the
    /// hop.
    static let issueHops = (
        stem: ((launch: 110.0, land: 450.0), (launch: 550.0, land: 746.0)),
        dot: ((launch: 150.0, land: 470.0), (launch: 590.0, land: 766.0))
    )

    /// The spring the stem lands on: kicked with the speed it falls at, it
    /// squashes the stem by `issueSquash` of its length, so the stem's top
    /// carries on at the speed it had and the squash is the landing. For a
    /// damping of 0.5 the reach of a kick scales with the response.
    static let issueStemSpring: AboutIconSpring = {
        let speed = landingSpeed(issueHops.stem.0, height: issueJump)
        let reach = issueSquash * issueStemLength / speed
        let unit = AboutIconSpring(response: 2 * .pi, damping: 0.5).kickReach
        return AboutIconSpring(response: 2 * .pi * reach / unit, damping: 0.5)
    }()

    /// A hop of `height` points between take-off and landing: a parabola in
    /// time, as a thrown thing rises and falls, fastest as it leaves and as
    /// it lands.
    static func hop(_ t: Double, _ flight: (launch: Double, land: Double), height: Double) -> AboutJet {
        guard t > flight.launch, t < flight.land else { return AboutJet(0) }
        let span = flight.land - flight.launch
        let u = (t - flight.launch) / span
        return AboutJet(
            4 * height * u * (1 - u),
            rate: 4 * height * (1 - 2 * u) / span,
            acceleration: -8 * height / (span * span)
        )
    }

    /// The speed a hop lands at, points per ms.
    static func landingSpeed(_ flight: (launch: Double, land: Double), height: Double) -> Double {
        4 * height / (flight.land - flight.launch)
    }

    /// When each wisp of steam is born and how long it lives, in ms.
    static let wispBirths = (180.0, 260.0)
    static let wispLife = 440.0

    /// The doc's text lines, their written overrun and the guides' fade.
    static let licenceLineLength = 11.4417 - 5.6416
    static let licenceOverrun = 0.3
    static let licenceGuideFade = 0.75
    /// How far the folded corner's crease moves toward the page's corner.
    static let creaseFlex = 0.35

    // MARK: The lens's route

    /// The lens at rest, in the glyph's points.
    static let lensDock = CGPoint(x: 11.7079, y: 14.8345)
    /// Where the lens reads: the two text lines' heights and the run along
    /// them, with the turn between them made of two quarter circles.
    static let lensRoute = (
        top: 5.4905, bottom: 8.2500,
        left: 6.3, right: 10.3, turn: 0.69
    )
    /// The control points of the lift-off and return arcs, relative to the
    /// dock, and the distance the lens runs past the dock on its return.
    static let lensDeparture = CGVector(dx: -5.30, dy: -3.17)
    static let lensReturn = CGVector(dx: -5.02, dy: -1.39)
    static let lensOvershoot = 0.35

    /// The length of the reading route from the top line's start to the
    /// lower line's end.
    static var lensScanLength: Double {
        let r = lensRoute
        let straight = r.right - r.left
        return 2 * straight + .pi * r.turn + (r.bottom - r.top - 2 * r.turn)
    }

    /// Where the lens runs past its dock on the return, relative to the dock.
    static var lensPastDock: CGVector {
        let length = hypot(lensReturn.dx, lensReturn.dy)
        return CGVector(dx: -lensReturn.dx / length * lensOvershoot, dy: -lensReturn.dy / length * lensOvershoot)
    }

    /// The lens's offset from its dock `t` ms into the story.
    static func lensTravel(at t: Double) -> (x: AboutJet, y: AboutJet) {
        let r = lensRoute
        let dock = lensDock
        let start = CGVector(dx: r.left - dock.x, dy: r.top - dock.y)
        let end = CGVector(dx: r.left - dock.x, dy: r.bottom - dock.y)
        if t < 240 {
            return bezier(.zero, lensDeparture, start, ease(t, 0, 240))
        }
        if t < 760 {
            let s = lensScanLength * ease(t, 240, 760)
            let point = scanPoint(s)
            return (AboutJet(Double(-dock.x)) + point.x, AboutJet(Double(-dock.y)) + point.y)
        }
        if t < 980 {
            return bezier(end, lensReturn, lensPastDock, ease(t, 760, 980))
        }
        let home = 1 - ease(t, 980, 1_140)
        return (Double(lensPastDock.dx) * home, Double(lensPastDock.dy) * home)
    }

    /// A point on the quadratic Bezier `a`, `b`, `c` at the parameter `u`.
    private static func bezier(_ a: CGVector, _ b: CGVector, _ c: CGVector, _ u: AboutJet) -> (x: AboutJet, y: AboutJet) {
        let uu = u * u
        func axis(_ p0: Double, _ p1: Double, _ p2: Double) -> AboutJet {
            p0 + (2 * (p1 - p0) * u + (p0 - 2 * p1 + p2) * uu)
        }
        return (axis(a.dx, b.dx, c.dx), axis(a.dy, b.dy, c.dy))
    }

    /// The point `s` points along the reading route, in the glyph's points:
    /// right along the top line, a quarter circle down, a short drop, a
    /// quarter circle back, and left along the lower line.
    private static func scanPoint(_ s: AboutJet) -> (x: AboutJet, y: AboutJet) {
        let r = lensRoute
        let straight = r.right - r.left
        let arc = .pi / 2 * r.turn
        let drop = r.bottom - r.top - 2 * r.turn
        if s.value < straight {
            return (r.left + s, AboutJet(r.top))
        }
        if s.value < straight + arc {
            let angle = (1 / r.turn) * (s - straight)
            return (r.right + r.turn * AboutJet.sin(angle), (r.top + r.turn) - r.turn * AboutJet.cos(angle))
        }
        if s.value < straight + arc + drop {
            return (AboutJet(r.right + r.turn), (r.top + r.turn) + (s - (straight + arc)))
        }
        if s.value < straight + 2 * arc + drop {
            let angle = (1 / r.turn) * (s - (straight + arc + drop))
            return (r.right + r.turn * AboutJet.cos(angle), (r.bottom - r.turn) + r.turn * AboutJet.sin(angle))
        }
        return (r.right - (s - (straight + 2 * arc + drop)), AboutJet(r.bottom))
    }

    /// The handle's resting direction from the lens's centre.
    static let handleDirection: CGVector = {
        let dx = 15.7945 - 11.7079
        let dy = 19.0029 - 14.8345
        let length = hypot(dx, dy)
        return CGVector(dx: dx / length, dy: dy / length)
    }()

    /// How many degrees the handle turns per point per ms of the lens's speed
    /// across it: chosen so the handle trails by 6 degrees at the fastest
    /// crossing in the story.
    static let handleTrailGain: Double = {
        var fastest = 0.0
        var t = 0.0
        while t <= 1_140 {
            let lens = lensTravel(at: t)
            let across = lens.x.rate * Double(handleDirection.dy) - lens.y.rate * Double(handleDirection.dx)
            fastest = max(fastest, abs(across))
            t += 0.5
        }
        return fastest > 0 ? 6 / fastest : 0
    }()

    /// The handle's turn, in degrees, as the lens moves: it lags behind the
    /// lens's motion across it, in proportion to that speed.
    private static func handleTrail(_ lens: (x: AboutJet, y: AboutJet)) -> AboutJet {
        let h = handleDirection
        let gain = handleTrailGain
        return AboutJet(
            gain * (lens.x.rate * Double(h.dy) - lens.y.rate * Double(h.dx)),
            rate: gain * (lens.x.acceleration * Double(h.dy) - lens.y.acceleration * Double(h.dx))
        )
    }
}

/// The quintic smoothstep jet, written short for the beat sheets.
private func ease(_ t: Double, _ start: Double, _ end: Double) -> AboutJet {
    AboutJet.ease(t, from: start, to: end)
}
