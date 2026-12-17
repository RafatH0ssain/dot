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

    @MainActor
    private final class Session {
        let controller = SettingsWindowController(offscreen: true, headless: true)
        let store: ConfigStore
        let bundle: CredentialBundleStore
        private(set) var window: NSWindow?

        init(config: DotConfig) {
            store = ConfigStore(config: config)
            bundle = MemoryCredentialKeychain().store(account: "com.andlo.dot.words-harness")
        }

        @MainActor
        func show(tab: Int = 0) throws {
            let existing = Set(NSApplication.shared.windows.map { ObjectIdentifier($0) })
            controller.show(
                store: store,
                providers: MenuBuilder.providerRows(config: store.config) { _ in false },
                tab: tab,
                onChange: {},
                onSetAPIKey: { _, _, _ in nil },
                onChangeShortcut: {},
                credentialBundle: bundle
            )
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
            if window == nil {
                window = try XCTUnwrap(NSApplication.shared.windows.first(where: {
                    !existing.contains(ObjectIdentifier($0)) && $0.title == "Dot Settings"
                }), "the Settings window was not created")
            }
        }

        func close() {
            controller.close()
        }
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

    private func mounted(_ session: Session) throws -> Mounted {
        let window = try XCTUnwrap(session.window, "the session showed no Settings window")
        let host = try XCTUnwrap(visiblePageHost(in: window.contentView), "the General page drew no scroll host")
        host.layoutSubtreeIfNeeded()
        return Mounted(
            controller: session.controller,
            store: session.store,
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

    private func keyProxies(in mounted: Mounted) -> [NSView] {
        allViews(in: mounted.hosting)
            .filter { String(describing: type(of: $0)).contains("KeyViewProxy") }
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

    private func frameInHosting(_ view: NSView, _ mounted: Mounted) -> CGRect {
        view.convert(view.bounds, to: mounted.hosting)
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
        let session = Session(config: threeRows())
        defer { session.close() }
        try session.show()
        let before = try mounted(session)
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
            session.store.config.wordReplacements,
            [
                WordReplacement(write: "Alpha", heard: "one"),
                WordReplacement(write: "Gamma", heard: "three"),
            ],
            "the middle row was not the one removed"
        )
        let after = try mounted(session)
        scrollToBottom(after)
        let remainingWrites = textFields(placeholder: "Write", in: after).map(\.stringValue)
        let remainingHeard = textFields(placeholder: "When Dot hears, comma separated", in: after).map(\.stringValue)
        print("WORDS-REMOVE writes_before=\(["Alpha", "Beta", "Gamma"]) writes_after=\(remainingWrites) heard_after=\(remainingHeard)")
        XCTAssertEqual(remainingWrites, ["Alpha", "Gamma"], "a remaining row showed another row's write word")
        XCTAssertEqual(remainingHeard, ["one", "three"], "a remaining row showed another row's heard phrase")
    }

    /// Empty rows draw no header: only the explanation and the button are in
    /// the Words card. Three rows draw the header row, the fields, the remove
    /// controls, and Add word last, below every row.
    func testWordsHeaderAppearsOnlyWithRowsAndAddWordIsLast() throws {
        var emptyBottomY: CGFloat = 0
        do {
            let session = Session(config: .default)
            defer { session.close() }
            try session.show()
            let mounted = try mounted(session)
            scrollToBottom(mounted)
            XCTAssertTrue(textFields(placeholder: "Write", in: mounted).isEmpty)
            XCTAssertTrue(textFields(placeholder: "When Dot hears, comma separated", in: mounted).isEmpty)
            XCTAssertTrue(removeProxies(in: mounted).isEmpty)
            let bottom = try XCTUnwrap(
                keyProxies(in: mounted).max { $0.frame.maxY < $1.frame.maxY },
                "the empty Words section drew no Add word button"
            )
            emptyBottomY = bottom.frame.minY
            print("WORDS-LAYOUT rows=0 proxies=\(keyProxies(in: mounted).count) bottom=\(bottom.frame)")
        }

        do {
            let session = Session(config: threeRows())
            defer { session.close() }
            try session.show()
            let mounted = try mounted(session)
            scrollToBottom(mounted)
            let writes = textFields(placeholder: "Write", in: mounted)
            let heard = textFields(placeholder: "When Dot hears, comma separated", in: mounted)
            let removes = removeProxies(in: mounted)
            XCTAssertEqual(writes.count, 3)
            XCTAssertEqual(heard.count, 3)
            XCTAssertEqual(removes.count, 3)

            for index in 0..<3 {
                let writeFrame = frameInHosting(writes[index], mounted)
                let heardFrame = frameInHosting(heard[index], mounted)
                let removeFrame = removes[index].frame
                XCTAssertEqual(writeFrame.midY, heardFrame.midY, accuracy: 2, "row \(index + 1) fields are on different lines")
                XCTAssertEqual(writeFrame.midY, removeFrame.midY, accuracy: 2, "row \(index + 1) remove control is off its line")
                XCTAssertLessThan(writeFrame.minX, heardFrame.minX, "row \(index + 1) drew Write after When Dot hears")
                XCTAssertLessThan(heardFrame.minX, removeFrame.minX, "row \(index + 1) drew the remove control before When Dot hears")
            }
            let rowBottoms = writes.map { frameInHosting($0, mounted).maxY }
                + heard.map { frameInHosting($0, mounted).maxY }
                + removes.map(\.frame.maxY)
            let bottom = try XCTUnwrap(
                keyProxies(in: mounted).max { $0.frame.maxY < $1.frame.maxY },
                "the Words section drew no Add word button"
            )
            let pitch = frameInHosting(writes[2], mounted).minY - frameInHosting(writes[1], mounted).minY
            let addedByRows = bottom.frame.minY - emptyBottomY
            let headerAllowance = addedByRows - 3 * pitch
            print("WORDS-LAYOUT rows=3 proxies=\(keyProxies(in: mounted).count) bottom=\(bottom.frame) rowMaxY=\(rowBottoms.max() ?? 0) addedByRows=\(addedByRows) pitch=\(pitch) headerAllowance=\(headerAllowance)")
            XCTAssertGreaterThan(
                bottom.frame.minY,
                rowBottoms.max() ?? 0,
                "Add word was not drawn below the correction rows"
            )
            XCTAssertGreaterThan(
                headerAllowance,
                20,
                "three rows did not add a header row above the fields: rows added \(addedByRows) pt, three row pitches are \(3 * pitch) pt"
            )
        }
    }

    /// The explanation comes first, the column labels exist only when rows
    /// exist, the labels align with the field columns using the existing
    /// caption face, and the fields carry the review's accessibility names.
    func testWordsSectionLayoutAndLabelsInSource() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/Dot/SettingsView.swift"),
            encoding: .utf8
        )
        let sectionStart = try XCTUnwrap(source.range(of: "    private var wordsSection: some View {"))
        let sectionEnd = try XCTUnwrap(
            source.range(of: "    private var historyLimitRow: some View {", range: sectionStart.upperBound..<source.endIndex)
        )
        let section = String(source[sectionStart.lowerBound..<sectionEnd.lowerBound])

        let explanation = try XCTUnwrap(section.range(of: "\"Fix words Dot mishears\""))
        let subtitle = try XCTUnwrap(section.range(of: "subtitle: SettingsExplanation.wordsSubtitle"))
        let help = try XCTUnwrap(section.range(of: "help: SettingsExplanation.wordsHelp"))
        let rowsGuard = try XCTUnwrap(section.range(of: "if !config.wordReplacements.isEmpty {"))
        let headers = try XCTUnwrap(section.range(of: "wordsColumnHeaders"))
        let rowFields = try XCTUnwrap(section.range(of: "ForEach(Array(config.wordReplacements.enumerated())"))
        let addWord = try XCTUnwrap(section.range(of: "Button(\"Add word\")"))
        XCTAssertLessThan(explanation.lowerBound, subtitle.lowerBound)
        XCTAssertLessThan(subtitle.lowerBound, help.lowerBound)
        XCTAssertLessThan(help.lowerBound, rowsGuard.lowerBound, "the column header guard came before the explanation")
        XCTAssertLessThan(rowsGuard.lowerBound, headers.lowerBound, "the column headers were not inside the rows guard")
        XCTAssertLessThan(headers.lowerBound, rowFields.lowerBound, "the column headers came after the fields")
        XCTAssertLessThan(rowFields.lowerBound, addWord.lowerBound, "Add word came before the rows")

        for label in [
            ".accessibilityLabel(\"Write, correction \\(index + 1)\")",
            ".accessibilityLabel(\"When Dot hears, correction \\(index + 1)\")",
            "AppRemoveButton(\"Remove correction \\(index + 1)\")",
        ] {
            XCTAssertTrue(section.contains(label), "the Words section is missing \(label)")
        }
        XCTAssertFalse(section.contains("Write, word "), "a field kept its old accessibility name")
        XCTAssertFalse(section.contains("When Dot hears, word "), "a field kept its old accessibility name")

        let headerStart = try XCTUnwrap(source.range(of: "    private var wordsColumnHeaders: some View {"))
        let headerEnd = try XCTUnwrap(
            source.range(of: "\n    }\n", range: headerStart.upperBound..<source.endIndex)
        )
        let header = String(source[headerStart.lowerBound..<headerEnd.lowerBound])
        XCTAssertTrue(header.contains("Text(\"Write\")"))
        XCTAssertTrue(header.contains("Text(\"When Dot hears\")"))
        XCTAssertTrue(header.contains(".font(DotType.tabularFont(11, .medium))"))
        XCTAssertTrue(header.contains(".foregroundStyle(DotTheme.ink2)"))
        XCTAssertTrue(header.contains(".padding(.leading, 9)"))
        XCTAssertTrue(header.contains(".frame(width: 150, alignment: .leading)"))
        XCTAssertTrue(header.contains(".frame(maxWidth: .infinity, alignment: .leading)"))
        XCTAssertTrue(header.contains("Color.clear"))
        XCTAssertTrue(header.contains(".frame(width: 22, height: 22)"))
        XCTAssertTrue(header.contains("HStack(spacing: 10)"), "the header does not use the row's column spacing")

        let buttonStart = try XCTUnwrap(source.range(of: "private struct AppRemoveButton: View {"))
        let buttonEnd = try XCTUnwrap(
            source.range(of: "\n}\n", range: buttonStart.upperBound..<source.endIndex)
        )
        let button = String(source[buttonStart.lowerBound..<buttonEnd.lowerBound])
        XCTAssertTrue(button.contains("init(_ label: String = \"Remove\""), "the remove label does not default to Remove")
        XCTAssertTrue(button.contains(".accessibilityLabel(label)"))
        XCTAssertTrue(
            source.contains("AppRemoveButton {"),
            "another caller no longer uses the default Remove label"
        )
    }
}
