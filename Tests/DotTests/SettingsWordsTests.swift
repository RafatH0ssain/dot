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
        func mouseEvent(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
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
        }
        let down = try mouseEvent(.leftMouseDown)
        let up = try mouseEvent(.leftMouseUp)
        // A text field's mouseDown runs a tracking loop that takes the mouse-up
        // from the event queue, while a control that does not track leaves it
        // queued, so the helper queues the up first and delivers it itself when
        // nobody took it.
        NSApplication.shared.postEvent(up, atStart: false)
        mounted.window.sendEvent(down)
        if let queued = NSApplication.shared.nextEvent(
            matching: .leftMouseUp,
            until: .distantPast,
            inMode: .default,
            dequeue: true
        ) {
            mounted.window.sendEvent(queued)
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


    private struct SettleOutcome {
        let reached: Bool
        let elapsed: TimeInterval
        let polls: Int
    }

    /// Polls every ~16 ms until the condition holds or the deadline passes.
    @discardableResult
    private func settle(
        deadline: TimeInterval = 2.0,
        _ condition: () -> Bool
    ) -> SettleOutcome {
        let start = CACurrentMediaTime()
        var polls = 0
        while true {
            polls += 1
            if condition() {
                return SettleOutcome(reached: true, elapsed: CACurrentMediaTime() - start, polls: polls)
            }
            let elapsed = CACurrentMediaTime() - start
            if elapsed >= deadline {
                return SettleOutcome(reached: false, elapsed: elapsed, polls: polls)
            }
            pump(0.016)
        }
    }

    private func sendKey(
        _ character: String,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags = [],
        to window: NSWindow
    ) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: character,
                charactersIgnoringModifiers: character.lowercased(),
                isARepeat: false,
                keyCode: keyCode
            ))
            window.sendEvent(event)
        }
    }

    private func addWordProxy(in mounted: Mounted) throws -> NSView {
        try XCTUnwrap(
            keyProxies(in: mounted).max { $0.frame.maxY < $1.frame.maxY },
            "the General page drew no Add word button"
        )
    }

    /// Clicking Add word draws a new row and moves keyboard focus to its Write
    /// field within the settle window, the way #85 settles a page update.
    func testAddWordDrawsANewRowAndFocusesItsWriteField() throws {
        let session = Session(config: .default)
        defer { session.close() }
        try session.show()
        let mounted = try mounted(session)
        scrollToBottom(mounted)
        XCTAssertEqual(session.store.config.wordReplacements.count, 0)

        let add = try addWordProxy(in: mounted)
        try sendClick(mounted, at: CGPoint(x: add.frame.midX, y: add.frame.midY))
        var observedField: NSTextField?
        var observedEditor: NSTextView?
        let outcome = settle {
            mounted.container.layoutSubtreeIfNeeded()
            let writes = textFields(placeholder: "Write", in: mounted)
            guard writes.count == 1, session.store.config.wordReplacements.count == 1 else { return false }
            let field = writes[0]
            guard let current = field.currentEditor() as? NSTextView,
                  mounted.window.firstResponder === current
            else { return false }
            observedField = field
            observedEditor = current
            return true
        }
        print("WORDS-ADD drawn=\(observedField != nil) focused=\(observedEditor != nil) rows=\(session.store.config.wordReplacements.count) elapsed_ms=\(Int((outcome.elapsed * 1000).rounded())) polls=\(outcome.polls) reached=\(outcome.reached)")
        XCTAssertTrue(outcome.reached, "Add word drew no focused Write field within 2 s: rows=\(session.store.config.wordReplacements.count), fields=\(textFields(placeholder: "Write", in: mounted).count), firstResponder=\(String(describing: mounted.window.firstResponder))")
        let field = try XCTUnwrap(observedField)
        let fieldEditor = try XCTUnwrap(observedEditor)
        XCTAssertEqual(field.stringValue, "", "the new row's Write field did not start empty")
        XCTAssertTrue(mounted.window.firstResponder === fieldEditor, "the new row's Write field is not first responder")
    }

    /// Typing Anand with real key events reaches the field, the store and
    /// leaves the very same field editor first responder after every key.
    func testTypingAnandKeepsTheSameFieldEditorFirstResponderOnEveryKeystroke() throws {
        let session = Session(config: .default)
        defer { session.close() }
        try session.show()
        let mounted = try mounted(session)
        scrollToBottom(mounted)
        let add = try addWordProxy(in: mounted)
        try sendClick(mounted, at: CGPoint(x: add.frame.midX, y: add.frame.midY))
        let focused = settle {
            mounted.container.layoutSubtreeIfNeeded()
            let writes = textFields(placeholder: "Write", in: mounted)
            return writes.count == 1 && writes[0].currentEditor() != nil
                && mounted.window.firstResponder === writes[0].currentEditor()
        }
        XCTAssertTrue(focused.reached, "Add word did not focus the new Write field within 2 s")
        let writeField = try XCTUnwrap(textFields(placeholder: "Write", in: mounted).first)
        let editor = try XCTUnwrap(writeField.currentEditor() as? NSTextView, "the Write field has no field editor")
        let editorIdentity = ObjectIdentifier(editor)
        XCTAssertTrue(mounted.window.firstResponder === editor, "the Write field editor is not first responder before typing")

        let keys: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("A", 0, .shift),
            ("n", 45, []),
            ("a", 0, []),
            ("n", 45, []),
            ("d", 2, []),
        ]
        var typed = ""
        for (character, keyCode, flags) in keys {
            try sendKey(character, keyCode: keyCode, flags: flags, to: mounted.window)
            typed += character
            pump(0.05)
            mounted.container.layoutSubtreeIfNeeded()
            let currentEditor = writeField.currentEditor() as? NSTextView
            let first = mounted.window.firstResponder as? NSTextView
            print("WORDS-TYPE typed=\(typed) editor_same=\(currentEditor.map { ObjectIdentifier($0) == editorIdentity } ?? false) first_same=\(first.map { ObjectIdentifier($0) == editorIdentity } ?? false) field=\(writeField.stringValue) store=\(session.store.config.wordReplacements.map(\.write))")
            XCTAssertTrue(
                currentEditor === editor && first === editor,
                "typing \(typed) replaced the field editor or lost first responder: field editor=\(String(describing: currentEditor)), first responder=\(String(describing: first))"
            )
        }
        let stored = settle {
            session.store.config.wordReplacements.first?.write == "Anand"
        }
        print("WORDS-TYPE-FINAL field=\(writeField.stringValue) editor=\(editor.string) store=\(session.store.config.wordReplacements.map { "\($0.write)|\($0.heard)" }) reached=\(stored.reached) elapsed_ms=\(Int((stored.elapsed * 1000).rounded())) polls=\(stored.polls)")
        XCTAssertEqual(writeField.stringValue, "Anand", "the Write field did not show Anand")
        XCTAssertEqual(editor.string, "Anand", "the field editor did not hold Anand")
        XCTAssertTrue(stored.reached, "the store did not receive Anand")
        XCTAssertEqual(
            session.store.config.wordReplacements.first?.write,
            "Anand",
            "the store did not hold Anand"
        )
        XCTAssertTrue(mounted.window.firstResponder === editor, "the field editor lost first responder after typing Anand")
    }

    /// Closing Settings and reopening it draws the rows in the store, including
    /// changes written while it was closed.
    func testCloseAndReopenShowsTheStoredRows() throws {
        let session = Session(config: threeRows())
        defer { session.close() }
        try session.show()
        let first = try mounted(session)
        scrollToBottom(first)
        XCTAssertEqual(
            textFields(placeholder: "Write", in: first).map(\.stringValue),
            ["Alpha", "Beta", "Gamma"]
        )
        session.close()
        pump(0.2)
        session.store.config.wordReplacements = [
            WordReplacement(write: "Anand", heard: "anand"),
            WordReplacement(write: "Gamma", heard: "three"),
        ]
        try session.show()
        let reopened = try mounted(session)
        scrollToBottom(reopened)
        let writes = textFields(placeholder: "Write", in: reopened).map(\.stringValue)
        let heard = textFields(placeholder: "When Dot hears, comma separated", in: reopened).map(\.stringValue)
        print("WORDS-REOPEN writes=\(writes) heard=\(heard) store=\(session.store.config.wordReplacements.count)")
        XCTAssertEqual(writes, ["Anand", "Gamma"], "the reopened Settings did not draw the stored rows")
        XCTAssertEqual(heard, ["anand", "three"], "the reopened Settings did not draw the stored heard phrases")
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
    /// Tab moves through the Words fields in row order. With Full Keyboard
    /// Access off, the default setting, macOS leaves the remove and Add word
    /// buttons out of the loop, so the sequence is Write 1, When Dot hears 1,
    /// Write 2, When Dot hears 2, and the next Tab wraps to the first menu on
    /// the page. With the buttons in the loop the sequence would be Write 1,
    /// When Dot hears 1, Remove correction 1, Write 2, When Dot hears 2,
    /// Remove correction 2, Add word.
    func testTabMovesThroughTheWordsFieldsInRowOrder() throws {
        var config = DotConfig.default
        config.wordReplacements = [
            WordReplacement(write: "Alpha", heard: "one"),
            WordReplacement(write: "Beta", heard: "two"),
        ]
        let session = Session(config: config)
        defer { session.close() }
        try session.show()
        let mounted = try mounted(session)
        scrollToBottom(mounted)
        mounted.window.makeKey()
        defer { mounted.window.resignKey() }

        let writes = textFields(placeholder: "Write", in: mounted)
        let heard = textFields(placeholder: "When Dot hears, comma separated", in: mounted)
        let removes = removeProxies(in: mounted)
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(heard.count, 2)
        XCTAssertEqual(removes.count, 2)

        let writeFrame = frameInHosting(writes[0], mounted)
        try sendClick(mounted, at: CGPoint(x: writeFrame.midX, y: writeFrame.midY))
        pump(0.15)
        mounted.container.layoutSubtreeIfNeeded()
        XCTAssertTrue(
            mounted.window.firstResponder === writes[0].currentEditor(),
            "clicking Write 1 did not focus its field editor"
        )

        func tab() throws {
            try sendKey("\t", keyCode: 48, to: mounted.window)
            pump(0.08)
            mounted.container.layoutSubtreeIfNeeded()
        }
        func focused(_ fields: [NSTextField]) -> Int? {
            let responder = mounted.window.firstResponder
            return fields.firstIndex { $0.currentEditor() === responder }
        }
        func focusedFieldIndex() -> (write: Int?, heard: Int?) {
            (
                focused(textFields(placeholder: "Write", in: mounted)),
                focused(textFields(placeholder: "When Dot hears, comma separated", in: mounted))
            )
        }

        try tab()
        var active = focusedFieldIndex()
        XCTAssertNil(active.write, "Tab from Write 1 stayed on a Write field")
        XCTAssertEqual(active.heard, 0, "Tab from Write 1 did not focus When Dot hears 1")

        try tab()
        active = focusedFieldIndex()
        XCTAssertNil(active.heard, "Tab from When Dot hears 1 stayed on a When Dot hears field")
        XCTAssertEqual(active.write, 1, "Tab from When Dot hears 1 did not focus Write 2")

        try tab()
        active = focusedFieldIndex()
        XCTAssertNil(active.write, "Tab from Write 2 stayed on a Write field")
        XCTAssertEqual(active.heard, 1, "Tab from Write 2 did not focus When Dot hears 2")

        let fullKeyboardAccess = NSApplication.shared.isFullKeyboardAccessEnabled
        print(
            "WORDS-TAB fka=\(fullKeyboardAccess) write=\(String(describing: active.write)) heard=\(String(describing: active.heard))"
        )

        try tab()
        active = focusedFieldIndex()
        let responder = mounted.window.firstResponder
        let removesAfter = removeProxies(in: mounted)
        let addAfter = try addWordProxy(in: mounted)
        XCTAssertNotNil(responder, "Tab from When Dot hears 2 left no first responder")
        XCTAssertNil(active.write, "Tab from When Dot hears 2 focused a Write field")
        XCTAssertNil(active.heard, "Tab from When Dot hears 2 focused a When Dot hears field")
        XCTAssertFalse(
            removesAfter.contains { $0 === responder },
            "Tab from When Dot hears 2 focused a remove button while Full Keyboard Access is off"
        )
        XCTAssertFalse(
            responder === addAfter,
            "Tab from When Dot hears 2 focused Add word while Full Keyboard Access is off"
        )
        XCTAssertFalse(
            responder is NSTextView,
            "Tab from When Dot hears 2 did not leave the Words text fields"
        )
    }
}
