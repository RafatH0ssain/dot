import AppKit
import DotCore
import SwiftUI
import XCTest
@testable import Dot

@MainActor
final class SettingsWordsTests: XCTestCase {
    private struct Mounted {
        let controller: SettingsWindowController
        let store: ConfigStore
        let window: NSWindow
        let container: DotPageScrollHostView
        let hosting: NSHostingView<AnyView>
        let clip: NSClipView
    }

    nonisolated override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            _ = NSApplication.shared
            XCTAssertTrue(FontFixture.register())
            AssistantStoredKeysCache.keys = []
            AboutEntranceGate.lastStartedAt = 1_000_000
        }
    }

    nonisolated override func tearDown() {
        MainActor.assumeIsolated {
            DotMotion.reducesMotionOverride = nil
            AssistantStoredKeysCache.keys = nil
            AboutEntranceGate.lastStartedAt = nil
        }
        super.tearDown()
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private func bundle() -> CredentialBundleStore {
        MemoryCredentialKeychain().store(account: "com.andlo.dot.words-harness")
    }

    private func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }

    private func visiblePageHost(in view: NSView?) -> DotPageScrollHostView? {
        guard let view, !view.isHidden else { return nil }
        if let host = view as? DotPageScrollHostView { return host }
        for sub in view.subviews {
            if let found = visiblePageHost(in: sub) { return found }
        }
        return nil
    }

    private func show(_ controller: SettingsWindowController, store: ConfigStore) throws -> NSWindow {
        let existing = Set(NSApplication.shared.windows.map { ObjectIdentifier($0) })
        controller.show(
            store: store,
            providers: MenuBuilder.providerRows(config: store.config) { _ in false },
            tab: 0,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentialBundle: bundle()
        )
        pump(0.4)
        return try XCTUnwrap(NSApplication.shared.windows.first(where: {
            !existing.contains(ObjectIdentifier($0)) && $0.title == "Dot Settings"
        }), "the Settings window was not created")
    }

    private func mounted(_ controller: SettingsWindowController, store: ConfigStore) throws -> Mounted {
        let window = try XCTUnwrap(NSApplication.shared.windows.first { $0.title == "Dot Settings" })
        let host = try XCTUnwrap(visiblePageHost(in: window.contentView), "the General page drew no scroll host")
        host.layoutSubtreeIfNeeded()
        return Mounted(
            controller: controller,
            store: store,
            window: window,
            container: host,
            hosting: host.hostingView,
            clip: host.scrollView.contentView
        )
    }

    private func scrollToBottom(_ mounted: Mounted) {
        let maxY = max(0, mounted.hosting.frame.height - mounted.clip.bounds.height)
        mounted.clip.scroll(to: NSPoint(x: 0, y: maxY))
        mounted.container.scrollView.reflectScrolledClipView(mounted.clip)
        pump(0.15)
        mounted.container.layoutSubtreeIfNeeded()
    }

    private func sendClick(_ mounted: Mounted, at viewPoint: CGPoint) throws {
        let windowPoint = mounted.hosting.convert(viewPoint, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: windowPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: mounted.window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ))
            mounted.window.sendEvent(event)
        }
        pump(0.15)
    }

    private func removeProxies(in mounted: Mounted) -> [NSView] {
        allViews(in: mounted.hosting)
            .filter { String(describing: type(of: $0)).contains("KeyViewProxy") }
            .filter { abs($0.frame.width - 22) < 0.6 && abs($0.frame.height - 22) < 0.6 }
            .sorted { $0.frame.minY < $1.frame.minY }
    }

    private func textFields(placeholder: String, in mounted: Mounted) -> [NSTextField] {
        allViews(in: mounted.hosting)
            .compactMap { $0 as? NSTextField }
            .filter { $0.placeholderString == placeholder }
            .sorted { lhs, rhs in
                let a = lhs.convert(lhs.bounds, to: mounted.hosting)
                let b = rhs.convert(rhs.bounds, to: mounted.hosting)
                return mounted.hosting.isFlipped ? a.minY < b.minY : a.maxY > b.maxY
            }
    }

    private func threeRows() -> DotConfig {
        var config = DotConfig.default
        config.wordReplacements = [
            WordReplacement(write: "Alpha", heard: "one"),
            WordReplacement(write: "Beta", heard: "two"),
            WordReplacement(write: "Gamma", heard: "three"),
        ]
        return config
    }

    /// Removing the middle of three rows leaves the other two showing their
    /// own words: a row keeps its identity by id, not by its old position.
    func testRemovingTheMiddleRowLeavesTheOtherRowsShowingTheirOwnWords() throws {
        let store = ConfigStore(config: threeRows())
        let controller = SettingsWindowController(offscreen: true, headless: true)
        defer { controller.close() }
        _ = try show(controller, store: store)
        let before = try mounted(controller, store: store)
        scrollToBottom(before)

        XCTAssertEqual(
            textFields(placeholder: "Write", in: before).map(\.stringValue),
            ["Alpha", "Beta", "Gamma"]
        )
        XCTAssertEqual(
            textFields(placeholder: "When Dot hears, comma separated", in: before).map(\.stringValue),
            ["one", "two", "three"]
        )
        let removes = removeProxies(in: before)
        XCTAssertEqual(removes.count, 3, "the General page drew \(removes.count) remove controls for three rows")

        let middle = removes[1]
        try sendClick(before, at: CGPoint(x: middle.frame.midX, y: middle.frame.midY))
        pump(0.25)
        before.container.layoutSubtreeIfNeeded()

        XCTAssertEqual(
            store.config.wordReplacements,
            [
                WordReplacement(write: "Alpha", heard: "one"),
                WordReplacement(write: "Gamma", heard: "three"),
            ],
            "the middle row was not the one removed"
        )
        let after = try mounted(controller, store: store)
        scrollToBottom(after)
        let remainingWrites = textFields(placeholder: "Write", in: after).map(\.stringValue)
        let remainingHeard = textFields(placeholder: "When Dot hears, comma separated", in: after).map(\.stringValue)
        print("WORDS-REMOVE writes_before=\(["Alpha", "Beta", "Gamma"]) writes_after=\(remainingWrites) heard_after=\(remainingHeard)")
        XCTAssertEqual(remainingWrites, ["Alpha", "Gamma"], "a remaining row showed another row's write word")
        XCTAssertEqual(remainingHeard, ["one", "three"], "a remaining row showed another row's heard phrase")
    }
}
