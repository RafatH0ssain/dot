import XCTest
@testable import Dot

/// Writes the ring, wake and companion sheets and clips when
/// `DOT_ABOUT_LIQUID_DIR` names a directory; otherwise it is skipped.
@MainActor
final class AboutLiquidRenderTests: XCTestCase {
    func testRenderTheLiquidStudy() throws {
        guard let path = ProcessInfo.processInfo.environment["DOT_ABOUT_LIQUID_DIR"] else {
            throw XCTSkip("set DOT_ABOUT_LIQUID_DIR to render the study")
        }
        FontFixture.register()
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try UIPreview.renderAboutPlateMotionSheets(to: directory)
        try UIPreview.renderAboutLiquidClips(to: directory)
    }
}

/// Measures the ring and the wake on the rendered 2x pixels.
@MainActor
final class AboutLiquidPixelTests: XCTestCase {
    private func luminance(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Double {
        guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return 0 }
        return 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
    }

    func testTheRingAndWakeOnTheRenderedPixels() throws {
        FontFixture.register()
        let ink = NSColor(AboutDialInk.value).usingColorSpace(.sRGB)!
        let inkL = 0.2126 * ink.redComponent + 0.7152 * ink.greenComponent + 0.0722 * ink.blueComponent
        let blank = try UIPreview.aboutMotionBitmap(input: AboutMotionInput())
        // An empty patch of the plate in the upper band.
        let plateL = luminance(blank, x: 2 * 300, y: 2 * 60)
        func added(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> Double {
            // The blank frame is subtracted, so glyphs do not count as ring.
            (luminance(rep, x: x, y: y) - luminance(blank, x: x, y: y)) / (inkL - plateL)
        }
        // Peak opacity over the whole plate for a click near the left edge,
        // so the ring is still on the plate at 900 ms.
        var peaks: [Double] = []
        for elapsed in [300.0, 700, 1400] {
            let rep = try UIPreview.aboutMotionBitmap(
                input: AboutMotionInput(ripples: [AboutRipple(origin: CGPoint(x: 40, y: 60), elapsed: elapsed)])
            )
            var best = 0.0
            for py in stride(from: 4, to: 2 * 116, by: 1) {
                for px in stride(from: 4, to: 2 * 560, by: 1) {
                    best = max(best, added(rep, px, py))
                }
            }
            peaks.append(best)
        }
        // Crests along the radius to the right of a click in the middle of
        // the plate, where no text knocks the lattice out.
        let click = CGPoint(x: 280, y: 60)
        var crestCounts: [Int] = []
        var crestLevels: [Double] = []
        for elapsed in [300.0] {
            let rep = try UIPreview.aboutMotionBitmap(
                input: AboutMotionInput(ripples: [AboutRipple(origin: click, elapsed: elapsed)])
            )
            var column: [Double] = []
            for px in Int(click.x * 2 + 8)..<(2 * 420) {
                var best = 0.0
                for py in (2 * 60 - 4)...(2 * 60 + 4) {
                    best = max(best, added(rep, px, py))
                }
                column.append(best)
            }
            var dots: [Double] = []
            var index = 0
            while index < column.count {
                dots.append(column[index..<min(index + 16, column.count)].max() ?? 0)
                index += 16
            }
            var crests = 0
            for i in dots.indices.dropFirst().dropLast()
            where dots[i] >= 0.15 && dots[i] > dots[i - 1] && dots[i] >= dots[i + 1] {
                crests += 1
                crestLevels.append(dots[i])
            }
            crestCounts.append(crests)
        }
        print("PIXEL-RING-CRESTS-300 " + crestLevels.map { String(format: "%.3f", $0) }.joined(separator: " "))
        print(String(format: "PIXEL-RING peak opacity 300 %.3f 700 %.3f 1400 %.3f; crests at 300 ms %d",
                     peaks[0], peaks[1], peaks[2], crestCounts[0]))
        XCTAssertGreaterThanOrEqual(crestCounts[0], 2, "fewer than two crests at 300 ms on the render")
        XCTAssertGreaterThanOrEqual(peaks[0], 0.6)
        XCTAssertGreaterThanOrEqual(peaks[1], 0.3)
        XCTAssertLessThan(peaks[2], 0.03, "the ring is still on the render at 1400 ms")
    }

    /// WCAG relative luminance of an sRGB pixel.
    private func relativeLuminance(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Double {
        guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return 0 }
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
    }

    /// Small text under the inverted dot: the contrast between the dot's
    /// face and the strongest glyph pixel of the label beneath it.
    func testSmallTextUnderTheDotKeepsItsContrast() throws {
        FontFixture.register()
        var ratios: [String: Double] = [:]
        for (name, centre) in [("Version", CGPoint(x: 44, y: 100)), ("macOS", CGPoint(x: 320, y: 100))] {
            let input = AboutMotionInput(
                companion: AboutCompanionState(centre: centre, velocity: .zero),
                companionSettled: true
            )
            let rep = try UIPreview.aboutMotionBitmap(input: input)
            var values: [Double] = []
            for dy in -24...24 {
                for dx in -24...24 where dx * dx + dy * dy <= 24 * 24 {
                    values.append(relativeLuminance(rep, x: Int(centre.x * 2) + dx, y: Int(centre.y * 2) + dy))
                }
            }
            values.sort()
            let face = values[values.count / 2]
            let glyph = values.first ?? face
            let ratio = (max(face, glyph) + 0.05) / (min(face, glyph) + 0.05)
            ratios[name] = ratio
            print(String(format: "DOT-CONTRAST %@ face %.3f glyph %.3f ratio %.2f", name, face, glyph, ratio))
        }
        for (name, ratio) in ratios {
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name) under the dot is below 4.5:1")
        }
    }
}
