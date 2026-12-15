import AppKit
import DotCore
import XCTest
@testable import Dot

@MainActor
final class HUDWarmUpLaunchTests: XCTestCase {
    private var directory: URL!
    private var hud: HUD!
    private var delegate: AppDelegate!
    private var previousLogURL: URL?

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-warmup-launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        previousLogURL = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: directory.appendingPathComponent(Log.fileName)))
        hud = HUD(offscreen: true)
        hud.visualizer = .matrix
        hud.material = .black
        delegate = AppDelegate(hud: hud, recorder: Recorder())
        delegate.installHUDActions()
        AppDelegate.firstUseWarmUpSchedulingOverride = true
        AppDelegate.firstUseWarmUpWindowStatesOverride = []
    }

    override func tearDown() async throws {
        AppDelegate.firstUseWarmUpSchedulingOverride = false
        AppDelegate.firstUseWarmUpWindowStatesOverride = nil
        delegate = nil
        hud = nil
        Log.shared.flush()
        if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
        previousLogURL = nil
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    func testLaunchCardHideSchedulesOneWarmUpAfterTheDelay() throws {
        showLaunchCardThenHide()
        waitUntil { (try? self.warmUpLines().count == 1) ?? false }
        XCTAssertTrue(delegate.debugFirstUseWarmUpRan)
        XCTAssertEqual(try warmUpLines().count, 1)
    }

    func testTakeStartedInsideTheDelayCancelsWarmUp() throws {
        showLaunchCardThenHide()
        delegate.debugNoteTakeStarted()
        RunLoop.main.run(until: Date().addingTimeInterval(1.4))
        XCTAssertEqual(try warmUpLines().count, 0, "a take that started inside the delay still got a warm-up")
        delegate.debugMarkLaunchCardShown()
        hud.showReady(shortcut: "⌘⇧M")
        hud.hide()
        RunLoop.main.run(until: Date().addingTimeInterval(1.4))
        XCTAssertEqual(try warmUpLines().count, 0, "a later hide ran the warm-up after a take had built the cards")
    }

    func testVisibleMainWindowBlocksAndCloseRearms() throws {
        AppDelegate.firstUseWarmUpWindowStatesOverride = [
            .init(isVisible: true, canBecomeMain: true),
        ]
        showLaunchCardThenHide()
        RunLoop.main.run(until: Date().addingTimeInterval(1.3))
        XCTAssertFalse(delegate.debugFirstUseWarmUpRan)

        AppDelegate.firstUseWarmUpWindowStatesOverride = []
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: nil)
        waitUntil { (try? self.warmUpLines().count == 1) ?? false }
        XCTAssertTrue(delegate.debugFirstUseWarmUpRan)
        XCTAssertEqual(try warmUpLines().count, 1)
    }

    func testXCTestIsolationStillSuppressesSchedulingByDefault() throws {
        AppDelegate.firstUseWarmUpSchedulingOverride = false
        showLaunchCardThenHide()
        RunLoop.main.run(until: Date().addingTimeInterval(1.3))
        XCTAssertFalse(delegate.debugFirstUseWarmUpRan)
        XCTAssertEqual(try warmUpLines().count, 0)
    }

    private func showLaunchCardThenHide() {
        hud.showReady(shortcut: "⌘⇧M")
        delegate.debugMarkLaunchCardShown()
        hud.hide()
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func warmUpLines() throws -> [[String: Any]] {
        Log.shared.flush()
        let text = try String(contentsOf: directory.appendingPathComponent(Log.fileName), encoding: .utf8)
        return try text.split(separator: "\n").compactMap { line in
            guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["event"] as? String == "hud.warmup" else { return nil }
            return object
        }
    }
}
