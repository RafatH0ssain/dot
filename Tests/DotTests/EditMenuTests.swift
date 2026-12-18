import AppKit
@testable import Dot
import SwiftUI
import XCTest

/// The standard text-editing shortcuts reach Dot's text fields through the Edit menu.
///
/// Every window here is a nonactivating panel placed off every display, so it
/// can take the keyboard without activating the test process or appearing on
/// screen. The field editor records a paste instead of reading the pasteboard,
/// the panel records a key-binding command nothing answers instead of letting
/// AppKit play the alert sound, and History copies into a list, so no test
/// touches the clipboard.
@MainActor
final class EditMenuTests: XCTestCase {
    private var savedMenu: NSMenu?
    private var panels: [KeyPanel] = []

    override func setUp() async throws {
        savedMenu = NSApplication.shared.mainMenu
    }

    override func tearDown() async throws {
        for panel in panels { panel.orderOut(nil); panel.close() }
        panels = []
        NSApp.mainMenu = savedMenu
    }

    /// Every standard editing shortcut names its action and goes to the first responder.
    func testTheEditMenuCarriesTheStandardTextShortcuts() {
        let items = EditMenu.makeMainMenu().items.compactMap(\.submenu).flatMap(\.items)
        let expected: [(key: String, modifiers: NSEvent.ModifierFlags, action: Selector)] = [
            ("x", .command, #selector(NSText.cut(_:))),
            ("c", .command, #selector(NSText.copy(_:))),
            ("v", .command, #selector(NSText.paste(_:))),
            ("a", .command, #selector(NSText.selectAll(_:))),
            ("z", .command, NSSelectorFromString("undo:")),
            ("z", [.command, .shift], NSSelectorFromString("redo:")),
        ]
        for shortcut in expected {
            let item = items.first {
                $0.keyEquivalent == shortcut.key && $0.keyEquivalentModifierMask == shortcut.modifiers
            }
            XCTAssertEqual(item?.action, shortcut.action, "no item for \(shortcut.modifiers) \(shortcut.key)")
            XCTAssertNil(item?.target, "\(shortcut.key) must go to the field being edited")
        }
        XCTAssertNil(
            items.first { $0.keyEquivalent == "q" || $0.keyEquivalent == "w" },
            "the menu must not add a way to quit Dot or close its windows by accident"
        )
    }

    /// Command-V pastes into a focused field only once the Edit menu is installed.
    ///
    /// Without the menu the same event reaches nothing, which is the defect: a
    /// key could be typed into the API key field but not pasted. The panel
    /// records the command nothing answers, so the test proves the same thing
    /// without the alert sound that command would otherwise have played.
    func testCommandVReachesTheFocusedFieldOnlyThroughTheEditMenu() throws {
        let (panel, editor) = focusedField()

        NSApp.mainMenu = nil
        NSApp.sendEvent(try commandKey("v", in: panel))
        XCTAssertEqual(editor.pastes, 0, "without an Edit menu Command-V should reach nothing")
        // With no menu item for the key, AppKit's key binding turns Command-V
        // into its no-op command, which falls to the panel and would answer
        // with the alert sound; the panel records it instead.
        XCTAssertEqual(
            panel.unhandledCommands,
            [NSSelectorFromString("noop:")],
            "Command-V should reach the panel as a command nothing answers"
        )

        NSApp.mainMenu = EditMenu.makeMainMenu()
        NSApp.sendEvent(try commandKey("v", in: panel))
        XCTAssertEqual(editor.pastes, 1, "Command-V did not paste into the focused field")
    }

    /// A view that handles a Command shortcut itself still receives it first.
    ///
    /// The shortcut recorder takes every Command combination the user presses;
    /// the Edit menu must not take Command-V or Command-Z away from it.
    func testAViewThatHandlesACommandShortcutItselfStillReceivesIt() throws {
        let (panel, editor) = focusedField()
        let capture = CapturingView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        panel.contentView?.addSubview(capture)
        XCTAssertTrue(panel.makeFirstResponder(capture))
        NSApp.mainMenu = EditMenu.makeMainMenu()

        NSApp.sendEvent(try commandKey("v", in: panel))
        NSApp.sendEvent(try commandKey("z", in: panel))

        XCTAssertEqual(capture.captured, ["v", "z"], "the menu took a shortcut the view handles")
        XCTAssertEqual(capture.menuActions, [], "the menu acted before the view could take the shortcut")
        XCTAssertEqual(editor.pastes, 0)
    }

    /// Command-C in the History list still copies the selected transcript.
    ///
    /// The Edit menu is offered Command-C before the list's own key handling,
    /// and a Copy item that nothing answers still swallows the shortcut, so the
    /// list has to answer Copy itself.
    func testCommandCInTheHistoryListStillCopiesTheSelectedTranscript() throws {
        FontFixture.register()
        let entries = (0..<4).map { "History transcript \($0)" }
        let copied = CopyLog()
        let size = CGSize(width: 620, height: 560)
        let host = NSHostingView(rootView: AnyView(
            HistoryView(
                history: entries,
                onCopy: { copied.texts.append($0) },
                onClear: {},
                onClose: {}
            )
            .environment(\.historyHeadless, true)
        ))
        host.frame = NSRect(origin: .zero, size: size)
        let panel = keyPanel(size: size)
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        CATransaction.flush()
        let table = try XCTUnwrap(
            allViews(in: host).first { $0 is HistoryTranscriptTableView } as? HistoryTranscriptTableView,
            "the History list has no table"
        )
        XCTAssertTrue(panel.makeFirstResponder(table))
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        XCTAssertEqual(table.selectedRow, 2)
        NSApp.mainMenu = EditMenu.makeMainMenu()

        NSApp.sendEvent(try commandKey("c", in: panel))

        XCTAssertEqual(copied.texts, [entries[2]], "Command-C did not copy the selected transcript")
    }

    /// Command-Z undoes typing in the prompt editor, and once the prompt is
    /// replaced from outside, as Reset does, it never undoes into the new text.
    ///
    /// Undo replays each edit at the range it was typed at. Replayed against a
    /// replaced prompt it would cut the new words apart, and the editor would
    /// save the result as the prompt.
    func testCommandZInThePromptEditorNeverUndoesIntoReplacedText() throws {
        FontFixture.register()
        let saved = TextBox("Original prompt")
        let size = CGSize(width: 420, height: 160)
        func editor() -> AnyView {
            AnyView(DotTextEditor(
                text: Binding(get: { saved.text }, set: { saved.text = $0 }),
                height: size.height,
                accessibilityLabel: "Prompt"
            ))
        }
        let host = NSHostingView(rootView: editor())
        host.frame = NSRect(origin: .zero, size: size)
        let panel = keyPanel(size: size)
        panel.contentView = host
        settle(host)
        let textView = try XCTUnwrap(DotTextEditor.scrollView(in: host)?.documentView as? NSTextView)
        XCTAssertTrue(panel.makeFirstResponder(textView))
        NSApp.mainMenu = EditMenu.makeMainMenu()

        type(" edited", into: textView)
        XCTAssertEqual(saved.text, "Original prompt edited")
        NSApp.sendEvent(try commandKey("z", in: panel))
        XCTAssertEqual(textView.string, "Original prompt", "Command-Z did not undo the typing")
        XCTAssertEqual(saved.text, "Original prompt", "the undone prompt was not saved")

        type(" again", into: textView)
        let length = (textView.string as NSString).length
        textView.setSelectedRange(NSRange(location: length - 3, length: 3))
        textView.delete(nil)
        XCTAssertEqual(saved.text, "Original prompt ag")
        endEvent()
        let reset = "A much longer prompt that was reset from outside"
        saved.text = reset
        host.rootView = editor()
        settle(host)
        XCTAssertEqual(textView.string, reset)

        try assertUndoIsUnavailable(in: panel)
        XCTAssertEqual(textView.string, reset, "the earlier edits came back after the prompt was replaced")
        XCTAssertEqual(saved.text, reset)
    }

    /// A prompt editor that takes another's place, as choosing another style
    /// does, starts with nothing to undo.
    ///
    /// Typing is registered with the window, so the window would otherwise keep
    /// the replaced editor's edits, and Command-Z in the new editor would act
    /// on a field that is gone.
    func testCommandZInANewPromptEditorNeverUndoesTheEditorItReplaced() throws {
        FontFixture.register()
        let first = TextBox("The first style's prompt")
        let second = TextBox("The second style's prompt")
        let size = CGSize(width: 420, height: 160)
        func editor(_ saved: TextBox, id: Int) -> AnyView {
            AnyView(DotTextEditor(
                text: Binding(get: { saved.text }, set: { saved.text = $0 }),
                height: size.height,
                accessibilityLabel: "Prompt"
            ).id(id))
        }
        let host = NSHostingView(rootView: editor(first, id: 1))
        host.frame = NSRect(origin: .zero, size: size)
        let panel = keyPanel(size: size)
        panel.contentView = host
        settle(host)
        let firstView = try XCTUnwrap(DotTextEditor.scrollView(in: host)?.documentView as? NSTextView)
        XCTAssertTrue(panel.makeFirstResponder(firstView))
        NSApp.mainMenu = EditMenu.makeMainMenu()
        type(" edited", into: firstView)
        XCTAssertEqual(first.text, "The first style's prompt edited")

        host.rootView = editor(second, id: 2)
        settle(host)
        let secondView = try XCTUnwrap(DotTextEditor.scrollView(in: host)?.documentView as? NSTextView)
        XCTAssertFalse(secondView === firstView, "the editor was kept, so the test proves nothing")
        XCTAssertTrue(panel.makeFirstResponder(secondView))
        XCTAssertEqual(panel.undoManager?.canUndo, false, "the replaced editor left its typing to undo")
        try assertUndoIsUnavailable(in: panel)

        XCTAssertEqual(first.text, "The first style's prompt edited", "the typing of the replaced editor came back")
        XCTAssertEqual(second.text, "The second style's prompt")
        XCTAssertEqual(secondView.string, "The second style's prompt")
    }

    /// Command-Z undoes typing in the island's editor, and once Dot redraws the
    /// text in a new ink or replaces it, as another version does, it never
    /// undoes into what is shown.
    ///
    /// Undo after a new ink would put back old characters in the old ink.
    func testCommandZInTheIslandEditorNeverUndoesIntoReplacedText() throws {
        FontFixture.register()
        let shown = TextBox("The first version.")
        let size = CGSize(width: 400, height: 120)
        func island(systemInk: Bool = true) -> AnyView {
            AnyView(HUDInlineTranscriptView(
                target: .version(take: 1, id: 1),
                text: shown.text,
                isEditing: true,
                usesSystemInk: systemInk,
                onBeginEditing: { _ in true },
                canEdit: { _ in true },
                onEndEditing: { _ in },
                onUpdateText: { _, text in shown.text = text }
            ).frame(width: size.width, height: size.height))
        }
        let host = NSHostingView(rootView: island(systemInk: false))
        host.frame = NSRect(origin: .zero, size: size)
        let panel = keyPanel(size: size)
        panel.contentView = host
        settle(host)
        let textView = try XCTUnwrap(
            allViews(in: host).first { $0 is HUDTranscriptNSTextView } as? HUDTranscriptNSTextView,
            "the island has no text view"
        )
        XCTAssertTrue(panel.makeFirstResponder(textView))
        NSApp.mainMenu = EditMenu.makeMainMenu()

        type(" Edited.", into: textView)
        XCTAssertEqual(shown.text, "The first version. Edited.")
        NSApp.sendEvent(try commandKey("z", in: panel))
        XCTAssertEqual(textView.string, "The first version.", "Command-Z did not undo the typing")

        type(" Edited.", into: textView)
        host.rootView = island(systemInk: true)
        settle(host)
        try assertUndoIsUnavailable(in: panel)
        XCTAssertEqual(textView.string, "The first version. Edited.", "the typing made in the old ink came back")

        type(" Again.", into: textView)
        let next = "A second version that is longer than the first."
        shown.text = next
        host.rootView = island()
        settle(host)
        XCTAssertEqual(textView.string, next)

        try assertUndoIsUnavailable(in: panel)
        XCTAssertEqual(textView.string, next, "the earlier typing came back into the replaced text")
    }

    /// Types at the end of the text the way a key press inserts it, then lets
    /// the run loop close the undo group, as it does after each event.
    private func type(_ text: String, into textView: NSTextView) {
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        endEvent()
    }

    /// Lets the run loop close the open undo group, as it does after each
    /// event. Both editors write their text back before the edit returns, so
    /// only the undo group waits on this pass.
    private func endEvent() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private func settle(_ host: NSView) {
        for _ in 0 ..< 3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// An off-screen panel that has the keyboard, the way a Settings window has it.
    private func keyPanel(size: CGSize, editor: RecordingFieldEditor? = nil) -> KeyPanel {
        let panel = KeyPanel(size: size, editor: editor)
        panels.append(panel)
        panel.orderFrontRegardless()
        panel.makeKey()
        XCTAssertTrue(panel.isKeyWindow, "the fixture could not make the panel key")
        return panel
    }

    /// A key panel whose text field is being edited with a recording field editor.
    private func focusedField() -> (KeyPanel, RecordingFieldEditor) {
        let editor = RecordingFieldEditor()
        editor.isFieldEditor = true
        let panel = keyPanel(size: CGSize(width: 320, height: 80), editor: editor)
        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 280, height: 24))
        panel.contentView?.addSubview(field)
        XCTAssertTrue(panel.makeFirstResponder(field))
        XCTAssertTrue(panel.firstResponder === editor, "the field is not being edited")
        return (panel, editor)
    }

    private func commandKey(_ key: String, in window: NSWindow) throws -> NSEvent {
        let keyCodes: [String: UInt16] = ["a": 0, "x": 7, "c": 8, "v": 9, "z": 6]
        return try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: key,
            charactersIgnoringModifiers: key,
            isARepeat: false,
            keyCode: try XCTUnwrap(keyCodes[key])
        ))
    }

    /// Asserts the Edit menu's Undo item has nothing to act on in this panel.
    ///
    /// Undo has no target, so AppKit validates it against the key panel's
    /// responder chain when its submenu updates: the panel answers `undo:` and
    /// reports whether its undo manager can undo. With an empty undo stack the
    /// item is disabled, and a Command-Z key equivalent that reached the menu
    /// would answer with the alert sound instead of an action. The test asks
    /// the menu for that state rather than pressing the key: it proves the
    /// Undo item validates as disabled and the panel has nothing to undo.
    private func assertUndoIsUnavailable(
        in panel: KeyPanel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertTrue(panel.isKeyWindow, "the panel does not have the keyboard", file: file, line: line)
        let undo = NSApp.mainMenu?.items
            .compactMap(\.submenu)
            .flatMap(\.items)
            .first { $0.action == NSSelectorFromString("undo:") }
        guard let undo else {
            XCTFail("the installed main menu has no Undo item", file: file, line: line)
            return
        }
        undo.menu?.update()
        XCTAssertFalse(undo.isEnabled, "Undo is enabled with nothing to undo", file: file, line: line)
        let undoManager = try XCTUnwrap(panel.undoManager, "the panel has no undo manager", file: file, line: line)
        XCTAssertFalse(undoManager.canUndo, "the panel has typing to undo", file: file, line: line)
    }

    private func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }
}

/// The transcripts History handed to its copy action.
private final class CopyLog {
    var texts: [String] = []
}

/// The text a binding or a card holds outside the view that edits it.
private final class TextBox {
    var text: String

    init(_ text: String) {
        self.text = text
    }
}

/// A field editor that counts pastes instead of reading the pasteboard.
private final class RecordingFieldEditor: NSTextView {
    var pastes = 0

    override func paste(_ sender: Any?) {
        pastes += 1
    }
}

/// A nonactivating panel off every display that can take the keyboard.
///
/// A nonactivating panel becomes key without activating its app, which is how
/// the island takes the keyboard for inline edits; a test can therefore give
/// it the keyboard without taking focus from whatever the person is using.
///
/// A key-binding command that reaches the end of the responder chain is
/// recorded instead of left to AppKit, which answers it with the alert sound.
private final class KeyPanel: NSPanel {
    private let editor: RecordingFieldEditor?
    /// The commands the panel was asked for and nothing in the chain answered.
    private(set) var unhandledCommands: [Selector] = []

    init(size: CGSize, editor: RecordingFieldEditor?) {
        self.editor = editor
        super.init(
            contentRect: NSRect(origin: OffscreenWindow.origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        setFrameOrigin(OffscreenWindow.origin)
    }

    override var canBecomeKey: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        editor ?? super.fieldEditor(createFlag, for: object)
    }

    override func doCommand(by selector: Selector) {
        if !tryToPerform(selector, with: nil) {
            unhandledCommands.append(selector)
        }
    }
}

/// A view that takes every Command combination, as the shortcut recorder does.
///
/// It also answers Paste and Undo, so the Edit menu's items are enabled while
/// it has the keyboard: if the menu were offered the shortcut first, it would
/// act, and the test would see it.
private final class CapturingView: NSView {
    var captured: [String] = []
    var menuActions: [String] = []

    override var acceptsFirstResponder: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        captured.append(event.charactersIgnoringModifiers ?? "")
        return true
    }

    @objc func paste(_ sender: Any?) {
        menuActions.append("paste")
    }

    @objc func undo(_ sender: Any?) {
        menuActions.append("undo")
    }
}
