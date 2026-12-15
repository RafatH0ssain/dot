import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Dot

/// A real mouse-down on the plate, sent through the real window that hosts the
/// About page inside the Settings scroll container.
///
/// The window is off screen, never key and the app is not active, which is
/// exactly the case of a first click into Settings from another app.
@MainActor
final class AboutPlateClickTests: XCTestCase {
    @Observable
    @MainActor
    final class Clock {
        var current: Double
        init(_ current: Double) { self.current = current }
        func read() -> Double { current }
    }

    @MainActor
    private final class Scheduler: AboutWakeScheduling {
        func wake(afterMilliseconds milliseconds: Double, _ fire: @escaping @MainActor () -> Void) -> AboutWakeToken {
            AboutWakeToken()
        }
        func cancel(_ token: AboutWakeToken) {}
    }

    private struct Host {
        let window: OffscreenWindow
        let tracker: AboutMarkTrackingView
        let probe: AboutLiveProbe
    }

    private func pump(_ rounds: Int = 8) {
        for _ in 0..<rounds { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func findTracker(in view: NSView) -> AboutMarkTrackingView? {
        if let tracker = view as? AboutMarkTrackingView { return tracker }
        for child in view.subviews {
            if let found = findTracker(in: child) { return found }
        }
        return nil
    }

    private func makeHost(
        clock: Clock,
        updateCheck: (@MainActor () async -> AboutUpdateState)? = nil
    ) throws -> Host {
        FontFixture.register()
        let probe = AboutLiveProbe()
        let size = CGSize(width: 820, height: 600)
        let page = AboutPage(
            version: "1.0",
            build: "1",
            now: { clock.read() },
            updateCheck: updateCheck ?? { .upToDate },
            probe: probe,
            wakeScheduler: Scheduler()
        )
        let root = AnyView(
            DotPageScrollContainer(content: page.padding(.horizontal, 28).frame(maxWidth: .infinity, alignment: .leading))
                .frame(width: size.width, height: size.height)
        )
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = OffscreenWindow(size: size, styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView])
        window.isMovableByWindowBackground = true
        window.contentView = hosting
        window.orderFrontRegardless()
        pump()
        let tracker = try XCTUnwrap(findTracker(in: hosting), "the page mounted no tracking view")
        return Host(window: window, tracker: tracker, probe: probe)
    }

    /// Sends a mouse-down and a mouse-up at a plate-local point through the
    /// window, the path AppKit itself uses for a click.
    private func click(_ plate: CGPoint, in host: Host) throws {
        let viewPoint = NSPoint(x: plate.x, y: host.tracker.bounds.height - plate.y)
        let windowPoint = host.tracker.convert(viewPoint, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: windowPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: host.window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ))
            host.window.sendEvent(event)
        }
        pump(2)
    }

    private func resetGlobals() {
        DotMotion.reducesMotionOverride = nil
        AboutEntranceGate.lastStartedAt = nil
    }

    /// A click anywhere on the plate that is not a control launches one ring
    /// from the clicked point, even in a window that is neither key nor in an
    /// active app, and the press does not drag the window.
    func testAClickThroughTheWindowLaunchesARingFromThePoint() throws {
        DotMotion.reducesMotionOverride = false
        AboutEntranceGate.lastStartedAt = 1_000_000
        defer { resetGlobals() }
        let clock = Clock(1_000_000)
        let host = try makeHost(clock: clock)
        defer { host.window.close() }
        XCTAssertFalse(host.window.isKeyWindow, "the check needs a window that is not key")
        let store = try XCTUnwrap(host.probe.store, "no store")
        let frameBefore = host.window.frame

        // Open lattice, the title, the tagline, the rule and the colophon labels.
        let points = [
            CGPoint(x: 260, y: 30), CGPoint(x: 30, y: 30), CGPoint(x: 60, y: 58),
            CGPoint(x: 300, y: 84), CGPoint(x: 30, y: 100), CGPoint(x: 500, y: 100),
        ]
        for (index, point) in points.enumerated() {
            clock.current += 50
            let before = store.ripples.count
            try click(point, in: host)
            let added = min(store.ripples.count, AboutMotion.Matrix.maxRipples) - min(before, AboutMotion.Matrix.maxRipples)
            XCTAssertTrue(
                added == 1 || (before >= AboutMotion.Matrix.maxRipples && store.ripples.count == AboutMotion.Matrix.maxRipples),
                "click \(index) at \(point) launched no ring"
            )
            let ring = try XCTUnwrap(store.ripples.last)
            XCTAssertEqual(ring.origin.x, point.x, accuracy: 1, "ring x for \(point)")
            XCTAssertEqual(ring.origin.y, point.y, accuracy: 1, "ring y for \(point)")
            XCTAssertEqual(ring.startedAt, clock.current, "ring time for \(point)")
        }
        XCTAssertLessThanOrEqual(store.ripples.count, AboutMotion.Matrix.maxRipples)
        XCTAssertEqual(host.window.frame, frameBefore, "a press on the plate dragged the window")
    }

    /// The update control keeps its own click: a press on it runs the check
    /// and launches no ring. The copy button is not pressed here because it
    /// writes the general pasteboard; its exclusion is the same frame test in
    /// `handlePlateClick`.
    func testTheUpdateControlKeepsItsClick() throws {
        DotMotion.reducesMotionOverride = false
        AboutEntranceGate.lastStartedAt = 1_000_000
        defer { resetGlobals() }
        let clock = Clock(1_000_000)
        var checks = 0
        let host = try makeHost(clock: clock, updateCheck: {
            checks += 1
            return .upToDate
        })
        defer { host.window.close() }
        let store = try XCTUnwrap(host.probe.store, "no store")
        let size = host.tracker.bounds.size
        try click(AboutMotion.Plate.controlCentre(plateSize: size), in: host)
        pump()
        XCTAssertEqual(checks, 1, "the update control did not receive its click")
        XCTAssertTrue(store.ripples.isEmpty, "a press on the update control launched a ring")
    }

    /// Under Reduce Motion the same click leaves a still tint and no ring.
    func testUnderReduceMotionAClickLeavesATint() throws {
        DotMotion.reducesMotionOverride = true
        AboutEntranceGate.lastStartedAt = 1_000_000
        defer { resetGlobals() }
        let clock = Clock(1_000_000)
        let host = try makeHost(clock: clock)
        defer { host.window.close() }
        let store = try XCTUnwrap(host.probe.store, "no store")
        try click(CGPoint(x: 260, y: 30), in: host)
        XCTAssertTrue(store.ripples.isEmpty, "Reduce Motion launched a ring")
        XCTAssertEqual(store.tints.count, 1, "Reduce Motion left no tint")
    }
}
