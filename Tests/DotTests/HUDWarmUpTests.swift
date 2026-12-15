import AppKit
import DotCore
import XCTest
@testable import Dot

@MainActor
final class HUDWarmUpTests: XCTestCase {
    private var directory: URL!
    private var hud: HUD!

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-warmup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertTrue(Log.shared.openFile(at: directory.appendingPathComponent(Log.fileName)))
        hud = HUD(offscreen: true)
        hud.visualizer = .matrix
        hud.material = .black
    }

    override func tearDown() async throws {
        hud = nil
        Log.shared.flush()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    func testWarmUpFinishesWithoutOrderingAWindow() throws {
        let before = Set(NSApp.windows)
        let session = hud.warmUpFirstUse()
        waitUntil { session.isFinished }
        XCTAssertTrue(session.isFinished)
        XCTAssertFalse(session.aborted)
        XCTAssertEqual(session.modesDone, 4)
        XCTAssertGreaterThan(session.totalMS, 0)
        XCTAssertGreaterThan(session.longestStepMS, 0)
        XCTAssertEqual(Set(NSApp.windows), before, "warm-up ordered a window")
    }

    func testWarmUpAbortsWhenATakeStarts() {
        let session = hud.warmUpFirstUse()
        hud.showRecording(elapsed: "0:00")
        waitUntil { session.isFinished }
        XCTAssertTrue(session.isFinished)
        XCTAssertTrue(session.aborted)
        XCTAssertLessThan(session.modesDone, 4)
    }

    func testWarmUpReleasesItsViews() {
        let session = hud.warmUpFirstUse()
        weak var observed: NSView?
        waitUntil {
            observed = session.debugLastHostingView
            return observed != nil
        }
        XCTAssertNotNil(observed)
        waitUntil { session.isFinished }
        XCTAssertNil(observed, "warm-up retained its hosting view")
    }

    func testWarmUpWritesExactlyOneEvent() throws {
        let session = hud.warmUpFirstUse()
        waitUntil { session.isFinished }
        let fields = try warmUpLines()
        XCTAssertEqual(fields.count, 1)
        XCTAssertEqual(fields.first?["modes"] as? Int, session.modesDone)
        XCTAssertEqual(fields.first?["aborted"] as? Bool, false)
    }

    func testVisibleMainWindowBlocksWarmUp() {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 100, height: 100),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(HUDWarmUpGate.permitsStart(states: [
            .init(isVisible: true, canBecomeMain: true),
        ]))
    }

    func testVisibleNonMainPanelDoesNotBlockWarmUp() {
        let panel = NSPanel(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 100, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(HUDWarmUpGate.permitsStart(states: [
            .init(isVisible: true, canBecomeMain: false),
        ]))
        XCTAssertTrue(HUDWarmUpGate.permitsStart(states: []))
    }

    /// The palette cannot become main, but while it is open and key the person
    /// is typing in it, and a warm-up step would stall the keystrokes.
    func testVisibleKeyPanelBlocksWarmUp() {
        XCTAssertFalse(HUDWarmUpGate.permitsStart(states: [
            .init(isVisible: true, canBecomeMain: false, isKey: true),
        ]))
        XCTAssertTrue(HUDWarmUpGate.permitsStart(states: [
            .init(isVisible: false, canBecomeMain: false, isKey: true),
        ]))
    }

    func testWarmUpDoesNotChangeTheLiveHUDState() {
        let mode = hud.debugModel.mode
        let cardSize = hud.debugModel.cardSize
        let history = hud.debugModeHistory
        let statistics = hud.debugFrameStatistics.current()
        let visualizer = hud.visualizer
        let material = hud.material

        let session = hud.warmUpFirstUse()
        waitUntil { session.isFinished }

        XCTAssertEqual(hud.debugModel.mode, mode)
        XCTAssertEqual(hud.debugModel.cardSize, cardSize)
        XCTAssertEqual(hud.debugModeHistory, history)
        XCTAssertEqual(hud.debugFrameStatistics.current(), statistics)
        XCTAssertEqual(hud.visualizer, visualizer)
        XCTAssertEqual(hud.material, material)
        XCTAssertFalse(hud.isVisible)
    }

    /// Known-bad guard: the warm-up has four card modes plus a render step. A
    /// mistaken count of six must be caught by this assertion.
    func testKnownBadModeCountIsCaught() {
        let session = hud.warmUpFirstUse()
        waitUntil { session.isFinished }
        XCTExpectFailure("the warm-up has four card modes, not six") {
            XCTAssertEqual(session.modesDone, 6)
        }
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
    }

    private func warmUpLines() throws -> [[String: Any]] {
        Log.shared.flush()
        let url = directory.appendingPathComponent(Log.fileName)
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").compactMap { line in
            guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["event"] as? String == "hud.warmup" else { return nil }
            return object
        }
    }
}
