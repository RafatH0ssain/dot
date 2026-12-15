import AppKit
import SwiftUI
import XCTest
@testable import Dot

@MainActor
final class AboutRowIconTests: XCTestCase {
    override func setUp() {
        super.setUp()
        FontFixture.register()
    }

    /// Alpha of a view drawn black in the row's 20 pt symbol slot at 2x, with
    /// room on every side so a symbol wider than the slot is not cut off.
    private func alpha<Content: View>(_ content: Content) throws -> (values: [Double], width: Int, height: Int) {
        let view = content
            .font(DotType.font(16, .medium))
            .foregroundStyle(Color.black)
            .frame(width: 20, alignment: .leading)
            .padding(.vertical, 4)
            .padding(.leading, 4)
            .padding(.trailing, 12)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: image)
        var values: [Double] = []
        values.reserveCapacity(rep.pixelsWide * rep.pixelsHigh)
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                values.append(Double(rep.colorAt(x: x, y: y)?.alphaComponent ?? 0))
            }
        }
        return (values, rep.pixelsWide, rep.pixelsHigh)
    }

    /// The ink-mask overlap of two antialiased renders: the summed smaller
    /// alpha over the summed larger alpha. For opaque masks it is the usual
    /// intersection over union; on edges it counts partial coverage rather
    /// than flipping whole pixels at a threshold, which a stroke centred on a
    /// pixel boundary would do.
    private func overlap(_ a: [Double], _ b: [Double]) -> Double {
        var low = 0.0
        var high = 0.0
        for (x, y) in zip(a, b) {
            low += min(x, y)
            high += max(x, y)
        }
        return high > 0 ? low / high : 0
    }

    /// The fit reference: the parts at rest against the real symbol. The parts
    /// are fitted to the macOS 27 glyphs, so it runs only there.
    func testTheAssembledPartsCoverTheSymbol() throws {
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27 {
            throw XCTSkip("parts are fitted to the macOS 27 SF Symbols glyphs")
        }
        for icon in AboutRowIcon.allCases {
            let symbol = try alpha(Image(systemName: icon.symbol))
            let parts = try alpha(AboutRowIconLeaf.posed(icon, pose: .rest))
            XCTAssertEqual(symbol.width, parts.width, icon.symbol)
            XCTAssertEqual(symbol.height, parts.height, icon.symbol)
            let iou = overlap(symbol.values, parts.values)
            let symbolMass = symbol.values.reduce(0, +)
            let partsMass = parts.values.reduce(0, +)
            let massDifference = abs(partsMass - symbolMass) / symbolMass
            print(String(
                format: "ICON-FIT %@ iou %.4f mass %.2f vs %.2f pt2 diff %+.2f%%",
                icon.symbol, iou, partsMass / 4, symbolMass / 4, (partsMass - symbolMass) / symbolMass * 100
            ))
            XCTAssertGreaterThanOrEqual(iou, 0.92, "\(icon.symbol) parts do not cover the symbol")
            XCTAssertLessThanOrEqual(massDifference, 0.06, "\(icon.symbol) parts carry a different weight of ink")
        }
    }

    /// A view drawn black at 2x with `pad` points around it: the render's size
    /// in points and the box of its ink (alpha above 0.02), in the same
    /// points, or nil when nothing is drawn.
    private func inkBox<Content: View>(_ content: Content, pad: CGFloat) throws -> (size: CGSize, ink: CGRect?) {
        let renderer = ImageRenderer(content: content
            .font(DotType.font(16, .medium))
            .foregroundStyle(Color.black)
            .padding(pad))
        renderer.scale = 2
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        let size = CGSize(width: CGFloat(rep.pixelsWide) / 2, height: CGFloat(rep.pixelsHigh) / 2)
        guard maxX >= 0 else { return (size, nil) }
        let ink = CGRect(
            x: CGFloat(minX) / 2, y: CGFloat(minY) / 2,
            width: CGFloat(maxX - minX + 1) / 2, height: CGFloat(maxY - minY + 1) / 2
        )
        return (size, ink)
    }

    /// Each icon's ink-centre offset from the centre of its box, measured
    /// from the parts at 2x on macOS 27.2. A glyph's ink is not centred in
    /// its box by design (the magnifier's handle hangs off the lens), so the
    /// check is against these, not against zero.
    private static let restingInkOffset: [AboutRowIcon: CGVector] = [
        .globe: CGVector(dx: 0, dy: 0),
        .code: CGVector(dx: 0, dy: -0.25),
        .issue: CGVector(dx: 0, dy: 0.25),
        .support: CGVector(dx: 0, dy: 0),
        .licence: CGVector(dx: 0, dy: 0),
        .welcome: CGVector(dx: -0.25, dy: 0),
        .log: CGVector(dx: 0.5, dy: -0.5),
    ]

    /// The parts sit where they were fitted in the box the row lays out for
    /// the icon, on every system: the row centres that box in the slot, so
    /// parts that moved inside it would sit off the row's line. The box is the leaf's own size,
    /// read from the render, so a leaf sized by the system's symbol would
    /// move the box on a system whose glyph box differs. On macOS 27, whose
    /// glyphs the parts are fitted to, the real symbol's ink sits within half
    /// a point of the parts as well.
    func testThePartsSitInTheLeafsBoxOnEverySystem() throws {
        let pad = AboutRowIconLeaf.margin + 1
        let onFittedSystem = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
        for icon in AboutRowIcon.allCases {
            let render = try inkBox(AboutRowIconLeaf(icon: icon, state: nil, now: { 0 }), pad: pad)
            let ink = try XCTUnwrap(render.ink, "\(icon.symbol) drew nothing")
            let box = CGRect(x: pad, y: pad, width: render.size.width - 2 * pad, height: render.size.height - 2 * pad)
            let offset = CGVector(dx: ink.midX - box.midX, dy: ink.midY - box.midY)
            print(String(
                format: "ICON-PLACE %@ box %.2fx%.2f ink x %.2f-%.2f y %.2f-%.2f offset %+.3f,%+.3f",
                icon.symbol, box.width, box.height, ink.minX - box.minX, ink.maxX - box.minX,
                ink.minY - box.minY, ink.maxY - box.minY, offset.dx, offset.dy
            ))
            XCTAssertEqual(box.size.width, icon.layoutSize.width, "\(icon.symbol) box is not the leaf's fixed size")
            XCTAssertEqual(box.size.height, icon.layoutSize.height, "\(icon.symbol) box is not the leaf's fixed size")
            let room = box.insetBy(dx: -AboutRowIconLeaf.margin, dy: -AboutRowIconLeaf.margin)
            XCTAssertTrue(room.contains(ink), "\(icon.symbol) parts leave the box and its margin")
            let expected = try XCTUnwrap(Self.restingInkOffset[icon], "\(icon.symbol) has no measured offset")
            XCTAssertLessThanOrEqual(abs(offset.dx - expected.dx), 0.25, "\(icon.symbol) parts moved across the row")
            XCTAssertLessThanOrEqual(abs(offset.dy - expected.dy), 0.25, "\(icon.symbol) parts moved off the row's line")

            guard onFittedSystem else { continue }
            let symbol = try inkBox(Image(systemName: icon.symbol), pad: pad)
            let glyph = try XCTUnwrap(symbol.ink)
            let glyphBox = CGRect(x: pad, y: pad, width: symbol.size.width - 2 * pad, height: symbol.size.height - 2 * pad)
            XCTAssertEqual(glyphBox.size, box.size, "\(icon.symbol) fixed box is not the macOS 27 symbol's box")
            XCTAssertLessThanOrEqual(abs(glyph.midX - glyphBox.midX - offset.dx), 0.5, "\(icon.symbol) parts are not where the glyph sits")
            XCTAssertLessThanOrEqual(abs(glyph.midY - glyphBox.midY - offset.dy), 0.5, "\(icon.symbol) parts are not where the glyph sits")
        }
    }

    /// The largest per-pixel alpha difference between two renders.
    private func largestDelta(_ a: [Double], _ b: [Double]) -> Double {
        zip(a, b).reduce(0) { max($0, abs($1.0 - $1.1)) }
    }

    /// The leaf draws the parts at rest on every system, exactly as the
    /// posed rest frame, and a play starts and ends on that same frame, so
    /// nothing swaps or jumps when a play begins or locks back in.
    func testTheLeafRestsOnItsPartsAndThePlayStartsAndEndsThere() throws {
        let tail = 0.01
        for icon in AboutRowIcon.allCases {
            let reference = try alpha(AboutRowIconLeaf.posed(icon, pose: .rest))
            let scheduler = AboutDueScheduler()
            let now: @MainActor @Sendable () -> Double = { MainActor.assumeIsolated { scheduler.time } }
            let store = AboutMotionStore(now: now, scheduler: scheduler)
            let state = try XCTUnwrap(store.iconState(0))
            func leaf() throws -> (values: [Double], width: Int, height: Int) {
                try alpha(AboutRowIconLeaf(icon: icon, state: state, now: now))
            }

            let rest = try leaf()
            XCTAssertEqual(rest.width, reference.width, icon.symbol)
            XCTAssertEqual(rest.height, reference.height, icon.symbol)
            let restDelta = largestDelta(rest.values, reference.values)
            let storeless = try alpha(AboutRowIconLeaf(icon: icon, state: nil, now: now))
            let storelessDelta = largestDelta(storeless.values, reference.values)

            store.enterIcon(0)
            scheduler.time += Timeline.dwell
            scheduler.fireAll()
            XCTAssertTrue(state.drawingParts, "\(icon.symbol) did not start its play")
            let first = try leaf()
            let firstDelta = largestDelta(first.values, rest.values)
            scheduler.time += Timeline.duration - tail
            XCTAssertTrue(state.drawingParts, "\(icon.symbol) ended its play early")
            let last = try leaf()
            let lastDelta = largestDelta(last.values, rest.values)
            scheduler.time += tail
            scheduler.fireAll()
            XCTAssertFalse(state.drawingParts, "\(icon.symbol) did not end its play")
            let after = try leaf()
            let afterDelta = largestDelta(after.values, rest.values)
            // The first moving frames: a part that has moved by millionths of
            // a point must draw as it does at rest, so a part that changes how
            // it is drawn once it leaves rest shows here.
            var leaving = 0.0
            for epsilon in [1e-9, 1e-6] {
                let moved = try alpha(AboutRowIconLeaf.posed(icon, pose: AboutIconPose(lead: epsilon, lag: epsilon)))
                leaving = max(leaving, largestDelta(moved.values, rest.values))
            }

            print(String(
                format: "ICON-REST %@ rest %.4f storeless %.4f first %.4f leaving %.4f last %.4f after %.4f",
                icon.symbol, restDelta, storelessDelta, firstDelta, leaving, lastDelta, afterDelta
            ))
            XCTAssertLessThanOrEqual(leaving, 2.0 / 255, "\(icon.symbol) changes how it draws as it leaves rest")
            XCTAssertEqual(restDelta, 0, "\(icon.symbol) rests on something other than its parts")
            XCTAssertEqual(storelessDelta, 0, "\(icon.symbol) without a store rests on something other than its parts")
            XCTAssertEqual(afterDelta, 0, "\(icon.symbol) does not return to its rest frame")
            // The play tests hold the pose within 0.001 of rest at its ends;
            // at that pose no part moves by a fiftieth of a 2x pixel.
            XCTAssertLessThanOrEqual(firstDelta, 2.0 / 255, "\(icon.symbol) jumps as its play starts")
            XCTAssertLessThanOrEqual(lastDelta, 2.0 / 255, "\(icon.symbol) jumps as its play ends")
        }
    }

    func testThePartsMoveDuringThePlay() throws {
        for icon in AboutRowIcon.allCases {
            let rest = try alpha(AboutRowIconLeaf.posed(icon, pose: .rest))
            let apart = try alpha(AboutRowIconLeaf.posed(icon, pose: .apart))
            XCTAssertLessThan(overlap(rest.values, apart.values), 0.9, "\(icon.symbol) parts barely move")
        }
    }

    /// At their furthest the parts stay inside the leaf's canvas: the
    /// symbol's bounds with the margin on every side.
    func testThePartsStayInsideTheIconsClipBox() throws {
        for icon in AboutRowIcon.allCases {
            let renderer = ImageRenderer(content: Image(systemName: icon.symbol).font(DotType.font(16, .medium)))
            renderer.scale = 1
            let size = try XCTUnwrap(renderer.nsImage).size
            let margin = AboutRowIconLeaf.margin
            let box = CGRect(x: -margin, y: -margin, width: size.width + 2 * margin, height: size.height + 2 * margin)
            var worst = CGFloat.infinity
            for step in 0...20 {
                let value = Double(step) / 20
                for ink in icon.inks(AboutIconPose(lead: value, lag: value)) {
                    let bounds: CGRect
                    switch ink {
                    case .stroke(let path, let width):
                        bounds = path.boundingRect.insetBy(dx: -width / 2, dy: -width / 2)
                    case .clipped(let path, let width, let rect):
                        bounds = path.boundingRect.insetBy(dx: -width / 2, dy: -width / 2).intersection(rect)
                    case .fill(let path):
                        bounds = path.boundingRect
                    case .clear:
                        continue
                    }
                    worst = min(worst, bounds.minX - box.minX, bounds.minY - box.minY,
                                box.maxX - bounds.maxX, box.maxY - bounds.maxY)
                }
            }
            print(String(format: "ICON-CLIP %@ least room %.2f pt", icon.symbol, worst))
            XCTAssertGreaterThanOrEqual(worst, 0, "\(icon.symbol) leaves its clip box")
        }
    }

    /// The play's lead pose at `elapsed` ms after the dwell.
    private func lead(_ elapsed: Double) -> CGFloat {
        CGFloat(AboutIconTimeline.displacement(elapsed: elapsed, start: 0, end: AboutIconTimeline.duration))
    }

    private func lag(_ elapsed: Double) -> CGFloat {
        CGFloat(AboutIconTimeline.displacement(
            elapsed: elapsed, start: AboutIconTimeline.stagger, end: AboutIconTimeline.duration
        ))
    }

    /// As the globe turns, no two of its near-vertical strokes merge into a
    /// mark wider than 1.4 strokes. Measured on the 2x render of the rim, the
    /// centre line and the meridians, row by row across the middle half of
    /// the globe (the parallels are horizontal and the poles are where every
    /// meridian meets the rim at rest too): a mark is a run of pixels above
    /// a quarter alpha, and its width is the run's summed alpha.
    func testTheTurningGlobeNeverThickensAStroke() throws {
        let g = AboutRowIcon.globeGeometry
        let limit = 1.4 * Double(g.grid) * 2
        var worst = 0.0
        var report: [String] = []
        for elapsed in stride(from: 0.0, through: AboutIconTimeline.duration, by: 20) {
            let inks = AboutRowIcon.globeMeridians(lead(elapsed))
            let view = Canvas { context, _ in
                context.translateBy(x: 4, y: 4)
                for ink in inks {
                    switch ink {
                    case .stroke(let path, let width):
                        context.stroke(path, with: .color(.black), style: StrokeStyle(lineWidth: width, lineCap: .round))
                    default:
                        XCTFail("unexpected part")
                    }
                }
            }
            .frame(width: 28, height: 28)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let centreRow = (g.centre.y + 4) * 2
            let band = g.radius * 0.5 * 2
            var widest = 0.0
            for y in Int((centreRow - band).rounded(.up))...Int((centreRow + band).rounded(.down)) {
                var run = 0.0
                for x in 0..<rep.pixelsWide {
                    let alpha = Double(rep.colorAt(x: x, y: y)?.alphaComponent ?? 0)
                    if alpha > 0.25 {
                        run += alpha
                    } else {
                        widest = max(widest, run)
                        run = 0
                    }
                }
                widest = max(widest, run)
            }
            worst = max(worst, widest)
            report.append(String(format: "%.0f ms %.2f px", elapsed, widest))
        }
        print(String(format: "GLOBE-TURN peak %.3f deg | ", AboutRowIcon.globeTurn)
            + "GLOBE-MERGED " + report.joined(separator: ", ") + String(format: " | limit %.2f px", limit))
        XCTAssertLessThanOrEqual(worst, limit, "two globe strokes merged into a wider mark")
    }

    /// The doc's text lines stay inside the page outline's inner edge at
    /// every frame of the play.
    func testTheDocLinesNeverCrossTheOutline() {
        var least = CGFloat.infinity
        var hidden: CGFloat = 0
        for elapsed in stride(from: 0.0, through: AboutIconTimeline.duration, by: 1) {
            let lines = AboutRowIcon.licenceLines(lead(elapsed), lag(elapsed))
            for (start, end) in lines.ends {
                let left = max(start - lines.width / 2, lines.interior.minX)
                let right = min(end + lines.width / 2, lines.interior.maxX)
                least = min(least, left - lines.interior.minX, lines.interior.maxX - right)
                hidden = max(hidden, lines.interior.minX - (start - lines.width / 2))
            }
        }
        print(String(format: "DOC-CLIP least gap to the inner edge %.3f pt, most hidden under the edge %.3f pt", least, hidden))
        XCTAssertGreaterThanOrEqual(least, 0)
    }

    // MARK: Timeline

    private typealias Timeline = AboutIconTimeline

    func testADwellStartsThePlayAndThePartsLockIntoTheGlyph() {
        var timeline = Timeline()
        timeline.enter(at: 1_000, allowed: true)
        XCTAssertEqual(timeline.phase, .pending(since: 1_000))
        XCTAssertEqual(timeline.nextChange(after: 1_000), 1_000 + Timeline.dwell)
        timeline.begin(at: 1_119, allowed: true)
        XCTAssertEqual(timeline.phase, .pending(since: 1_000), "the play started before the dwell")
        timeline.begin(at: 1_120, allowed: true)
        XCTAssertEqual(timeline.phase, .assembling(start: 1_120))
        XCTAssertEqual(timeline.pose(at: 1_120).lead, 0, accuracy: 1e-12)
        XCTAssertEqual(timeline.pose(at: 1_120 + Timeline.departure).lead, 1, accuracy: 1e-9)
        XCTAssertEqual(timeline.pose(at: 1_120 + Timeline.stagger + Timeline.departure).lag, 1, accuracy: 1e-9)
        XCTAssertEqual(timeline.pose(at: 1_120 + Timeline.duration), .rest)
        XCTAssertFalse(timeline.isDrawingParts(at: 1_120 + Timeline.duration))
        // The parts leave the glyph without a jump, reach the furthest point
        // with no speed and arrive with no speed, for the lead and the lag.
        let step = 0.01
        for part in [\AboutIconPose.lead, \AboutIconPose.lag] {
            XCTAssertLessThan(timeline.pose(at: 1_120 + step)[keyPath: part], 0.001, "the parts jumped out")
            let late = timeline.pose(at: 1_120 + Timeline.duration - step)[keyPath: part]
            XCTAssertLessThan(late / step, 1e-5, "the parts snapped into the glyph")
            var previous = 0.0
            var peaked = false
            for time in stride(from: 1_120.0, through: 1_120 + Timeline.duration, by: 0.5) {
                let value = timeline.pose(at: time)[keyPath: part]
                XCTAssertGreaterThanOrEqual(value, 0)
                XCTAssertLessThanOrEqual(value, 1 + 1e-12)
                if value < previous - 1e-12 { peaked = true }
                if peaked { XCTAssertLessThanOrEqual(value, previous + 1e-12, "the assembly went back out") }
                previous = value
            }
        }
    }

    func testLeavingDuringTheDwellCancelsIt() {
        var timeline = Timeline()
        timeline.enter(at: 0, allowed: true)
        timeline.leave(at: 80)
        XCTAssertEqual(timeline.phase, .idle)
        timeline.begin(at: 120, allowed: true)
        XCTAssertEqual(timeline.phase, .idle, "a cancelled dwell still started")
        // A dwell that never played does not need a rearm.
        timeline.enter(at: 100, allowed: true)
        XCTAssertEqual(timeline.phase, .pending(since: 100))
    }

    func testAScrollDropsTheDwell() {
        var timeline = Timeline()
        timeline.enter(at: 0, allowed: true)
        timeline.begin(at: 120, allowed: false)
        XCTAssertEqual(timeline.phase, .idle)
        XCTAssertFalse(timeline.isDrawingParts(at: 130))
    }

    func testLeavingMidPlaySettlesFromTheCurrentPose() {
        var timeline = Timeline()
        timeline.enter(at: 0, allowed: true)
        timeline.begin(at: 120, allowed: true)
        let before = timeline.pose(at: 200)
        timeline.leave(at: 200)
        XCTAssertEqual(timeline.pose(at: 200), before, "the parts jumped on the leave")
        XCTAssertEqual(timeline.pose(at: 200 + Timeline.settle), .rest)
        var previous = before
        for time in stride(from: 201.0, through: 200 + Timeline.settle, by: 1) {
            let value = timeline.pose(at: time)
            XCTAssertLessThanOrEqual(value.lead, previous.lead + 1e-12, "the settle went back out")
            XCTAssertLessThanOrEqual(value.lag, previous.lag + 1e-12, "the settle went back out")
            previous = value
        }
        XCTAssertFalse(timeline.isDrawingParts(at: 200 + Timeline.settle))
    }

    func testAPlayedIconRearmsOnlyAfterTheLeavePlusTheRearm() {
        var timeline = Timeline()
        timeline.enter(at: 0, allowed: true)
        timeline.begin(at: 120, allowed: true)
        // Staying on the row plays it once; nothing is queued.
        XCTAssertNil(timeline.nextChange(after: 500))
        timeline.leave(at: 600)
        timeline.enter(at: 700, allowed: true)
        XCTAssertEqual(timeline.phase, .idle, "the icon replayed before it rearmed")
        timeline.leave(at: 720)
        timeline.enter(at: 720 + Timeline.rearm - 1, allowed: true)
        XCTAssertEqual(timeline.phase, .idle)
        timeline.leave(at: 1_000)
        timeline.enter(at: 1_000 + Timeline.rearm, allowed: true)
        XCTAssertEqual(timeline.phase, .pending(since: 1_000 + Timeline.rearm))
    }

    func testReduceMotionPlaysNothing() {
        var timeline = Timeline()
        timeline.enter(at: 0, allowed: false)
        XCTAssertEqual(timeline.phase, .idle)
        XCTAssertNil(timeline.nextChange(after: 0))
    }

    func testTheStoreStartsAndEndsAPlayOnTheScheduler() throws {
        let scheduler = AboutDueScheduler()
        let store = AboutMotionStore(now: { MainActor.assumeIsolated { scheduler.time } }, scheduler: scheduler)
        let state = try XCTUnwrap(store.iconState(0))
        store.enterIcon(0)
        store.enterIcon(0)
        XCTAssertFalse(state.drawingParts)
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(state.drawingParts, "the dwell did not start the play")
        scheduler.time += Timeline.duration
        scheduler.fireAll()
        XCTAssertFalse(state.drawingParts, "the play did not end")
        store.setReduceMotion(true)
        store.leaveIcon(0)
        scheduler.time += 1_000
        store.enterIcon(0)
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertFalse(state.drawingParts, "Reduce Motion played the icon")
    }
}

/// Wakes fired by hand once the test's clock has reached them.
@MainActor
final class AboutDueScheduler: AboutWakeScheduling {
    private var entries: [(due: Double, fire: @MainActor () -> Void, token: AboutWakeToken)] = []
    var time = 10_000.0

    func wake(afterMilliseconds milliseconds: Double, _ fire: @escaping @MainActor () -> Void) -> AboutWakeToken {
        let token = AboutWakeToken()
        entries.append((time + milliseconds, fire, token))
        token.onCancel = { [weak self] in self?.entries.removeAll { $0.token === token } }
        return token
    }

    func cancel(_ token: AboutWakeToken) {
        token.onCancel?()
        token.onCancel = nil
    }

    func fireAll() {
        while let index = entries.indices.filter({ entries[$0].due <= time })
            .min(by: { entries[$0].due < entries[$1].due }) {
            let entry = entries.remove(at: index)
            entry.fire()
        }
    }
}
