import AppKit
import SwiftUI
import XCTest
@testable import Dot

/// The row icons' static drawing, copied verbatim from main before the icon
/// stories landed (fd20f5c), renamed so it sits beside the stories' drawing
/// without touching it.
///
/// The rest frame of every icon must be this drawing byte for byte: the
/// stories replace it only while a story plays or settles. The copy keeps
/// main's own path construction and stroke calls, so the comparison is against
/// what main actually drew rather than against a description of it.
enum AboutRowIconMainReference {
    private static let quarter = CGFloat.pi / 2

    enum Ink {
        case stroke(Path, CGFloat)
        case clipped(Path, CGFloat, CGRect)
        case fill(Path)
        case clear(Path)
    }

    static func inks(_ icon: AboutRowIcon, m: CGFloat = 0, n: CGFloat = 0) -> [Ink] {
        switch icon {
        case .globe: return globe(m)
        case .code: return code(m)
        case .issue: return issue(m)
        case .support: return support(m)
        case .licence: return licence(m, n)
        case .welcome: return welcome(m, n)
        case .log: return log(m)
        }
    }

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

    static let globeTurn: Double = {
        let g = globeGeometry
        let phi = asin(Double(g.halfWidth / g.radius))
        let limit = asin(1 - 2 * Double(g.grid / g.radius))
        return (limit - phi) * 180 / .pi - 2
    }()

    static func globeMeridians(_ m: CGFloat) -> [Ink] {
        let g = globeGeometry
        var ring = Path()
        ring.addMainEllipseArc(centre: g.centre, rx: g.radius, ry: g.radius, from: 0, to: 4 * quarter)
        var axis = Path()
        axis.move(to: CGPoint(x: g.centre.x, y: g.centre.y - g.radius))
        axis.addLine(to: CGPoint(x: g.centre.x, y: g.centre.y + g.radius))
        let phi = asin(Double(g.halfWidth / g.radius))
        let theta = globeTurn * .pi / 180 * Double(m)
        var meridian = Path()
        meridian.addMainEllipseArc(
            centre: g.centre,
            rx: g.radius * CGFloat(sin(phi + theta)),
            ry: g.radius,
            from: 0,
            to: 4 * quarter
        )
        return [.stroke(ring, g.rim), .stroke(axis, g.grid), .stroke(meridian, g.grid)]
    }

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

    private static func issue(_ m: CGFloat) -> [Ink] {
        let x0: CGFloat = 2.6290, y0: CGFloat = 2.1348
        let x1: CGFloat = 18.7310, y1: CGFloat = 14.1331
        let r: CGFloat = 2.8194
        let tailX: CGFloat = 6.5984, tailY: CGFloat = 17.4562, tailJoin: CGFloat = 10.5248
        var bubble = Path()
        bubble.move(to: CGPoint(x: tailX, y: y1))
        bubble.addLine(to: CGPoint(x: x0 + r, y: y1))
        bubble.addMainEllipseArc(centre: CGPoint(x: x0 + r, y: y1 - r), rx: r, ry: r, from: quarter, to: 2 * quarter)
        bubble.addLine(to: CGPoint(x: x0, y: y0 + r))
        bubble.addMainEllipseArc(centre: CGPoint(x: x0 + r, y: y0 + r), rx: r, ry: r, from: 2 * quarter, to: 3 * quarter)
        bubble.addLine(to: CGPoint(x: x1 - r, y: y0))
        bubble.addMainEllipseArc(centre: CGPoint(x: x1 - r, y: y0 + r), rx: r, ry: r, from: 3 * quarter, to: 4 * quarter)
        bubble.addLine(to: CGPoint(x: x1, y: y1 - r))
        bubble.addMainEllipseArc(centre: CGPoint(x: x1 - r, y: y1 - r), rx: r, ry: r, from: 0, to: quarter)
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
        saucer.addMainEllipseArc(centre: CGPoint(x: 12.2552, y: 12.6155), rx: 9.5916, ry: 3.5899, from: 0, to: 4 * quarter)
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
        body.addMainEllipseArc(centre: c, rx: rx, ry: topRY, from: 4 * quarter, to: 2 * quarter, clockwise: true)
        body.closeSubpath()

        var outline = Path()
        outline.move(to: CGPoint(x: c.x - rx, y: c.y))
        bowl(&outline)
        var top = Path()
        top.addMainEllipseArc(centre: c, rx: rx, ry: topRY, from: 2 * quarter, to: 4 * quarter)
        var rim = Path()
        rim.addMainEllipseArc(centre: c, rx: rx, ry: rimRY, from: 0, to: 4 * quarter)
        rim.closeSubpath()
        var handle = Path()
        handle.addMainEllipseArc(centre: CGPoint(x: 19.2950, y: 7.2651), rx: 2.1203, ry: 1.9024, from: -quarter, to: quarter)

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
        outline.addMainEllipseArc(centre: CGPoint(x: x1 - r, y: y1 - r), rx: r, ry: r, from: 0, to: quarter)
        outline.addLine(to: CGPoint(x: x0 + r, y: y1))
        outline.addMainEllipseArc(centre: CGPoint(x: x0 + r, y: y1 - r), rx: r, ry: r, from: quarter, to: 2 * quarter)
        outline.addLine(to: CGPoint(x: x0, y: y0 + r))
        outline.addMainEllipseArc(centre: CGPoint(x: x0 + r, y: y0 + r), rx: r, ry: r, from: 2 * quarter, to: 3 * quarter)
        outline.closeSubpath()
        var fold = Path()
        fold.move(to: CGPoint(x: foldX, y: y0))
        fold.addLine(to: CGPoint(x: foldX, y: foldY - foldR))
        fold.addMainEllipseArc(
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

    /// Main's drawing call: the parts with the context's foreground and, where
    /// the parts clear something, in a layer of their own.
    static func draw(_ icon: AboutRowIcon, in context: inout GraphicsContext, m: CGFloat = 0, n: CGFloat = 0) {
        let inks = inks(icon, m: m, n: n)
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
        if icon == .support || icon == .log {
            context.drawLayer { layer in paint(&layer) }
        } else {
            paint(&context)
        }
    }
}

private extension Path {
    /// Main's elliptical arc: short chords a quarter point or less apart.
    mutating func addMainEllipseArc(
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

/// The rest frame of every row icon is main's static drawing byte for byte.
///
/// The renderer's cached edge pixels settle after a few draws of the same
/// path, so each frame is drawn eight times and its last draw compared, with
/// the last three draws required to agree.
@MainActor
final class AboutRowIconRestTests: XCTestCase {
    override func setUp() {
        super.setUp()
        FontFixture.register()
    }

    private func framed<Content: View>(_ content: Content, room: CGFloat) -> some View {
        content
            .font(DotType.font(16, .medium))
            .foregroundStyle(Color.black)
            .frame(width: 20, alignment: .leading)
            .padding(.vertical, 4 + room)
            .padding(.leading, 4 + room)
            .padding(.trailing, 12 + room)
    }

    /// The leaf's rest frame: the parts at rest in the leaf's own box.
    private func branchRest(_ icon: AboutRowIcon) -> some View {
        AboutRowIconLeaf.posed(icon, pose: .rest)
    }

    /// Main's drawing in the same box, with the same margin and transform the
    /// leaf gives its parts.
    private func mainRest(_ icon: AboutRowIcon) -> some View {
        AboutRowIconLeaf.slot(icon)
            .overlay(alignment: .topLeading) {
                Canvas { context, _ in
                    context.translateBy(x: icon.canvasMargin, y: icon.canvasMargin)
                    AboutRowIconMainReference.draw(icon, in: &context)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .padding(-icon.canvasMargin)
            }
    }

    @ViewBuilder
    private func rest(_ icon: AboutRowIcon, reference: Bool) -> some View {
        if reference {
            mainRest(icon)
        } else {
            branchRest(icon)
        }
    }

    /// The rendered RGBA bytes of a view at `scale`.
    private func pixels<Content: View>(_ content: Content, scale: CGFloat) throws -> [UInt8] {
        let renderer = ImageRenderer(content: framed(content, room: 10))
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.cgImage)
        let width = image.width
        let height = image.height
        let bytes = width * height * 4
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 64)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
        let context = try XCTUnwrap(CGContext(
            data: buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return Array(UnsafeRawBufferPointer(start: buffer, count: bytes))
    }

    /// Eight draws of the frame; its last draw, once the last three agree.
    private func warmPixels(reference: Bool, icon: AboutRowIcon, scale: CGFloat) throws -> [UInt8] {
        var draws: [[UInt8]] = []
        for _ in 0..<8 {
            draws.append(try pixels(rest(icon, reference: reference), scale: scale))
        }
        for draw in draws[5...6] {
            XCTAssertEqual(
                draw, draws[7],
                "\(icon.symbol) \(reference ? "main" : "branch") rest frame at \(Int(scale))x still changes after five draws")
        }
        return draws[7]
    }

    /// The rest frame of all seven icons at 1x and 2x is main's static drawing
    /// byte for byte: the stories draw their own parts only while a story
    /// plays or settles.
    func testEveryRestFrameMatchesMainByteForByte() throws {
        for scale in [CGFloat(1), CGFloat(2)] {
            for icon in AboutRowIcon.allCases {
                let branch = try warmPixels(reference: false, icon: icon, scale: scale)
                let main = try warmPixels(reference: true, icon: icon, scale: scale)
                XCTAssertEqual(branch.count, main.count, "\(icon.symbol) rendered at another size")
                var mismatched = 0
                var largest = 0
                for (a, b) in zip(branch, main) where a != b {
                    mismatched += 1
                    largest = max(largest, abs(Int(a) - Int(b)))
                }
                print("ICON-REST-BYTES \(icon.symbol) \(Int(scale))x mismatched \(mismatched) of \(branch.count) largest \(largest)")
                XCTAssertEqual(
                    mismatched, 0,
                    "\(icon.symbol) rest frame at \(Int(scale))x is not byte-identical to main's drawing")
            }
        }
    }
}
