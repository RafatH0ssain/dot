import AppKit
import Darwin
import DotCore
import os
import SwiftUI
import XCTest
@testable import Dot

@MainActor
final class SettingsWindowRetentionTests: XCTestCase {
    func testCloseClearsTheTypedSecretAndReopenShowsAnEmptyKeyField() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        let keyField = KeyField()
        show(controller, store: store, tab: 1, keyField: keyField)
        pump(0.2)

        keyField.text = "sk-secret-that-must-not-survive"
        pump(0.1)
        XCTAssertEqual(keyField.text, "sk-secret-that-must-not-survive")

        controller.close()
        pump(0.1)
        XCTAssertEqual(keyField.text, "", "the typed key stayed in shared state after close")

        show(controller, store: store, tab: 1, keyField: keyField)
        pump(0.2)
        let window = try settingsWindow()
        let secure = secureFields(in: window.contentView)
        XCTAssertFalse(secure.isEmpty, "the key field was not found after reopen")
        XCTAssertTrue(secure.allSatisfy { ($0.stringValue as String).isEmpty },
                      "a retained key field showed the old secret")
    }

    func testRetainedCloseCallsOnCloseExactlyOncePerClose() throws {
        XCTAssertTrue(FontFixture.register())
        var closes = 0
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        show(controller, store: store, onClose: { closes += 1 })
        pump(0.2)
        controller.close()
        pump(0.1)
        XCTAssertEqual(closes, 1)
        controller.close()
        pump(0.1)
        XCTAssertEqual(closes, 1, "a second close notified again")
        show(controller, store: store, onClose: { closes += 1 })
        pump(0.2)
        controller.close()
        pump(0.1)
        XCTAssertEqual(closes, 2)
    }

    func testConfigChangedWhileClosedIsShownOnReopen() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        show(controller, store: store)
        pump(0.2)
        controller.close()
        pump(0.1)

        store.config.recordingMode = .hold
        show(controller, store: store)
        pump(0.2)
        let window = try settingsWindow()
        let select = selects(label: "Recording mode", in: window.contentView).first
        let value = select?.accessibilityValue() as? String ?? ""
        XCTAssertEqual(value, RecordingMode.hold.title,
                       "the retained view did not read the config written while closed")
    }

    func testReopenRefreshesTheMicrophoneListAndDefaultInput() throws {
        XCTAssertTrue(FontFixture.register())
        let originalCache = MicrophoneCatalog.cache
        defer { MicrophoneCatalog.cache = originalCache }
        let answer = OSAllocatedUnfairLock(initialState: CatalogCache.Snapshot(
            devices: [MicrophoneDevice(uid: "old-device", name: "Old Mic")],
            defaultInputUID: "old-default"))
        MicrophoneCatalog.cache = CatalogCache(discovery: { answer.withLock { $0 } })
        pump(0.2)

        let controller = SettingsWindowController(offscreen: true, headless: false)
        let store = ConfigStore(config: .default)
        let selection = SettingsReplaySelection()
        show(controller, store: store, tab: 0, selection: selection)
        pump(0.3)
        XCTAssertEqual(selection.microphoneUIDs, ["old-device"])
        XCTAssertEqual(selection.defaultInputUID, "old-default")

        controller.close()
        pump(0.1)
        let next = CatalogCache.Snapshot(
            devices: [MicrophoneDevice(uid: "new-device", name: "New Mic")],
            defaultInputUID: "new-default")
        answer.withLock { $0 = next }
        MicrophoneCatalog.cache.debugSetSnapshot(next)
        store.config.microphoneDeviceUID = "new-device"
        pump(0.1)

        show(controller, store: store, tab: 0, selection: selection)
        pump(0.3)
        XCTAssertEqual(selection.microphoneUIDs, ["new-device"],
                       "the retained view kept the first microphone list")
        XCTAssertEqual(selection.defaultInputUID, "new-default",
                       "the retained view kept the first default input")
        let microphone = selects(label: "Microphone", in: try settingsWindow().contentView).first
        XCTAssertEqual(microphone?.accessibilityValue() as? String, "New Mic",
                       "the reopened microphone picker did not offer the new device")
    }

    func testReopenUsesTheRequestedTabAndClearsFocus() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        let selection = SettingsReplaySelection()
        show(controller, store: store, tab: 3, selection: selection)
        pump(0.2)
        selection.page = .about
        pump(0.2)
        let window = try settingsWindow()
        window.makeFirstResponder(window.contentView)
        controller.close()
        pump(0.1)
        XCTAssertFalse(window.isVisible, "the closed window stayed in the window list")

        show(controller, store: store, tab: 0, selection: selection)
        pump(0.2)
        let reopened = try settingsWindow()
        XCTAssertTrue(reopened.isVisible)
        XCTAssertFalse(reopened.firstResponder === window.contentView,
                       "the old first responder survived close and reopen")
        let generalSelect = selects(label: "Recording mode", in: reopened.contentView).first
        XCTAssertNotNil(generalSelect, "reopen did not apply the requested General tab")
    }

    func testAboutRevisitReusesItsPageHost() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        let selection = SettingsReplaySelection()
        show(controller, store: store, tab: 4, selection: selection)
        pump(0.3)
        let window = try settingsWindow()
        let first = aboutHost(in: window.contentView)
        XCTAssertNotNil(first, "the About page did not build a scroll host")
        let hostsBefore = DotPageScrollHostView.debugInitCount

        selection.page = .general
        pump(0.2)
        selection.page = .about
        pump(0.3)
        let second = aboutHost(in: try settingsWindow().contentView)
        XCTAssertEqual(DotPageScrollHostView.debugInitCount, hostsBefore,
                       "a revisit allocated a new page host")
        XCTAssertTrue(first === second, "the About page host was rebuilt on revisit")
    }

    func testHiddenAndOrderedOutAboutHasNoClockTicks() throws {
        XCTAssertTrue(FontFixture.register())
        let probe = AboutLiveProbe()
        let selection = SettingsReplaySelection()
        selection.aboutProbe = probe
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        show(controller, store: store, tab: 4, selection: selection)
        pump(0.25)
        XCTAssertGreaterThan(aboutTicks(probe), 0, "the opening About page did not tick")

        selection.page = .general
        pump(0.3)
        let hiddenBefore = aboutTicks(probe)
        pump(2.0)
        XCTAssertEqual(aboutTicks(probe) - hiddenBefore, 0,
                       "a hidden About page kept ticking")

        selection.page = .about
        pump(0.3)
        controller.close()
        pump(0.3)
        let closedBefore = aboutTicks(probe)
        pump(2.0)
        XCTAssertEqual(aboutTicks(probe) - closedBefore, 0,
                       "an ordered-out About page kept ticking")

        show(controller, store: store, tab: 4, selection: selection)
        pump(0.3)
    }

    func testRetainedRevisitKeepsEachPageHostAndItsState() throws {
        XCTAssertTrue(FontFixture.register())
        let rootUpdatesAtStart = DotPageScrollHostView.debugRootViewUpdateCount
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        store.config.assistant.serviceChosen = true
        let selection = SettingsReplaySelection()
        show(controller, store: store, tab: 0, selection: selection)
        pump(0.3)

        let general = try XCTUnwrap(
            visiblePageHost(in: try settingsWindow().contentView),
            "the General page did not build a scroll host"
        )
        let clip = general.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: 120))
        general.scrollView.reflectScrolledClipView(clip)
        pump(0.1)
        let scrolled = clip.bounds.origin.y
        XCTAssertEqual(scrolled, 120, accuracy: 1, "the General page did not scroll")
        XCTAssertGreaterThan(
            general.hostingView.frame.height,
            clip.bounds.height,
            "the General page did not overflow its scroll view"
        )

        selection.page = .assistant
        pump(0.3)
        let assistantWindow = try settingsWindow()
        let keyField = try XCTUnwrap(
            visibleSecureFields(in: assistantWindow.contentView).first,
            "the Assistant API key field was not drawn"
        )
        try type(into: keyField, "typed-but-unsaved")
        XCTAssertEqual(keyField.stringValue, "typed-but-unsaved",
                       "typing did not reach the Assistant key field")

        selection.page = .provider
        pump(0.2)
        let window = try settingsWindow()
        let hostsBefore = pageHosts(in: window.contentView)
        let initsBefore = DotPageScrollHostView.debugInitCount
        XCTAssertEqual(hostsBefore.count, 3, "three visited pages did not keep three containers")

        selection.page = .general
        pump(0.3)
        let generalAgain = try XCTUnwrap(
            visiblePageHost(in: try settingsWindow().contentView),
            "the revisit to General drew no visible host"
        )
        XCTAssertTrue(generalAgain === general, "the revisit to General replaced its page host")
        XCTAssertEqual(
            generalAgain.scrollView.contentView.bounds.origin.y,
            scrolled,
            accuracy: 1,
            "the revisit to General lost its scroll offset"
        )

        selection.page = .assistant
        pump(0.3)
        let assistantAgain = try XCTUnwrap(
            visibleSecureFields(in: try settingsWindow().contentView).first,
            "the revisit to the Assistant page drew no API key field"
        )
        XCTAssertEqual(
            assistantAgain.stringValue,
            "typed-but-unsaved",
            "the revisit to the Assistant page lost the key field's @State text"
        )

        let hostsAfter = pageHosts(in: try settingsWindow().contentView)
        XCTAssertEqual(
            DotPageScrollHostView.debugInitCount,
            initsBefore,
            "a revisit allocated a new page host"
        )
        XCTAssertEqual(hostsAfter.count, hostsBefore.count, "a revisit created a new page container")
        let beforeIDs = Set(hostsBefore.map { ObjectIdentifier($0) })
        let afterIDs = Set(hostsAfter.map { ObjectIdentifier($0) })
        XCTAssertEqual(afterIDs, beforeIDs, "a revisit replaced a cached page container")
        print("RETAINED-REVISIT hosts=\(hostsAfter.count) initDelta=\(DotPageScrollHostView.debugInitCount - initsBefore) rootUpdates=\(DotPageScrollHostView.debugRootViewUpdateCount - rootUpdatesAtStart) scroll=\(generalAgain.scrollView.contentView.bounds.origin.y) keyState=\(assistantAgain.stringValue)")
    }

    func testRevealDoesNotResizeAnAlreadySizedWindow() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        show(controller, store: store)
        pump(0.2)
        DotWindowHost.debugResetSetContentSizeCount()
        controller.close()
        pump(0.1)
        show(controller, store: store)
        pump(0.2)
        XCTAssertEqual(DotWindowHost.debugSetContentSizeCount, 0,
                       "reopen resized a window that already had the content size")
    }

    func testSelectControllerInitializationDoesNotAllocateItsPanel() {
        DotSelectPanel.debugResetInitCount()
        let before = DotSelectPanel.debugInitCount
        _ = DotSelectListController()
        XCTAssertEqual(DotSelectPanel.debugInitCount, before,
                       "a page switch paid for a select panel before any list opened")
    }

    func testFootprintDeltaForRetainedWindow() throws {
        XCTAssertTrue(FontFixture.register())
        func measure(_ retain: Bool) -> Int64 {
            DotWindowHost.debugRetainOverride = retain
            defer { DotWindowHost.debugRetainOverride = nil }
            let controller = SettingsWindowController(offscreen: true)
            let store = ConfigStore(config: .default)
            show(controller, store: store)
            pump(0.15)
            let before = Int64(probeFootprintBytes())
            controller.close()
            pump(0.15)
            let after = Int64(probeFootprintBytes())
            return after - before
        }
        _ = measure(true)
        _ = measure(false)
        let retained = measure(true)
        let ordinary = measure(false)
        print(String(
            format: "SETTINGS_FOOTPRINT retained_bytes=%lld ordinary_bytes=%lld delta_bytes=%lld",
            retained, ordinary, retained - ordinary))
        // phys_footprint is page-granular and can read zero. Only the
        // retention budget is meaningful; allocator movement is not.
        XCTAssertLessThanOrEqual(
            retained - ordinary,
            25 * 1024 * 1024,
            "retaining the Settings window exceeded the 25 MB footprint budget")
    }

    func testClosingAnotherDotWindowLeavesTheSettingsKeyAlone() {
        let notices = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: .dotSettingsDidClose, object: nil, queue: .main) { _ in
                notices.withLock { $0 += 1 }
            }
        defer { NotificationCenter.default.removeObserver(token) }
        for animated in [false, true] {
            let host = DotWindowHost(title: "History", size: CGSize(width: 300, height: 200), offscreen: true)
            host.present { Text("History") }
            pump(0.1)
            host.window?.performClose(nil)
            pump(0.1)
            host.present { Text("History") }
            pump(0.1)
            host.dismiss(animated: animated)
            pump(0.5)
        }
        XCTAssertEqual(notices.withLock { $0 }, 0, "closing a window other than Settings posted the Settings close notice")
    }

    func testFocusedSpeechAndAssistantKeysAreEmptyAfterEveryClosePath() throws {
        XCTAssertTrue(FontFixture.register())
        enum ClosePath: String, CaseIterable {
            case performClose
            case closeButton
            case dismiss
            case windowClose
        }

        func run(_ path: ClosePath) throws {
            let controller = SettingsWindowController(offscreen: true)
            let store = ConfigStore(config: .default)
            let keyField = KeyField()
            let selection = SettingsReplaySelection()
            store.config.assistant.serviceChosen = true
            show(controller, store: store, tab: 1, keyField: keyField, selection: selection)
            pump(0.3)

            let window = try settingsWindow()
            let speechField = try XCTUnwrap(visibleSecureFields(in: window.contentView).first,
                                            "the speech key field was not visible")
            let speechTyped = "speech-\(path.rawValue)"
            try type(into: speechField, speechTyped)
            XCTAssertEqual(keyField.text, speechTyped, "the field editor did not reach the speech key")

            selection.page = .assistant
            pump(0.3)
            let assistantWindow = try settingsWindow()
            let assistantField = try XCTUnwrap(visibleSecureFields(in: assistantWindow.contentView).first,
                                               "the Assistant key field was not visible")
            let assistantTyped = "assistant-\(path.rawValue)"
            try type(into: assistantField, assistantTyped)
            XCTAssertEqual(assistantField.stringValue, assistantTyped,
                           "the field editor did not reach the Assistant key")

            switch path {
            case .performClose:
                assistantWindow.performClose(nil)
            case .closeButton:
                assistantWindow.standardWindowButton(.closeButton)?.performClick(nil)
            case .dismiss:
                controller.close()
            case .windowClose:
                assistantWindow.close()
            }
            pump(0.4)

            XCTAssertEqual(keyField.text, "", "\(path.rawValue) wrote the focused speech key back")
            XCTAssertEqual(assistantField.stringValue, "",
                           "\(path.rawValue) wrote the focused Assistant key back")

            show(controller, store: store, tab: 1, keyField: keyField, selection: selection)
            pump(0.3)
            let speechReopened = try settingsWindow()
            let speechValues = visibleSecureFields(in: speechReopened.contentView).map(\.stringValue)
            XCTAssertTrue(speechValues.allSatisfy { ($0 as String).isEmpty },
                          "\(path.rawValue) reopened with a speech key: \(speechValues)")

            selection.page = .assistant
            pump(0.3)
            let assistantReopened = try settingsWindow()
            let assistantValues = visibleSecureFields(in: assistantReopened.contentView).map(\.stringValue)
            XCTAssertTrue(assistantValues.allSatisfy { ($0 as String).isEmpty },
                          "\(path.rawValue) reopened with an Assistant key: \(assistantValues)")
        }

        for path in ClosePath.allCases { try run(path) }
    }

    func testFocusedSpeechKeyIsClearedOnEveryClosePath() throws {
        XCTAssertTrue(FontFixture.register())
        enum ClosePath: String, CaseIterable {
            case performClose
            case closeButton
            case dismiss
            case windowClose
        }

        func run(_ path: ClosePath) throws {
            let controller = SettingsWindowController(offscreen: true)
            let store = ConfigStore(config: .default)
            let keyField = KeyField()
            show(controller, store: store, tab: 1, keyField: keyField)
            pump(0.3)

            let window = try settingsWindow()
            let speechField = try XCTUnwrap(visibleSecureFields(in: window.contentView).first,
                                            "the speech key field was not visible")
            let typed = "speech-focus-\(path.rawValue)"
            try type(into: speechField, typed)
            XCTAssertEqual(keyField.text, typed, "the field editor did not reach the speech key")
            let editor = try XCTUnwrap(window.fieldEditor(true, for: speechField) as? NSTextView,
                                       "the speech field had no editor")
            XCTAssertTrue(window.firstResponder === editor,
                          "the speech field lost focus before \(path.rawValue)")

            switch path {
            case .performClose:
                window.performClose(nil)
            case .closeButton:
                window.standardWindowButton(.closeButton)?.performClick(nil)
            case .dismiss:
                controller.close()
            case .windowClose:
                window.close()
            }
            pump(0.4)

            XCTAssertEqual(keyField.text, "", "\(path.rawValue) wrote the focused speech key back")
            let closedValues = visibleSecureFields(in: window.contentView).map(\.stringValue)
            XCTAssertTrue(closedValues.allSatisfy { ($0 as String).isEmpty },
                          "\(path.rawValue) left the focused speech field showing text: \(closedValues)")
            show(controller, store: store, tab: 1, keyField: keyField)
            pump(0.3)
            let reopened = try settingsWindow()
            XCTAssertTrue(reopened.isVisible, "\(path.rawValue) window did not reveal")
            let values = visibleSecureFields(in: reopened.contentView).map(\.stringValue)
            XCTAssertTrue(values.allSatisfy { ($0 as String).isEmpty },
                          "\(path.rawValue) reopened with a focused speech key: \(values)")
        }

        for path in ClosePath.allCases { try run(path) }
    }

    func testEveryClosePathClearsTheSecretAndNotifiesOnce() throws {
        XCTAssertTrue(FontFixture.register())
        enum ClosePath: String, CaseIterable {
            case performClose
            case closeButton
            case dismiss
            case windowClose
        }

        func run(_ path: ClosePath) throws {
            let controller = SettingsWindowController(offscreen: true)
            let store = ConfigStore(config: .default)
            let keyField = KeyField()
            let selection = SettingsReplaySelection()
            var closes = 0
            let notices = OSAllocatedUnfairLock(initialState: 0)
            store.config.assistant.serviceChosen = true
            show(controller, store: store, tab: 1, keyField: keyField, selection: selection,
                 onClose: { closes += 1 })
            pump(0.2)
            let window = try settingsWindow()
            keyField.text = "sk-\(path.rawValue)"
            pump(0.1)
            selection.page = .assistant
            pump(0.3)
            let assistantField = try XCTUnwrap(
                visibleSecureFields(in: try settingsWindow().contentView).first,
                "the Assistant key field was not visible")
            try type(into: assistantField, "assistant-\(path.rawValue)")

            let token = NotificationCenter.default.addObserver(
                forName: .dotSettingsDidClose, object: nil, queue: .main) { _ in
                    notices.withLock { $0 += 1 }
                }
            defer { NotificationCenter.default.removeObserver(token) }

            switch path {
            case .performClose:
                window.performClose(nil)
            case .closeButton:
                window.standardWindowButton(.closeButton)?.performClick(nil)
            case .dismiss:
                controller.close()
            case .windowClose:
                window.close()
            }
            pump(0.2)

            let noticeCount = notices.withLock { $0 }
            XCTAssertEqual(noticeCount, 1, "\(path.rawValue) posted \(noticeCount) close notices")
            XCTAssertEqual(closes, 1, "\(path.rawValue) called onClose \(closes) times")
            XCTAssertEqual(keyField.text, "", "\(path.rawValue) left the typed key in state")
            XCTAssertEqual(assistantField.stringValue, "",
                           "\(path.rawValue) left the typed Assistant key in state")

            show(controller, store: store, tab: 1, keyField: keyField, selection: selection,
                 onClose: { closes += 1 })
            pump(0.2)
            let reopened = try settingsWindow()
            XCTAssertTrue(reopened.isVisible, "\(path.rawValue) window did not reveal")
            let secure = secureFields(in: reopened.contentView)
            XCTAssertTrue(secure.allSatisfy { ($0.stringValue as String).isEmpty },
                          "\(path.rawValue) reopen showed the old key")

            selection.page = .assistant
            pump(0.3)
            let assistantReopened = visibleSecureFields(in: try settingsWindow().contentView)
            XCTAssertTrue(assistantReopened.allSatisfy { ($0.stringValue as String).isEmpty },
                          "\(path.rawValue) reopen showed the old Assistant key")
        }

        for path in ClosePath.allCases { try run(path) }
    }

    func testReopenUsesTheLatestProvidersList() throws {
        XCTAssertTrue(FontFixture.register())
        let base = MenuBuilder.providerRows(config: .default) { _ in false }
        let withoutKey = base.map { provider -> MenuProvider in
            var copy = provider
            copy.hasKey = false
            return copy
        }
        let withKey = base.map { provider -> MenuProvider in
            var copy = provider
            copy.hasKey = true
            return copy
        }
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        show(controller, store: store, tab: 1, providers: withoutKey)
        pump(0.2)
        controller.close()
        pump(0.1)
        show(controller, store: store, tab: 1, providers: withKey)
        pump(0.2)
        let window = try settingsWindow()
        let field = secureFields(in: window.contentView).first
        XCTAssertEqual(field?.placeholderString, "Replace the API key",
                       "the retained view kept the first providers list")
    }

    // MARK: - Fixtures

    private func show(
        _ controller: SettingsWindowController,
        store: ConfigStore,
        tab: Int = 0,
        providers providedProviders: [MenuProvider]? = nil,
        keyField: KeyField? = nil,
        selection: SettingsReplaySelection? = nil,
        onClose: @escaping () -> Void = {}
    ) {
        let providers = providedProviders
            ?? MenuBuilder.providerRows(config: store.config) { _ in false }
        controller.show(
            store: store,
            providers: providers,
            tab: tab,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            onClose: onClose,
            selectionBinding: selection,
            keyField: keyField
        )
    }

    private func settingsWindow() throws -> NSWindow {
        let windows = NSApplication.shared.windows.filter { $0.title == "Dot Settings" }
        return try XCTUnwrap(windows.last, "no Settings window exists")
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private func secureFields(in view: NSView?) -> [NSSecureTextField] {
        guard let view else { return [] }
        var found = (view as? NSSecureTextField).map { [$0] } ?? []
        for sub in view.subviews { found += secureFields(in: sub) }
        return found
    }

    private func visibleSecureFields(in view: NSView?) -> [NSSecureTextField] {
        guard let view, !view.isHidden else { return [] }
        var found = (view as? NSSecureTextField).map { [$0] } ?? []
        for sub in view.subviews { found += visibleSecureFields(in: sub) }
        return found
    }

    private func type(into field: NSSecureTextField, _ text: String) throws {
        let window = try XCTUnwrap(field.window, "the key field had no window")
        window.makeFirstResponder(field)
        let editor = try XCTUnwrap(window.fieldEditor(true, for: field) as? NSTextView,
                                   "the key field had no field editor")
        XCTAssertTrue(window.firstResponder === editor, "the field editor was not first responder")
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        pump(0.05)
    }

    private func aboutTicks(_ probe: AboutLiveProbe) -> Int {
        probe.rootSamples + probe.matrixSamples + probe.companionSamples + probe.iconSamples
    }

    private func pageHosts(in view: NSView?) -> [DotPageScrollHostView] {
        guard let view else { return [] }
        var found = (view as? DotPageScrollHostView).map { [$0] } ?? []
        for sub in view.subviews { found += pageHosts(in: sub) }
        return found
    }

    private func visiblePageHost(in view: NSView?) -> DotPageScrollHostView? {
        guard let view, !view.isHidden else { return nil }
        if let host = view as? DotPageScrollHostView { return host }
        for sub in view.subviews {
            if let found = visiblePageHost(in: sub) { return found }
        }
        return nil
    }

    private func aboutHost(in view: NSView?) -> DotPageScrollHostView? {
        guard let view else { return nil }
        if let host = view as? DotPageScrollHostView, host.scrollView.surface == "about" {
            return host
        }
        for sub in view.subviews {
            if let found = aboutHost(in: sub) { return found }
        }
        return nil
    }

    private func selects(label: String, in view: NSView?) -> [DotSelectAccessibilityView] {
        guard let view else { return [] }
        var found: [DotSelectAccessibilityView] = []
        if let select = view as? DotSelectAccessibilityView, select.accessibilityLabel() == label {
            found.append(select)
        }
        for sub in view.subviews { found += selects(label: label, in: sub) }
        return found
    }

    @inline(__always)
    private func probeFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { integerPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), integerPointer, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
