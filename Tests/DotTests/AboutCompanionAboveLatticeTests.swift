import AppKit
import SwiftUI
import XCTest
@testable import Dot

/// The white dot the disc becomes hides what the plate drew under it.
///
/// Away from its corner the disc is white in a difference blend above the
/// plate, so it inverts every plate pixel it covers. The lattice, the grazing
/// sheen and the packet are kept out of the dot, while the title, the tagline,
/// the cells, the controls and the rules still invert. Every measurement here
/// is on the 2x offscreen plate render.
@MainActor
final class AboutCompanionAboveLatticeTests: XCTestCase {
    private let pageSize = CGSize(width: 565, height: 170)

    /// The frames the lattice keeps clear of, plus the plate itself.
    private static let measuredFrames = [
        "plate", "title", "tagline", "control", "status",
        "versionLabel", "versionValue", "copy", "systemLabel", "systemValue",
    ]

    /// The renderer's bytes are opaque sRGB in R, G, B, alpha order, which is
    /// what every channel reading below decodes.
    func testTheRenderPixelsAreOpaqueRGBA() throws {
        FontFixture.register()
        let pixels = Pixels(try UIPreview.aboutMotionBitmap(input: AboutMotionInput(), size: pageSize))
        let plate = pixels[10, 10]
        print(String(format: "DOT-PIXELS plate %.0f %.0f %.0f alpha %d", plate.r, plate.g, plate.b, pixels.alpha(10, 10)))
        XCTAssertEqual(pixels.alpha(10, 10), 255, "the render is not opaque, so the bytes are not RGBA")
        XCTAssertEqual(plate.r, 36, accuracy: 3, "the plate's red channel is not 36")
        XCTAssertEqual(plate.g, 33, accuracy: 3, "the plate's green channel is not 33")
        XCTAssertEqual(plate.b, 30, accuracy: 3, "the plate's blue channel is not 30")
    }

    // MARK: Acceptance 1: the lattice under the away dot

    /// The dot over plain lattice with the pointer patch lit under it: its face
    /// carries no dot at all and reads as the plate's inverted colour.
    func testTheAwayDotHidesTheLatticeUnderIt() throws {
        FontFixture.register()
        let layout = try frames()
        let point = try plainLatticePoint(layout)
        let plate = plateSize(layout)
        let input = awayInput(centre: point, pointer: point)

        let away = Pixels(try UIPreview.aboutMotionBitmap(input: input, size: pageSize))
        let pose = AboutMotion.companionPose(input: input, plateSize: plate)
        let face = try plateFace()

        let inside = insideDot(away, pose: pose)
        print(String(
            format: "DOT-LATTICE centre %.1f %.1f face %.2f %.2f %.2f luminance sd %.3f over %d px, want %.2f %.2f %.2f",
            point.x, point.y, inside.mean.r, inside.mean.g, inside.mean.b,
            inside.deviation, inside.count, face.inverted.r, face.inverted.g, face.inverted.b
        ))

        XCTAssertEqual(inside.deviation, 0, accuracy: tolerance, "the lattice shows inside the dot")
        XCTAssertEqual(inside.mean.r, face.inverted.r, accuracy: tolerance, "the dot's face is not the inverted plate")
        XCTAssertEqual(inside.mean.g, face.inverted.g, accuracy: tolerance, "the dot's face is not the inverted plate")
        XCTAssertEqual(inside.mean.b, face.inverted.b, accuracy: tolerance, "the dot's face is not the inverted plate")

        // The frame is not vacuous: the pointer lights the lattice around the
        // dot and under it, and the dots outside it are drawn.
        let lit = try litDots(away, input: input, plate: plate, pose: pose, knockout: layout, from: 18, to: 30)
        print("DOT-LATTICE lit dots: \(lit.lit) on the frame around the dot, \(lit.covered) the dot covers")
        XCTAssertGreaterThan(lit.covered, 3, "the pointer lit no dot under the dot, so the frame proves nothing")
        XCTAssertGreaterThan(lit.lit, 3, "no dot was drawn around the dot, so the frame proves nothing")
    }

    /// A click ripple's crest crossing the dot: its dots do not show either.
    func testTheAwayDotHidesAClickRippleUnderIt() throws {
        FontFixture.register()
        let layout = try frames()
        let point = try plainLatticePoint(layout)
        let plate = plateSize(layout)
        let origin = CGPoint(x: point.x - 30, y: point.y)
        let ripples = [AboutRipple(origin: origin, elapsed: 100)]
        let input = awayInput(centre: point, ripples: ripples)

        let away = Pixels(try UIPreview.aboutMotionBitmap(input: input, size: pageSize))
        let pose = AboutMotion.companionPose(input: input, plateSize: plate)
        let face = try plateFace()

        let inside = insideDot(away, pose: pose)
        print(String(
            format: "DOT-RIPPLE centre %.1f %.1f origin %.1f %.1f face %.2f %.2f %.2f luminance sd %.3f over %d px, want %.2f %.2f %.2f",
            point.x, point.y, origin.x, origin.y,
            inside.mean.r, inside.mean.g, inside.mean.b,
            inside.deviation, inside.count, face.inverted.r, face.inverted.g, face.inverted.b
        ))

        XCTAssertEqual(inside.deviation, 0, accuracy: tolerance, "the ripple shows inside the dot")
        XCTAssertEqual(inside.mean.r, face.inverted.r, accuracy: tolerance, "the dot's face is not the inverted plate")
        XCTAssertEqual(inside.mean.g, face.inverted.g, accuracy: tolerance, "the dot's face is not the inverted plate")
        XCTAssertEqual(inside.mean.b, face.inverted.b, accuracy: tolerance, "the dot's face is not the inverted plate")

        // The crest is on the plate at this age: the ripple lights the lattice
        // the dot covers, and the dots outside the dot are drawn.
        let lit = try litDots(away, input: input, plate: plate, pose: pose, knockout: layout, from: 18, to: 45)
        print("DOT-RIPPLE lit dots: \(lit.lit) on the frame outside the dot, \(lit.covered) the dot covers")
        XCTAssertGreaterThan(lit.covered, 2, "the ripple lit no dot under the dot, so the frame proves nothing")
        XCTAssertGreaterThan(lit.lit, 1, "the ripple drew no dot outside the dot, so the frame proves nothing")
    }

    // MARK: A dot in motion

    /// A dot carried fast along a diagonal, its ellipse stretched along its
    /// velocity and turned with it: the lattice under it is hidden just the
    /// same, across the whole stretched face.
    func testTheMovingStretchedAwayDotHidesTheLatticeUnderIt() throws {
        FontFixture.register()
        let layout = try frames()
        let point = try plainLatticePoint(layout)
        let plate = plateSize(layout)
        let input = movingAwayInput(centre: point, pointer: point)

        let away = Pixels(try UIPreview.aboutMotionBitmap(input: input, size: pageSize))
        let pose = AboutMotion.companionPose(input: input, plateSize: plate)
        let face = try plateFace()

        print(String(
            format: "DOT-MOVING stretch %.3f angle %.3f major %.1f minor %.1f",
            pose.stretch, pose.angle, pose.majorAxis, pose.minorAxis
        ))
        XCTAssertGreaterThan(pose.stretch, 1.1, "the dot is not stretched along its velocity")
        XCTAssertNotEqual(pose.angle, 0, accuracy: 0.01, "the dot is not turned with its velocity")

        let inside = insideDot(away, pose: pose)
        print(String(
            format: "DOT-MOVING-LATTICE centre %.1f %.1f face %.2f %.2f %.2f luminance sd %.3f over %d px, want %.2f %.2f %.2f",
            point.x, point.y, inside.mean.r, inside.mean.g, inside.mean.b,
            inside.deviation, inside.count, face.inverted.r, face.inverted.g, face.inverted.b
        ))
        XCTAssertEqual(inside.deviation, 0, accuracy: tolerance, "the lattice shows inside the moving dot")
        XCTAssertEqual(inside.mean.r, face.inverted.r, accuracy: tolerance, "the dot's face is not the inverted plate")
        XCTAssertEqual(inside.mean.g, face.inverted.g, accuracy: tolerance, "the dot's face is not the inverted plate")
        XCTAssertEqual(inside.mean.b, face.inverted.b, accuracy: tolerance, "the dot's face is not the inverted plate")

        let lit = try litDots(away, input: input, plate: plate, pose: pose, knockout: layout, from: 18, to: 40)
        print("DOT-MOVING lit dots: \(lit.lit) on the frame around the dot, \(lit.covered) the dot covers")
        XCTAssertGreaterThan(lit.covered, 3, "the pointer lit no dot under the dot, so the frame proves nothing")
        XCTAssertGreaterThan(lit.lit, 3, "no dot was drawn around the dot, so the frame proves nothing")
    }

    /// The moving dot's edge: the ring just inside the ellipse reads as the
    /// dot's own fill, so no dark ring runs where the clip meets the lattice.
    func testTheMovingStretchedAwayDotHasNoDarkRing() throws {
        FontFixture.register()
        let layout = try frames()
        let point = try plainLatticePoint(layout)
        let plate = plateSize(layout)
        let input = movingAwayInput(centre: point, pointer: point)

        let away = Pixels(try UIPreview.aboutMotionBitmap(input: input, size: pageSize))
        let pose = AboutMotion.companionPose(input: input, plateSize: plate)
        let face = try plateFace()

        let fill = insideDot(away, pose: pose, inset: 0, from: 0, to: 0.5)
        let ring = insideDot(away, pose: pose, inset: 0, from: 0.75, to: 0.92)
        print(String(
            format: "DOT-MOVING-RING fill %.2f %.2f %.2f sd %.3f over %d px; ring %.2f %.2f %.2f sd %.3f over %d px; want %.2f %.2f %.2f",
            fill.mean.r, fill.mean.g, fill.mean.b, fill.deviation, fill.count,
            ring.mean.r, ring.mean.g, ring.mean.b, ring.deviation, ring.count,
            face.inverted.r, face.inverted.g, face.inverted.b
        ))
        XCTAssertGreaterThan(ring.count, 100, "the ring sampled too few pixels")
        XCTAssertGreaterThan(fill.count, 100, "the fill sampled too few pixels")
        XCTAssertEqual(ring.deviation, 0, accuracy: tolerance, "the edge ring is not flat")
        XCTAssertEqual(ring.mean.r, fill.mean.r, accuracy: tolerance, "a dark ring runs along the dot's edge")
        XCTAssertEqual(ring.mean.g, fill.mean.g, accuracy: tolerance, "a dark ring runs along the dot's edge")
        XCTAssertEqual(ring.mean.b, fill.mean.b, accuracy: tolerance, "a dark ring runs along the dot's edge")
        XCTAssertEqual(ring.mean.r, face.inverted.r, accuracy: tolerance, "the edge ring is not the inverted plate")
        XCTAssertEqual(ring.mean.g, face.inverted.g, accuracy: tolerance, "the edge ring is not the inverted plate")
        XCTAssertEqual(ring.mean.b, face.inverted.b, accuracy: tolerance, "the edge ring is not the inverted plate")
    }

    /// The dot touches nothing outside its own ellipse: away from the disc the
    /// plate is the frame it is with the companion parked.
    func testTheAwayDotChangesNothingOutsideItsEllipse() throws {
        FontFixture.register()
        let layout = try frames()
        let point = try plainLatticePoint(layout)
        let plate = plateSize(layout)
        let pointer = CGPoint(x: 180, y: 60)
        let input = awayInput(centre: point, pointer: pointer)

        let parked = Pixels(try UIPreview.aboutMotionBitmap(input: AboutMotionInput(pointer: pointer), size: pageSize))
        let away = Pixels(try UIPreview.aboutMotionBitmap(input: input, size: pageSize))
        let pose = AboutMotion.companionPose(input: input, plateSize: plate)
        let centre = (x: Double(pose.centre.x) * 2, y: Double(pose.centre.y) * 2)
        let major = Double(pose.majorAxis)
        let minor = Double(pose.minorAxis)

        // The parked disc's own place: it is the mark the companion replaced,
        // so the two frames differ there and nowhere else.
        let home = AboutMotion.Plate.discCentre(plateSize: plate)
        // Its radius in pixels, plus its antialiased edge and its hairline.
        let parkedRadius = Double(AboutMotion.Plate.discDiameter) + 4

        var compared = 0
        var mismatched = 0
        var first = CGPoint.zero
        for py in 0..<away.height {
            for px in 0..<away.width {
                let u = (Double(px) - centre.x) / major
                let v = (Double(py) - centre.y) / minor
                // Clear of the ellipse's antialiased edge and of the clip's
                // own one-pixel edge, which a dot straddling the edge shows in.
                guard u * u + v * v > 1.25 else { continue }
                let hx = Double(px) - Double(home.x) * 2
                let hy = Double(py) - Double(home.y) * 2
                guard hx * hx + hy * hy > parkedRadius * parkedRadius else { continue }
                compared += 1
                guard away.raw(px, py) != parked.raw(px, py) else { continue }
                if mismatched == 0 { first = CGPoint(x: Double(px) / 2, y: Double(py) / 2) }
                mismatched += 1
            }
        }
        print("DOT-OUTSIDE compared \(compared) px, mismatched \(mismatched), first at \(first)")
        XCTAssertGreaterThan(compared, 100_000, "too few pixels were compared")
        XCTAssertEqual(mismatched, 0, "the dot changed the plate outside its own ellipse")
    }

    // MARK: Acceptance 2: the text keeps inverting

    /// The title under the dot is inverted, not hidden: its glyphs read as the
    /// inverse of the parked frame.
    func testTheTitleStillInvertsInsideTheAwayDot() throws {
        FontFixture.register()
        let layout = try frames()
        let title = try XCTUnwrap(layout["title"], "the title frame was not measured")
        let centre = CGPoint(x: title.minX + 8, y: title.midY)
        let input = awayInput(centre: centre)

        let parked = Pixels(try UIPreview.aboutMotionBitmap(input: AboutMotionInput(), size: pageSize))
        let away = Pixels(try UIPreview.aboutMotionBitmap(input: input, size: pageSize))
        let pose = AboutMotion.companionPose(input: input, plateSize: plateSize(layout))
        let dot = (x: Double(pose.centre.x) * 2, y: Double(pose.centre.y) * 2)
        let radius = Double(pose.minorAxis) - 2

        var glyphs = 0
        var difference = 0.0
        for py in 0..<away.height {
            for px in 0..<away.width {
                let dx = Double(px) - dot.x
                let dy = Double(py) - dot.y
                guard dx * dx + dy * dy <= radius * radius else { continue }
                let before = parked.luminance(px, py)
                guard before >= 128 else { continue }
                glyphs += 1
                difference += abs(away.luminance(px, py) - before)
            }
        }
        let mean = glyphs > 0 ? difference / Double(glyphs) : 0
        print(String(
            format: "DOT-TITLE centre %.1f %.1f glyph px %d mean |difference| %.2f",
            centre.x, centre.y, glyphs, mean
        ))
        XCTAssertGreaterThan(glyphs, 20, "the dot was not over title glyphs")
        XCTAssertGreaterThanOrEqual(mean, 100, "the title under the dot is not inverted")
    }

    /// Reduce Motion draws one plate whether or not a companion is carried: the
    /// dot is not part of that answer.
    func testReduceMotionDrawsTheSamePlateWithAndWithoutTheCompanion() throws {
        FontFixture.register()
        let tint = [AboutTint(origin: CGPoint(x: 200, y: 60), elapsed: 40)]
        let without = Pixels(try UIPreview.aboutMotionBitmap(
            input: AboutMotionInput(tints: tint, reduceMotion: true),
            size: pageSize
        ))
        let with = Pixels(try UIPreview.aboutMotionBitmap(
            input: AboutMotionInput(
                tints: tint,
                reduceMotion: true,
                companion: AboutCompanionState(centre: CGPoint(x: 220, y: 70), velocity: .zero)
            ),
            size: pageSize
        ))
        XCTAssertEqual(without.mismatches(with), 0, "Reduce Motion drew the companion")
    }

    // MARK: Reference frames

    /// Writes the frames the before and after runs are compared on, and the
    /// PNGs the fix is judged by, when `DOT_ABOUT_AWAY_FRAMES` names a
    /// directory; otherwise it is skipped.
    func testWriteTheCompanionAboveLatticeFrames() throws {
        guard let path = ProcessInfo.processInfo.environment["DOT_ABOUT_AWAY_FRAMES"] else {
            throw XCTSkip("set DOT_ABOUT_AWAY_FRAMES to write the frames")
        }
        FontFixture.register()
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let layout = try frames()
        let point = try plainLatticePoint(layout)
        let title = try XCTUnwrap(layout["title"], "the title frame was not measured")
        let overTitle = CGPoint(x: title.maxX - 4, y: title.midY)
        let ripples = [AboutRipple(origin: CGPoint(x: overTitle.x - 18, y: overTitle.y + 4), elapsed: 80)]

        let frames: [(String, AboutMotionInput)] = [
            ("parked", AboutMotionInput(pointer: point)),
            ("parked-ripple", AboutMotionInput(ripples: [AboutRipple(origin: point, elapsed: 300)])),
            ("parked-tint", AboutMotionInput(tints: [AboutTint(origin: point, elapsed: 40)], reduceMotion: true)),
            ("title-away", awayInput(centre: overTitle)),
            ("lattice-away", awayInput(centre: point, pointer: point)),
            ("ripple-away", awayInput(centre: point, ripples: ripples)),
        ]
        for (name, input) in frames {
            let rep = try UIPreview.aboutMotionBitmap(input: input, size: pageSize)
            try write(rep, to: directory.appendingPathComponent("\(name).png"))
            try Data(Pixels(rep).bytes).write(to: directory.appendingPathComponent("\(name).bin"))
        }
        // The frame the fix is judged by: the dot half over the title and half
        // over plain lattice, with a click's ring alive under it.
        let delivered = try UIPreview.aboutMotionBitmap(
            input: awayInput(centre: overTitle, ripples: ripples),
            size: pageSize
        )
        try write(delivered, to: directory.appendingPathComponent("dot-over-title-ripple.png"))
        try write(
            try cropped(delivered, around: overTitle, points: CGSize(width: 220, height: 120)),
            to: directory.appendingPathComponent("dot-over-title-ripple-detail.png")
        )
        print("DOT-FRAMES wrote the frames and the PNGs to \(directory.path)")
    }

    /// Compares the current frames against the ones an unfixed build wrote when
    /// `DOT_ABOUT_AWAY_REFERENCE` names that build's directory: the parked
    /// and Reduce Motion frames are byte-identical, and so are the title's glyph
    /// pixels under the dot, where no lattice dot lies beneath them.
    func testTheFramesMatchTheUnfixedBuild() throws {
        guard let path = ProcessInfo.processInfo.environment["DOT_ABOUT_AWAY_REFERENCE"] else {
            throw XCTSkip("set DOT_ABOUT_AWAY_REFERENCE to compare against an unfixed build")
        }
        FontFixture.register()
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let layout = try frames()
        let point = try plainLatticePoint(layout)
        let title = try XCTUnwrap(layout["title"], "the title frame was not measured")
        let overTitle = CGPoint(x: title.maxX - 4, y: title.midY)

        let frames: [(String, AboutMotionInput)] = [
            ("parked", AboutMotionInput(pointer: point)),
            ("parked-ripple", AboutMotionInput(ripples: [AboutRipple(origin: point, elapsed: 300)])),
            ("parked-tint", AboutMotionInput(tints: [AboutTint(origin: point, elapsed: 40)], reduceMotion: true)),
        ]
        for (name, input) in frames {
            let current = Pixels(try UIPreview.aboutMotionBitmap(input: input, size: pageSize))
            let reference = try Data(contentsOf: directory.appendingPathComponent("\(name).bin"))
            let count = current.mismatchedBytes(reference)
            print("DOT-REFERENCE \(name) mismatched bytes \(count) of \(current.bytes.count)")
            XCTAssertEqual(count, 0, "\(name) is not byte-identical to the unfixed build")
        }

        let current = Pixels(try UIPreview.aboutMotionBitmap(input: awayInput(centre: overTitle), size: pageSize))
        let reference = Pixels(
            stride: current.stride,
            width: current.width,
            height: current.height,
            bytes: Array(try Data(contentsOf: directory.appendingPathComponent("title-away.bin")))
        )
        let parked = Pixels(try UIPreview.aboutMotionBitmap(input: AboutMotionInput(), size: pageSize))
        let pose = AboutMotion.companionPose(input: awayInput(centre: overTitle), plateSize: plateSize(layout))
        let dot = (x: Double(pose.centre.x) * 2, y: Double(pose.centre.y) * 2)
        let radius = Double(pose.minorAxis) - 2
        var glyphs = 0
        var glyphMismatches = 0
        var inside = 0
        var insideMismatches = 0
        for py in 0..<current.height {
            for px in 0..<current.width {
                let dx = Double(px) - dot.x
                let dy = Double(py) - dot.y
                guard dx * dx + dy * dy <= radius * radius else { continue }
                inside += 1
                let differs = current.raw(px, py) != reference.raw(px, py)
                if differs { insideMismatches += 1 }
                guard parked.luminance(px, py) >= 128 else { continue }
                glyphs += 1
                if differs { glyphMismatches += 1 }
            }
        }
        print("DOT-REFERENCE title glyphs \(glyphs) px mismatched \(glyphMismatches); dot interior \(inside) px mismatched \(insideMismatches)")
        XCTAssertEqual(glyphMismatches, 0, "the title's glyphs under the dot changed")
    }

    // MARK: Measurement

    /// One luminance step of tolerance out of 255, on the face's standard
    /// deviation and on each channel's mean.
    private let tolerance = 2.0

    private func plateSize(_ layout: [String: CGRect]) -> CGSize {
        guard let plate = layout["plate"], plate.width > 0 else {
            return CGSize(width: pageSize.width, height: pageSize.height)
        }
        return plate.size
    }

    private func awayInput(
        centre: CGPoint,
        pointer: CGPoint? = nil,
        ripples: [AboutRipple] = []
    ) -> AboutMotionInput {
        AboutMotionInput(
            pointer: pointer,
            ripples: ripples,
            companion: AboutCompanionState(centre: centre, velocity: .zero),
            companionSettled: true
        )
    }

    /// A dot carried fast along a diagonal: its ellipse is stretched along the
    /// velocity, turned with it, and the spring has not settled.
    private func movingAwayInput(
        centre: CGPoint,
        pointer: CGPoint? = nil,
        velocity: CGVector = CGVector(dx: 460, dy: 380)
    ) -> AboutMotionInput {
        AboutMotionInput(
            pointer: pointer,
            companion: AboutCompanionState(
                centre: centre,
                velocity: velocity,
                smoothedVelocity: velocity,
                axis: atan2(velocity.dy, velocity.dx)
            ),
            companionSettled: false
        )
    }

    private struct Readings {
        var count = 0
        var mean = (r: 0.0, g: 0.0, b: 0.0)
        var deviation = 0.0
        var inverted = (r: 0.0, g: 0.0, b: 0.0)
    }

    /// The dot's face, measured `inset` pixels inside the ellipse's edge and
    /// between two ellipse-normalised radii (1 is the edge, 0 the centre).
    /// The default is the whole face two pixels inside its edge.
    private func insideDot(
        _ pixels: Pixels,
        pose: AboutCompanionPose,
        inset: Double = 2,
        from inner: Double = 0,
        to outer: Double = 1
    ) -> Readings {
        let a = Double(pose.majorAxis) - inset
        let b = Double(pose.minorAxis) - inset
        guard a > 0, b > 0 else { return Readings() }
        let centre = (x: Double(pose.centre.x) * 2, y: Double(pose.centre.y) * 2)
        let cosine = cos(Double(pose.angle))
        let sine = sin(Double(pose.angle))
        var readings = Readings()
        var sum = (r: 0.0, g: 0.0, b: 0.0)
        var squares = 0.0
        for py in 0..<pixels.height {
            for px in 0..<pixels.width {
                let dx = Double(px) - centre.x
                let dy = Double(py) - centre.y
                let u = dx * cosine + dy * sine
                let v = -dx * sine + dy * cosine
                let rho = (u * u / (a * a) + v * v / (b * b)).squareRoot()
                guard rho <= outer, rho >= inner else { continue }
                let colour = pixels[px, py]
                sum.r += colour.r
                sum.g += colour.g
                sum.b += colour.b
                let value = luminance(colour)
                squares += value * value
                readings.count += 1
            }
        }
        guard readings.count > 0 else { return readings }
        let count = Double(readings.count)
        readings.mean = (sum.r / count, sum.g / count, sum.b / count)
        let mean = luminance(readings.mean)
        readings.deviation = max(0, squares / count - mean * mean).squareRoot()
        return readings
    }

    /// The plate's own colour and its inverse, from the most common colour a
    /// resting parked plate draws: the plate is one flat fill.
    private func plateFace() throws -> Readings {
        let resting = Pixels(try UIPreview.aboutMotionBitmap(input: AboutMotionInput(), size: pageSize))
        var counts: [UInt32: Int] = [:]
        for py in stride(from: 0, to: resting.height, by: 2) {
            for px in stride(from: 0, to: resting.width, by: 2) {
                counts[resting.packed(px, py), default: 0] += 1
            }
        }
        var readings = Readings()
        guard let key = counts.max(by: { $0.value < $1.value })?.key else { return readings }
        readings.inverted = (
            255 - Double((key >> 16) & 0xFF),
            255 - Double((key >> 8) & 0xFF),
            255 - Double(key & 0xFF)
        )
        return readings
    }

    /// Lattice points the input lights to full energy, between two distances
    /// from the dot's centre: those the frame draws just outside the dot, and
    /// those under the dot, which the dot's own face must not show.
    private func litDots(
        _ pixels: Pixels,
        input: AboutMotionInput,
        plate: CGSize,
        pose: AboutCompanionPose,
        knockout: [String: CGRect],
        from near: Double,
        to far: Double
    ) throws -> (lit: Int, covered: Int) {
        let frames = knockout.filter { $0.key != "plate" }.map(\.value)
        var lit = 0
        var covered = 0
        for point in AboutMotion.Matrix.lattice(plateSize: plate) {
            let distance = Double(hypot(point.x - pose.centre.x, point.y - pose.centre.y))
            guard AboutMotion.Matrix.energy(
                at: point,
                input: input,
                plateSize: plate,
                knockoutFrames: frames
            ) >= 0.8 else { continue }
            if pose.contains(point) {
                covered += 1
                continue
            }
            guard distance >= near, distance <= far else { continue }
            if drawn(pixels, near: point) { lit += 1 }
        }
        return (lit, covered)
    }

    /// Whether the frame carries a dot at a lattice point, allowing for the
    /// ripple's shear and its wider crest dots.
    private func drawn(_ pixels: Pixels, near point: CGPoint) -> Bool {
        let centreX = Int(point.x * 2)
        let centreY = Int(point.y * 2)
        for py in (centreY - 3)...(centreY + 3) {
            for px in (centreX - 3)...(centreX + 3) where pixels.luminance(px, py) > 90 {
                return true
            }
        }
        return false
    }

    private func frames() throws -> [String: CGRect] {
        let box = FrameBox()
        let page = AboutPage(
            version: "1.0",
            build: "1",
            onLayout: { box.frames = $0.frames },
            previewMotion: AboutMotionInput()
        )
        let hosting = NSHostingView(
            rootView: ScrollView(.vertical) {
                page.frame(width: pageSize.width)
            }
            .frame(width: pageSize.width, height: pageSize.height)
            .background(DotTheme.paper)
            .environment(\.colorScheme, .dark)
            .environment(\.displayScale, 2)
        )
        hosting.frame = NSRect(origin: .zero, size: pageSize)
        hosting.appearance = NSAppearance(named: .darkAqua)
        for _ in 0..<8 {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        hosting.layoutSubtreeIfNeeded()
        let measured = box.frames.filter { Self.measuredFrames.contains($0.key) }
        for name in Self.measuredFrames {
            guard let frame = measured[name] else { continue }
            print(String(format: "DOT-FRAME %@ %.1f %.1f %.1f %.1f", name, frame.minX, frame.minY, frame.width, frame.height))
        }
        let plate = try XCTUnwrap(box.frames["plate"], "the plate frame was not measured")
        XCTAssertEqual(plate.minX, 0, accuracy: 0.5, "the plate is not at the page's origin")
        XCTAssertEqual(plate.minY, 0, accuracy: 0.5, "the plate is not at the page's origin")
        return measured
    }

    /// The lattice point furthest from every text frame and from the corner
    /// disc's parked place, so the dot is measured over plain lattice.
    private func plainLatticePoint(_ layout: [String: CGRect]) throws -> CGPoint {
        let plate = try XCTUnwrap(layout["plate"], "the plate frame was not measured")
        let text = layout.filter { $0.key != "plate" }.map(\.value)
        let home = AboutMotion.Plate.discCentre(plateSize: plate.size)
        // The upper band between the title and the control: plain lattice, the
        // part of the plate the owner is looking at.
        let title = try XCTUnwrap(layout["title"], "the title frame was not measured")
        let control = try XCTUnwrap(layout["control"], "the control frame was not measured")
        let leading = title.maxX + 40
        let trailing = control.minX - 40
        var best = CGPoint.zero
        var bestClearance = -Double.infinity
        for point in AboutMotion.Matrix.lattice(plateSize: plate.size) {
            guard point.x >= leading, point.x <= trailing,
                  point.y >= 24, point.y <= AboutMotion.Plate.upperBandHeight - 6
            else { continue }
            var clearance = Double(hypot(point.x - home.x, point.y - home.y))
            for frame in text {
                clearance = min(clearance, Double(distance(point, frame)))
            }
            if clearance > bestClearance {
                bestClearance = clearance
                best = point
            }
        }
        XCTAssertGreaterThan(bestClearance, 20, "no plain lattice point is clear of the text")
        return best
    }

    private func distance(_ point: CGPoint, _ frame: CGRect) -> CGFloat {
        let dx = max(frame.minX - point.x, max(0, point.x - frame.maxX))
        let dy = max(frame.minY - point.y, max(0, point.y - frame.maxY))
        return hypot(dx, dy)
    }

    private func luminance(_ colour: (r: Double, g: Double, b: Double)) -> Double {
        0.2126 * colour.r + 0.7152 * colour.g + 0.0722 * colour.b
    }

    private func cropped(
        _ rep: NSBitmapImageRep,
        around centre: CGPoint,
        points: CGSize
    ) throws -> NSBitmapImageRep {
        let width = min(rep.pixelsWide, Int(points.width) * 2)
        let height = min(rep.pixelsHigh, Int(points.height) * 2)
        let originX = max(0, min(rep.pixelsWide - width, Int(centre.x * 2 - Double(width) / 2)))
        let originY = max(0, min(rep.pixelsHigh - height, Int(centre.y * 2 - Double(height) / 2)))
        let crop = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), "no crop")
        let source = try XCTUnwrap(rep.bitmapData, "no source pixels")
        let destination = try XCTUnwrap(crop.bitmapData, "no crop pixels")
        for row in 0..<height {
            memcpy(
                destination + row * crop.bytesPerRow,
                source + (originY + row) * rep.bytesPerRow + originX * 4,
                width * 4
            )
        }
        return crop
    }

    private func write(_ rep: NSBitmapImageRep, to url: URL) throws {
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]), "no PNG")
        try data.write(to: url)
    }

    @MainActor
    private final class FrameBox {
        var frames: [String: CGRect] = [:]
    }
}

/// The renderer's own pixels, so two frames are compared on the bytes they
/// were drawn with rather than on a re-encoded PNG.
///
/// The bytes are opaque sRGB in R, G, B, alpha order; ``testTheRenderPixelsAreOpaqueRGBA``
/// pins that.
private struct Pixels {
    let stride: Int
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init(_ rep: NSBitmapImageRep) {
        stride = rep.bytesPerRow
        width = rep.pixelsWide
        height = rep.pixelsHigh
        if let data = rep.bitmapData {
            bytes = Array(UnsafeBufferPointer(start: data, count: rep.bytesPerRow * height))
        } else {
            bytes = []
        }
    }

    init(stride: Int, width: Int, height: Int, bytes: [UInt8]) {
        self.stride = stride
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    subscript(x: Int, y: Int) -> (r: Double, g: Double, b: Double) {
        let raw = self.raw(x, y)
        return (Double(raw.0), Double(raw.1), Double(raw.2))
    }

    func raw(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let index = y * stride + x * 4
        guard index + 2 < bytes.count else { return (0, 0, 0) }
        return (Int(bytes[index]), Int(bytes[index + 1]), Int(bytes[index + 2]))
    }

    func alpha(_ x: Int, _ y: Int) -> Int {
        let index = y * stride + x * 4
        guard index + 3 < bytes.count else { return 0 }
        return Int(bytes[index + 3])
    }

    func packed(_ x: Int, _ y: Int) -> UInt32 {
        let colour = raw(x, y)
        return (UInt32(colour.0) << 16) | (UInt32(colour.1) << 8) | UInt32(colour.2)
    }

    func luminance(_ x: Int, _ y: Int) -> Double {
        luminance(self[x, y])
    }

    func mismatchedBytes(_ reference: Data) -> Int {
        guard reference.count == bytes.count else { return -1 }
        var count = 0
        reference.withUnsafeBytes { pointer in
            let other = pointer.bindMemory(to: UInt8.self)
            for index in bytes.indices where bytes[index] != other[index] {
                count += 1
            }
        }
        return count
    }

    func mismatches(_ other: Pixels) -> Int {
        guard other.bytes.count == bytes.count else { return -1 }
        var count = 0
        for index in bytes.indices where bytes[index] != other.bytes[index] {
            count += 1
        }
        return count
    }

    private func luminance(_ colour: (r: Double, g: Double, b: Double)) -> Double {
        0.2126 * colour.r + 0.7152 * colour.g + 0.0722 * colour.b
    }
}
