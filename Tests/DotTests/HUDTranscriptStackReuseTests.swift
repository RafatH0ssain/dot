import AppKit
import DotCore
import SwiftUI
import XCTest
@testable import Dot

/// The island keeps one transcript text stack and hands it from card to card.
/// Each test leaves one piece of a card's state on the stack, takes the card
/// away, shows the next one, and checks that the piece did not come along.
@MainActor
final class HUDTranscriptStackReuseTests: XCTestCase {
    private let size = CGSize(width: 480, height: 200)
    private static let long = (0 ..< 80).map { "Line \($0) of a long take." }.joined(separator: " ")
    private static let next = (0 ..< 60).map { "Next \($0) words of another take." }.joined(separator: " ")

    private final class Calls {
        var begun: [InlineEditTarget] = []
        var ended: [InlineEditTarget] = []
        var updates: [(InlineEditTarget, String)] = []
    }

    @MainActor
    private struct Rig {
        let window: OffscreenWindow
        let host: NSHostingView<AnyView>
        let pool: HUDTranscriptStackPool

        func settle(runLoop: Bool = true) {
            host.layoutSubtreeIfNeeded()
            if runLoop {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }

        func show(
            _ text: String,
            target: InlineEditTarget = .original(transcript: 1),
            calls: Calls = Calls(),
            allowsEditing: Bool = true,
            runLoop: Bool = true
        ) {
            host.rootView = AnyView(HUDInlineTranscriptView(
                target: target,
                text: text,
                isEditing: false,
                usesSystemInk: false,
                onBeginEditing: { target in
                    calls.begun.append(target)
                    return allowsEditing
                },
                canEdit: { _ in allowsEditing },
                onEndEditing: { calls.ended.append($0) },
                onUpdateText: { calls.updates.append(($0, $1)) },
                stackPool: pool
            ).frame(width: 400, height: 120))
            settle(runLoop: runLoop)
        }

        /// Takes the card away, so its representable is dismantled.
        func clear() {
            host.rootView = AnyView(Color.clear.frame(width: 400, height: 120))
            settle()
        }

        func stack() throws -> (NSScrollView, HUDTranscriptNSTextView) {
            let scroll = try XCTUnwrap(Self.views(in: host).compactMap { $0 as? NSScrollView }.first, "no transcript on screen")
            let text = try XCTUnwrap(scroll.documentView as? HUDTranscriptNSTextView)
            return (scroll, text)
        }

        static func views(in root: NSView) -> [NSView] {
            root.subviews + root.subviews.flatMap { views(in: $0) }
        }
    }

    private func makeRig() -> Rig {
        let window = OffscreenWindow(size: size)
        let host = NSHostingView(rootView: AnyView(Color.clear.frame(width: 400, height: 120)))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        let rig = Rig(window: window, host: host, pool: HUDTranscriptStackPool())
        addTeardownBlock { @MainActor in window.close() }
        return rig
    }

    // MARK: - Reuse itself

    func testTheNextCardTakesTheKeptStack() throws {
        let rig = makeRig()
        rig.show(Self.long)
        let (firstScroll, firstText) = try rig.stack()
        rig.clear()
        XCTAssertNil(firstScroll.superview, "the dismantled card left its stack in the window")
        rig.show(Self.next)
        let (scroll, text) = try rig.stack()
        XCTAssertTrue(scroll === firstScroll, "the next card built a new scroll view")
        XCTAssertTrue(text === firstText, "the next card built a new text view")
        XCTAssertEqual(rig.pool.debugReuses, 1)
        XCTAssertTrue(text.isSelectable, "the reused text cannot be selected")
        XCTAssertTrue(text.isEditable, "the reused text cannot be edited")
    }

    /// A second transcript that appears while the kept one is still on screen
    /// gets a stack of its own, so the outgoing card keeps its words.
    func testASecondCardOnScreenAtOnceGetsItsOwnStack() throws {
        let rig = makeRig()
        let calls = Calls()
        rig.host.rootView = AnyView(VStack {
            HUDInlineTranscriptView(
                target: .original(transcript: 1), text: "outgoing", isEditing: false, usesSystemInk: false,
                onBeginEditing: { _ in true }, canEdit: { _ in true }, onEndEditing: { calls.ended.append($0) },
                onUpdateText: { _, _ in }, stackPool: rig.pool
            ).frame(width: 400, height: 50)
            HUDInlineTranscriptView(
                target: .version(take: 1, id: 2), text: "incoming", isEditing: false, usesSystemInk: false,
                onBeginEditing: { _ in true }, canEdit: { _ in true }, onEndEditing: { calls.ended.append($0) },
                onUpdateText: { _, _ in }, stackPool: rig.pool
            ).frame(width: 400, height: 50)
        })
        rig.settle()
        let texts = Rig.views(in: rig.host).compactMap { $0 as? HUDTranscriptNSTextView }
        XCTAssertEqual(texts.count, 2)
        XCTAssertEqual(Set(texts.map(\.string)), ["outgoing", "incoming"])
        XCTAssertFalse(texts[0] === texts[1])
    }

    // MARK: - One test per reset

    func testTheReusedStackHoldsOnlyTheNewText() throws {
        let rig = makeRig()
        rig.show(Self.long)
        rig.clear()
        rig.show("Short.")
        let (_, text) = try rig.stack()
        XCTAssertEqual(text.string, "Short.", "the reused stack kept the previous card's words")
        XCTAssertEqual(text.textStorage?.length, ("Short." as NSString).length)
    }

    func testTheReusedStackHasNoSelectionFromTheLastCard() throws {
        let rig = makeRig()
        rig.show(Self.long)
        let (_, first) = try rig.stack()
        first.setSelectedRange(NSRange(location: 40, length: 12))
        XCTAssertEqual(first.selectedRange(), NSRange(location: 40, length: 12), "the selection did not take")
        rig.clear()
        rig.show(Self.next)
        let (_, text) = try rig.stack()

        // A stack built for the same words is the reference.
        let fresh = makeRig()
        fresh.host.rootView = AnyView(HUDInlineTranscriptView(
            target: .original(transcript: 1), text: Self.next, isEditing: false, usesSystemInk: false,
            onBeginEditing: { _ in true }, canEdit: { _ in true }, onEndEditing: { _ in },
            onUpdateText: { _, _ in }
        ).frame(width: 400, height: 120))
        fresh.settle()
        let (_, reference) = try fresh.stack()
        XCTAssertNotEqual(text.selectedRange(), NSRange(location: 40, length: 12), "the last card's selection came along")
        XCTAssertEqual(text.selectedRange(), reference.selectedRange(), "the reused stack's selection is not a new stack's")
    }

    func testTheReusedStackHasNoUndoFromTheLastCard() throws {
        let rig = makeRig()
        rig.show(Self.long)
        let (_, first) = try rig.stack()
        let undo = try XCTUnwrap(first.undoManager, "the text view has no undo manager in its window")
        let storage = try XCTUnwrap(first.textStorage)
        undo.registerUndo(withTarget: storage) { storage in
            storage.setAttributedString(NSAttributedString(string: "an edit from the last card"))
        }
        XCTAssertTrue(undo.canUndo, "the undo did not register")
        rig.clear()
        rig.show(Self.next)
        let (_, text) = try rig.stack()
        if let manager = text.undoManager, manager.canUndo {
            manager.undo()
        }
        XCTAssertEqual(text.string, Self.next, "undo put the last card's edit into this one")
    }

    func testTheReusedStackOpensOnItsFirstLine() throws {
        let rig = makeRig()
        rig.show(Self.long)
        let (firstScroll, first) = try rig.stack()
        let bottom = first.frame.height - firstScroll.contentView.bounds.height
        XCTAssertGreaterThan(bottom, 40, "the body does not overflow, so the test proves nothing")
        firstScroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        firstScroll.reflectScrolledClipView(firstScroll.contentView)
        rig.clear()
        // The first frame of the next card is drawn before any queued work runs.
        rig.show(Self.next, runLoop: false)
        let (scroll, _) = try rig.stack()
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 0, accuracy: 0.5, "the next card opened where the last was scrolled")
    }

    func testTheReusedStackIsNotFocused() throws {
        let rig = makeRig()
        rig.show(Self.long)
        let (_, first) = try rig.stack()
        XCTAssertTrue(rig.window.makeFirstResponder(first))
        XCTAssertTrue(rig.window.firstResponder === first)
        rig.clear()
        XCTAssertFalse(rig.window.firstResponder === first, "the dismantled card's text kept the focus")
        rig.show(Self.next)
        XCTAssertFalse(rig.window.firstResponder === first, "the next card opened focused")
    }

    func testTheReusedStackIsEditableAfterARefusedEdit() throws {
        let rig = makeRig()
        rig.show(Self.long, allowsEditing: false)
        let (_, first) = try rig.stack()
        XCTAssertFalse(first.beginEditingIfAllowed())
        XCTAssertFalse(first.isEditable, "the refusal did not lock the field")
        rig.clear()
        rig.show(Self.next)
        let (_, text) = try rig.stack()
        XCTAssertTrue(text.isEditable, "the last card's refusal locked the next card")
    }

    func testTheReusedStackHasNoCompositionFromTheLastCard() throws {
        let rig = makeRig()
        rig.show(Self.long)
        let (_, first) = try rig.stack()
        XCTAssertTrue(rig.window.makeFirstResponder(first))
        first.setSelectedRange(NSRange(location: 4, length: 0))
        first.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(first.hasMarkedText(), "the composition did not start")
        rig.clear()
        rig.show(Self.next)
        let (_, text) = try rig.stack()
        XCTAssertFalse(text.hasMarkedText(), "the last card's composition came along")
        XCTAssertEqual(text.string, Self.next)
    }

    func testTheReusedStackTalksToTheNewCard() throws {
        let rig = makeRig()
        let old = Calls()
        rig.show(Self.long, target: .original(transcript: 1), calls: old)
        rig.clear()
        let new = Calls()
        rig.show(Self.next, target: .version(take: 2, id: 3), calls: new)
        let (_, text) = try rig.stack()

        XCTAssertTrue(text.beginEditingIfAllowed())
        XCTAssertEqual(new.begun, [.version(take: 2, id: 3)], "the click did not reach the new card")
        XCTAssertTrue(old.begun.isEmpty, "the click reached the old card")

        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.insertText("Edited ", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(new.updates.last?.0, .version(take: 2, id: 3), "the edit did not reach the new card")
        XCTAssertEqual(new.updates.last?.1, "Edited " + Self.next)
        XCTAssertTrue(old.updates.isEmpty, "the edit reached the old card")

        text.onFinishEditing?()
        XCTAssertEqual(new.ended, [.version(take: 2, id: 3)])
        XCTAssertTrue(old.ended.isEmpty)
    }

    func testTheReusedStackHasNoFindBarFromTheLastCard() throws {
        let rig = makeRig()
        rig.show(Self.long)
        let (firstScroll, _) = try rig.stack()
        firstScroll.isFindBarVisible = true
        XCTAssertTrue(firstScroll.isFindBarVisible, "the find bar did not show")
        rig.clear()
        rig.show(Self.next)
        let (scroll, _) = try rig.stack()
        XCTAssertFalse(scroll.isFindBarVisible, "the last card's find bar came along")
    }

    // MARK: - The island

    /// Laid out at the width the card is heading for, the text still fits the
    /// body exactly once the card has settled: on the original and on a
    /// finished version.
    func testTheSettledTextIsAsWideAsTheBody() throws {
        _ = NSApplication.shared
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.showTranscript(text: HUDPreview.longTranscript, delivery: .pasted, elapsed: "0:12", destination: "Notes")
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        func check(_ label: String) throws {
            let texts = Rig.views(in: hud.debugRootView).compactMap { $0 as? HUDTranscriptNSTextView }
            let text = try XCTUnwrap(texts.last, "no text on the \(label)")
            let scroll = try XCTUnwrap(text.enclosingScrollView)
            XCTAssertEqual(text.frame.width, scroll.contentView.bounds.width, accuracy: 0.5, "the \(label) text is not as wide as its body")
            let container = try XCTUnwrap(text.textContainer)
            XCTAssertEqual(
                container.containerSize.width,
                scroll.contentView.bounds.width - text.textContainerInset.width * 2,
                accuracy: 0.5,
                "the \(label) text wraps at a width other than its body's"
            )
        }
        try check("original")
        var card = RewriteCard(original: HUDPreview.longTranscript, choices: RewriteStyle.builtIns, destination: "Notes")
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        hud.setRewrite(card)
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        try check("version")
    }

    /// One island keeps one stack across takes.
    func testTheIslandKeepsOneStackAcrossTakes() throws {
        _ = NSApplication.shared
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        let pool = hud.debugModel.transcriptStacks
        hud.showTranscript(text: "The first take.", delivery: .pasted, elapsed: "0:03", destination: "Notes")
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        let first = try XCTUnwrap(pool.debugStack, "the first card kept no stack")
        hud.showRecording(elapsed: "0:00")
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        XCTAssertNil(first.superview, "the recording card still holds the transcript")
        hud.showTranscript(text: "The second take.", delivery: .pasted, elapsed: "0:04", destination: "Notes")
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        XCTAssertTrue(pool.debugStack === first, "the island built a second kept stack")
        XCTAssertEqual(pool.debugReuses, 1, "the second card did not take the kept stack")
        XCTAssertNotNil(first.superview, "the kept stack is not on the second card")
        XCTAssertEqual((first.documentView as? NSTextView)?.string, "The second take.")
    }
}
