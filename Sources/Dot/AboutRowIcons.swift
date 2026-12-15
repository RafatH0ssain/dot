import AppKit
import Observation
import SwiftUI

/// The seven About row symbols, each rebuilt from strokes and fills so its
/// parts can move.
///
/// At rest a row draws the real SF Symbol. While the icon plays, the symbol is
/// hidden and the parts below are drawn over its bounds instead; with no
/// displacement they cover the symbol's ink (an ink-mask overlap of at least
/// 0.92 at 2x, checked by the row icon tests). The geometry is in the symbol image's
/// own points at 16 pt medium, measured against renders of the symbol.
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

    /// One drawing step. `clear` erases what is under it, for a part that
    /// sits in front of another with a gap around it.
    enum Ink {
        case stroke(Path, CGFloat)
        /// A stroke drawn only inside a rectangle, for a part that slides
        /// out from under another.
        case clipped(Path, CGFloat, CGRect)
        case fill(Path)
        case clear(Path)
    }

    /// The parts at `pose`, where 0 is the assembled glyph and 1 the furthest
    /// the parts travel apart.
    func inks(_ pose: AboutIconPose) -> [Ink] {
        let m = CGFloat(pose.lead)
        let n = CGFloat(pose.lag)
        switch self {
        case .globe: return Self.globe(m)
        case .code: return Self.code(m)
        case .issue: return Self.issue(m)
        case .support: return Self.support(m)
        case .licence: return Self.licence(m, n)
        case .welcome: return Self.welcome(m, n)
        case .log: return Self.log(m)
        }
    }

    var hasClear: Bool { self == .support || self == .log }

    // MARK: Geometry

    private static let quarter = CGFloat.pi / 2

    /// The globe turns about its vertical axis and back.
    ///
    /// The glyph's ellipse is a meridian great circle at longitude `phi`,
    /// whose projected half-width is `R sin(phi)`. Turning by `theta` widens
    /// it to `R sin(phi + theta)`. The rim, the centre line and the parallels
    /// do not move; a turn about the axis leaves them in place.
    private static func globe(_ m: CGFloat) -> [Ink] {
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
        return globeMeridians(m) + [.stroke(parallels, g.grid)]
    }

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

    /// The globe's turn at the furthest point of the play, in degrees: 2
    /// degrees short of the turn that brings the meridian within two stroke
    /// widths of the rim, so it never thickens the rim. About 17 degrees.
    static let globeTurn: Double = {
        let g = globeGeometry
        let phi = asin(Double(g.halfWidth / g.radius))
        let limit = asin(1 - 2 * Double(g.grid / g.radius))
        return (limit - phi) * 180 / .pi - 2
    }()

    /// The rim, the centre line and the meridians: the near-vertical strokes
    /// of the globe, without the parallels.
    static func globeMeridians(_ m: CGFloat) -> [Ink] {
        let g = globeGeometry
        var ring = Path()
        ring.addEllipseArc(centre: g.centre, rx: g.radius, ry: g.radius, from: 0, to: 4 * quarter)
        var axis = Path()
        axis.move(to: CGPoint(x: g.centre.x, y: g.centre.y - g.radius))
        axis.addLine(to: CGPoint(x: g.centre.x, y: g.centre.y + g.radius))
        let phi = asin(Double(g.halfWidth / g.radius))
        let theta = globeTurn * .pi / 180 * Double(m)
        var meridian = Path()
        meridian.addEllipseArc(
            centre: g.centre,
            rx: g.radius * CGFloat(sin(phi + theta)),
            ry: g.radius,
            from: 0,
            to: 4 * quarter
        )
        return [.stroke(ring, g.rim), .stroke(axis, g.grid), .stroke(meridian, g.grid)]
    }

    /// The brackets step 3.5 points apart and the slash tips 30 degrees, then
    /// all three close up.
    private static func code(_ m: CGFloat) -> [Ink] {
        let tip: CGFloat = 2.7436
        let end: CGFloat = 8.0006
        let cy: CGFloat = 9.0251
        let half: CGFloat = 4.8311
        let axis: CGFloat = 13.0497
        let spread = 3.5 * m
        var left = Path()
        left.addLines([
            CGPoint(x: end - spread, y: cy - half),
            CGPoint(x: tip - spread, y: cy),
            CGPoint(x: end - spread, y: cy + half),
        ])
        var right = Path()
        right.addLines([
            CGPoint(x: 2 * axis - end + spread, y: cy - half),
            CGPoint(x: 2 * axis - tip + spread, y: cy),
            CGPoint(x: 2 * axis - end + spread, y: cy + half),
        ])
        let start = CGPoint(x: 11.1278, y: 15.7549)
        let finish = CGPoint(x: 15.0491, y: 2.3301)
        var slash = Path()
        slash.move(to: start)
        slash.addLine(to: finish)
        let middle = CGPoint(x: (start.x + finish.x) / 2, y: (start.y + finish.y) / 2)
        return [
            .stroke(left, 1.4321),
            .stroke(right, 1.4321),
            .stroke(slash.applying(rotation(about: middle, degrees: 30 * m)), 1.4335),
        ]
    }

    /// The bubble swells while its stem lifts and its point drops, then all
    /// three close back into the mark.
    private static func issue(_ m: CGFloat) -> [Ink] {
        let x0: CGFloat = 2.6290, y0: CGFloat = 2.1348
        let x1: CGFloat = 18.7310, y1: CGFloat = 14.1331
        let r: CGFloat = 2.8194
        let tailX: CGFloat = 6.5984, tailY: CGFloat = 17.4562, tailJoin: CGFloat = 10.5248
        var bubble = Path()
        bubble.move(to: CGPoint(x: tailX, y: y1))
        bubble.addLine(to: CGPoint(x: x0 + r, y: y1))
        bubble.addEllipseArc(centre: CGPoint(x: x0 + r, y: y1 - r), rx: r, ry: r, from: quarter, to: 2 * quarter)
        bubble.addLine(to: CGPoint(x: x0, y: y0 + r))
        bubble.addEllipseArc(centre: CGPoint(x: x0 + r, y: y0 + r), rx: r, ry: r, from: 2 * quarter, to: 3 * quarter)
        bubble.addLine(to: CGPoint(x: x1 - r, y: y0))
        bubble.addEllipseArc(centre: CGPoint(x: x1 - r, y: y0 + r), rx: r, ry: r, from: 3 * quarter, to: 4 * quarter)
        bubble.addLine(to: CGPoint(x: x1, y: y1 - r))
        bubble.addEllipseArc(centre: CGPoint(x: x1 - r, y: y1 - r), rx: r, ry: r, from: 0, to: quarter)
        bubble.addLine(to: CGPoint(x: tailJoin, y: y1))
        bubble.addLine(to: CGPoint(x: tailX, y: tailY))
        bubble.closeSubpath()
        let markX: CGFloat = 10.6656
        var stem = Path()
        stem.move(to: CGPoint(x: markX, y: 4.7921 - 2.0 * m))
        stem.addLine(to: CGPoint(x: markX, y: 8.7971 - 2.0 * m))
        let dotRadius: CGFloat = 0.7862
        let dotY = 11.3104 + 1.5 * m
        let dot = Path(ellipseIn: CGRect(
            x: markX - dotRadius,
            y: dotY - dotRadius,
            width: dotRadius * 2,
            height: dotRadius * 2
        ))
        let swell = 1 + 0.14 * m
        let middle = CGPoint(x: (x0 + x1) / 2, y: (y0 + y1) / 2)
        let grown = bubble.applying(
            CGAffineTransform(translationX: -middle.x, y: -middle.y)
                .concatenating(CGAffineTransform(scaleX: swell, y: swell))
                .concatenating(CGAffineTransform(translationX: middle.x, y: middle.y))
        )
        return [.stroke(grown, 1.2560), .stroke(stem, 1.3173), .fill(dot)]
    }

    /// The cup lifts 3.5 points off the saucer with a tilt while the saucer
    /// dips, and the two settle back together.
    private static func support(_ m: CGFloat) -> [Ink] {
        let c = CGPoint(x: 12.2473, y: 4.7705)
        let rx: CGFloat = 6.6334
        let rimRY: CGFloat = 2.5983
        let topRY: CGFloat = 2.5983
        let width: CGFloat = 1.2160
        let depth: CGFloat = 7.9696
        let side: CGFloat = 0.8613
        let base: CGFloat = 0.4634
        var saucer = Path()
        saucer.addEllipseArc(centre: CGPoint(x: 12.2552, y: 12.6155), rx: 9.5916, ry: 3.5899, from: 0, to: 4 * quarter)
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

        let lift = rotation(about: CGPoint(x: c.x, y: c.y + depth), degrees: -10 * m)
            .concatenating(CGAffineTransform(translationX: 0, y: -3.5 * m))
        let dip = CGAffineTransform(translationX: 0, y: 1 * m)
        return [
            .stroke(saucer.applying(dip), width),
            .clear(body.applying(lift)),
            .stroke(rim.applying(lift), width),
            .stroke(top.applying(lift), width),
            .stroke(outline.applying(lift), width),
            .stroke(handle.applying(lift), width),
        ]
    }

    /// The two text lines, 4 points left at full travel, and the page's
    /// interior inside the outline stroke that they are drawn within.
    static func licenceLines(_ m: CGFloat, _ n: CGFloat) -> (path: Path, width: CGFloat, interior: CGRect, ends: [(CGFloat, CGFloat)]) {
        let x0: CGFloat = 2.6337, y0: CGFloat = 2.1338
        let x1: CGFloat = 14.6252, y1: CGFloat = 17.7417
        let stroke: CGFloat = 1.2504
        let start: CGFloat = 5.6416, end: CGFloat = 11.4417
        var path = Path()
        var ends: [(CGFloat, CGFloat)] = []
        for (y, shift) in [(CGFloat(11.4881), -4 * m), (CGFloat(14.2472), -4 * n)] {
            path.move(to: CGPoint(x: start + shift, y: y))
            path.addLine(to: CGPoint(x: end + shift, y: y))
            ends.append((start + shift, end + shift))
        }
        let interior = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            .insetBy(dx: stroke / 2, dy: stroke / 2)
        return (path, 0.9770, interior, ends)
    }

    /// The two lines slide out from under the page's left edge and settle
    /// onto the page, the lower one 40 ms behind the upper. They are drawn
    /// only inside the outline, so they never cross it.
    private static func licence(_ m: CGFloat, _ n: CGFloat) -> [Ink] {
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
        let lines = licenceLines(m, n)
        return [
            .stroke(outline, 1.2504),
            .stroke(fold, 1.2504),
            .clipped(lines.path, lines.width, lines.interior),
        ]
    }

    /// The large star grows from 70 percent while the two small ones fly in
    /// from 3 points out, turning a quarter turn, the smallest 40 ms behind.
    private static func welcome(_ m: CGFloat, _ n: CGFloat) -> [Ink] {
        let hub = CGPoint(x: 9.8768, y: 13.2905)
        let stars: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (9.8768, 13.2905, 5.7576, 5.7675, 0.2157, 0.1115, 1 - 0.3 * m, 0, 0),
            (4.5411, 7.7482, 2.2839, 2.4912, 0.2981, -0.0216, 1, 90 * m, 3 * m),
            (8.3186, 3.4408, 1.3358, 1.1941, 0.2924, -0.0491, 1, 90 * n, 3 * n),
        ]
        var inks: [Ink] = []
        for (cx, cy, a, b, k, j, scale, turn, travel) in stars {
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
            let away = hypot(cx - hub.x, cy - hub.y)
            let centre = away > 0
                ? CGPoint(x: cx + (cx - hub.x) / away * travel, y: cy + (cy - hub.y) / away * travel)
                : CGPoint(x: cx, y: cy)
            let pose = CGAffineTransform(translationX: -cx, y: -cy)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(rotationAngle: turn * .pi / 180))
                .concatenating(CGAffineTransform(translationX: centre.x, y: centre.y))
            let posed = star.applying(pose)
            inks.append(.fill(posed))
            inks.append(.stroke(posed, 0.7458))
        }
        return inks
    }

    /// The lens travels 4 points off the page to the lower right and returns.
    private static func log(_ m: CGFloat) -> [Ink] {
        let x0: CGFloat = 2.6294, y0: CGFloat = 2.1293
        let x1: CGFloat = 14.6259, y1: CGFloat = 17.7398
        let r: CGFloat = 1.7944
        let page = Path(roundedRect: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), cornerRadius: r, style: .circular)
        var lines = Path()
        for y in [CGFloat(5.4905), CGFloat(8.2500)] {
            lines.move(to: CGPoint(x: 5.7245, y: y))
            lines.addLine(to: CGPoint(x: 11.5196, y: y))
        }
        // The lens is built at its slid place rather than transformed there: a
        // transformed ellipse is drawn through another path primitive whose
        // antialiasing differs, so the ring would change weight the moment it
        // left rest and again as it locked back in.
        let shift = 4 * m / CGFloat(2).squareRoot()
        let centre = CGPoint(x: 11.7079 + shift, y: 14.8345 + shift)
        let lensRadius: CGFloat = 2.5977
        let clearRadius: CGFloat = 4.2176
        let lens = Path(ellipseIn: CGRect(
            x: centre.x - lensRadius, y: centre.y - lensRadius,
            width: lensRadius * 2, height: lensRadius * 2
        ))
        let gap = Path(ellipseIn: CGRect(
            x: centre.x - clearRadius, y: centre.y - clearRadius,
            width: clearRadius * 2, height: clearRadius * 2
        ))
        let diagonal = lensRadius * CGFloat(0.5).squareRoot()
        var handle = Path()
        handle.move(to: CGPoint(x: centre.x + diagonal, y: centre.y + diagonal))
        handle.addLine(to: CGPoint(x: 15.7945 + shift, y: 19.0029 + shift))
        return [
            .stroke(page, 1.2593),
            .stroke(lines, 0.9816),
            .clear(gap),
            .stroke(lens, 1.0651),
            .stroke(handle, 1.3181),
        ]
    }

    private static func rotation(about point: CGPoint, degrees: CGFloat) -> CGAffineTransform {
        CGAffineTransform(translationX: -point.x, y: -point.y)
            .concatenating(CGAffineTransform(rotationAngle: degrees * .pi / 180))
            .concatenating(CGAffineTransform(translationX: point.x, y: point.y))
    }

    /// Draws the parts with the context's foreground, the symbol's own ink.
    func draw(in context: inout GraphicsContext, pose: AboutIconPose) {
        let inks = inks(pose)
        let paint = { (layer: inout GraphicsContext) in
            for ink in inks {
                switch ink {
                case .stroke(let path, let width):
                    layer.stroke(
                        path,
                        with: .foreground,
                        style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
                    )
                case .clipped(let path, let width, let rect):
                    var clipped = layer
                    clipped.clip(to: Path(rect))
                    clipped.stroke(
                        path,
                        with: .foreground,
                        style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
                    )
                case .fill(let path):
                    layer.fill(path, with: .foreground)
                case .clear(let path):
                    layer.blendMode = .clear
                    layer.fill(path, with: .color(.black))
                    layer.blendMode = .normal
                }
            }
        }
        if hasClear {
            context.drawLayer { layer in paint(&layer) }
        } else {
            paint(&context)
        }
    }
}

extension Path {
    /// An elliptical arc as short chords, a quarter point or less apart, so
    /// a stroke along it has the same round joins everywhere.
    mutating func addEllipseArc(
        centre: CGPoint,
        rx: CGFloat,
        ry: CGFloat,
        from start: CGFloat,
        to end: CGFloat,
        clockwise: Bool = false
    ) {
        let sweep = clockwise ? -abs(start - end) : abs(end - start)
        let count = max(8, Int((abs(sweep) * max(rx, ry) / 0.25).rounded(.up)))
        for index in 0...count {
            let angle = start + sweep * CGFloat(index) / CGFloat(count)
            let point = CGPoint(x: centre.x + rx * cos(angle), y: centre.y + ry * sin(angle))
            if index == 0, isEmpty || currentPoint == nil {
                move(to: point)
            } else {
                addLine(to: point)
            }
        }
    }
}

/// How far the parts are from the glyph: `lead` for most parts, `lag` for
/// the ones that start 40 ms later. Zero is the assembled glyph.
struct AboutIconPose: Equatable, Sendable {
    var lead: Double
    var lag: Double

    static let rest = AboutIconPose(lead: 0, lag: 0)
    static let apart = AboutIconPose(lead: 1, lag: 1)
}

/// When a row's icon plays, as times on the page clock.
///
/// Hovering starts a 120 ms dwell; if the pointer is still there the parts
/// move for 280 ms and lock back into the glyph. Leaving or a scroll during
/// the dwell cancels it; leaving while the parts move lets them settle from
/// where they are over 160 ms. Once an icon has played it waits for the
/// pointer to leave and stay away 250 ms before it can play again, so a
/// pointer that rests on a row, or wobbles across its edge, plays it once.
struct AboutIconTimeline: Equatable, Sendable {
    static let dwell: Double = 120
    static let duration: Double = 280
    static let settle: Double = 160
    static let rearm: Double = 250

    /// The 40 ms a lagging part starts after the lead.
    static let stagger: Double = 40
    /// How long the parts travel out before they assemble.
    static let departure: Double = 90

    enum Phase: Equatable, Sendable {
        case idle
        case pending(since: Double)
        case assembling(start: Double)
        case settling(start: Double, from: AboutIconPose)
    }

    private(set) var phase: Phase = .idle
    private(set) var hovering = false
    /// Whether the icon played during this visit and needs a leave to rearm.
    private(set) var spent = false
    private(set) var leftAt: Double?

    /// The phase at `time`: a play or a settle that has run its length is
    /// over. A dwell stays pending until ``begin(at:)`` starts it, so the
    /// parts always start from the glyph at the moment they are first drawn.
    func resolved(at time: Double) -> Phase {
        switch phase {
        case .idle, .pending:
            return phase
        case .assembling(let start):
            return time >= start + Self.duration ? .idle : phase
        case .settling(let start, _):
            return time >= start + Self.settle ? .idle : phase
        }
    }

    /// How far a part is from the glyph, 0 through 1, at `elapsed` ms into a
    /// play whose part leaves at `start` and must be home by `end`.
    ///
    /// The part travels out along `1 - (1 - u)^2` for 90 ms, arriving at the
    /// furthest point with no speed, then assembles along `(1 - v)^3 (1 + 3v)`,
    /// which leaves and arrives with no speed and never passes the glyph: a
    /// critically damped settle cut to an exact end, so the parts lock rather
    /// than snap.
    static func displacement(elapsed: Double, start: Double, end: Double) -> Double {
        let local = elapsed - start
        guard local > 0, elapsed < end else { return 0 }
        if local < departure {
            let u = local / departure
            return 1 - (1 - u) * (1 - u)
        }
        let v = min(1, (local - departure) / (end - start - departure))
        return (1 - v) * (1 - v) * (1 - v) * (1 + 3 * v)
    }

    /// The parts' pose at `time`. A cancelled play eases from its pose to
    /// rest along `(1 - s)^2`.
    func pose(at time: Double) -> AboutIconPose {
        switch resolved(at: time) {
        case .idle, .pending:
            return .rest
        case .assembling(let start):
            let elapsed = time - start
            return AboutIconPose(
                lead: Self.displacement(elapsed: elapsed, start: 0, end: Self.duration),
                lag: Self.displacement(elapsed: elapsed, start: Self.stagger, end: Self.duration)
            )
        case .settling(let start, let from):
            let s = min(max((time - start) / Self.settle, 0), 1)
            let scale = (1 - s) * (1 - s)
            return AboutIconPose(lead: from.lead * scale, lag: from.lag * scale)
        }
    }

    /// Whether the parts, rather than the symbol, are drawn at `time`.
    func isDrawingParts(at time: Double) -> Bool {
        switch resolved(at: time) {
        case .assembling, .settling: return true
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
        case .assembling(let start):
            return start + Self.duration
        case .settling(let start, _):
            return start + Self.settle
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
        phase = .assembling(start: time)
    }

    /// The pointer left, or a scroll took the row from under it.
    mutating func leave(at time: Double) {
        let current = resolved(at: time)
        if hovering { leftAt = time }
        hovering = false
        switch current {
        case .pending, .idle:
            phase = .idle
        case .assembling:
            phase = .settling(start: time, from: pose(at: time))
        case .settling:
            phase = current
        }
    }

    /// Reduce Motion: no parts move from now on, and none are drawn.
    mutating func stop() {
        phase = .idle
    }
}

/// One row icon's timeline, observed only by that icon's leaf.
@Observable
@MainActor
final class AboutIconState {
    private(set) var timeline = AboutIconTimeline()
    /// Whether the leaf draws the parts; flips only at a phase change, so the
    /// leaf is invalidated twice per play.
    private(set) var drawingParts = false
    @ObservationIgnored fileprivate var token: AboutWakeToken?

    fileprivate func set(_ timeline: AboutIconTimeline, at time: Double) {
        if self.timeline != timeline { self.timeline = timeline }
        let drawing = timeline.isDrawingParts(at: time)
        if drawingParts != drawing { drawingParts = drawing }
    }
}

extension AboutMotionStore {
    /// The pointer is over row `row`'s icon. Called on every hover move; only
    /// the first call of a visit does anything.
    func enterIcon(_ row: Int) {
        guard let state = iconState(row), !state.timeline.hovering else { return }
        let time = now()
        var timeline = state.timeline
        timeline.enter(at: time, allowed: !reduceMotion && !DotScrollInteraction.isScrolling)
        apply(timeline, to: state, at: time)
    }

    /// The pointer left row `row`, or a scroll took it away.
    func leaveIcon(_ row: Int) {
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
        let time = now()
        for state in iconStates {
            var timeline = state.timeline
            timeline.stop()
            apply(timeline, to: state, at: time)
        }
    }

    func iconState(_ row: Int) -> AboutIconState? {
        iconStates.indices.contains(row) ? iconStates[row] : nil
    }

    private func apply(_ timeline: AboutIconTimeline, to state: AboutIconState, at time: Double) {
        state.set(timeline, at: time)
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
/// The leaf observes only its own icon's `drawingParts`,
/// which flips twice per play; at rest it draws one static canvas, and it
/// ticks inside its own `TimelineView` only while the parts move. A hover, a
/// move or a frame of the play never evaluates the row or the page.
struct AboutRowIconLeaf: View {
    let icon: AboutRowIcon
    let state: AboutIconState?
    let now: @MainActor @Sendable () -> Double
    var probe: AboutLiveProbe?

    /// Room around the symbol's bounds for parts that travel past them.
    static let margin: CGFloat = 3

    var body: some View {
        let drawing = state?.drawingParts ?? false
        Self.slot(icon)
            .overlay(alignment: .topLeading) {
                if drawing, let state {
                    TimelineView(.animation) { _ in
                        parts(state.timeline.pose(at: now()))
                    }
                    .padding(-Self.margin)
                } else {
                    Self.parts(icon, pose: .rest)
                        .padding(-Self.margin)
                }
            }
    }

    private func parts(_ pose: AboutIconPose) -> some View {
        probe?.iconSamples += 1
        return Self.parts(icon, pose: pose)
    }

    /// The parts at `pose`, sized to overlay the symbol's bounds with
    /// ``margin`` to spare on every side.
    static func parts(_ icon: AboutRowIcon, pose: AboutIconPose) -> some View {
        Canvas { context, _ in
            context.translateBy(x: margin, y: margin)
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
                parts(icon, pose: pose).padding(-margin)
            }
    }
}
