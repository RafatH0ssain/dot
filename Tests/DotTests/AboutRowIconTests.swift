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
    /// `room` widens that for a moving frame whose parts travel past the box.
    private func alpha<Content: View>(_ content: Content, room: CGFloat = 0) throws -> (values: [Double], width: Int, height: Int) {
        let view = content
            .font(DotType.font(16, .medium))
            .foregroundStyle(Color.black)
            .frame(width: 20, alignment: .leading)
            .padding(.vertical, 4 + room)
            .padding(.leading, 4 + room)
            .padding(.trailing, 12 + room)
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
        let onFittedSystem = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
        for icon in AboutRowIcon.allCases {
            let pad = icon.canvasMargin + 1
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
            let room = box.insetBy(dx: -icon.canvasMargin, dy: -icon.canvasMargin)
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

    /// The icon's rest frame as the renderer draws it once warm. SwiftUI's
    /// renderer draws a path it has drawn a few times through a cache whose
    /// edge pixels can differ from its first draws by a 255th: in a fresh
    /// process the globe's rest frame changes on its fourth draw and the
    /// cup's on its third, and then stays as it is. The app draws its rest
    /// frames over and over, so frames are compared with the warm one,
    /// whatever ran before; the last three of eight draws must agree, or the
    /// renderer is still changing and an exact comparison would mean nothing.
    private func warmRestFrame(_ icon: AboutRowIcon) throws -> (values: [Double], width: Int, height: Int) {
        var draws: [(values: [Double], width: Int, height: Int)] = []
        for _ in 0..<8 {
            draws.append(try alpha(AboutRowIconLeaf.posed(icon, pose: .rest)))
        }
        for draw in draws[5...6] {
            XCTAssertEqual(largestDelta(draw.values, draws[7].values), 0, "\(icon.symbol) rest frame still changes after five draws")
        }
        return draws[7]
    }

    /// A store on a hand-fired scheduler, and the state of `icon`'s row.
    private func store(for icon: AboutRowIcon) throws -> (
        store: AboutMotionStore, state: AboutIconState, scheduler: AboutDueScheduler,
        now: @MainActor @Sendable () -> Double, row: Int
    ) {
        let scheduler = AboutDueScheduler()
        let now: @MainActor @Sendable () -> Double = { MainActor.assumeIsolated { scheduler.time } }
        let store = AboutMotionStore(now: now, scheduler: scheduler)
        let row = try XCTUnwrap(AboutRowIcon.allCases.firstIndex(of: icon))
        let state = try XCTUnwrap(store.iconState(row))
        XCTAssertEqual(state.timeline.icon, icon, "row \(row) holds another icon's state")
        return (store, state, scheduler, now, row)
    }

    /// A store on a hand-fired scheduler, attached and presented with no
    /// entrance running, so a story is the only thing that moves on the plate
    /// and its dismantle ends a presentation that was really on screen. The
    /// gate is the `AboutEntranceGate.lastStartedAt` the caller restores.
    private func presentedStore() -> (
        store: AboutMotionStore, scheduler: AboutDueScheduler,
        now: @MainActor @Sendable () -> Double, gate: Double?
    ) {
        let scheduler = AboutDueScheduler()
        let gate = AboutEntranceGate.lastStartedAt
        AboutEntranceGate.lastStartedAt = scheduler.time
        let now: @MainActor @Sendable () -> Double = { MainActor.assumeIsolated { scheduler.time } }
        let store = AboutMotionStore(now: now, scheduler: scheduler)
        store.attach()
        store.setPresented(true)
        return (store, scheduler, now, gate)
    }

    /// Runs the main loop until `condition` holds, or `seconds` pass.
    @discardableResult
    private func wait(until condition: () -> Bool, seconds: Double = 3) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    /// Waits for the main actor to take a turn after everything this test has
    /// queued on it: a task queued now runs after the deferred icon writes the
    /// store queued before it. Returns whether the turn was taken.
    private func waitForTheTurn() -> Bool {
        var ran = false
        Task { @MainActor in ran = true }
        return wait(until: { ran })
    }

    /// The leaf draws the parts at rest on every system, exactly as the
    /// posed rest frame, and a play starts and ends on that same frame, so
    /// nothing swaps or jumps when a play begins or locks back in.
    func testTheLeafRestsOnItsPartsAndThePlayStartsAndEndsThere() throws {
        let tail = 0.01
        for icon in AboutRowIcon.allCases {
            let reference = try warmRestFrame(icon)
            let (store, state, scheduler, now, row) = try store(for: icon)
            func leaf() throws -> (values: [Double], width: Int, height: Int) {
                try alpha(AboutRowIconLeaf(icon: icon, state: state, now: now))
            }

            let rest = try leaf()
            XCTAssertEqual(rest.width, reference.width, icon.symbol)
            XCTAssertEqual(rest.height, reference.height, icon.symbol)
            let restDelta = largestDelta(rest.values, reference.values)
            let storeless = try alpha(AboutRowIconLeaf(icon: icon, state: nil, now: now))
            let storelessDelta = largestDelta(storeless.values, reference.values)

            store.enterIcon(row)
            scheduler.time += Timeline.dwell
            scheduler.fireAll()
            XCTAssertTrue(state.drawingParts, "\(icon.symbol) did not start its play")
            let first = try leaf()
            let firstDelta = largestDelta(first.values, rest.values)
            scheduler.time += state.timeline.duration - tail
            XCTAssertTrue(state.drawingParts, "\(icon.symbol) ended its play early")
            let last = try leaf()
            let lastDelta = largestDelta(last.values, rest.values)
            scheduler.time += tail
            scheduler.fireAll()
            XCTAssertFalse(state.drawingParts, "\(icon.symbol) did not end its play")
            let after = try leaf()
            let afterDelta = largestDelta(after.values, rest.values)
            // The first moving frames: parts that have moved by millionths of
            // a point, in every channel at once, must draw as they do at
            // rest, so a part that changes how it is drawn once it leaves
            // rest (a layer, an erase, a clip) shows here. The globe samples
            // past a hundred-thousandth of a degree too, the turn its drawing
            // once switched at: the meridians meeting at its poles must draw
            // the rest frame there, not a frame composited another way.
            var epsilons = [1e-9, 1e-6]
            if icon == .globe { epsilons.append(1.1e-4) }
            var leaving = 0.0
            for epsilon in epsilons {
                let moved = try alpha(AboutRowIconLeaf.posed(icon, pose: AboutIconPose(SIMD8(repeating: epsilon))))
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
            // The timeline tests hold the pose within 0.001 of rest at its
            // ends; at that pose no part moves by a fiftieth of a 2x pixel.
            XCTAssertLessThanOrEqual(firstDelta, 2.0 / 255, "\(icon.symbol) jumps as its play starts")
            XCTAssertLessThanOrEqual(lastDelta, 2.0 / 255, "\(icon.symbol) jumps as its play ends")
        }
    }

    /// The globe's frame at rest is its frame just off rest.
    ///
    /// The globe once drew main's own strokes on every turn a stroke could not
    /// see and its moving frame just above that, and the two composited the
    /// meridians meeting at the poles differently: a frame that landed just
    /// above the switch drew the poles lighter than the rest frame did, and
    /// the story's last frames sit right there. The poses here are the turn
    /// either side of the switch and the story's own last frames at the
    /// plate's 120 Hz.
    func testTheGlobeLeavesRestWithoutAStep() throws {
        let icon = AboutRowIcon.globe
        let rest = try warmRestFrame(icon)
        // Each pose is drawn warm: the renderer's first draws of a content
        // can differ from its later ones by a few 255ths.
        func drawn(_ pose: AboutIconPose) throws -> [Double] {
            var values: [Double] = []
            for _ in 0..<8 { values = try alpha(AboutRowIconLeaf.posed(icon, pose: pose)).values }
            return values
        }
        func drawn(_ turn: Double) throws -> [Double] {
            try drawn(AboutIconPose(SIMD8(turn, 0, 0, 0, 0, 0, 0, 0)))
        }
        let invisible: Double = 1e-4
        let below = try drawn(0.9 * invisible)
        let above = try drawn(1.1 * invisible)
        let belowDelta = largestDelta(below, rest.values)
        let aboveDelta = largestDelta(above, rest.values)
        let switchDelta = largestDelta(below, above)

        let step = 1000.0 / 120
        var frames: [[Double]] = []
        var time = icon.storyDuration - 4 * step
        while time <= icon.storyDuration {
            frames.append(try drawn(icon.story(at: time).pose))
            time += step
        }
        var ordinary = 0.0
        for index in 1..<(frames.count - 1) {
            ordinary = max(ordinary, largestDelta(frames[index - 1], frames[index]))
        }
        let lockIn = largestDelta(frames[frames.count - 2], frames[frames.count - 1])
        print(String(
            format: "GLOBE-HANDOVER below %.4f above %.4f switch %.4f ordinary %.4f lock-in %.4f",
            belowDelta, aboveDelta, switchDelta, ordinary, lockIn
        ))
        XCTAssertLessThanOrEqual(belowDelta, 2.0 / 255, "the globe draws a frame just below the switch other than its rest frame")
        XCTAssertLessThanOrEqual(aboveDelta, 2.0 / 255, "the globe draws a frame just above the switch other than its rest frame")
        XCTAssertLessThanOrEqual(switchDelta, 2.0 / 255, "the globe steps across the turn a stroke cannot see")
        // The last frame before the lock-in costs no more than its neighbours
        // do, and never more than the bar the rest tests call a step.
        XCTAssertLessThanOrEqual(lockIn, max(ordinary, 2.0 / 255), "the globe steps as its story locks in")
    }

    /// Somewhere in its story every icon looks clearly unlike its glyph.
    func testThePartsMoveDuringThePlay() throws {
        for icon in AboutRowIcon.allCases {
            let room = icon.canvasMargin
            let rest = try alpha(AboutRowIconLeaf.posed(icon, pose: .rest), room: room)
            var least = 1.0
            var leastAt = 0.0
            for time in stride(from: 0.0, through: icon.storyDuration, by: 20) {
                let frame = try alpha(AboutRowIconLeaf.posed(icon, pose: icon.story(at: time).pose), room: room)
                let shared = overlap(rest.values, frame.values)
                if shared < least {
                    least = shared
                    leastAt = time
                }
            }
            print(String(format: "ICON-MOVE %@ least overlap with rest %.3f at %.0f ms", icon.symbol, least, leastAt))
            XCTAssertLessThan(least, 0.9, "\(icon.symbol) parts barely move")
        }
    }

    /// Every pose a hover can draw: the story every 2 ms, and the settle of a
    /// play cut short every 20 ms, every 5 ms of the settle.
    private func everyDrawnPose(_ icon: AboutRowIcon) -> [AboutIconPose] {
        var poses: [AboutIconPose] = []
        for time in stride(from: 0.0, through: icon.storyDuration, by: 2) {
            poses.append(icon.story(at: time).pose)
        }
        for cut in stride(from: 20.0, to: icon.storyDuration, by: 20) {
            var timeline = Timeline(icon: icon)
            timeline.enter(at: 0, allowed: true)
            timeline.begin(at: Timeline.dwell, allowed: true)
            timeline.leave(at: Timeline.dwell + cut)
            for step in stride(from: 0.0, through: Timeline.settleLimit, by: 5) {
                poses.append(timeline.pose(at: Timeline.dwell + cut + step))
            }
        }
        return poses
    }

    /// At their furthest, in the story and in any settle, the parts stay
    /// inside the leaf's canvas: the icon's box with its canvas margin on
    /// every side.
    func testThePartsStayInsideTheIconsClipBox() throws {
        for icon in AboutRowIcon.allCases {
            let margin = icon.canvasMargin
            let size = icon.layoutSize
            let box = CGRect(x: -margin, y: -margin, width: size.width + 2 * margin, height: size.height + 2 * margin)
            var worst = CGFloat.infinity
            for pose in everyDrawnPose(icon) {
                for ink in icon.inks(pose) {
                    var bounds: CGRect
                    switch ink {
                    case .stroke(let path, let width, _, let clip):
                        bounds = path.boundingRect.insetBy(dx: -width / 2, dy: -width / 2)
                        if let clip { bounds = bounds.intersection(clip.boundingRect) }
                    case .fill(let path):
                        bounds = path.boundingRect
                    case .erase:
                        continue
                    }
                    guard !bounds.isNull, !bounds.isEmpty else { continue }
                    worst = min(worst, bounds.minX - box.minX, bounds.minY - box.minY,
                                box.maxX - bounds.maxX, box.maxY - bounds.maxY)
                }
            }
            print(String(format: "ICON-CLIP %@ least room %.2f pt in a %.1f pt margin", icon.symbol, worst, margin))
            XCTAssertGreaterThanOrEqual(worst, 0, "\(icon.symbol) leaves its clip box")
        }
    }

    /// As the globe turns, no two of its near-vertical strokes merge into a
    /// mark wider than 1.4 strokes. Measured on the 2x render of the rim and
    /// the meridians as the leaf draws them, row by row across the middle
    /// half of the globe (the parallels are horizontal and the poles are where
    /// every meridian meets the rim at rest too): a mark is a run of pixels
    /// above a quarter alpha, and its width is the run's summed alpha.
    func testTheTurningGlobeNeverThickensAStroke() throws {
        let g = AboutRowIcon.globeGeometry
        let icon = AboutRowIcon.globe
        let limit = 1.4 * Double(g.grid) * 2
        var worst = 0.0
        var worstAt = 0.0
        var peak = 0.0
        var report: [String] = []
        for time in stride(from: 0.0, through: icon.storyDuration, by: 10) {
            let turn = icon.story(at: time).pose[0]
            peak = max(peak, turn)
            let drawn = icon.reduced(AboutIconPose(SIMD8(turn, 0, 0, 0, 0, 0, 0, 0)))[0]
            let view = Canvas { context, _ in
                context.translateBy(x: 4, y: 4)
                var sink = AboutIconCanvasSink(context: context)
                AboutRowIcon.globeFrame(turn: drawn, into: &sink)
            }
            .foregroundStyle(Color.black)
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
            if widest > worst {
                worst = widest
                worstAt = time
            }
            report.append(String(format: "%.0f:%.2f", time, widest))
        }
        print(String(format: "GLOBE-TURN peak %.3f deg | worst %.2f px at %.0f ms | ", peak, worst, worstAt)
            + "GLOBE-MERGED " + report.joined(separator: " ") + String(format: " | limit %.2f px", limit))
        XCTAssertLessThanOrEqual(worst, limit, "two globe strokes merged into a wider mark")
    }

    /// The jumping mark never touches the bubble's top or itself, in the
    /// story or in any settle: a quarter point between the stem's cap and the
    /// inside of the bubble's outline, and between the stem and the dot, so
    /// at 2x there is always half a pixel of paper between strokes.
    func testTheJumpingMarkNeverTouchesTheBubble() {
        let icon = AboutRowIcon.issue
        var ceiling = CGFloat.infinity
        var between = CGFloat.infinity
        for pose in everyDrawnPose(icon) {
            let inks = icon.inks(pose)
            guard inks.count == 3,
                  case .stroke(let bubble, let bubbleWidth, _, _) = inks[0],
                  case .stroke(let stem, let stemWidth, _, _) = inks[1],
                  case .fill(let dot) = inks[2] else {
                return XCTFail("the bubble is not a bubble, a stem and a dot")
            }
            ceiling = min(ceiling, (stem.boundingRect.minY - stemWidth / 2) - (bubble.boundingRect.minY + bubbleWidth / 2))
            between = min(between, dot.boundingRect.minY - (stem.boundingRect.maxY + stemWidth / 2))
        }
        print(String(format: "ISSUE-CLEAR least stem-to-ceiling %.3f pt, stem-to-dot %.3f pt", ceiling, between))
        XCTAssertGreaterThanOrEqual(ceiling, 0.25, "the stem touches the bubble's top")
        XCTAssertGreaterThanOrEqual(between, 0.25, "the dot touches the stem")
    }

    /// A wisp of steam that a settle carries past the end of its life is not
    /// drawn again as a new one: its age wraps to 0, and the furthest any
    /// settle carries it past 1 stays below the age a wisp appears at.
    func testASettledWispNeverComesBack() {
        let icon = AboutRowIcon.support
        var furthest = 0.0
        for cut in stride(from: 5.0, to: icon.storyDuration, by: 5) {
            var timeline = Timeline(icon: icon)
            timeline.enter(at: 0, allowed: true)
            timeline.begin(at: Timeline.dwell, allowed: true)
            timeline.leave(at: Timeline.dwell + cut)
            guard case .settling(let settle) = timeline.phase else { continue }
            for time in stride(from: settle.start, through: settle.end, by: 1) {
                let pose = settle.pose(at: time)
                for channel in [3, 4] where pose[channel] > 1 {
                    furthest = max(furthest, pose[channel] - 1)
                }
            }
        }
        print(String(format: "WISP-WRAP furthest a settle carries a wisp past its life %.4f (appears at %.2f)",
                     furthest, AboutRowIcon.wisps.appears))
        XCTAssertLessThan(furthest, AboutRowIcon.wisps.appears, "a settled wisp is drawn again as a new one")
    }

    /// A wisp takes ink only once it is long enough to read as a line, so its
    /// round end never shows alone as a speck: every wisp stroke drawn with
    /// any ink, at any age, is at least three quarters of a point tall. A
    /// wisp rises straight up at an even rate along its length, so its
    /// path's height is the length drawn.
    func testAWispIsNeverDrawnAsASpeck() {
        let icon = AboutRowIcon.support
        var shortest = Double.infinity
        var drawn = 0
        for age in stride(from: 0.0, through: 1.0, by: 0.0005) {
            for ink in icon.inks(AboutIconPose(SIMD8(0, 0, 0, age, 0, 0, 0, 0))) {
                guard case .stroke(let path, let width, let opacity, _) = ink,
                      width == AboutRowIcon.wisps.width, opacity > 0 else { continue }
                drawn += 1
                shortest = min(shortest, Double(path.boundingRect.height))
            }
        }
        print(String(format: "WISP-SPECK %d inked wisp frames, shortest %.3f pt", drawn, shortest))
        XCTAssertGreaterThan(drawn, 0, "no wisp was drawn")
        XCTAssertGreaterThanOrEqual(shortest, 0.75, "a wisp is drawn with ink while it is a speck")
    }

    /// The doc's text lines, written and overrun, stay inside the page
    /// outline's inner edge at every millisecond of the story.
    func testTheDocLinesNeverCrossTheOutline() {
        let icon = AboutRowIcon.licence
        var least = CGFloat.infinity
        for time in stride(from: 0.0, through: icon.storyDuration, by: 1) {
            let lines = AboutRowIcon.licenceLines(icon.story(at: time).pose)
            for ink in [lines.upper, lines.lower] {
                least = min(least, ink.0 - lines.interior.minX, lines.interior.maxX - ink.1)
            }
        }
        print(String(format: "DOC-CLIP least gap to the inner edge %.3f pt", least))
        XCTAssertGreaterThanOrEqual(least, 0)
    }

    // MARK: Stories

    /// The value of `channel` `time` ms into `icon`'s story.
    private func value(_ icon: AboutRowIcon, _ channel: Int, at time: Double) -> Double {
        icon.story(at: time).pose[channel]
    }

    /// The least or greatest value of `channel` over `range`, sampled every
    /// quarter millisecond.
    private func extreme(
        _ icon: AboutRowIcon, _ channel: Int, in range: ClosedRange<Double>, greatest: Bool
    ) -> Double {
        var best = greatest ? -Double.infinity : Double.infinity
        for time in stride(from: range.lowerBound, through: range.upperBound, by: 0.25) {
            let v = value(icon, channel, at: time)
            best = greatest ? max(best, v) : min(best, v)
        }
        return best
    }

    /// Each story's beats, at the times and to the values its beat sheet
    /// gives. A beat that is the end of an ease is exact; a spring's
    /// overshoot is checked against the spring's own overshoot.
    func testEveryStoryHitsItsBeats() {
        let exact = 1e-9
        // Globe: a wind-up the other way, a roll past half a turn, an unwind
        // onto the half turn.
        XCTAssertEqual(value(.globe, 0, at: 140), -8, accuracy: exact, "globe wind-up")
        XCTAssertEqual(value(.globe, 0, at: 800), 184, accuracy: exact, "globe roll")
        XCTAssertEqual(value(.globe, 0, at: 1_080), 180, accuracy: exact, "globe unwind")

        // Code: brackets part, the slash spins past half a turn and unwinds,
        // the brackets close one after the other and compress.
        let snap = AboutIconSpring(response: 230, damping: 0.56)
        XCTAssertEqual(value(.code, 0, at: 190), 2.2, accuracy: exact, "left bracket parted")
        XCTAssertEqual(value(.code, 1, at: 190), 2.2, accuracy: exact, "right bracket parted")
        XCTAssertEqual(value(.code, 2, at: 150), 0, accuracy: exact, "slash waits for the brackets")
        XCTAssertEqual(value(.code, 2, at: 680), 184, accuracy: exact, "slash spun past half a turn")
        XCTAssertEqual(value(.code, 2, at: 800), 180, accuracy: exact, "slash unwound")
        XCTAssertEqual(value(.code, 0, at: 690), 2.2, accuracy: exact, "left bracket holds until 690")
        XCTAssertEqual(value(.code, 1, at: 725), 2.2, accuracy: exact, "right bracket holds until 725")
        XCTAssertLessThan(value(.code, 0, at: 700), 2.2, "left bracket did not start closing at 690")
        XCTAssertEqual(value(.code, 1, at: 724), 2.2, accuracy: exact, "right bracket closed with the left")
        XCTAssertEqual(snap.overshoot * 2.2, 0.26, accuracy: 0.01, "the snap's compression is not about 0.26 pt")
        XCTAssertEqual(extreme(.code, 0, in: 690...1_080, greatest: false), -2.2 * snap.overshoot, accuracy: 0.002, "left compression")
        XCTAssertEqual(extreme(.code, 1, in: 725...1_080, greatest: false), -2.2 * snap.overshoot, accuracy: 0.002, "right compression")

        // Issue: the bubble crouches, springs up 16.5 percent taller (and as
        // much narrower) and wobbles back on S(300, 0.45); its tail wags 12
        // deg each way 50 ms behind it. The mark jumps 3 pt, lands with a 15
        // percent squash and hops 1 pt more; the dot leaves 40 ms after the
        // stem.
        let wobble = AboutIconSpring(response: 300, damping: 0.45)
        let stretch = AboutRowIcon.issueStretch
        XCTAssertEqual(value(.issue, 0, at: 80), -0.25 * stretch, accuracy: exact, "bubble crouched by 80")
        XCTAssertEqual(value(.issue, 0, at: 240), stretch, accuracy: exact, "bubble stretched by 240")
        XCTAssertEqual(value(.issue, 0, at: 340), stretch, accuracy: exact, "bubble held until it is let go at 340")
        XCTAssertEqual(stretch, 0.16, accuracy: 0.01, "the stretch is not about 16 percent")
        XCTAssertEqual(extreme(.issue, 0, in: 340...1_100, greatest: false), -stretch * wobble.overshoot, accuracy: 0.0005,
                       "first wobble: the bubble squashes past rest")
        XCTAssertEqual(extreme(.issue, 0, in: 600...1_100, greatest: true), stretch * wobble.overshoot * wobble.overshoot, accuracy: 0.0005,
                       "second wobble: it stretches once more")
        XCTAssertEqual(value(.issue, 1, at: 130), 0, accuracy: exact, "tail waits 50 ms behind the shell")
        XCTAssertEqual(value(.issue, 1, at: 290), 12, accuracy: exact, "tail wags 12 deg one way")
        XCTAssertEqual(value(.issue, 1, at: 530), -9, accuracy: exact, "tail wags back the other way")
        XCTAssertEqual(value(.issue, 1, at: 700), 3.75, accuracy: exact, "tail wags once more")
        XCTAssertEqual(value(.issue, 1, at: 820), 0, accuracy: exact, "tail home by 820")
        let hops = AboutRowIcon.issueHops
        XCTAssertEqual(value(.issue, 2, at: hops.stem.0.launch), 0, accuracy: exact, "stem takes off at 110")
        XCTAssertEqual(value(.issue, 2, at: 280), 3, accuracy: exact, "stem jumps 3 pt")
        XCTAssertEqual(value(.issue, 2, at: hops.stem.0.land), 0, accuracy: exact, "stem lands at 450")
        XCTAssertEqual(extreme(.issue, 3, in: 450...550, greatest: true), 0.15 * AboutRowIcon.issueStemLength, accuracy: 0.003,
                       "stem squashes 15 percent as it lands")
        XCTAssertEqual(value(.issue, 2, at: 648), 1, accuracy: exact, "stem hops 1 pt more")
        XCTAssertEqual(value(.issue, 4, at: hops.dot.0.launch), 0, accuracy: exact, "dot takes off 40 ms after the stem")
        XCTAssertEqual(hops.dot.0.launch - hops.stem.0.launch, 40, "the dot does not lag 40 ms")
        XCTAssertEqual(value(.issue, 4, at: 310), 3, accuracy: exact, "dot jumps 3 pt")
        XCTAssertEqual(value(.issue, 4, at: 678), 1, accuracy: exact, "dot hops 1 pt more")
        XCTAssertEqual(extreme(.issue, 5, in: 470...560, greatest: true), 0.15, accuracy: 0.002, "dot flattens 15 percent as it lands")
        XCTAssertLessThan(extreme(.issue, 5, in: 766...1_100, greatest: true), 0.15, "the second landing is not the smaller")

        // Support: the cup is lifted on an arc and tipped, two wisps of steam
        // rise 80 ms apart, the cup drops and lands at speed, and cup and
        // saucer dip and rock.
        let landing = AboutIconSpring(response: 220, damping: 0.62)
        XCTAssertEqual(value(.support, 0, at: 300), 2.2, accuracy: exact, "cup lifted 2.2 pt")
        XCTAssertEqual(value(.support, 1, at: 300), -0.8, accuracy: exact, "cup swung 0.8 pt aside")
        XCTAssertEqual(value(.support, 2, at: 300), 11, accuracy: exact, "cup tipped 11 deg")
        XCTAssertEqual(value(.support, 0, at: 620), 2.2, accuracy: exact, "cup held until 620")
        XCTAssertEqual(value(.support, 0, at: 825), 0, accuracy: exact, "cup landed at 825")
        XCTAssertLessThan(icon(.support, rate: 0, at: 824.9), -0.9 * 2.2 * 3 / 205, "the cup did not land at speed")
        let births = AboutRowIcon.wispBirths
        XCTAssertEqual(births.1 - births.0, 80, "the wisps are not 80 ms apart")
        XCTAssertEqual(value(.support, 3, at: births.0), 0, accuracy: exact, "first wisp born at 180")
        XCTAssertEqual(value(.support, 3, at: births.0 + AboutRowIcon.wispLife), 1, accuracy: exact, "first wisp gone by 620")
        XCTAssertEqual(value(.support, 4, at: births.1), 0, accuracy: exact, "second wisp born at 260")
        XCTAssertEqual(value(.support, 4, at: births.1 + AboutRowIcon.wispLife), 1, accuracy: exact, "second wisp gone by 700")
        XCTAssertEqual(AboutRowIcon.wisps.height, 5, "the wisps are not 5 pt tall")
        XCTAssertEqual(AboutRowIcon.wisps.rise, 2, "the wisps do not rise 2 pt")
        XCTAssertEqual(AboutRowIcon.wisps.width, 0.8 * 1.2160, accuracy: 1e-6, "the wisps are not 0.8 of the cup's stroke")
        XCTAssertEqual(AboutRowIcon.wispOpacity(1), 0, "a wisp at the end of its life is still drawn")
        XCTAssertEqual(AboutRowIcon.wispOpacity(0), 0, "a wisp is drawn before it appears")
        XCTAssertEqual(extreme(.support, 5, in: 825...1_120, greatest: true), 0.5, accuracy: 0.002, "landing dip")
        XCTAssertEqual(extreme(.support, 6, in: 825...1_120, greatest: false), -3, accuracy: 0.01, "landing rock")
        XCTAssertGreaterThan(landing.overshoot, 0, "the landing spring does not swing")

        // Licence: the lines fade to guides, are written over, each tip
        // running 0.3 pt long and drawing back over 60 ms; the crease flexes.
        let length = AboutRowIcon.licenceLineLength
        XCTAssertEqual(value(.licence, 0, at: 130), 0.75, accuracy: exact, "lines faded to 25 percent guides")
        XCTAssertEqual(value(.licence, 1, at: 130), 0, accuracy: exact, "upper line starts at 130")
        XCTAssertEqual(value(.licence, 1, at: 490), length + 0.3, accuracy: exact, "upper tip overruns 0.3 pt")
        XCTAssertEqual(value(.licence, 1, at: 550), length, accuracy: exact, "upper tip eased back by 550")
        XCTAssertEqual(value(.licence, 2, at: 525), 0, accuracy: exact, "lower line starts at 525")
        XCTAssertEqual(value(.licence, 2, at: 885), length + 0.3, accuracy: exact, "lower tip overruns 0.3 pt")
        XCTAssertEqual(value(.licence, 2, at: 945), length, accuracy: exact, "lower tip eased back by 945")
        XCTAssertEqual(value(.licence, 3, at: 895), 0, accuracy: exact, "crease waits for the lower line")
        XCTAssertEqual(value(.licence, 3, at: 960), 0.35, accuracy: exact, "crease flexed 0.35 pt")
        XCTAssertEqual(value(.licence, 0, at: 1_010), 0, accuracy: exact, "lines back to full ink")

        // What's new: each star tucks to 90 percent, opens to 112 (the tiny
        // one 120) turning 18 deg, alternating, and springs back past rest.
        let recoil = AboutIconSpring(response: 240, damping: 0.60)
        for (start, scale, turn, open) in [(0.0, 0, 1, 0.12), (250.0, 2, 3, 0.12), (520.0, 4, 5, 0.20)] {
            let sign = turn == 3 ? -1.0 : 1.0
            XCTAssertEqual(value(.welcome, scale, at: start), 0, accuracy: exact, "star \(scale / 2) starts at \(start)")
            XCTAssertEqual(value(.welcome, scale, at: start + 100), -0.10, accuracy: exact, "star \(scale / 2) tucked to 90 percent")
            XCTAssertEqual(value(.welcome, scale, at: start + 240), open, accuracy: exact, "star \(scale / 2) opened")
            XCTAssertEqual(value(.welcome, turn, at: start + 240), 18 * sign, accuracy: exact, "star \(scale / 2) turned")
            let back = extreme(.welcome, turn, in: (start + 240)...1_020, greatest: sign < 0)
            XCTAssertEqual(back, -18 * sign * recoil.overshoot, accuracy: 0.01, "star \(scale / 2) recoil")
        }
        XCTAssertEqual(18 * recoil.overshoot, 2, accuracy: 0.35, "the recoil is not about 2 deg")

        // Privacy: the lens arcs to the top line, reads it to the right,
        // turns down onto the lower line, reads it back, swings 0.35 pt past
        // its dock and settles there with the gap around it whole again.
        let r = AboutRowIcon.lensRoute
        let dock = AboutRowIcon.lensDock
        func lens(_ time: Double) -> CGPoint {
            let pose = AboutRowIcon.log.story(at: time).pose
            return CGPoint(x: Double(dock.x) + pose[0], y: Double(dock.y) + pose[1])
        }
        XCTAssertEqual(lens(240).x, r.left, accuracy: exact, "lens at the top line by 240")
        XCTAssertEqual(lens(240).y, r.top, accuracy: exact, "lens at the top line by 240")
        XCTAssertEqual(lens(455).x, r.right, accuracy: 0.1, "lens at the top line's right end by 455")
        XCTAssertEqual(lens(455).y, r.top, accuracy: 0.01, "lens still on the top line at 455")
        XCTAssertEqual(lens(540).y, r.bottom, accuracy: 0.05, "lens turned down onto the lower line by 540")
        XCTAssertEqual(lens(760).x, r.left, accuracy: exact, "lens read the lower line back by 760")
        XCTAssertEqual(lens(760).y, r.bottom, accuracy: exact, "lens read the lower line back by 760")
        let past = CGVector(dx: lens(980).x - dock.x, dy: lens(980).y - dock.y)
        XCTAssertEqual(hypot(past.dx, past.dy), 0.35, accuracy: exact, "lens swung 0.35 pt past its dock")
        let trail = max(extreme(.log, 2, in: 0...1_140, greatest: true), -extreme(.log, 2, in: 0...1_140, greatest: false))
        XCTAssertEqual(trail, 6, accuracy: 0.05, "handle trails by 6 deg")
        XCTAssertEqual(AboutRowIcon.lensMagnification, 1.15, "ink is not drawn 15 percent thicker in the lens")
        for time in stride(from: 240.0, through: 760, by: 1) {
            XCTAssertEqual(AboutRowIcon.lensKnockout(AboutRowIcon.log.story(at: time).pose), 0,
                           "the lens erased the page it reads at \(time) ms")
        }
        XCTAssertEqual(AboutRowIcon.lensKnockout(AboutRowIcon.log.story(at: 1_140).pose), 1, "the gap is not whole at rest")
    }

    /// The rate of `channel` `time` ms into `icon`'s story.
    private func icon(_ icon: AboutRowIcon, rate channel: Int, at time: Double) -> Double {
        icon.story(at: time).rate[channel]
    }

    /// Every story starts on the glyph, ends exactly on it (a half turn of
    /// the globe or the slash is the glyph), stays there, and fits the
    /// owner's second-long budget.
    func testEveryStoryStartsAndEndsOnTheGlyphWithinItsBudget() {
        for icon in AboutRowIcon.allCases {
            XCTAssertEqual(icon.story(at: 0).pose, .rest, "\(icon.symbol) does not start at rest")
            XCTAssertEqual(icon.story(at: 0).rate, .zero, "\(icon.symbol) starts moving")
            for time in [icon.storyDuration, icon.storyDuration + 0.5, icon.storyDuration + 500] {
                let pose = icon.story(at: time)
                XCTAssertEqual(icon.reduced(pose.pose), .rest, "\(icon.symbol) is not at rest at \(time) ms")
                XCTAssertEqual(pose.rate, .zero, "\(icon.symbol) still moves at \(time) ms")
            }
            XCTAssertGreaterThanOrEqual(icon.storyDuration, 1_000, "\(icon.symbol) story is shorter than a second")
            XCTAssertLessThanOrEqual(icon.storyDuration, 1_140, "\(icon.symbol) story runs past 1140 ms")
            var timeline = Timeline(icon: icon)
            timeline.enter(at: 0, allowed: true)
            timeline.begin(at: Timeline.dwell, allowed: true)
            XCTAssertEqual(timeline.nextChange(after: Timeline.dwell), Timeline.dwell + icon.storyDuration)
            XCTAssertFalse(timeline.isDrawingParts(at: Timeline.dwell + 1_140), "\(icon.symbol) plays past dwell + 1140 ms")
        }
        XCTAssertEqual(AboutRowIcon.longestStory, 1_140)
    }

    /// No part of any story moves at a constant speed: in no 50 ms window
    /// (three frames) does a moving channel's rate stay within 0.1 percent
    /// of its peak rate. The longest ease in the stories, 660 ms, changes
    /// its rate by 1.1 percent of its peak over the 50 ms around its
    /// fastest point, ten times that, so only a linear segment trips this.
    func testNoStoryMovesAtAConstantSpeed() {
        let window = 50.0
        let step = 1.0
        for icon in AboutRowIcon.allCases {
            var closest = Double.infinity
            var closestAt = (channel: 0, time: 0.0)
            for channel in 0..<icon.channelCount {
                let times = Array(stride(from: 0.5, to: icon.storyDuration, by: step))
                let rates = times.map { icon.story(at: $0).rate[channel] }
                let peak = rates.map(abs).max() ?? 0
                guard peak > 0 else { continue }
                let span = Int(window / step)
                for first in 0..<max(0, rates.count - span) {
                    let slice = rates[first...(first + span)]
                    guard slice.allSatisfy({ abs($0) > 0.01 * peak }) else { continue }
                    let spread = ((slice.max() ?? 0) - (slice.min() ?? 0)) / peak
                    if spread < closest {
                        closest = spread
                        closestAt = (channel, times[first])
                    }
                }
            }
            print(String(
                format: "ICON-LINEAR %@ steadiest 50 ms window changes rate by %.2f%% of peak (channel %d at %.0f ms)",
                icon.symbol, closest * 100, closestAt.channel, closestAt.time
            ))
            XCTAssertGreaterThan(closest, 0.001, "\(icon.symbol) channel \(closestAt.channel) moves at a constant speed from \(closestAt.time) ms")
        }
    }

    /// The rates a story reports are the derivatives of its poses, so a
    /// settle that starts from them starts at the speed that was drawn.
    /// Checked against a central difference, or a one-sided one where the
    /// rate has a corner (the cup's landing, the lens's turns). The error is
    /// measured against the fastest the channel is drawn moving, from the
    /// poses themselves, so a channel that reports no rate at all while it
    /// moves fails rather than going unchecked.
    func testTheStoryRatesAreTheDerivativesOfItsPoses() {
        let h = 1e-3
        for icon in AboutRowIcon.allCases {
            var peaks = SIMD8<Double>.zero
            for time in stride(from: 0.5, to: icon.storyDuration, by: 1) {
                let ahead = icon.story(at: time + h).pose
                let behind = icon.story(at: time - h).pose
                for channel in 0..<8 {
                    peaks[channel] = max(peaks[channel], abs(ahead[channel] - behind[channel]) / (2 * h))
                }
            }
            var worst = 0.0
            var worstAt = (channel: 0, time: 0.0)
            for channel in 0..<icon.channelCount {
                XCTAssertGreaterThan(peaks[channel], 0, "\(icon.symbol) channel \(channel) never moves")
            }
            for time in stride(from: 0.5, to: icon.storyDuration, by: 1) {
                let motion = icon.story(at: time)
                let ahead = icon.story(at: time + h).pose
                let behind = icon.story(at: time - h).pose
                for channel in 0..<icon.channelCount where peaks[channel] > 0 {
                    let central = (ahead[channel] - behind[channel]) / (2 * h)
                    let forward = (ahead[channel] - motion.pose[channel]) / h
                    let backward = (motion.pose[channel] - behind[channel]) / h
                    let error = [central, forward, backward].map { abs($0 - motion.rate[channel]) }.min() ?? 0
                    let relative = error / peaks[channel]
                    if relative > worst {
                        worst = relative
                        worstAt = (channel, time)
                    }
                }
            }
            print(String(format: "ICON-RATE %@ worst rate error %.2e of peak (channel %d at %.1f ms)",
                         icon.symbol, worst, worstAt.channel, worstAt.time))
            XCTAssertLessThan(worst, 1e-3, "\(icon.symbol) channel \(worstAt.channel) reports a wrong rate at \(worstAt.time) ms")
        }
    }

    // MARK: Timeline

    private typealias Timeline = AboutIconTimeline

    func testADwellStartsThePlayAndThePartsLockIntoTheGlyph() {
        for icon in AboutRowIcon.allCases {
            var timeline = Timeline(icon: icon)
            timeline.enter(at: 1_000, allowed: true)
            XCTAssertEqual(timeline.phase, .pending(since: 1_000))
            XCTAssertEqual(timeline.nextChange(after: 1_000), 1_000 + Timeline.dwell)
            timeline.begin(at: 1_119, allowed: true)
            XCTAssertEqual(timeline.phase, .pending(since: 1_000), "the play started before the dwell")
            timeline.begin(at: 1_120, allowed: true)
            XCTAssertEqual(timeline.phase, .playing(start: 1_120))
            XCTAssertEqual(timeline.pose(at: 1_120), .rest)
            XCTAssertTrue(timeline.isDrawingParts(at: 1_120 + timeline.duration - 0.01))
            XCTAssertEqual(timeline.pose(at: 1_120 + timeline.duration), .rest)
            XCTAssertFalse(timeline.isDrawingParts(at: 1_120 + timeline.duration))
            // The parts leave the glyph without a jump and arrive with no
            // speed, in every channel.
            let step = 0.01
            let early = icon.reduced(timeline.pose(at: 1_120 + step))
            let late = icon.reduced(timeline.pose(at: 1_120 + timeline.duration - step))
            for channel in 0..<8 {
                XCTAssertLessThan(abs(early[channel]), 0.001, "\(icon.symbol) channel \(channel) jumped out")
                XCTAssertLessThan(abs(late[channel]) / step, 1e-5, "\(icon.symbol) channel \(channel) snapped into the glyph")
            }
        }
    }

    func testLeavingDuringTheDwellCancelsIt() {
        var timeline = Timeline(icon: .code)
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
        var timeline = Timeline(icon: .code)
        timeline.enter(at: 0, allowed: true)
        timeline.begin(at: 120, allowed: false)
        XCTAssertEqual(timeline.phase, .idle)
        XCTAssertFalse(timeline.isDrawingParts(at: 130))
    }

    /// A play cut short at a quarter, half and three quarters of every story
    /// settles from the pose and the velocity it was drawn with: the pose
    /// does not jump, the sampled velocity does not jump, the settle never
    /// runs past 220 ms or the story's own end, its excursion past the cut
    /// stays inside the cubic's bound, and it ends exactly at rest.
    ///
    /// The velocity bound: for a path whose second derivative is at most
    /// `M` either side of the cut, the backward and forward differences over
    /// `h` differ by at most `M h` from each other (Taylor, `h/2` each side).
    /// `M` is taken as the larger second difference of the three steps on
    /// each side, doubled for the change in curvature over a step; a jump in
    /// velocity of `J` shows as `J` on top of that.
    func testACutShortPlaySettlesFromItsPoseAndVelocity() {
        let h = 0.25
        for icon in AboutRowIcon.allCases {
            for fraction in [0.25, 0.5, 0.75] {
                var timeline = Timeline(icon: icon)
                let start = Timeline.dwell
                timeline.enter(at: 0, allowed: true)
                timeline.begin(at: start, allowed: true)
                let cut = start + fraction * timeline.duration
                let name = "\(icon.symbol) cut at \(Int(fraction * 100))%"
                let before = [cut - 3 * h, cut - 2 * h, cut - h].map { timeline.pose(at: $0) }
                let atCut = timeline.pose(at: cut)
                let story = icon.story(at: cut - start)
                timeline.leave(at: cut)
                guard case .settling(let settle) = timeline.phase else {
                    XCTFail("\(name) did not settle")
                    continue
                }
                XCTAssertEqual(timeline.pose(at: cut), atCut, "\(name): the parts jumped on the leave")
                XCTAssertEqual(settle.rate(at: cut), story.rate, "\(name): the settle dropped the velocity")
                XCTAssertEqual(settle.duration, min(Timeline.settleLimit, timeline.duration - (cut - start)), accuracy: 1e-9)
                XCTAssertLessThanOrEqual(settle.end, cut + Timeline.settleLimit, "\(name) settles for longer than 220 ms")
                XCTAssertLessThanOrEqual(settle.end, start + timeline.duration, "\(name) settles past the story's end")
                let after = [cut + h, cut + 2 * h, cut + 3 * h].map { timeline.pose(at: $0) }
                var worstJump = 0.0
                for channel in 0..<icon.channelCount {
                    let p = before.map { $0[channel] } + [atCut[channel]] + after.map { $0[channel] }
                    let incoming = (p[3] - p[2]) / h
                    let outgoing = (p[4] - p[3]) / h
                    let curveIn = max(abs(p[3] - 2 * p[2] + p[1]), abs(p[2] - 2 * p[1] + p[0])) / (h * h)
                    let curveOut = max(abs(p[5] - 2 * p[4] + p[3]), abs(p[6] - 2 * p[5] + p[4])) / (h * h)
                    let bound = 2 * h * max(curveIn, curveOut) + 1e-9
                    worstJump = max(worstJump, abs(outgoing - incoming) / bound)
                    XCTAssertLessThanOrEqual(abs(outgoing - incoming), bound,
                                             "\(name): channel \(channel) changed speed at the cut")
                    // The settle is the Hermite from (origin, v) to the target:
                    // it never runs more than 4/27 of `duration |v|` past either.
                    let low = min(settle.origin[channel], settle.target[channel])
                        - 4.0 / 27 * settle.duration * abs(settle.velocity[channel]) - 1e-9
                    let high = max(settle.origin[channel], settle.target[channel])
                        + 4.0 / 27 * settle.duration * abs(settle.velocity[channel]) + 1e-9
                    for time in stride(from: cut, through: settle.end, by: 1) {
                        let v = settle.pose(at: time)[channel]
                        XCTAssertGreaterThanOrEqual(v, low, "\(name): channel \(channel) ran out of bounds at \(time)")
                        XCTAssertLessThanOrEqual(v, high, "\(name): channel \(channel) ran out of bounds at \(time)")
                    }
                    // It arrives with no speed: the backward difference into
                    // the end is the curvature there times h/2, bounded as
                    // above by the second difference of the last steps.
                    let q = [settle.end, settle.end - h, settle.end - 2 * h].map { settle.pose(at: $0)[channel] }
                    let landing = (q[0] - q[1]) / h
                    let curveEnd = abs(q[0] - 2 * q[1] + q[2]) / (h * h)
                    XCTAssertLessThanOrEqual(abs(landing), 2 * h * curveEnd + 1e-9, "\(name): channel \(channel) arrived moving")
                }
                XCTAssertEqual(settle.rate(at: settle.end), .zero, "\(name) arrived moving")
                print(String(format: "ICON-CUT %@ settle %.0f ms, worst speed change %.3f of its bound", name, settle.duration, worstJump))
                XCTAssertEqual(icon.reduced(settle.pose(at: settle.end)), .rest, "\(name) did not end exactly at rest")
                XCTAssertEqual(timeline.pose(at: settle.end), .rest, "\(name) did not end exactly at rest")
                XCTAssertFalse(timeline.isDrawingParts(at: settle.end), "\(name) kept drawing after its settle")
            }
        }
    }

    func testAPlayedIconRearmsOnlyAfterTheLeavePlusTheRearm() {
        var timeline = Timeline(icon: .code)
        timeline.enter(at: 0, allowed: true)
        timeline.begin(at: 120, allowed: true)
        let end = 120 + timeline.duration
        // Staying on the row plays it once; nothing is queued after it.
        XCTAssertEqual(timeline.nextChange(after: 500), end)
        XCTAssertNil(timeline.nextChange(after: end))
        timeline.leave(at: end + 100)
        timeline.enter(at: end + 200, allowed: true)
        XCTAssertEqual(timeline.phase, .idle, "the icon replayed before it rearmed")
        timeline.leave(at: end + 220)
        timeline.enter(at: end + 220 + Timeline.rearm - 1, allowed: true)
        XCTAssertEqual(timeline.phase, .idle)
        timeline.leave(at: end + 1_000)
        timeline.enter(at: end + 1_000 + Timeline.rearm, allowed: true)
        XCTAssertEqual(timeline.phase, .pending(since: end + 1_000 + Timeline.rearm))
    }

    func testReduceMotionPlaysNothing() {
        var timeline = Timeline(icon: .code)
        timeline.enter(at: 0, allowed: false)
        XCTAssertEqual(timeline.phase, .idle)
        XCTAssertNil(timeline.nextChange(after: 0))
    }

    func testTheStoreStartsAndEndsAPlayOnTheScheduler() throws {
        let (store, state, scheduler, _, row) = try store(for: .globe)
        store.enterIcon(row)
        store.enterIcon(row)
        XCTAssertFalse(state.drawingParts)
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(state.drawingParts, "the dwell did not start the play")
        scheduler.time += state.timeline.duration
        scheduler.fireAll()
        XCTAssertFalse(state.drawingParts, "the play did not end")
        store.setReduceMotion(true)
        store.leaveIcon(row)
        scheduler.time += 1_000
        store.enterIcon(row)
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertFalse(state.drawingParts, "Reduce Motion played the icon")
    }

    /// A story in flight, the plate's click view dismantled with the view
    /// graph, and a page bound to the same store again before the dismantle's
    /// write has had its turn: the new page draws the icons at rest on its
    /// first frame, and a hover it takes in that turn plays, not being put
    /// back to rest by the write the dismantle left behind.
    func testABindInTheSameTurnAsADismantleKeepsItsFirstFrameAndItsHover() throws {
        let icon = AboutRowIcon.globe
        let hovered = AboutRowIcon.code
        let reference = try warmRestFrame(icon)
        let (store, scheduler, now, gate) = presentedStore()
        defer {
            AboutEntranceGate.lastStartedAt = gate
            store.detach()
        }
        let row = try XCTUnwrap(AboutRowIcon.allCases.firstIndex(of: icon))
        let otherRow = try XCTUnwrap(AboutRowIcon.allCases.firstIndex(of: hovered))
        let state = try XCTUnwrap(store.iconState(row))
        let other = try XCTUnwrap(store.iconState(otherRow))

        store.enterIcon(row)
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(state.drawingParts, "the dwell did not start the story")
        scheduler.time += 200
        XCTAssertNotEqual(state.timeline.pose(at: scheduler.time), .rest, "the story is not moving")

        store.dismantlePresentation()
        XCTAssertTrue(state.drawingParts, "the dismantle wrote the icon's observed state")
        // The page binds the same store again before the deferred turn; the
        // bind writes no observed icon state, and the pointer enters another
        // row's icon in that turn.
        store.setPresented(true)
        XCTAssertTrue(state.drawingParts, "the bind wrote the icon's observed state")
        store.enterIcon(otherRow)

        let first = try alpha(AboutRowIconLeaf(icon: icon, state: state, now: now))
        let stale = largestDelta(first.values, reference.values)
        print(String(format: "ICON-REBIND bound before the turn: first frame %.4f off rest", stale))
        XCTAssertLessThanOrEqual(stale, 2.0 / 255, "the rebound page's first frame was the stale story pose")

        XCTAssertTrue(waitForTheTurn(), "the main actor did not take the turn the dismantle deferred to")
        XCTAssertTrue(other.timeline.hovering, "the dismantle's write dropped the hover entered in that turn")
        XCTAssertFalse(state.drawingParts, "the icon the story belonged to did not come to rest")
        XCTAssertEqual(state.timeline.pose(at: scheduler.time), .rest, "the icon the story belonged to did not come to rest")
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(other.drawingParts, "the hover entered in the rebound page's turn never played")
        scheduler.time += 200
        XCTAssertNotEqual(other.timeline.pose(at: scheduler.time), .rest, "the hovered icon did not move")
    }

    /// A page rebuilt in the make-before-dismantle order attaches the same
    /// store before the old bridge is dismantled, and attaches it again when
    /// the rebuilt bridge reports the window it already names. The rebuild's
    /// next frame is the icons at rest, and a hover it takes before the
    /// dismantle's write has had its turn plays: the rebuild keeps neither a
    /// stale frame of the story nor a hover written over.
    func testAMakeBeforeDismantleRebuildKeepsItsFrameAndItsHover() throws {
        let icon = AboutRowIcon.globe
        let hovered = AboutRowIcon.code
        let reference = try warmRestFrame(icon)
        let (store, scheduler, now, gate) = presentedStore()
        defer {
            AboutEntranceGate.lastStartedAt = gate
            store.detach()
        }
        let row = try XCTUnwrap(AboutRowIcon.allCases.firstIndex(of: icon))
        let otherRow = try XCTUnwrap(AboutRowIcon.allCases.firstIndex(of: hovered))
        let state = try XCTUnwrap(store.iconState(row))
        let other = try XCTUnwrap(store.iconState(otherRow))

        store.enterIcon(row)
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(state.drawingParts, "the dwell did not start the story")
        scheduler.time += 200

        // Make: the rebuilt page attaches to the same store while the old
        // bridge is still up. Dismantle: the old bridge goes after it.
        store.attach()
        store.detach()
        XCTAssertTrue(state.drawingParts, "the dismantle wrote the icon's observed state")

        let frame = try alpha(AboutRowIconLeaf(icon: icon, state: state, now: now))
        let stale = largestDelta(frame.values, reference.values)
        print(String(format: "ICON-REBIND made before the dismantle: next frame %.4f off rest", stale))
        XCTAssertLessThanOrEqual(stale, 2.0 / 255, "the rebuilt page drew the stale story pose")

        // The rebuild takes a hover before the turn, and then its bridge
        // reports the window it already names and attaches again.
        store.enterIcon(otherRow)
        XCTAssertTrue(waitForTheTurn(), "the main actor did not take the turn the dismantle deferred to")
        store.attach()
        XCTAssertTrue(other.timeline.hovering, "the dismantle's write dropped the hover entered in the rebuilt page's turn")
        XCTAssertFalse(state.drawingParts, "the icon the story belonged to did not come to rest")
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(other.drawingParts, "the hover entered in the rebuilt page's turn never played")
        scheduler.time += 200
        XCTAssertNotEqual(other.timeline.pose(at: scheduler.time), .rest, "the hovered icon did not move")
    }

    /// A dismantle puts every story's timeline back to rest in its own call,
    /// which no leaf observes, and leaves the drawing flags the leaves do
    /// observe for the next main-actor turn: the flag still reads as the story
    /// left it when the dismantle returns, and every icon has come to rest by
    /// the time the turn has been taken.
    func testADismantleLeavesTheIconsDrawingFlagsForTheNextTurn() throws {
        let icon = AboutRowIcon.globe
        let (store, scheduler, _, gate) = presentedStore()
        defer {
            AboutEntranceGate.lastStartedAt = gate
            store.detach()
        }
        let row = try XCTUnwrap(AboutRowIcon.allCases.firstIndex(of: icon))
        let state = try XCTUnwrap(store.iconState(row))

        store.enterIcon(row)
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(state.drawingParts, "the dwell did not start the story")
        scheduler.time += 200

        store.dismantlePresentation()
        XCTAssertTrue(state.drawingParts, "the dismantle wrote the icon's observed state")
        XCTAssertEqual(
            state.timeline.pose(at: scheduler.time), .rest,
            "the dismantle did not put the story's timeline back to rest")
        XCTAssertTrue(
            wait(until: { store.iconStates.allSatisfy { !$0.drawingParts } }),
            "the icon kept drawing parts after the dismantle's turn")
        for iconState in store.iconStates {
            XCTAssertEqual(
                iconState.timeline.pose(at: scheduler.time), .rest,
                "\(iconState.timeline.icon.symbol) did not stay at rest")
        }
    }

    /// A store detached and attached again before its dismantle's rest has
    /// landed draws its icons from rest, whose timelines the dismantle wrote,
    /// and leaves the drawing flags the leaves observe to the dismantle's
    /// turn: the attach writes no observed icon state, and every icon has come
    /// to rest by the time the turn has been taken.
    func testAnAttachBeforeTheTurnLeavesTheDrawingFlagsToTheTurn() throws {
        let icon = AboutRowIcon.globe
        let (store, scheduler, _, gate) = presentedStore()
        defer {
            AboutEntranceGate.lastStartedAt = gate
            store.detach()
        }
        let row = try XCTUnwrap(AboutRowIcon.allCases.firstIndex(of: icon))
        let state = try XCTUnwrap(store.iconState(row))

        store.enterIcon(row)
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(state.drawingParts, "the dwell did not start the story")
        scheduler.time += 200

        store.detach()
        XCTAssertTrue(state.drawingParts, "the dismantle wrote the icon's observed state")
        store.attach()
        XCTAssertTrue(state.drawingParts, "the attach wrote the icon's observed state")
        XCTAssertEqual(
            state.timeline.pose(at: scheduler.time), .rest,
            "the attach did not draw the story's icon from rest")
        XCTAssertTrue(
            wait(until: { store.iconStates.allSatisfy { !$0.drawingParts } }),
            "the icon kept drawing parts after the dismantle's turn")
    }

    /// A dismantle's rest is applied early when an icon hears from the pointer
    /// before its turn, and cleared from the store then. The dismantle's late
    /// turn writes nothing: a story started after that flush keeps its
    /// timeline and its drawing flag when the turn is taken.
    func testARestFlushedBeforeItsTurnLeavesAStoryStartedSincePlaying() throws {
        let icon = AboutRowIcon.globe
        let hovered = AboutRowIcon.code
        let (store, scheduler, _, gate) = presentedStore()
        defer {
            AboutEntranceGate.lastStartedAt = gate
            store.detach()
        }
        let row = try XCTUnwrap(AboutRowIcon.allCases.firstIndex(of: icon))
        let otherRow = try XCTUnwrap(AboutRowIcon.allCases.firstIndex(of: hovered))
        let state = try XCTUnwrap(store.iconState(row))
        let other = try XCTUnwrap(store.iconState(otherRow))

        store.enterIcon(row)
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(state.drawingParts, "the dwell did not start the story")
        scheduler.time += 200

        store.dismantlePresentation()
        XCTAssertTrue(state.drawingParts, "the dismantle wrote the icon's observed state")

        // The page binds the store again, which writes no observed icon state,
        // and the pointer enters another row's icon before the turn: hearing
        // the pointer applies the rest the dismantle left and clears it from
        // the store, and the hovered icon then plays its own story.
        store.setPresented(true)
        XCTAssertTrue(state.drawingParts, "the bind wrote the icon's observed state")
        store.enterIcon(otherRow)
        XCTAssertFalse(state.drawingParts, "the pointer did not apply the rest the dismantle left")
        scheduler.time += Timeline.dwell
        scheduler.fireAll()
        XCTAssertTrue(other.drawingParts, "the hovered icon did not start its story")
        scheduler.time += 200
        let pose = other.timeline.pose(at: scheduler.time)
        let timeline = other.timeline
        XCTAssertNotEqual(pose, .rest, "the hovered icon is not moving")

        XCTAssertTrue(waitForTheTurn(), "the main actor did not take the turn the dismantle deferred to")
        XCTAssertTrue(other.drawingParts, "the dismantle's late turn stopped the story started after its rest was applied")
        XCTAssertEqual(other.timeline, timeline, "the dismantle's late turn rewrote the story's timeline")
        XCTAssertEqual(other.timeline.pose(at: scheduler.time), pose, "the dismantle's late turn moved the story's icon")
        XCTAssertTrue(other.timeline.hovering, "the dismantle's late turn dropped the hover")
        XCTAssertFalse(state.drawingParts, "the story the dismantle stopped drew parts again")
    }

    /// With Reduce Motion on, a hover draws the static glyph for as long as
    /// a story would run, and turning it on mid-play puts every part back
    /// at rest at once.
    func testReduceMotionDrawsOnlyTheStaticGlyph() throws {
        for icon in AboutRowIcon.allCases {
            let rest = try warmRestFrame(icon)
            let (store, state, scheduler, now, row) = try store(for: icon)
            store.setReduceMotion(true)
            store.enterIcon(row)
            for _ in 0..<14 {
                scheduler.time += 100
                scheduler.fireAll()
                XCTAssertFalse(state.drawingParts, "\(icon.symbol) moved under Reduce Motion")
                XCTAssertEqual(state.timeline.pose(at: scheduler.time), .rest, "\(icon.symbol) left rest under Reduce Motion")
            }
            let still = try alpha(AboutRowIconLeaf(icon: icon, state: state, now: now))
            XCTAssertEqual(largestDelta(still.values, rest.values), 0, "\(icon.symbol) drew something other than its glyph")

            store.setReduceMotion(false)
            store.leaveIcon(row)
            scheduler.time += 1_000
            store.enterIcon(row)
            scheduler.time += Timeline.dwell
            scheduler.fireAll()
            XCTAssertTrue(state.drawingParts, "\(icon.symbol) did not play with Reduce Motion off")
            scheduler.time += state.timeline.duration / 2
            XCTAssertNotEqual(state.timeline.pose(at: scheduler.time), .rest, "\(icon.symbol) was not moving mid-play")
            store.setReduceMotion(true)
            XCTAssertFalse(state.drawingParts, "\(icon.symbol) kept moving once Reduce Motion was on")
            XCTAssertEqual(state.timeline.pose(at: scheduler.time), .rest, "\(icon.symbol) did not stop at rest")
            let stopped = try alpha(AboutRowIconLeaf(icon: icon, state: state, now: now))
            XCTAssertEqual(largestDelta(stopped.values, rest.values), 0, "\(icon.symbol) stopped off its glyph")
        }
    }

    // MARK: Cost

    /// A sink that keeps nothing: what a frame costs to build, without the
    /// drawing.
    private struct DiscardingSink: AboutIconInkSink {
        var paths = 0
        mutating func stroke(_ path: Path, width: CGFloat, opacity: Double, clip: Path?) { paths += clip == nil ? 1 : 2 }
        mutating func fill(_ path: Path) { paths += 1 }
        mutating func erase(_ path: Path, strength: Double) { paths += 1 }
    }

    /// Working out a frame's pose allocates nothing, for the story and for
    /// the timeline that reads it. Every frame of the story is worked out
    /// twice and the second pass is the one held to zero: the first can pay
    /// the Swift runtime's one-off cost of the generic types it meets first,
    /// which is reported, not a cost per frame.
    func testThePoseOfAFrameAllocatesNothing() throws {
        guard MainThreadAllocations.isAvailable else { return XCTFail("malloc_logger is not available") }
        for icon in AboutRowIcon.allCases {
            var timeline = Timeline(icon: icon)
            timeline.enter(at: 0, allowed: true)
            timeline.begin(at: Timeline.dwell, allowed: true)
            var sum = 0.0
            func everyFrame() {
                for time in stride(from: 0.0, through: icon.storyDuration, by: 1) {
                    sum += icon.story(at: time).pose[0]
                    sum += timeline.pose(at: Timeline.dwell + time).channels.sum()
                }
            }
            let first = MainThreadAllocations.count { everyFrame() }
            let steady = MainThreadAllocations.count { everyFrame() }
            print("ICON-ALLOC-POSE \(icon.symbol) first pass \(first.allocations) allocations \(first.frees) frees, "
                + "second pass \(steady.allocations) allocations \(steady.frees) frees (checksum \(sum))")
            XCTAssertEqual(steady.allocations, 0, "\(icon.symbol) allocates while working out a pose")
        }
    }

    /// A frame's paths are all the frame allocates, and none of it outlives
    /// the frame: every allocation is freed before it returns, and the same
    /// pose costs the same every time it is drawn.
    func testAFrameKeepsNothingOnceItIsDrawn() throws {
        guard MainThreadAllocations.isAvailable else { return XCTFail("malloc_logger is not available") }
        for icon in AboutRowIcon.allCases {
            var warm = DiscardingSink()
            icon.emit(icon.story(at: 500).pose, into: &warm)
            icon.emit(.rest, into: &warm)
            var most = 0
            var mostPaths = 0
            var restCount = 0
            var restPaths = 0
            for time in stride(from: 0.0, through: icon.storyDuration, by: 1_000.0 / 60) {
                let pose = time == 0 ? AboutIconPose.rest : icon.story(at: time).pose
                var sink = DiscardingSink()
                let first = MainThreadAllocations.count { icon.emit(pose, into: &sink) }
                var again = DiscardingSink()
                let second = MainThreadAllocations.count { icon.emit(pose, into: &again) }
                XCTAssertEqual(first.allocations, first.frees, "\(icon.symbol) kept an allocation past the frame at \(time) ms")
                XCTAssertEqual(first.allocations, second.allocations, "\(icon.symbol) frame at \(time) ms costs differently when drawn again")
                if time == 0 {
                    restCount = first.allocations
                    restPaths = sink.paths
                }
                if first.allocations > most {
                    most = first.allocations
                    mostPaths = sink.paths
                }
            }
            print("ICON-ALLOC-FRAME \(icon.symbol) rest \(restCount) allocations for \(restPaths) paths, most \(most) for \(mostPaths) paths")
        }
    }

    /// The leaf's body is what the shared tick rebuilds every frame of a
    /// story: the slot and its overlay for the moving frame, and the parts
    /// view of that frame's pose. Its cost per tick does not grow with the
    /// number of ticks the story has run: a hundred and twenty ticks of the
    /// story allocate exactly twelve times what ten ticks do, so nothing the
    /// leaf builds per tick is kept or accumulates as the story plays.
    func testTheLeafsBodyCostsTheSamePerTickHoweverLongTheStoryHasRun() throws {
        guard MainThreadAllocations.isAvailable else { return XCTFail("malloc_logger is not available") }
        for icon in AboutRowIcon.allCases {
            let (store, state, scheduler, now, row) = try store(for: icon)
            store.enterIcon(row)
            scheduler.time += Timeline.dwell
            scheduler.fireAll()
            XCTAssertTrue(state.drawingParts, "\(icon.symbol) did not start its story")
            let start = scheduler.time
            let leaf = AboutRowIconLeaf(icon: icon, state: state, store: store, now: now)
            func tick(_ index: Int) {
                scheduler.time = start + Double(index) * 1_000.0 / 120
                _ = leaf.body
            }
            // The first ticks pay the Swift runtime's one-off cost of the
            // generic view types and closures the body builds.
            for index in 0..<8 { tick(index) }
            let ten = MainThreadAllocations.count { for index in 0..<10 { tick(index) } }
            let long = MainThreadAllocations.count { for index in 0..<120 { tick(index) } }
            print("ICON-ALLOC-TICK \(icon.symbol) 10 ticks \(ten.allocations) allocations \(ten.frees) frees, "
                + "120 ticks \(long.allocations) allocations \(long.frees) frees")
            XCTAssertEqual(
                long.allocations * 10, ten.allocations * 120,
                "\(icon.symbol) body allocates \(long.allocations) over 120 ticks against \(ten.allocations) over 10")
            XCTAssertEqual(ten.allocations, ten.frees, "\(icon.symbol) body kept an allocation past its tick")
            XCTAssertEqual(long.allocations, long.frees, "\(icon.symbol) body kept an allocation past its ticks")
        }
    }

    /// A frame of the play, drawn into the leaf's canvas, costs at most
    /// 0.3 ms at the 95th percentile in an optimized build on this Mac: the
    /// pose, the paths and the drawing calls, timed inside the canvas's own
    /// closure as the leaf runs it, at 2x.
    func testAFrameOfThePlayFitsItsBudget() throws {
        let enforced = FrameTiming.isEnforced && Self.optimized
        final class Samples { var values: [Double] = [] }
        for icon in AboutRowIcon.allCases {
            var timeline = Timeline(icon: icon)
            timeline.enter(at: 0, allowed: true)
            timeline.begin(at: Timeline.dwell, allowed: true)
            let samples = Samples()
            let margin = icon.canvasMargin
            for round in 0..<4 {
                for time in stride(from: 0.0, through: icon.storyDuration, by: 1_000.0 / 60) {
                    let at = Timeline.dwell + time
                    let view = Canvas { context, _ in
                        let began = DispatchTime.now().uptimeNanoseconds
                        let pose = timeline.pose(at: at)
                        context.translateBy(x: margin, y: margin)
                        icon.draw(in: &context, pose: pose)
                        let took = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
                        if round > 0 { samples.values.append(took) }
                    }
                    .foregroundStyle(Color.black)
                    .frame(width: icon.layoutSize.width + 2 * margin, height: icon.layoutSize.height + 2 * margin)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 2
                    _ = renderer.cgImage
                }
            }
            let sorted = samples.values.sorted()
            let p50 = sorted[sorted.count / 2]
            let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
            print(String(
                format: "ICON-DRAW %@ frames %d p50 %.4f p95 %.4f max %.4f ms (optimized %@, enforced %@)",
                icon.symbol, sorted.count, p50, p95, sorted.last ?? 0,
                Self.optimized ? "yes" : "no", enforced ? "yes" : "no"
            ))
            if enforced {
                XCTAssertLessThanOrEqual(p95, 0.3, "\(icon.symbol) frame p95 is over 0.3 ms")
            }
        }
    }

    private static var optimized: Bool { !_isDebugAssertConfiguration() }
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
