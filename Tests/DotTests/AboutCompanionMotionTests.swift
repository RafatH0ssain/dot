import CoreGraphics
import XCTest
@testable import Dot

/// The corner disc that keeps the pointer company, and the click ripple's
/// bounds, sampled with injected time.
@MainActor
final class AboutCompanionMotionTests: XCTestCase {
    private let plate = AboutMotion.Plate.referenceSize
    private var home: CGPoint { AboutMotion.Plate.discCentre(plateSize: plate) }

    private func pose(_ timeline: AboutCompanionTimeline, at time: Double) -> AboutCompanionPose {
        let state = timeline.sprung(at: time)
        let input = AboutMotionInput(
            companion: AboutCompanionState(centre: state.position, velocity: state.velocity),
            companionSettled: timeline.isSettled(at: time)
        )
        return AboutMotion.companionPose(input: input, plateSize: plate)
    }

    /// A pointer that enters at the left, sweeps across the plate with a
    /// retarget every 120 Hz frame and leaves at 900 ms.
    private func sweep() -> (timeline: AboutCompanionTimeline, retargets: [Double], exit: Double) {
        let start = 1_000.0
        var timeline = AboutCompanionTimeline(home: home, toward: CGPoint(x: 60, y: 60), at: start)
        var retargets: [Double] = []
        var time = start
        while time < start + 900 {
            time += 1000.0 / 120
            let phase = (time - start) / 900
            timeline.follow(CGPoint(x: 60 + 380 * phase, y: 59 + 30 * sin(phase * 7)), at: time)
            retargets.append(time)
        }
        return (timeline, retargets, time)
    }

    func testTheDiscNeverJumpsAtARetarget() {
        let start = 1_000.0
        var timeline = AboutCompanionTimeline(home: home, toward: CGPoint(x: 60, y: 60), at: start)
        var time = start
        var worst = 0.0
        var worstSpeed = 0.0
        for frame in 1...240 {
            time = start + Double(frame) * 1000 / 120
            let before = timeline.sprung(at: time)
            let point = CGPoint(x: 60 + Double(frame % 97) * 3.7, y: 20 + Double(frame % 13) * 6)
            if frame == 180 {
                timeline.returnHome(at: time)
            } else if frame < 180 || frame > 200 {
                timeline.follow(point, at: time)
            }
            let after = timeline.sprung(at: time)
            worst = max(worst, hypot(after.position.x - before.position.x, after.position.y - before.position.y))
            if frame != 180 {
                worstSpeed = max(
                    worstSpeed,
                    hypot(after.velocity.dx - before.velocity.dx, after.velocity.dy - before.velocity.dy)
                )
            }
        }
        print(String(format: "COMPANION-RETARGET max jump %.6f pt, max velocity change %.6f pt/s", worst, worstSpeed))
        XCTAssertLessThanOrEqual(worst, 0.01, "a retarget moved the disc")
        XCTAssertLessThanOrEqual(worstSpeed, 1e-6, "a retarget dropped the disc's velocity")
    }

    func testThePresentedPoseIsContinuousFrameToFrame() {
        let run = sweep()
        var timeline = run.timeline
        timeline.returnHome(at: run.exit)
        // Between 120 Hz frames the centre may only move as far as its own
        // speed carries it: the residual against the trapezoid of the two
        // velocities is the discontinuity.
        var worstResidual = 0.0
        var worstStep = 0.0
        var worstDiameter = 0.0
        let step = 1000.0 / 120
        var time = run.exit
        var previous = timeline.sprung(at: time)
        var previousPose = pose(timeline, at: time)
        while time < timeline.settleDeadline() + 50 {
            time += step
            let current = timeline.sprung(at: time)
            let currentPose = pose(timeline, at: time)
            let dt = step / 1000
            let expectedX = (previous.velocity.dx + current.velocity.dx) / 2 * dt
            let expectedY = (previous.velocity.dy + current.velocity.dy) / 2 * dt
            let moved = CGVector(
                dx: current.position.x - previous.position.x,
                dy: current.position.y - previous.position.y
            )
            worstResidual = max(worstResidual, hypot(moved.dx - expectedX, moved.dy - expectedY))
            worstStep = max(worstStep, hypot(moved.dx, moved.dy))
            worstDiameter = max(worstDiameter, abs(Double(currentPose.diameter - previousPose.diameter)))
            previous = current
            previousPose = currentPose
        }
        print(String(
            format: "COMPANION-RETURN-FRAMES max step %.3f pt, trapezoid residual %.4f pt, diameter step %.3f pt",
            worstStep, worstResidual, worstDiameter
        ))
        XCTAssertLessThanOrEqual(worstResidual, 2, "the return is not continuous at 120 Hz")
        XCTAssertEqual(timeline.sprung(at: time).position, home)
    }

    func testTheReturnNeverPassesTheCorner() {
        // Leaves at several places and speeds, including a disc already
        // flying toward its corner faster than the return spring would.
        let cases: [(CGPoint, CGVector)] = [
            (CGPoint(x: 100, y: 20), .zero),
            (CGPoint(x: 300, y: 90), CGVector(dx: 2_400, dy: -600)),
            (CGPoint(x: 500, y: 100), CGVector(dx: 3_000, dy: -3_000)),
            (CGPoint(x: 520, y: 30), CGVector(dx: -1_500, dy: 800)),
            (CGPoint(x: 40, y: 100), CGVector(dx: -900, dy: 900)),
        ]
        for (start, velocity) in cases {
            var timeline = AboutCompanionTimeline(home: home, toward: start, at: 0)
            timeline.position = start
            timeline.velocity = velocity
            timeline.anchorTime = 0
            timeline.returnHome(at: 0)
            let signX = (start.x - home.x).sign
            let signY = (start.y - home.y).sign
            var time = 0.0
            while time <= timeline.settleDeadline() {
                let position = timeline.sprung(at: time).position
                let dx = position.x - home.x
                let dy = position.y - home.y
                XCTAssertFalse(abs(dx) > 1e-6 && dx.sign != signX, "the return passed the corner in x from \(start) at \(time)")
                XCTAssertFalse(abs(dy) > 1e-6 && dy.sign != signY, "the return passed the corner in y from \(start) at \(time)")
                time += 1
            }
            XCTAssertTrue(timeline.isParked(at: timeline.settleDeadline()))
        }
    }

    /// The deadline the pause loop sleeps to is never early and at most 50 ms
    /// after the disc is truly still: within 0.25 pt of its target and under
    /// 1 pt/s.
    func testTheDeadlineFollowsTheTrueSettle() {
        func trueSettle(_ timeline: AboutCompanionTimeline, from start: Double) -> Double {
            var last = start
            var time = start
            while time < timeline.settleDeadline() {
                let state = timeline.sprung(at: time)
                let offset = hypot(state.position.x - timeline.target.x, state.position.y - timeline.target.y)
                if offset > 0.25 || hypot(state.velocity.dx, state.velocity.dy) > 1 { last = time }
                time += 0.5
            }
            return last
        }
        var travel = AboutCompanionTimeline(home: home, toward: CGPoint(x: 80, y: 40), at: 0)
        let travelSlack = travel.settleDeadline() - trueSettle(travel, from: 0)
        travel.returnHome(at: 150)
        let returnSlack = travel.settleDeadline() - trueSettle(travel, from: 150)
        var follow = AboutCompanionTimeline(home: home, toward: CGPoint(x: 80, y: 40), at: 0)
        follow.follow(CGPoint(x: 80, y: 40), at: 400)
        follow.follow(CGPoint(x: 120, y: 60), at: 600)
        let followSlack = follow.settleDeadline() - trueSettle(follow, from: 600)
        print(String(
            format: "COMPANION-DEADLINE slack travel %.1f ms, return %.1f ms, follow %.1f ms",
            travelSlack, returnSlack, followSlack
        ))
        for slack in [travelSlack, returnSlack, followSlack] {
            XCTAssertGreaterThanOrEqual(slack, 0, "the deadline came before the disc was still")
        }
        XCTAssertLessThanOrEqual(travelSlack, 50, "the travel's pause is late")
        XCTAssertLessThanOrEqual(returnSlack, 50, "the return's pause is late")
    }

    func testTheDiscShrinksStretchesAndInvertsByDistance() {
        let parked = AboutMotion.companionPose(input: AboutMotionInput(), plateSize: plate)
        XCTAssertEqual(parked.diameter, AboutMotion.Plate.discDiameter)
        XCTAssertEqual(parked.inversion, 0)
        var previous = AboutMotion.Plate.discDiameter
        for distance in stride(from: 0.0, through: 120, by: 2) {
            for speed in [0.0, 600, 2_400, 9_000] {
                let input = AboutMotionInput(
                    companion: AboutCompanionState(
                        centre: CGPoint(x: home.x - distance, y: home.y),
                        velocity: CGVector(dx: -speed, dy: 0)
                    ),
                    companionSettled: false
                )
                let pose = AboutMotion.companionPose(input: input, plateSize: plate)
                XCTAssertEqual(pose.majorAxis * pose.minorAxis, pose.diameter * pose.diameter, accuracy: 1e-6, "the stretch changed the area")
                XCTAssertLessThanOrEqual(pose.stretch, 1.22 + 1e-9)
                // The stretch grows over 30 to 650 pt/s of smoothed speed and
                // with the same departure ramp as the pour, so the disc in its
                // corner never stretches.
                let expected = 1 + 0.22
                    * AboutEasing.smoothstep(30, 650, speed)
                    * AboutEasing.smoothstep(0, 80, distance)
                XCTAssertEqual(Double(pose.stretch), expected, accuracy: 1e-9, "stretch at \(distance) pt, \(speed) pt/s")
                if distance == 0 { XCTAssertEqual(pose.stretch, 1, "the parked disc stretched") }
                if distance >= 24 { XCTAssertEqual(pose.inversion, 1, accuracy: 1e-12) }
                if distance >= 80 { XCTAssertEqual(pose.diameter, 32, accuracy: 1e-9) }
                if speed == 0 {
                    XCTAssertLessThanOrEqual(pose.diameter, previous + 1e-9, "the disc grew as it left")
                    previous = pose.diameter
                }
            }
        }
    }

    func testReduceMotionAndIncreaseContrastKeepTheDiscParked() {
        for (reduce, contrast) in [(true, false), (false, true)] {
            let store = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
            store.setReduceMotion(reduce)
            store.setIncreaseContrast(contrast)
            store.movePointer(CGPoint(x: 100, y: 40), at: 10)
            XCTAssertNil(store.companion, "the disc left with reduce \(reduce) contrast \(contrast)")
            let pose = AboutMotion.companionPose(input: store.input(at: 200), plateSize: plate)
            XCTAssertEqual(pose.diameter, AboutMotion.Plate.discDiameter)
            XCTAssertEqual(pose.centre, home)
        }
        // Turning contrast up while the disc is out sends it straight home.
        let store = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
        store.movePointer(CGPoint(x: 100, y: 40), at: 10)
        XCTAssertNotNil(store.companion)
        store.setIncreaseContrast(true)
        let pose = AboutMotion.companionPose(input: store.input(at: 2_000), plateSize: plate)
        XCTAssertEqual(pose.centre, home)
        XCTAssertEqual(pose.diameter, AboutMotion.Plate.discDiameter)
    }

    /// A resize while the disc is on its way home moves its corner: the
    /// return bends toward the new corner from its presented state, with no
    /// jump at the resize or when the disc parks, and rests on the new corner.
    func testAResizeMidReturnRetargetsTheReturnWithoutAJump() {
        let scheduler = AboutDueScheduler()
        let store = AboutMotionStore(now: { MainActor.assumeIsolated { scheduler.time } }, scheduler: scheduler)
        store.plateSize = plate
        let frame = 1000.0 / 120
        /// The presented centre and velocity in points per millisecond. A
        /// parked disc is still, at the corner of the current plate.
        func state(at time: Double) -> (centre: CGPoint, velocity: CGVector) {
            let input = store.input(at: time)
            let centre = AboutMotion.companionPose(input: input, plateSize: store.plateSize).centre
            let velocity = input.companion?.velocity ?? .zero
            return (centre, CGVector(dx: velocity.dx / 1000, dy: velocity.dy / 1000))
        }
        func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

        let begin = scheduler.time
        store.movePointer(CGPoint(x: 80, y: 60), at: begin)
        scheduler.time += 800
        scheduler.fireAll()
        store.exitPointer(at: scheduler.time)
        // Between two frames a continuous spring moves by the trapezoid of
        // its two velocities, to within a tenth of a point at 120 Hz; a jump,
        // at the resize or when the disc parks, leaves its whole size here.
        let wider = CGSize(width: plate.width + 140, height: plate.height + 30)
        let resizeAt = scheduler.time + 120
        var resized = false
        var largestJump: CGFloat = 0
        var last = state(at: scheduler.time)
        while scheduler.time < begin + 3_000 {
            scheduler.time += frame
            if !resized, scheduler.time >= resizeAt {
                XCTAssertNotNil(store.companion, "the disc parked before the resize")
                store.plateSize = wider
                resized = true
            }
            scheduler.fireAll()
            let next = state(at: scheduler.time)
            let predicted = CGPoint(
                x: last.centre.x + (last.velocity.dx + next.velocity.dx) / 2 * frame,
                y: last.centre.y + (last.velocity.dy + next.velocity.dy) / 2 * frame
            )
            largestJump = max(largestJump, distance(predicted, next.centre))
            last = next
        }
        XCTAssertLessThanOrEqual(largestJump, 1, "the disc jumped between frames")
        XCTAssertNil(store.companion, "the disc did not park")
        let home = AboutMotion.Plate.discCentre(plateSize: wider)
        XCTAssertLessThanOrEqual(distance(last.centre, home), 0.001, "the disc did not rest on the new corner")
        print(String(format: "COMPANION-RESIZE largest jump %.4f pt", largestJump))
    }

    /// Leaving the corner, the disc never passes through a grey: its mean
    /// luminance stays within 3 percent of the darker of the porcelain face
    /// and the inverted plate at every distance of the crossfade.
    func testTheDiscNeverGreysAsItLeavesTheCorner() throws {
        FontFixture.register()
        let measured = try UIPreview.measureCompanionLuminance(distances: [0, 6, 12, 18, 24])
        let floor = min(measured.porcelain, measured.invertedPlate) - 0.03
        print(String(format: "COMPANION-LUMA porcelain %.4f inverted plate %.4f floor %.4f",
                     measured.porcelain, measured.invertedPlate, floor))
        for row in measured.rows {
            print(String(format: "COMPANION-LUMA %2.0f pt mean %.4f lowest %.4f", row.distance, row.mean, row.lowest))
            XCTAssertGreaterThanOrEqual(row.mean, floor, "the disc greyed at \(row.distance) pt")
        }
    }

    // MARK: Ripple

    func testTheRippleStaysInsideItsBoundsAndEnds() {
        let size = plate
        let origins = [CGPoint(x: 120, y: 40), CGPoint(x: 140, y: 60), CGPoint(x: 160, y: 50),
                       CGPoint(x: 300, y: 70), CGPoint(x: 310, y: 30)]
        var maxEnergy = 0.0
        var minRadius = Double.infinity
        var maxOffset = 0.0
        var maxDrawn = 0.0
        for elapsed in stride(from: 0.0, through: 1380, by: 20) {
            let ripples = origins.enumerated().map { index, origin in
                AboutRipple(origin: origin, elapsed: elapsed + Double(index) * 15)
            }
            let input = AboutMotionInput(ripples: ripples)
            let motion = AboutMotion.Matrix.motion(input: input, plateSize: size, knockoutFrames: [:])
            for dot in motion.dots {
                maxEnergy = max(maxEnergy, dot.energy)
                minRadius = min(minRadius, Double(dot.radiusDelta))
                maxOffset = max(maxOffset, hypot(dot.offsetX, dot.offsetY))
                maxDrawn = max(maxDrawn, dot.radius)
            }
        }
        print(String(format: "RIPPLE-BOUNDS energy %.4f radius delta %.4f offset %.4f drawn radius %.4f",
                     maxEnergy, minRadius, maxOffset, maxDrawn))
        XCTAssertLessThanOrEqual(maxEnergy, 1)
        XCTAssertGreaterThanOrEqual(minRadius, -AboutMotion.Matrix.rippleShrinkLimit - 1e-9)
        XCTAssertLessThanOrEqual(maxOffset, AboutMotion.Matrix.rippleDisplacementLimit + 1e-9)
        XCTAssertLessThanOrEqual(maxDrawn, AboutMotion.Matrix.rippleRadiusLimit + 1e-9, "a dot outgrew the radius cap")
        // The ring ends with its fade: its strength is zero from 1400 ms.
        XCTAssertEqual(AboutMotion.Matrix.rippleDuration, 1400)
        XCTAssertEqual(AboutMotion.Matrix.rippleStrength(elapsed: 1400), 0)
        XCTAssertGreaterThan(AboutMotion.Matrix.rippleStrength(elapsed: 1380), 0)
        // The fade is smooth: the last 20 ms change the strength by little.
        XCTAssertLessThan(AboutMotion.Matrix.rippleStrength(elapsed: 1380), 0.01)
        let spent = AboutMotionInput(ripples: [AboutRipple(origin: origins[0], elapsed: AboutMotion.Matrix.rippleDuration)])
        XCTAssertTrue(AboutMotion.Matrix.motion(input: spent, plateSize: size, knockoutFrames: [:]).dots.isEmpty,
                      "a ripple past its lifetime still lit the lattice")
    }

    func testTheRippleTravelsAtItsSpeedAndCrestsBehindItsFront() {
        let elapsed = 300.0
        let front = AboutMotion.Matrix.rippleSpeed * elapsed
        let ahead = AboutMotion.Matrix.rippleWave(distance: front + 30, elapsed: elapsed)
        let atFront = AboutMotion.Matrix.rippleWave(distance: front, elapsed: elapsed)
        XCTAssertGreaterThan(atFront.height, 20 * abs(ahead.height), "the leading edge is not sharp")
        let wavelet = AboutMotion.Matrix.rippleWave(distance: front - AboutMotion.Matrix.rippleWavelength, elapsed: elapsed)
        XCTAssertGreaterThan(wavelet.height, 0, "no wavelet trails the front a wavelength behind")
        XCTAssertLessThan(wavelet.height, atFront.height)
    }
    /// The opacity of the brightest dot on the lattice row through the click,
    /// at each lattice column to the right of it.
    private func radialOpacities(click: CGPoint, elapsed: Double) -> [(x: Double, opacity: Double)] {
        let input = AboutMotionInput(ripples: [AboutRipple(origin: click, elapsed: elapsed)])
        var byColumn: [Double: Double] = [:]
        AboutMotion.Matrix.forEachDot(input: input, plateSize: plate, knockoutFrames: [:]) { dot in
            guard abs(dot.y - Double(click.y)) <= 4, dot.x > Double(click.x) else { return }
            byColumn[dot.x] = max(byColumn[dot.x] ?? 0, dot.opacity)
        }
        // Every lattice column right of the click, unlit ones at zero, so a
        // gap between crests counts as the trough it is.
        let columns = AboutMotion.Matrix.lattice(plateSize: plate)
            .filter { abs(Double($0.y) - Double(click.y)) <= 4 && Double($0.x) > Double(click.x) }
            .map { Double($0.x) }
        return columns.sorted().map { ($0, byColumn[$0] ?? 0) }
    }

    /// The ring reads as water: from a click in the middle it is a circle
    /// whose top and bottom arcs are both on the plate at 180 ms, at 300 ms
    /// at least two crests stand apart along a radius, the leading crest is
    /// at least 0.6 opaque at 300 ms and 0.3 at 700 ms, and it is gone by
    /// 1400 ms.
    func testTheRingIsATrainOfCrestsThatStaysVisible() {
        let middle = CGPoint(x: 280, y: 60)
        var top = 0.0
        var bottom = 0.0
        let circle = AboutMotionInput(ripples: [AboutRipple(origin: middle, elapsed: 180)])
        AboutMotion.Matrix.forEachDot(input: circle, plateSize: plate, knockoutFrames: [:]) { dot in
            guard abs(dot.x - 280) <= 8 else { return }
            if dot.y < 60 - 30 { top = max(top, dot.opacity) }
            if dot.y > 60 + 30 { bottom = max(bottom, dot.opacity) }
        }
        print(String(format: "RING-CIRCLE-180 top %.3f bottom %.3f", top, bottom))
        XCTAssertGreaterThanOrEqual(top, 0.3, "no top arc at 180 ms")
        XCTAssertGreaterThanOrEqual(bottom, 0.3, "no bottom arc at 180 ms")

        let early = radialOpacities(click: middle, elapsed: 300)
        // A crest is a column brighter than both neighbours and at least 0.15.
        var crests: [(x: Double, opacity: Double)] = []
        for index in early.indices.dropFirst().dropLast()
        where early[index].opacity >= 0.15
            && early[index].opacity > early[index - 1].opacity
            && early[index].opacity >= early[index + 1].opacity {
            crests.append(early[index])
        }
        print("RING-CRESTS-300 " + crests.map { String(format: "x %.0f op %.3f", $0.x, $0.opacity) }.joined(separator: ", "))
        XCTAssertGreaterThanOrEqual(crests.count, 2, "fewer than two crests at 300 ms")
        let click = CGPoint(x: 40, y: 60)
        var peaks: [Double: Double] = [:]
        for elapsed in [300.0, 700, 1400] {
            peaks[elapsed] = radialOpacities(click: click, elapsed: elapsed).map(\.opacity).max() ?? 0
        }
        print(String(format: "RING-PEAK 300 %.3f 700 %.3f 1400 %.3f", peaks[300]!, peaks[700]!, peaks[1400]!))
        XCTAssertGreaterThanOrEqual(peaks[300]!, 0.6)
        XCTAssertGreaterThanOrEqual(peaks[700]!, 0.3)
        XCTAssertEqual(peaks[1400]!, 0, "the ring outlived 1400 ms")
    }

    /// The ring rises over 16 ms, so it never pops on.
    func testTheRingRisesInsteadOfPopping() {
        XCTAssertEqual(AboutMotion.Matrix.rippleStrength(elapsed: 0), 0)
        XCTAssertLessThan(AboutMotion.Matrix.rippleStrength(elapsed: 4), 0.3)
        XCTAssertGreaterThan(AboutMotion.Matrix.rippleStrength(elapsed: 16), 0.95)
    }

    /// A store fed a straight sweep leaves footprints 18 pt apart, at most 30
    /// a second and 8 at once, none below 70 pt/s, and every one is gone by
    /// 400 ms.
    func testTheWakeIsEvenCappedAndBrief() {
        let store = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
        // 120 Hz moves at 600 pt/s: 5 pt per event.
        var time = 1_000.0
        for step in 0...60 {
            store.movePointer(CGPoint(x: 20 + Double(step) * 5, y: 50), at: time)
            time += 1000.0 / 120
        }
        let wake = store.wake
        XCTAssertLessThanOrEqual(wake.count, AboutMotion.Matrix.maxWakeSamples)
        XCTAssertGreaterThan(wake.count, 2, "a fast sweep left no wake")
        for pair in zip(wake, wake.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.1.bornAt - pair.0.bornAt, 1000.0 / 30 - 1e-6, "footprints came faster than 30 a second")
            XCTAssertGreaterThanOrEqual(Double(pair.1.centre.x - pair.0.centre.x), 18 - 1e-6, "footprints closer than 18 pt")
        }
        let late = store.input(at: time + AboutMotion.Matrix.wakeLifetime)
        XCTAssertTrue(late.wake.isEmpty, "a wake ring outlived 400 ms")

        let slow = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
        time = 1_000
        for step in 0...120 {
            // 60 pt/s: under the threshold.
            slow.movePointer(CGPoint(x: 20 + Double(step) * 0.5, y: 50), at: time)
            time += 1000.0 / 120
        }
        XCTAssertTrue(slow.wake.isEmpty, "a slow pointer left a wake")
    }

    /// The wake behind a straight 120 Hz sweep along y = 60, read on the
    /// lattice column `delay` ms behind the pointer: its peak opacity and the
    /// height over which it lights dots.
    private func wakeBehind(speed: Double, delay: Double) -> (opacity: Double, width: Double) {
        let store = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
        var time = 1_000.0
        var x = 20.0
        while x < 440 {
            store.movePointer(CGPoint(x: x, y: 60), at: time)
            time += 1000.0 / 120
            x += speed / 120
        }
        let last = time - 1000.0 / 120
        let pointerX = x - speed / 120
        let behind = pointerX - speed * delay / 1000
        var input = store.input(at: last)
        input.pointer = nil
        input.companion = nil
        var opacity = 0.0
        var low = Double.infinity
        var high = -Double.infinity
        AboutMotion.Matrix.forEachDot(input: input, plateSize: plate, knockoutFrames: [:]) { dot in
            guard abs(dot.x - behind) <= 4.01 else { return }
            opacity = max(opacity, dot.opacity)
            if dot.opacity >= 0.05 {
                low = min(low, dot.y)
                high = max(high, dot.y)
            }
        }
        return (opacity, high >= low ? high - low : 0)
    }

    /// The wake is a spreading V of weak rings: at 600 pt/s, 120 ms behind
    /// the pointer, it is at least 20 pt wide and at least 0.3 opaque, wider
    /// farther back, and barely there at 100 pt/s.
    func testTheWakeIsAWideningVAndScalesWithSpeed() {
        let slow = wakeBehind(speed: 100, delay: 120)
        let near = wakeBehind(speed: 600, delay: 60)
        let medium = wakeBehind(speed: 600, delay: 120)
        let far = wakeBehind(speed: 600, delay: 200)
        print(String(format: "WAKE-V 600 pt/s width 60 ms %.0f, 120 ms %.0f, 200 ms %.0f pt; opacity 120 ms %.3f; 100 pt/s %.3f",
                     near.width, medium.width, far.width, medium.opacity, slow.opacity))
        XCTAssertLessThan(slow.opacity, 0.05, "the wake is more than barely there at 100 pt/s")
        XCTAssertGreaterThanOrEqual(medium.width, 20, "the wake is narrower than 20 pt 120 ms behind")
        XCTAssertGreaterThanOrEqual(medium.opacity, 0.3, "the wake is too faint 120 ms behind")
        XCTAssertGreaterThan(far.width, near.width, "the wake does not widen behind the pointer")
    }

    /// Under Reduce Motion a click leaves a still 28 pt tint that is gone by
    /// 120 ms: no ring, no wake and no travel.
    func testReduceMotionAnswersAClickWithAStillTint() {
        let store = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
        store.setReduceMotion(true)
        store.emitRipple(at: CGPoint(x: 200, y: 60), at: 1_000)
        XCTAssertTrue(store.ripples.isEmpty, "Reduce Motion launched a ring")
        XCTAssertEqual(store.tints.count, 1)
        var reach = 0.0
        AboutMotion.Matrix.forEachDot(input: store.input(at: 1_010), plateSize: plate, knockoutFrames: [:]) { dot in
            reach = max(reach, hypot(dot.x - 200, dot.y - 60))
            XCTAssertEqual(dot.offsetX, 0)
            XCTAssertEqual(dot.offsetY, 0)
        }
        XCTAssertGreaterThan(reach, 0, "the tint lit nothing")
        XCTAssertLessThanOrEqual(reach, 28)
        XCTAssertEqual(store.clock.settleDeadline(), 1_120)
        var lit = 0
        AboutMotion.Matrix.forEachDot(input: store.input(at: 1_120), plateSize: plate, knockoutFrames: [:]) { _ in lit += 1 }
        XCTAssertEqual(lit, 0, "the tint outlived 120 ms")
        store.movePointer(CGPoint(x: 220, y: 60), at: 1_020)
        XCTAssertTrue(store.wake.isEmpty, "Reduce Motion left a wake")
    }

    /// Half-point pointer noise is inside the 0.6 pt deadband: the dot does
    /// not re-anchor and its axis does not flick.
    func testPointerNoiseDoesNotJitterTheDot() {
        let store = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
        store.movePointer(CGPoint(x: 200, y: 60), at: 1_000)
        let anchored = store.companion
        for step in 1...40 {
            let wobble = step.isMultiple(of: 2) ? 0.5 : -0.5
            store.movePointer(CGPoint(x: 200 + wobble, y: 60 - wobble * 0.4), at: 1_000 + Double(step) * 8)
        }
        XCTAssertEqual(store.companion, anchored, "sub-deadband noise re-anchored the dot")
    }

    /// The stretch reads the 35 ms filtered velocity and never jumps at a
    /// retarget, even when the target reverses.
    func testTheStretchIsContinuousAcrossARetarget() {
        var timeline = AboutCompanionTimeline(home: home, toward: CGPoint(x: 120, y: 60), at: 0)
        var worstStretch = 0.0
        var worstAngle = 0.0
        var time = 0.0
        while time < 1_200 {
            let before = timeline.state(at: time)
            if time.truncatingRemainder(dividingBy: 200) < 1e-6, time > 0 {
                let target = Int(time / 200).isMultiple(of: 2) ? CGPoint(x: 120, y: 60) : CGPoint(x: 360, y: 40)
                timeline.follow(target, at: time)
            }
            let after = timeline.state(at: time)
            let beforePose = AboutMotion.companionPose(input: AboutMotionInput(companion: before, companionSettled: false), plateSize: plate)
            let afterPose = AboutMotion.companionPose(input: AboutMotionInput(companion: after, companionSettled: false), plateSize: plate)
            worstStretch = max(worstStretch, abs(Double(afterPose.stretch - beforePose.stretch)))
            worstAngle = max(worstAngle, abs(Double(afterPose.angle - beforePose.angle)))
            time += 1000.0 / 120
        }
        print(String(format: "COMPANION-STRETCH retarget step stretch %.6f angle %.6f", worstStretch, worstAngle))
        XCTAssertLessThanOrEqual(worstStretch, 1e-6, "the stretch jumped at a retarget")
        XCTAssertLessThanOrEqual(worstAngle, 1e-6, "the axis jumped at a retarget")
    }

    /// The dot leads the pointer while it moves and comes to rest on it once
    /// it stops.
    func testTheDotLeadsWhileMovingAndRestsOnThePointer() {
        let scheduler = AboutDueScheduler()
        let store = AboutMotionStore(now: { MainActor.assumeIsolated { scheduler.time } }, scheduler: scheduler)
        store.plateSize = plate
        // Pull the dot well out of the corner first, then sweep right.
        store.movePointer(CGPoint(x: 200, y: 60), at: scheduler.time)
        scheduler.time += 900
        scheduler.fireAll()
        let base = scheduler.time
        var pointer = CGPoint(x: 200, y: 60)
        for _ in 0..<30 {
            scheduler.time += 1000.0 / 120
            // 400 pt/s to the right.
            pointer = CGPoint(x: 200 + (scheduler.time - base) * 0.4, y: 60)
            store.movePointer(pointer, at: scheduler.time)
            scheduler.fireAll()
        }
        let target = store.companion?.target ?? .zero
        XCTAssertGreaterThan(target.x, pointer.x + 1, "the dot does not lead a moving pointer")
        XCTAssertLessThanOrEqual(target.x - pointer.x, 40 + 1e-6, "the lead passed its cap")
        scheduler.time += 100
        scheduler.fireAll()
        scheduler.time += 2_000
        scheduler.fireAll()
        let rest = store.input(at: scheduler.time).companion?.centre ?? .zero
        XCTAssertEqual(rest.x, pointer.x, accuracy: 0.25, "the dot did not come to rest on the pointer")
        XCTAssertEqual(rest.y, pointer.y, accuracy: 0.25)
    }
}
