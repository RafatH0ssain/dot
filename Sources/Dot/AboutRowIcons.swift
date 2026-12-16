import AppKit
import Observation
import SwiftUI

/// The seven About row symbols, each rebuilt from strokes and fills so its
/// parts can move.
///
/// A row draws these parts at rest and while the icon plays its story; at
/// rest they cover the SF Symbol's ink (an ink-mask overlap of at least 0.92
/// at 2x on macOS 27, checked by the row icon tests). The geometry is in the
/// symbol image's own points at 16 pt medium, measured against renders of the
/// symbol.
enum AboutRowIcon: String, CaseIterable, Sendable {
    case globe = "globe"
    case code = "chevron.left.forwardslash.chevron.right"
    case issue = "exclamationmark.bubble"
    case support = "cup.and.saucer"
    case licence = "doc.text"
    case welcome = "sparkles"
    case log = "doc.text.magnifyingglass"

    var symbol: String { rawValue }

    /// The box the parts are drawn in: the symbol's layout box at 16 points
    /// medium and 2x on macOS 27, the glyphs the parts are fitted to. The
    /// leaf takes this fixed size rather than the symbol's, so a system that
    /// draws the symbol in another box cannot move the parts within the row.
    var layoutSize: CGSize {
        switch self {
        case .globe: CGSize(width: 19.5, height: 19.5)
        case .code: CGSize(width: 26.5, height: 18.5)
        case .issue: CGSize(width: 21.5, height: 19.5)
        case .support: CGSize(width: 24.5, height: 18.5)
        case .licence: CGSize(width: 17.5, height: 20)
        case .welcome: CGSize(width: 18, height: 21)
        case .log: CGSize(width: 17.5, height: 22.5)
        }
    }

    /// Room around the layout box for parts that travel past it. The wisps
    /// of steam over the lifted cup rise to almost nine points above the
    /// box's top, inside the ten and three quarter points a 40 pt row leaves
    /// above it; every other story stays within three.
    var canvasMargin: CGFloat { self == .support ? 9.5 : 3 }

    /// One drawing step.
    enum Ink {
        /// A stroke at an opacity, drawn only inside `clip` when there is one.
        case stroke(Path, CGFloat, opacity: Double, clip: Path?)
        case fill(Path)
        /// Erases what is under it, wholly at a strength of 1, for a part
        /// that sits in front of another with a gap around it.
        case erase(Path, Double)
    }

    /// The parts at `pose`, as a list; for tests and renders. The leaf draws
    /// them straight into its canvas without building the list.
    func inks(_ pose: AboutIconPose) -> [Ink] {
        var list = AboutIconInkList()
        emit(pose, into: &list)
        return list.inks
    }

    /// Whether the parts at `pose` erase something, and so are drawn in a
    /// layer of their own: the cup clears the saucer behind it, the lens the
    /// page around it, and the doc fades its lines to guides.
    func erases(_ pose: AboutIconPose) -> Bool {
        switch self {
        case .support, .log: true
        case .licence: pose[0] > 0
        default: false
        }
    }

    /// Hands the parts at `pose` to `sink`, back to front.
    func emit<Sink: AboutIconInkSink>(_ pose: AboutIconPose, into sink: inout Sink) {
        let pose = reduced(pose)
        switch self {
        case .globe: Self.globe(turn: pose[0], into: &sink)
        case .code: Self.code(pose, into: &sink)
        case .issue: Self.issue(pose, into: &sink)
        case .support: Self.support(pose, into: &sink)
        case .licence: Self.licence(pose, into: &sink)
        case .welcome: Self.welcome(pose, into: &sink)
        case .log: Self.log(pose, into: &sink)
        }
    }

    // MARK: Geometry

    private static let quarter = CGFloat.pi / 2

    /// The globe turns about its polar axis.
    ///
    /// Its meridians are half great circles from pole to pole. The glyph
    /// draws the three in front, at longitudes 0 and plus and minus `phi`,
    /// whose projected half-widths are `R sin(longitude)`: the centre line and
    /// the two halves of the ellipse. The three behind them, half a turn on,
    /// come round to the front as the globe turns, so half a turn draws the
    /// glyph again; the two on the limb, a quarter turn from the centre line,
    /// cross the middle while the others are out at the limb, so the globe
    /// never turns empty. A meridian fades as it nears the limb, where it
    /// would thicken the rim, and is hidden behind it, so the two on the limb
    /// are not drawn at rest. The rim and the parallels do not move; a turn
    /// about the axis leaves them in place, and they are built once.
    ///
    /// At rest the globe is the glyph the row drew before the stories, in
    /// main's own strokes: the rim, the axis line, one ellipse for the two
    /// outer meridians, and the parallels. The turning globe draws those four
    /// strokes at every turn, its meridians narrowing and widening from the
    /// rest ones; a stroke a hundred-thousandth of a point from rest draws
    /// the rest frame at 2x, so a story that starts or ends on rest starts
    /// and ends on the glyph.
    private static func globe<Sink: AboutIconInkSink>(turn: Double, into sink: inout Sink) {
        let g = globeGeometry
        guard turn != 0 else {
            sink.stroke(globeRing, width: g.rim, opacity: 1, clip: nil)
            sink.stroke(globeRestAxis, width: g.grid, opacity: 1, clip: nil)
            sink.stroke(globeRestMeridian, width: g.grid, opacity: 1, clip: nil)
            sink.stroke(globeParallels, width: g.grid, opacity: 1, clip: nil)
            return
        }
        globeFrame(turn: turn, into: &sink)
        sink.stroke(globeParallels, width: g.grid, opacity: 1, clip: nil)
    }

    /// The globe's axis at rest, as main drew it: a line from pole to pole.
    private static let globeRestAxis: Path = {
        let g = globeGeometry
        var axis = Path()
        axis.move(to: CGPoint(x: g.centre.x, y: g.centre.y - g.radius))
        axis.addLine(to: CGPoint(x: g.centre.x, y: g.centre.y + g.radius))
        return axis
    }()

    /// The globe's outer meridians at rest, as main drew them: one full
    /// ellipse whose half-width is `R sin(phi)`, sampled from angle zero all
    /// the way round.
    private static let globeRestMeridian: Path = {
        let g = globeGeometry
        let phi = asin(Double(g.halfWidth / g.radius))
        var meridian = Path()
        meridian.addEllipseArc(
            centre: g.centre,
            rx: g.radius * CGFloat(sin(phi)),
            ry: g.radius,
            from: 0,
            to: 4 * quarter
        )
        return meridian
    }()

    static let globeGeometry = (
        centre: CGPoint(x: 9.5676, y: 9.5741),
        radius: CGFloat(7.4549),
        rim: CGFloat(1.0736),
        grid: CGFloat(1.0560),
        latitude: CGFloat(4.8938),
        bow: CGFloat(1.4723),
        reach: CGFloat(5.6370),
        halfWidth: CGFloat(3.3596)
    )

    /// The equator and the two parallels either side of it.
    private static let globeParallels: Path = {
        let g = globeGeometry
        var parallels = Path()
        parallels.move(to: CGPoint(x: g.centre.x - g.radius, y: g.centre.y))
        parallels.addLine(to: CGPoint(x: g.centre.x + g.radius, y: g.centre.y))
        parallels.move(to: CGPoint(x: g.centre.x - g.reach, y: g.centre.y - g.latitude))
        parallels.addQuadCurve(
            to: CGPoint(x: g.centre.x + g.reach, y: g.centre.y - g.latitude),
            control: CGPoint(x: g.centre.x, y: g.centre.y - g.latitude + 2 * g.bow)
        )
        parallels.move(to: CGPoint(x: g.centre.x - g.reach, y: g.centre.y + g.latitude))
        parallels.addQuadCurve(
            to: CGPoint(x: g.centre.x + g.reach, y: g.centre.y + g.latitude),
            control: CGPoint(x: g.centre.x, y: g.centre.y + g.latitude - 2 * g.bow)
        )
        return parallels
    }()

    private static let globeRing: Path = {
        let g = globeGeometry
        var ring = Path()
        ring.addEllipseArc(centre: g.centre, rx: g.radius, ry: g.radius, from: 0, to: 4 * quarter)
        return ring
    }()

    /// A meridian one point across at the equator, on the vertical through
    /// x = 0. Stretched across by `R sin(longitude)` and moved onto the
    /// globe's centre it has the chords of the meridian at that longitude
    /// built in place: the same chord count, which depends only on the
    /// radius, and the same points, since each is `centre + rx cos(angle)`.
    private static let unitMeridian: Path = {
        let g = globeGeometry
        var meridian = Path()
        meridian.addEllipseArc(centre: CGPoint(x: 0, y: g.centre.y), rx: 1, ry: g.radius, from: -quarter, to: quarter)
        return meridian
    }()

    /// The longitude of the glyph's outer meridians, `phi`, in radians.
    static let globeMeridianLongitude = asin(Double(globeGeometry.halfWidth / globeGeometry.radius))

    /// The meridians' longitudes at rest: the three in front, the three half
    /// a turn behind them, and the two on the limb.
    private static let globeMeridians: [Double] = {
        let phi = globeMeridianLongitude
        return [0, phi, -phi, .pi / 2, -.pi / 2, .pi, .pi + phi, .pi - phi]
    }()

    /// Where a meridian fades, as its gap to the rim at the equator in stroke
    /// widths: gone within one and a quarter strokes, whole from three and a
    /// half out. The gap narrows toward the poles, so at the edge of the
    /// globe's middle half a meridian one and a half strokes from the rim at
    /// the equator is half a pixel from it at 2x; it is all but gone there.
    /// The glyph's outer meridians sit 3.88 strokes in, so the rest is whole.
    static let meridianFade = (gone: 1.25, whole: 3.5)

    /// A meridian's opacity at `longitude` radians: 0 behind the globe, and
    /// fading as its stroke closes on the rim's.
    static func meridianOpacity(_ longitude: Double) -> Double {
        guard cos(longitude) > 0 else { return 0 }
        let g = globeGeometry
        let gap = Double(g.radius) * (1 - abs(sin(longitude))) / Double(g.grid)
        let u = (gap - meridianFade.gone) / (meridianFade.whole - meridianFade.gone)
        if u >= 1 { return 1 }
        if u <= 0 { return 0 }
        return u * u * u * (u * (6 * u - 15) + 10)
    }

    /// The rim and the meridians at `turn` degrees: the near-vertical strokes
    /// of the globe, without the parallels.
    ///
    /// The meridian nearest the axis is stroked on its own and the whole ones
    /// either side of it in one path, as main stroked the axis line and the
    /// outer ellipse, and a meridian fading at the limb on its own with its
    /// opacity. A stroke drawn on its own is composited on its own where the
    /// meridians meet at the poles, so grouping them as main did keeps those
    /// pole pixels the same at every turn, and the globe has no step where it
    /// leaves rest.
    static func globeFrame<Sink: AboutIconInkSink>(turn: Double, into sink: inout Sink) {
        let g = globeGeometry
        sink.stroke(globeRing, width: g.rim, opacity: 1, clip: nil)
        let theta = turn * .pi / 180
        var drawn: [(width: CGFloat, opacity: Double)] = []
        for rest in globeMeridians {
            let longitude = remainder(rest + theta, 2 * .pi)
            let opacity = meridianOpacity(longitude)
            guard opacity > 0 else { continue }
            drawn.append((g.radius * CGFloat(sin(longitude)), opacity))
        }
        let nearestAxis = drawn.indices.min { abs(drawn[$0].width) < abs(drawn[$1].width) }
        var whole = Path()
        for (index, meridian) in drawn.enumerated() {
            let across = CGAffineTransform(a: meridian.width, b: 0, c: 0, d: 1, tx: g.centre.x, ty: 0)
            if index == nearestAxis {
                sink.stroke(Self.axisMeridian(width: meridian.width), width: g.grid, opacity: meridian.opacity, clip: nil)
            } else if meridian.opacity < 1 {
                sink.stroke(unitMeridian.applying(across), width: g.grid, opacity: meridian.opacity, clip: nil)
            } else {
                whole.addPath(unitMeridian, transform: across)
            }
        }
        sink.stroke(whole, width: g.grid, opacity: 1, clip: nil)
    }

    /// The meridian nearest the axis at `width`, in chords no further than a
    /// thousandth of a point from the curve: one chord while it is narrow, so
    /// the axis at rest is main's own two-point line, and a fan as it widens.
    ///
    /// A line sampled as a fan of chords is not that line's stroke: the joins
    /// at its inner vertices darken the pixels along the edge, a few dozen
    /// 255ths at 2x. The axis is the one meridian that narrows onto a line,
    /// so it is sampled by its own width rather than once at full width.
    private static func axisMeridian(width: CGFloat) -> Path {
        let g = globeGeometry
        let tolerance: CGFloat = 0.001
        let count = max(1, Int((quarter * (abs(width) / tolerance).squareRoot()).rounded(.up)))
        var meridian = Path()
        for index in 0...count {
            let angle = -quarter + 2 * quarter * CGFloat(index) / CGFloat(count)
            let point = CGPoint(
                x: g.centre.x + width * cos(angle),
                y: g.centre.y + g.radius * sin(angle)
            )
            if index == 0 {
                meridian.move(to: point)
            } else {
                meridian.addLine(to: point)
            }
        }
        return meridian
    }

    /// The brackets step apart, the slash spins about its middle, and the
    /// brackets close on it.
    private static func code<Sink: AboutIconInkSink>(_ pose: AboutIconPose, into sink: inout Sink) {
        let tip: CGFloat = 2.7436
        let end: CGFloat = 8.0006
        let cy: CGFloat = 9.0251
        let half: CGFloat = 4.8311
        let axis: CGFloat = 13.0497
        let leftSpread = CGFloat(pose[0])
        let rightSpread = CGFloat(pose[1])
        var left = Path()
        left.move(to: CGPoint(x: end - leftSpread, y: cy - half))
        left.addLine(to: CGPoint(x: tip - leftSpread, y: cy))
        left.addLine(to: CGPoint(x: end - leftSpread, y: cy + half))
        var right = Path()
        right.move(to: CGPoint(x: 2 * axis - end + rightSpread, y: cy - half))
        right.addLine(to: CGPoint(x: 2 * axis - tip + rightSpread, y: cy))
        right.addLine(to: CGPoint(x: 2 * axis - end + rightSpread, y: cy + half))
        let start = CGPoint(x: 11.1278, y: 15.7549)
        let finish = CGPoint(x: 15.0491, y: 2.3301)
        var slash = Path()
        slash.move(to: start)
        slash.addLine(to: finish)
        let middle = CGPoint(x: (start.x + finish.x) / 2, y: (start.y + finish.y) / 2)
        sink.stroke(left, width: 1.4321, opacity: 1, clip: nil)
        sink.stroke(right, width: 1.4321, opacity: 1, clip: nil)
        sink.stroke(slash.applying(rotation(about: middle, degrees: CGFloat(pose[2]))), width: 1.4335, opacity: 1, clip: nil)
    }

    /// The bubble stretches up from its bottom edge, narrowing about its
    /// middle as it does so its area holds; its tail keeps its shape and wags
    /// about the middle of its root, which rides the bubble's bottom edge.
    /// The stem jumps and its top drops as it squashes; the dot jumps after
    /// it and flattens onto its bottom as it lands.
    private static func issue<Sink: AboutIconInkSink>(_ pose: AboutIconPose, into sink: inout Sink) {
        let b = bubblePoints
        let stretch = CGFloat(pose[0])
        let shell = CGAffineTransform(translationX: -b.middle, y: -b.floor)
            .concatenating(CGAffineTransform(scaleX: 1 / (1 + stretch), y: 1 + stretch))
            .concatenating(CGAffineTransform(translationX: b.middle, y: b.floor))
        var bubble = bubbleBody.applying(shell)
        let root = CGPoint(x: b.root, y: b.floor).applying(shell)
        let wag = CGFloat(pose[1]) * .pi / 180
        let arm = CGVector(dx: b.tail.x - b.root, dy: b.tail.y - b.floor)
        bubble.addLine(to: CGPoint(
            x: root.x + arm.dx * cos(wag) - arm.dy * sin(wag),
            y: root.y + arm.dx * sin(wag) + arm.dy * cos(wag)
        ))
        bubble.closeSubpath()
        let markX: CGFloat = 10.6656
        let lift = CGFloat(pose[2])
        var stem = Path()
        stem.move(to: CGPoint(x: markX, y: 4.7921 - lift + CGFloat(pose[3])))
        stem.addLine(to: CGPoint(x: markX, y: 8.7971 - lift))
        let dotRadius: CGFloat = 0.7862
        let flatten = CGFloat(pose[5])
        let tall = dotRadius * (1 - flatten)
        let wide = dotRadius / (1 - flatten)
        let bottom = 11.3104 + dotRadius - CGFloat(pose[4])
        let dot = Path(ellipseIn: CGRect(x: markX - wide, y: bottom - 2 * tall, width: 2 * wide, height: 2 * tall))
        sink.stroke(bubble, width: 1.2560, opacity: 1, clip: nil)
        sink.stroke(stem, width: 1.3173, opacity: 1, clip: nil)
        sink.fill(dot)
    }

    /// The bubble's middle, which it narrows about; its bottom edge, which it
    /// stretches up from; the middle of its tail's root, which the tail wags
    /// about; and the tail's point.
    static let bubblePoints = (
        middle: CGFloat((2.6290 + 18.7310) / 2),
        floor: CGFloat(14.1331),
        root: CGFloat((6.5984 + 10.5248) / 2),
        tail: CGPoint(x: 6.5984, y: 17.4562)
    )

    /// The bubble without its tail's point: from the tail's left side round
    /// the four corners to its right side.
    private static let bubbleBody: Path = {
        let x0: CGFloat = 2.6290, y0: CGFloat = 2.1348
        let x1: CGFloat = 18.7310, y1: CGFloat = 14.1331
        let r: CGFloat = 2.8194
        let tailJoin: CGFloat = 10.5248
        var body = Path()
        body.move(to: CGPoint(x: bubblePoints.tail.x, y: y1))
        body.addLine(to: CGPoint(x: x0 + r, y: y1))
        body.addEllipseArc(centre: CGPoint(x: x0 + r, y: y1 - r), rx: r, ry: r, from: quarter, to: 2 * quarter)
        body.addLine(to: CGPoint(x: x0, y: y0 + r))
        body.addEllipseArc(centre: CGPoint(x: x0 + r, y: y0 + r), rx: r, ry: r, from: 2 * quarter, to: 3 * quarter)
        body.addLine(to: CGPoint(x: x1 - r, y: y0))
        body.addEllipseArc(centre: CGPoint(x: x1 - r, y: y0 + r), rx: r, ry: r, from: 3 * quarter, to: 4 * quarter)
        body.addLine(to: CGPoint(x: x1, y: y1 - r))
        body.addEllipseArc(centre: CGPoint(x: x1 - r, y: y1 - r), rx: r, ry: r, from: 0, to: quarter)
        body.addLine(to: CGPoint(x: tailJoin, y: y1))
        return body
    }()

    /// The cup rises on an arc, tipped back about the foot of its bowl, two
    /// wisps of steam rise from its mouth, and the cup comes down: the cup
    /// and saucer dip and rock together about the saucer's middle. The parts
    /// are built once at rest and moved each frame.
    private static func support<Sink: AboutIconInkSink>(_ pose: AboutIconPose, into sink: inout Sink) {
        let c = cup
        let parts = cupParts
        let landing = rotation(about: c.saucerCentre, degrees: -CGFloat(pose[6]))
            .concatenating(CGAffineTransform(translationX: 0, y: CGFloat(pose[5])))
        let lift = rotation(about: CGPoint(x: c.centre.x, y: c.centre.y + c.depth), degrees: -CGFloat(pose[2]))
            .concatenating(CGAffineTransform(translationX: CGFloat(pose[1]), y: -CGFloat(pose[0])))
            .concatenating(landing)
        sink.stroke(parts.saucer.applying(landing), width: c.width, opacity: 1, clip: nil)
        sink.erase(parts.body.applying(lift), strength: 1)
        sink.stroke(parts.rim.applying(lift), width: c.width, opacity: 1, clip: nil)
        sink.stroke(parts.top.applying(lift), width: c.width, opacity: 1, clip: nil)
        sink.stroke(parts.outline.applying(lift), width: c.width, opacity: 1, clip: nil)
        sink.stroke(parts.handle.applying(lift), width: c.width, opacity: 1, clip: nil)

        // A wisp's foot rides the cup's mouth, but the wisp rises straight
        // up from it, as steam does, whatever the cup's tilt.
        func wisp(_ age: Double, across: CGFloat, phase: Double) {
            let age = age < 0 ? age + 1 : age
            let opacity = wispOpacity(age)
            let head = smooth(age, from: wisps.appears, to: 0.5)
            guard opacity > 0, head > 0 else { return }
            let foot = CGPoint(x: c.centre.x + across, y: wisps.foot).applying(lift)
            let rise = wisps.rise * CGFloat(age)
            // The point `u` of the way up a whole wisp, and the curve's
            // derivative there with respect to `u`: a sway that widens as it
            // rises, over `turns` of a full wave.
            func point(_ u: Double) -> (at: CGPoint, slope: CGVector) {
                let angle = 2 * .pi * wisps.turns * u + phase
                let reach = 0.4 + 0.6 * u
                return (
                    CGPoint(x: foot.x + wisps.sway * CGFloat(reach * sin(angle)), y: foot.y - rise - wisps.height * CGFloat(u)),
                    CGVector(
                        dx: wisps.sway * CGFloat(0.6 * sin(angle) + reach * 2 * .pi * wisps.turns * cos(angle)),
                        dy: -wisps.height
                    )
                )
            }
            // Cubic pieces whose ends and tangents lie on the curve: within a
            // hundredth of a point of it, in a few elements.
            let step = head / Double(wisps.pieces)
            let third = CGFloat(step / 3)
            var from = point(0)
            var path = Path()
            path.move(to: from.at)
            for index in 1...wisps.pieces {
                let to = point(step * Double(index))
                path.addCurve(
                    to: to.at,
                    control1: CGPoint(x: from.at.x + from.slope.dx * third, y: from.at.y + from.slope.dy * third),
                    control2: CGPoint(x: to.at.x - to.slope.dx * third, y: to.at.y - to.slope.dy * third)
                )
                from = to
            }
            sink.stroke(path, width: wisps.width, opacity: opacity, clip: nil)
        }
        wisp(pose[3], across: wisps.left, phase: 0)
        wisp(pose[4], across: wisps.right, phase: .pi)
    }

    /// The wisps of steam: where each foot sits across the cup's mouth and
    /// how high, their height, how far they rise as they go, their sway, the
    /// part of a wave they make and their stroke (0.8 of the cup's), the
    /// cubic pieces each is drawn in, and the age below which a wisp is not
    /// drawn. That age is above the furthest a settle carries a wisp past the
    /// end of its life, so a wisp that has gone never comes back as a new one.
    static let wisps = (
        left: CGFloat(-1.5), right: CGFloat(1.3), foot: CGFloat(0.8),
        height: CGFloat(5.0), rise: CGFloat(2.0), sway: CGFloat(0.6), turns: 0.9, width: CGFloat(0.8 * 1.2160),
        pieces: 4, appears: 0.06
    )

    /// A wisp's opacity at `age`: it takes ink as it draws on, from none
    /// while it is shorter than three quarters of a point to full once it is
    /// two and a quarter points long, so its round end never shows alone as a
    /// dot; it fades out over the second half of its life.
    static func wispOpacity(_ age: Double) -> Double {
        let length = Double(wisps.height) * smooth(age, from: wisps.appears, to: 0.5)
        return smooth(length, from: 0.75, to: 2.25) * (1 - smooth(age, from: 0.55, to: 1))
    }

    /// The quintic smoothstep from 0 at `start` to 1 at `end`.
    static func smooth(_ x: Double, from start: Double, to end: Double) -> Double {
        if x <= start { return 0 }
        if x >= end { return 1 }
        let u = (x - start) / (end - start)
        return u * u * u * (u * (6 * u - 15) + 10)
    }

    /// The cup's mouth (its centre, half-width and the depth of its ellipse),
    /// the bowl's depth, the stroke, and the saucer's middle.
    private static let cup = (
        centre: CGPoint(x: 12.2473, y: 4.7705),
        rx: CGFloat(6.6334),
        rimRY: CGFloat(2.5983),
        depth: CGFloat(7.9696),
        width: CGFloat(1.2160),
        saucerCentre: CGPoint(x: 12.2552, y: 12.6155)
    )

    /// The cup and saucer at rest: the saucer, the cup's body (the region it
    /// hides of the saucer behind it), the bowl's outline, the near half of
    /// its mouth, the whole rim, and the handle.
    private static let cupParts: (saucer: Path, body: Path, outline: Path, top: Path, rim: Path, handle: Path) = {
        let c = cup.centre
        let rx = cup.rx
        let rimRY = cup.rimRY
        let topRY = cup.rimRY
        let depth = cup.depth
        let side: CGFloat = 0.8613
        let base: CGFloat = 0.4634
        var saucer = Path()
        saucer.addEllipseArc(centre: cup.saucerCentre, rx: 9.5916, ry: 3.5899, from: 0, to: 4 * quarter)
        saucer.closeSubpath()

        func bowl(_ path: inout Path) {
            path.addCurve(
                to: CGPoint(x: c.x, y: c.y + depth),
                control1: CGPoint(x: c.x - rx, y: c.y + side * depth),
                control2: CGPoint(x: c.x - base * rx, y: c.y + depth)
            )
            path.addCurve(
                to: CGPoint(x: c.x + rx, y: c.y),
                control1: CGPoint(x: c.x + base * rx, y: c.y + depth),
                control2: CGPoint(x: c.x + rx, y: c.y + side * depth)
            )
        }
        var body = Path()
        body.move(to: CGPoint(x: c.x - rx, y: c.y))
        bowl(&body)
        body.addEllipseArc(centre: c, rx: rx, ry: topRY, from: 4 * quarter, to: 2 * quarter, clockwise: true)
        body.closeSubpath()

        var outline = Path()
        outline.move(to: CGPoint(x: c.x - rx, y: c.y))
        bowl(&outline)
        var top = Path()
        top.addEllipseArc(centre: c, rx: rx, ry: topRY, from: 2 * quarter, to: 4 * quarter)
        var rim = Path()
        rim.addEllipseArc(centre: c, rx: rx, ry: rimRY, from: 0, to: 4 * quarter)
        rim.closeSubpath()
        var handle = Path()
        handle.addEllipseArc(centre: CGPoint(x: 19.2950, y: 7.2651), rx: 2.1203, ry: 1.9024, from: -quarter, to: quarter)
        return (saucer, body, outline, top, rim, handle)
    }()


    /// The two text lines at `pose`: one path for both, their stroke, the
    /// page's interior inside the outline stroke they are drawn within, the
    /// ends of each line's ink, and for each line the point where its written
    /// part ends and its faded guide begins.
    ///
    /// A line is one stroke, so the written part and the guide never overlap
    /// at the pen's tip; the guide is the stroke's ink past the cut, erased
    /// down to the guide's opacity. The cut runs from the start of the line's
    /// ink to its end as the written length runs from 0 to the line's length.
    static func licenceLines(_ pose: AboutIconPose) -> (
        path: Path, width: CGFloat, interior: CGRect,
        upper: (CGFloat, CGFloat), lower: (CGFloat, CGFloat), cuts: (CGFloat, CGFloat)
    ) {
        let x0: CGFloat = 2.6337, y0: CGFloat = 2.1338
        let x1: CGFloat = 14.6252, y1: CGFloat = 17.7417
        let stroke: CGFloat = 1.2504
        let width: CGFloat = 0.9770
        let start: CGFloat = 5.6416, end: CGFloat = 11.4417
        let length = end - start
        let cap = width / 2
        var path = Path()
        func line(_ y: CGFloat, written: Double) -> (ink: (CGFloat, CGFloat), cut: CGFloat) {
            let reach = CGFloat(written) > length ? start + CGFloat(written) : end
            path.move(to: CGPoint(x: start, y: y))
            path.addLine(to: CGPoint(x: reach, y: y))
            let cut = start - cap + CGFloat(written) * (length + 2 * cap) / length
            return ((start - cap, reach + cap), cut)
        }
        let upper = line(licenceLineHeights.upper, written: pose[1])
        let lower = line(licenceLineHeights.lower, written: pose[2])
        let interior = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            .insetBy(dx: stroke / 2, dy: stroke / 2)
        return (path, width, interior, upper.ink, lower.ink, (upper.cut, lower.cut))
    }

    static let licenceLineHeights = (upper: CGFloat(11.4881), lower: CGFloat(14.2472))

    /// The lines fade to guides and are written over again, and the folded
    /// corner's crease flexes toward the page's corner. The lines are drawn
    /// only inside the outline, so they never cross it.
    private static func licence<Sink: AboutIconInkSink>(_ pose: AboutIconPose, into sink: inout Sink) {
        let outline = licencePage.outline
        var fold = licencePage.fold
        let flex = CGFloat(pose[3])
        if flex != 0 {
            // Scaled toward the page's corner, so the crease's ends slide
            // along the top and right edges and its bend moves `flex` points.
            let corner = licencePage.corner
            let reach = hypot(licencePage.bend.x - corner.x, licencePage.bend.y - corner.y)
            let scale = 1 - flex / reach
            fold = fold.applying(
                CGAffineTransform(translationX: -corner.x, y: -corner.y)
                    .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                    .concatenating(CGAffineTransform(translationX: corner.x, y: corner.y))
            )
        }
        let lines = licenceLines(pose)
        sink.stroke(outline, width: 1.2504, opacity: 1, clip: nil)
        sink.stroke(fold, width: 1.2504, opacity: 1, clip: nil)
        sink.stroke(lines.path, width: lines.width, opacity: 1, clip: Path(lines.interior))
        let fade = pose[0]
        guard fade > 0 else { return }
        // Past each cut, the line's ink is erased down to the guide. The bands
        // hold only the lines: the outline and the crease are clear of them.
        let band = lines.width
        var guides = Path()
        func guide(_ y: CGFloat, cut: CGFloat, ink: (CGFloat, CGFloat)) {
            guard cut < ink.1 else { return }
            guides.addRect(CGRect(x: cut, y: y - band, width: ink.1 + band - cut, height: 2 * band))
        }
        guide(licenceLineHeights.upper, cut: lines.cuts.0, ink: lines.upper)
        guide(licenceLineHeights.lower, cut: lines.cuts.1, ink: lines.lower)
        if !guides.isEmpty {
            sink.erase(guides, strength: fade)
        }
    }

    /// The page's outline and its folded corner's crease, built once; the
    /// page's top right corner, toward which the crease flexes, and the
    /// crease's bend.
    private static let licencePage: (outline: Path, fold: Path, corner: CGPoint, bend: CGPoint) = {
        let x0: CGFloat = 2.6337, y0: CGFloat = 2.1338
        let x1: CGFloat = 14.6252, y1: CGFloat = 17.7417
        let r: CGFloat = 1.7274
        let foldX: CGFloat = 8.6248, foldY: CGFloat = 8.1762, foldR: CGFloat = 0.7557
        let cutX: CGFloat = 9.1917, cutY: CGFloat = 7.6494
        var outline = Path()
        outline.move(to: CGPoint(x: x0 + r, y: y0))
        outline.addLine(to: CGPoint(x: cutX, y: y0))
        outline.addLine(to: CGPoint(x: x1, y: cutY))
        outline.addLine(to: CGPoint(x: x1, y: y1 - r))
        outline.addEllipseArc(centre: CGPoint(x: x1 - r, y: y1 - r), rx: r, ry: r, from: 0, to: quarter)
        outline.addLine(to: CGPoint(x: x0 + r, y: y1))
        outline.addEllipseArc(centre: CGPoint(x: x0 + r, y: y1 - r), rx: r, ry: r, from: quarter, to: 2 * quarter)
        outline.addLine(to: CGPoint(x: x0, y: y0 + r))
        outline.addEllipseArc(centre: CGPoint(x: x0 + r, y: y0 + r), rx: r, ry: r, from: 2 * quarter, to: 3 * quarter)
        outline.closeSubpath()
        var fold = Path()
        fold.move(to: CGPoint(x: foldX, y: y0))
        fold.addLine(to: CGPoint(x: foldX, y: foldY - foldR))
        fold.addEllipseArc(
            centre: CGPoint(x: foldX + foldR, y: foldY - foldR),
            rx: foldR, ry: foldR, from: 2 * quarter, to: quarter, clockwise: true
        )
        fold.addLine(to: CGPoint(x: x1, y: foldY))
        return (outline, fold, CGPoint(x: x1, y: y0), CGPoint(x: foldX, y: foldY))
    }()

    /// Each star scales about its own centre and turns.
    private static func welcome<Sink: AboutIconInkSink>(_ pose: AboutIconPose, into sink: inout Sink) {
        func star(
            _ cx: CGFloat, _ cy: CGFloat, _ a: CGFloat, _ b: CGFloat, _ k: CGFloat, _ j: CGFloat,
            scale: Double, turn: Double
        ) {
            var star = Path()
            let top = CGPoint(x: cx, y: cy - a)
            star.move(to: top)
            star.addCurve(
                to: CGPoint(x: cx + b, y: cy),
                control1: CGPoint(x: cx + j * b, y: cy - k * a),
                control2: CGPoint(x: cx + k * b, y: cy - j * a)
            )
            star.addCurve(
                to: CGPoint(x: cx, y: cy + a),
                control1: CGPoint(x: cx + k * b, y: cy + j * a),
                control2: CGPoint(x: cx + j * b, y: cy + k * a)
            )
            star.addCurve(
                to: CGPoint(x: cx - b, y: cy),
                control1: CGPoint(x: cx - j * b, y: cy + k * a),
                control2: CGPoint(x: cx - k * b, y: cy + j * a)
            )
            star.addCurve(
                to: top,
                control1: CGPoint(x: cx - k * b, y: cy - j * a),
                control2: CGPoint(x: cx - j * b, y: cy - k * a)
            )
            star.closeSubpath()
            let pose = CGAffineTransform(translationX: -cx, y: -cy)
                .concatenating(CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
                .concatenating(CGAffineTransform(rotationAngle: CGFloat(turn) * .pi / 180))
                .concatenating(CGAffineTransform(translationX: cx, y: cy))
            let posed = star.applying(pose)
            sink.fill(posed)
            sink.stroke(posed, width: 0.7458, opacity: 1, clip: nil)
        }
        star(9.8768, 13.2905, 5.7576, 5.7675, 0.2157, 0.1115, scale: 1 + pose[2], turn: pose[3])
        star(4.5411, 7.7482, 2.2839, 2.4912, 0.2981, -0.0216, scale: 1 + pose[0], turn: pose[1])
        star(8.3186, 3.4408, 1.3358, 1.1941, 0.2924, -0.0491, scale: 1 + pose[4], turn: pose[5])
    }

    /// The lens's radius and stroke, the gap it clears around itself at rest,
    /// and how far it must leave its corner before the gap is gone.
    static let lens = (radius: CGFloat(2.5977), width: CGFloat(1.0651), clear: CGFloat(4.2176), release: CGFloat(1.2))
    /// How much thicker the page's ink is drawn inside the lens.
    static let lensMagnification: CGFloat = 1.15

    /// How strongly the lens clears the page around it, 1 at its corner and 0
    /// once it is `lens.release` points away, so it never erases the page it
    /// reads.
    static func lensKnockout(_ pose: AboutIconPose) -> Double {
        let away = hypot(pose[0], pose[1]) / Double(lens.release)
        guard away > 0 else { return 1 }
        guard away < 1 else { return 0 }
        return 1 - away * away * away * (away * (6 * away - 15) + 10)
    }

    /// The lens reads the page and comes back to its corner; its handle
    /// trails its motion, and the page's ink is drawn a size up inside it.
    private static func log<Sink: AboutIconInkSink>(_ pose: AboutIconPose, into sink: inout Sink) {
        let x0: CGFloat = 2.6294, y0: CGFloat = 2.1293
        let x1: CGFloat = 14.6259, y1: CGFloat = 17.7398
        let r: CGFloat = 1.7944
        let page = Path(roundedRect: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), cornerRadius: r, style: .circular)
        var lines = Path()
        lines.move(to: CGPoint(x: 5.7245, y: 5.4905))
        lines.addLine(to: CGPoint(x: 11.5196, y: 5.4905))
        lines.move(to: CGPoint(x: 5.7245, y: 8.2500))
        lines.addLine(to: CGPoint(x: 11.5196, y: 8.2500))
        // The lens is built at its place rather than transformed there: a
        // transformed ellipse is drawn through another path primitive whose
        // antialiasing differs, so the ring would change weight the moment it
        // left rest and again as it locked back in.
        let centre = CGPoint(x: 11.7079 + CGFloat(pose[0]), y: 14.8345 + CGFloat(pose[1]))
        let ring = Path(ellipseIn: CGRect(
            x: centre.x - lens.radius, y: centre.y - lens.radius,
            width: lens.radius * 2, height: lens.radius * 2
        ))
        let gap = Path(ellipseIn: CGRect(
            x: centre.x - lens.clear, y: centre.y - lens.clear,
            width: lens.clear * 2, height: lens.clear * 2
        ))
        let diagonal = lens.radius * CGFloat(0.5).squareRoot()
        var near = CGPoint(x: centre.x + diagonal, y: centre.y + diagonal)
        var far = CGPoint(x: 15.7945 + CGFloat(pose[0]), y: 19.0029 + CGFloat(pose[1]))
        if pose[2] != 0 {
            let turn = rotation(about: centre, degrees: CGFloat(pose[2]))
            near = near.applying(turn)
            far = far.applying(turn)
        }
        var handle = Path()
        handle.move(to: near)
        handle.addLine(to: far)
        let knockout = lensKnockout(pose)
        sink.stroke(page, width: 1.2593, opacity: 1, clip: nil)
        sink.stroke(lines, width: 0.9816, opacity: 1, clip: nil)
        if knockout < 1 {
            let inside = lens.radius - lens.width / 2
            let glass = Path(ellipseIn: CGRect(x: centre.x - inside, y: centre.y - inside, width: inside * 2, height: inside * 2))
            sink.stroke(page, width: 1.2593 * lensMagnification, opacity: 1, clip: glass)
            sink.stroke(lines, width: 0.9816 * lensMagnification, opacity: 1, clip: glass)
        }
        if knockout > 0 {
            sink.erase(gap, strength: knockout)
        }
        sink.stroke(ring, width: lens.width, opacity: 1, clip: nil)
        sink.stroke(handle, width: 1.3181, opacity: 1, clip: nil)
    }

    private static func rotation(about point: CGPoint, degrees: CGFloat) -> CGAffineTransform {
        CGAffineTransform(translationX: -point.x, y: -point.y)
            .concatenating(CGAffineTransform(rotationAngle: degrees * .pi / 180))
            .concatenating(CGAffineTransform(translationX: point.x, y: point.y))
    }

    /// Draws the parts with the context's foreground, the symbol's own ink.
    func draw(in context: inout GraphicsContext, pose: AboutIconPose) {
        if erases(pose) {
            context.drawLayer { layer in
                var sink = AboutIconCanvasSink(context: layer)
                emit(pose, into: &sink)
            }
        } else {
            var sink = AboutIconCanvasSink(context: context)
            emit(pose, into: &sink)
        }
    }
}

/// Where an icon's parts go as they are built, back to front.
protocol AboutIconInkSink {
    mutating func stroke(_ path: Path, width: CGFloat, opacity: Double, clip: Path?)
    mutating func fill(_ path: Path)
    mutating func erase(_ path: Path, strength: Double)
}

/// Draws the parts straight into a canvas: nothing is collected per frame
/// but the paths themselves.
struct AboutIconCanvasSink: AboutIconInkSink {
    var context: GraphicsContext

    mutating func stroke(_ path: Path, width: CGFloat, opacity: Double, clip: Path?) {
        let style = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
        guard opacity < 1 || clip != nil else {
            context.stroke(path, with: .foreground, style: style)
            return
        }
        var layer = context
        if let clip { layer.clip(to: clip) }
        if opacity < 1 { layer.opacity = opacity }
        layer.stroke(path, with: .foreground, style: style)
    }

    mutating func fill(_ path: Path) {
        context.fill(path, with: .foreground)
    }

    mutating func erase(_ path: Path, strength: Double) {
        if strength >= 1 {
            context.blendMode = .clear
            context.fill(path, with: .color(.black))
            context.blendMode = .normal
        } else {
            var layer = context
            layer.blendMode = .destinationOut
            layer.opacity = strength
            layer.fill(path, with: .color(.black))
        }
    }
}

/// Collects the parts as a list of inks.
struct AboutIconInkList: AboutIconInkSink {
    var inks: [AboutRowIcon.Ink] = []

    mutating func stroke(_ path: Path, width: CGFloat, opacity: Double, clip: Path?) {
        inks.append(.stroke(path, width, opacity: opacity, clip: clip))
    }

    mutating func fill(_ path: Path) {
        inks.append(.fill(path))
    }

    mutating func erase(_ path: Path, strength: Double) {
        inks.append(.erase(path, strength))
    }
}

extension Path {
    /// An elliptical arc as short chords, a quarter point or less apart, so
    /// a stroke along it has the same round joins everywhere. With
    /// `startsSubpath` the arc begins a new subpath even when the path
    /// already has a current point.
    mutating func addEllipseArc(
        centre: CGPoint,
        rx: CGFloat,
        ry: CGFloat,
        from start: CGFloat,
        to end: CGFloat,
        clockwise: Bool = false,
        startsSubpath: Bool = false
    ) {
        let sweep = clockwise ? -abs(start - end) : abs(end - start)
        let count = max(8, Int((abs(sweep) * max(rx, ry) / 0.25).rounded(.up)))
        for index in 0...count {
            let angle = start + sweep * CGFloat(index) / CGFloat(count)
            let point = CGPoint(x: centre.x + rx * cos(angle), y: centre.y + ry * sin(angle))
            if index == 0, startsSubpath || isEmpty || currentPoint == nil {
                move(to: point)
            } else {
                addLine(to: point)
            }
        }
    }
}

/// When a row's icon plays, as times on the page clock.
///
/// Hovering starts a 120 ms dwell; if the pointer is still there the icon
/// plays its story once, about a second long. Leaving or a scroll during the
/// dwell cancels it; leaving while the story plays settles the parts from
/// the pose and velocity they had, within 220 ms and never past the story's
/// own end. Once an icon has played it waits for the pointer to leave and
/// stay away 250 ms before it can play again, so a pointer that rests on a
/// row, or wobbles across its edge, plays it once.
struct AboutIconTimeline: Equatable, Sendable {
    static let dwell: Double = 120
    /// The longest a settle after a cut-short story takes.
    static let settleLimit: Double = 220
    static let rearm: Double = 250

    enum Phase: Equatable, Sendable {
        case idle
        case pending(since: Double)
        case playing(start: Double)
        case settling(AboutIconSettle)
    }

    let icon: AboutRowIcon
    private(set) var phase: Phase = .idle
    private(set) var hovering = false
    /// Whether the icon played during this visit and needs a leave to rearm.
    private(set) var spent = false
    private(set) var leftAt: Double?

    init(icon: AboutRowIcon) {
        self.icon = icon
    }

    /// How long the icon's story plays.
    var duration: Double { icon.storyDuration }

    /// The phase at `time`: a story or a settle that has run its length is
    /// over. A dwell stays pending until ``begin(at:allowed:)`` starts it, so
    /// the parts always start from the glyph at the moment they are first
    /// drawn.
    func resolved(at time: Double) -> Phase {
        switch phase {
        case .idle, .pending:
            return phase
        case .playing(let start):
            return time >= start + duration ? .idle : phase
        case .settling(let settle):
            return time >= settle.end ? .idle : phase
        }
    }

    /// The parts' pose at `time`.
    func pose(at time: Double) -> AboutIconPose {
        switch resolved(at: time) {
        case .idle, .pending:
            return .rest
        case .playing(let start):
            return icon.story(at: time - start).pose
        case .settling(let settle):
            return settle.pose(at: time)
        }
    }

    /// Whether the parts are moving at `time`, so the leaf ticks.
    func isDrawingParts(at time: Double) -> Bool {
        switch resolved(at: time) {
        case .playing, .settling: return true
        case .idle, .pending: return false
        }
    }

    /// The next time something has to happen, if anything will.
    func nextChange(after time: Double) -> Double? {
        switch resolved(at: time) {
        case .idle:
            return nil
        case .pending(let since):
            return since + Self.dwell
        case .playing(let start):
            return start + duration
        case .settling(let settle):
            return settle.end
        }
    }

    mutating func enter(at time: Double, allowed: Bool) {
        guard !hovering else { return }
        hovering = true
        phase = resolved(at: time)
        if spent, let leftAt, time - leftAt >= Self.rearm {
            spent = false
        }
        guard allowed, !spent, phase == .idle else { return }
        phase = .pending(since: time)
    }

    /// Starts a dwell that has run its length. `allowed` is false while a
    /// scroll is under way, which drops the dwell instead.
    mutating func begin(at time: Double, allowed: Bool) {
        guard case .pending(let since) = phase, time >= since + Self.dwell else { return }
        guard allowed else {
            phase = .idle
            return
        }
        spent = true
        phase = .playing(start: time)
    }

    /// The pointer left, or a scroll took the row from under it.
    mutating func leave(at time: Double) {
        let current = resolved(at: time)
        if hovering { leftAt = time }
        hovering = false
        switch current {
        case .pending, .idle:
            phase = .idle
        case .playing(let start):
            let elapsed = time - start
            phase = .settling(AboutIconSettle(
                start: time,
                duration: min(Self.settleLimit, duration - elapsed),
                from: icon.story(at: elapsed),
                periods: icon.channelPeriods
            ))
        case .settling:
            phase = current
        }
    }

    /// Reduce Motion: no parts move from now on, and the glyph is drawn at
    /// rest.
    mutating func stop() {
        phase = .idle
    }
}

/// One row icon's timeline, drawn only by that icon's leaf.
@Observable
@MainActor
final class AboutIconState {
    /// The icon's phase and wake. The leaf reads it to draw a moving frame,
    /// but does not observe it: its redraws come from `drawingParts` and the
    /// plate's shared tick, so a phase write does not invalidate the row.
    @ObservationIgnored private(set) var timeline: AboutIconTimeline
    /// Whether the leaf draws moving parts; flips only at a phase change, so
    /// the leaf is invalidated twice per play.
    private(set) var drawingParts = false
    @ObservationIgnored fileprivate var token: AboutWakeToken?

    init(icon: AboutRowIcon) {
        timeline = AboutIconTimeline(icon: icon)
    }

    fileprivate func set(_ timeline: AboutIconTimeline, at time: Double) {
        if self.timeline != timeline { self.timeline = timeline }
        let drawing = timeline.isDrawingParts(at: time)
        if drawingParts != drawing { drawingParts = drawing }
    }

    /// Writes the timeline alone, which no leaf observes: a leaf reads it only
    /// while it draws moving parts, to work out the pose of that frame. A
    /// dismantle writes the rest timeline here so a leaf drawn before the
    /// observed drawing flag lands reads rest and draws the rest pose, never a
    /// stale frame of the story.
    fileprivate func setTimeline(_ timeline: AboutIconTimeline) {
        if self.timeline != timeline { self.timeline = timeline }
    }
}

/// The rest a dismantle leaves the icons, written to the drawing flags the
/// leaves observe on the next main-actor turn unless an icon hears from the
/// pointer first. The timelines are put back to rest by the dismantle itself
/// and are read by no leaf that observes them, so the dismantle invalidates
/// no view; only the drawing flags wait for the turn. The store holds the one
/// rest still owed; its identity is the token the dismantle's turn checks, so
/// a rest that was applied early, or replaced by a later dismantle's, is never
/// written twice.
@MainActor
final class AboutIconRest {
    let time: Double
    /// One stopped timeline for each of the store's icon states, in row order.
    let timelines: [AboutIconTimeline]

    init(time: Double, timelines: [AboutIconTimeline]) {
        self.time = time
        self.timelines = timelines
    }
}

extension AboutMotionStore {
    /// The pointer is over row `row`'s icon. Called on every hover move; only
    /// the first call of a visit does anything.
    func enterIcon(_ row: Int) {
        applyPendingIconRest()
        guard let state = iconState(row), !state.timeline.hovering else { return }
        let time = now()
        var timeline = state.timeline
        timeline.enter(at: time, allowed: !reduceMotion && !DotScrollInteraction.isScrolling)
        apply(timeline, to: state, at: time)
    }

    /// The pointer left row `row`, or a scroll took it away.
    func leaveIcon(_ row: Int) {
        applyPendingIconRest()
        guard let state = iconState(row) else { return }
        let time = now()
        var timeline = state.timeline
        timeline.leave(at: time)
        apply(timeline, to: state, at: time)
    }

    /// A scroll began: no pending icon may start, and a moving one settles.
    func leaveAllIcons() {
        for row in iconStates.indices { leaveIcon(row) }
    }

    /// Reduce Motion stops every icon where it is.
    func stopAllIcons() {
        applyPendingIconRest()
        let time = now()
        for state in iconStates {
            var timeline = state.timeline
            timeline.stop()
            apply(timeline, to: state, at: time)
        }
    }

    /// Puts every icon back at rest for a store that is being dismantled with
    /// the view graph.
    ///
    /// The wake is cancelled and the frame demand given back in this call, so
    /// the ticker stops at once through the store's own state. The timelines
    /// are written here too: no leaf observes them, so the graph is not
    /// invalidated, and a leaf drawn before the drawing flags land reads rest
    /// and draws the rest pose. The drawing flags, which the icon leaves do
    /// observe, are written after the dismantle returns: SwiftUI dismantles a
    /// bridge while it invalidates the graph, and a write to observed state
    /// there is an exclusivity violation on macOS 26. Both dismantle paths
    /// come through here, the plate's click view losing its store and the
    /// store detaching from its host.
    ///
    /// The rest the flags are owed is kept on the store, and a page bound or
    /// attached again before the turn draws its first frame from the timelines
    /// this call wrote and leaves the flags to the turn: the bind itself
    /// writes no observed icon state. An icon that hears from the pointer
    /// applies the rest first and clears it, and the turn's write then finds
    /// nothing of its own to land: a rebuild in the same turn can neither
    /// draw a stale frame of the story nor lose a hover it took before the
    /// turn.
    func dismantleIcons() {
        let time = now()
        var stopped: [AboutIconTimeline] = []
        stopped.reserveCapacity(iconStates.count)
        for state in iconStates {
            var timeline = state.timeline
            timeline.stop()
            if let token = state.token {
                iconScheduler.cancel(token)
                state.token = nil
            }
            state.setTimeline(timeline)
            stopped.append(timeline)
        }
        setIconDemand(false)
        let rest = AboutIconRest(time: time, timelines: stopped)
        pendingIconRest = rest
        Task { @MainActor [weak self] in
            guard let self, pendingIconRest === rest else { return }
            pendingIconRest = nil
            apply(rest)
        }
    }

    /// Writes the rest a dismantle left the icons to their drawing flags, if
    /// that write is still owed, and clears it from the store. Called before
    /// anything the pointer or a scroll asks an icon to do, so the icons are
    /// at rest before the pointer is heard, and the dismantle's turn then
    /// writes nothing.
    func applyPendingIconRest() {
        guard let rest = pendingIconRest else { return }
        pendingIconRest = nil
        apply(rest)
    }

    /// Puts every icon's timeline and observed drawing flag back to `rest`.
    private func apply(_ rest: AboutIconRest) {
        for (state, timeline) in zip(iconStates, rest.timelines) {
            state.set(timeline, at: rest.time)
        }
    }

    func iconState(_ row: Int) -> AboutIconState? {
        iconStates.indices.contains(row) ? iconStates[row] : nil
    }

    private func apply(_ timeline: AboutIconTimeline, to state: AboutIconState, at time: Double) {
        state.set(timeline, at: time)
        setIconDemand(iconStates.contains { $0.drawingParts })
        if let token = state.token {
            iconScheduler.cancel(token)
            state.token = nil
        }
        guard let next = timeline.nextChange(after: time) else { return }
        state.token = iconScheduler.wake(afterMilliseconds: max(0, next - time)) { [weak self, weak state] in
            guard let self, let state else { return }
            state.token = nil
            let now = self.now()
            var current = state.timeline
            // A dwell that ends during a scroll is dropped, not started.
            current.begin(at: now, allowed: !self.reduceMotion && !DotScrollInteraction.isScrolling)
            self.apply(current, to: state, at: now)
        }
    }
}

/// A row's icon, drawn from its hand-built parts at rest and during a play.
///
/// The parts are drawn at rest too, on every system, so nothing is swapped
/// when a play starts or ends: the symbols draw differently from one macOS to
/// the next, and the parts are fitted to one of them. The leaf's size is that
/// system's symbol box, fixed, so the row places it the same way everywhere.
///
/// The leaf has no frame source of its own. It observes its own icon's
/// `drawingParts`, which flips twice per play, and while the parts move it
/// reads the plate's shared tick, so a story is drawn by the same display
/// frame as every other leaf and its frames go through the visit's
/// statistics. The store holds the frame demand for the story while it runs,
/// so the ticker runs even with the plate parked, and the ticker stops when
/// the story is over, the page is hidden or the app is detached. At rest the
/// leaf reads nothing per frame; a hover, a move or a frame of the play never
/// evaluates the row or the page.
struct AboutRowIconLeaf: View {
    let icon: AboutRowIcon
    let state: AboutIconState?
    var store: AboutMotionStore?
    let now: @MainActor @Sendable () -> Double
    var probe: AboutLiveProbe?

    var body: some View {
        let drawing = state?.drawingParts ?? false
        Self.slot(icon)
            .overlay(alignment: .topLeading) {
                if drawing, let state {
                    let _ = store?.tick
                    parts(state.timeline.pose(at: now()))
                        .padding(-icon.canvasMargin)
                } else {
                    Self.parts(icon, pose: .rest)
                        .padding(-icon.canvasMargin)
                }
            }
    }

    private func parts(_ pose: AboutIconPose) -> some View {
        probe?.iconSamples += 1
        return Self.parts(icon, pose: pose)
    }

    /// The parts at `pose`, sized to overlay the symbol's bounds with the
    /// icon's canvas margin to spare on every side.
    static func parts(_ icon: AboutRowIcon, pose: AboutIconPose) -> some View {
        Canvas { context, _ in
            context.translateBy(x: icon.canvasMargin, y: icon.canvasMargin)
            icon.draw(in: &context, pose: pose)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The empty box the parts are laid out in.
    static func slot(_ icon: AboutRowIcon) -> some View {
        Color.clear.frame(width: icon.layoutSize.width, height: icon.layoutSize.height)
    }

    /// The parts at `pose` in the leaf's box, as the leaf draws a frame; for
    /// renders and tests that have no store.
    static func posed(_ icon: AboutRowIcon, pose: AboutIconPose) -> some View {
        slot(icon)
            .overlay(alignment: .topLeading) {
                parts(icon, pose: pose).padding(-icon.canvasMargin)
            }
    }
}
