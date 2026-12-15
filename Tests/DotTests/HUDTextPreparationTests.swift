import AppKit
import DotCore
import XCTest
@testable import Dot

/// How many times one transcript card measures and lays out its text: the
/// card height, the text storage, the layout and the fit, for the first card
/// of an island (a new text stack) and for the next one (the kept stack).
@MainActor
final class HUDTextPreparationTests: XCTestCase {
    struct Counts: Equatable, CustomStringConvertible {
        var heightMeasurements = 0
        var heightMemoHits = 0
        var storageReplacements = 0
        var ensureLayouts = 0
        var sizeToFits = 0

        @MainActor
        static func read() -> Counts {
            Counts(
                heightMeasurements: HUDTextPreparation.heightMeasurements,
                heightMemoHits: HUDTextPreparation.heightMemoHits,
                storageReplacements: HUDTextPreparation.storageReplacements,
                ensureLayouts: HUDTextPreparation.ensureLayouts,
                sizeToFits: HUDTextPreparation.sizeToFits
            )
        }

        var description: String {
            "measure \(heightMeasurements) memo \(heightMemoHits) storage \(storageReplacements) "
                + "ensureLayout \(ensureLayouts) sizeToFit \(sizeToFits)"
        }
    }

    // Texts no other test shows: the card height of the last text measured
    // is kept for the whole process, so a shared text would be answered from
    // another test's measurement.
    private static let first = (0 ..< 14).map { "The first take says \($0) things about the plan." }.joined(separator: " ")
    private static let second = (0 ..< 11).map { "The second take adds \($0) points to the notes." }.joined(separator: " ")
    private static let overflowing = (0 ..< 16).map { "A long take keeps \($0) lines past the edge." }.joined(separator: " ")

    @MainActor
    private final class LayoutCompletions: NSObject, @preconcurrency NSLayoutManagerDelegate {
        var count = 0
        func layoutManager(
            _ layoutManager: NSLayoutManager,
            didCompleteLayoutFor textContainer: NSTextContainer?,
            atEnd layoutFinishedFlag: Bool
        ) {
            count += 1
        }
    }

    private func makeIsland() -> HUD {
        _ = NSApplication.shared
        XCTAssertTrue(FontFixture.register())
        let hud = HUD(offscreen: true)
        hud.material = .black
        hud.debugSetReduceMotion(false)
        return hud
    }

    /// Shows a card the way the app does (the card, then the styles from the
    /// runner) and lets the size spring finish.
    private func show(_ text: String, on hud: HUD) {
        hud.showTranscript(text: text, delivery: .pasted, elapsed: "0:09", destination: "Notes")
        hud.setRewrite(RewriteCard(original: text, choices: RewriteStyle.builtIns, destination: "Notes"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
    }

    private func keptStack(of hud: HUD) throws -> (NSScrollView, NSTextView) {
        let scroll = try XCTUnwrap(hud.debugModel.transcriptStacks.debugStack, "the island kept no stack")
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        return (scroll, text)
    }

    /// A card measures its height once, replaces its text once, and lays the
    /// text out at most twice: once with the new words, and once more only if
    /// a legacy scroller appears beside them and narrows the body. The card's
    /// width spring and the clip view's frame changes add no pass.
    func testEachCardPreparesItsTextOnce() throws {
        let hud = makeIsland()
        defer { hud.hide() }
        hud.showRecording(elapsed: "0:00")
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        HUDTextPreparation.reset()
        show(Self.first, on: hud)
        let first = Counts.read()

        hud.showRecording(elapsed: "0:00")
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        hud.showTranscribing()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let (_, text) = try keptStack(of: hud)
        let completions = LayoutCompletions()
        text.layoutManager?.delegate = completions
        defer { text.layoutManager?.delegate = nil }
        HUDTextPreparation.reset()
        show(Self.second, on: hud)
        let kept = Counts.read()
        XCTAssertEqual(text.string, Self.second, "the second card did not use the kept stack")

        let style = NSScroller.preferredScrollerStyle == .legacy ? "legacy" : "overlay"
        print("TEXT_PREP scrollers \(style) first card: \(first)")
        print("TEXT_PREP scrollers \(style) kept stack: \(kept), layouts completed \(completions.count)")
        XCTAssertLessThanOrEqual(completions.count, 2, "the kept stack laid the second card out \(completions.count) times")
        for (label, counts) in [("first card", first), ("kept stack", kept)] {
            XCTAssertEqual(counts.heightMeasurements, 1, "the \(label) measured its height more than once: \(counts)")
            XCTAssertEqual(counts.storageReplacements, 1, "the \(label) replaced its text more than once: \(counts)")
            XCTAssertLessThanOrEqual(counts.ensureLayouts, 2, "the \(label) laid its text out again: \(counts)")
            XCTAssertLessThanOrEqual(counts.sizeToFits, 2, "the \(label) fitted its text again: \(counts)")
        }
    }

    /// With a legacy scroller beside the text, the body is the scroller's
    /// width narrower than the card. The text wraps at the body's width, as a
    /// card without a destination does, and frame changes like the spring's
    /// lay nothing out again.
    func testALegacyScrollerNarrowsTheTextOnceAndFramesAddNoPass() throws {
        let hud = makeIsland()
        defer { hud.hide() }
        show(Self.overflowing, on: hud)
        let (scroll, text) = try keptStack(of: hud)
        scroll.scrollerStyle = .legacy
        scroll.tile()
        scroll.needsLayout = true
        scroll.layoutSubtreeIfNeeded()
        let scroller = try XCTUnwrap(scroll.verticalScroller)
        XCTAssertFalse(scroller.isHidden, "the transcript does not overflow, so no scroller shows beside it")
        XCTAssertLessThan(scroll.contentView.frame.width, scroll.bounds.width - 10, "the legacy scroller took no width")

        HUDTextPreparation.reset()
        let size = scroll.frame.size
        for step in 0 ..< 12 {
            scroll.setFrameSize(NSSize(
                width: size.width - CGFloat(step % 3) * 0.3,
                height: size.height - CGFloat(step) * 0.25
            ))
            scroll.layoutSubtreeIfNeeded()
        }
        scroll.setFrameSize(size)
        scroll.layoutSubtreeIfNeeded()
        let counts = Counts.read()
        print("TEXT_PREP legacy frames: \(counts)")
        XCTAssertEqual(counts.ensureLayouts, 0, "frame changes laid the text out again: \(counts)")
        XCTAssertEqual(counts.sizeToFits, 0, "frame changes fitted the text again: \(counts)")

        let container = try XCTUnwrap(text.textContainer)
        let lineWidth = container.containerSize.width + text.textContainerInset.width * 2
        XCTAssertEqual(
            lineWidth,
            scroll.contentView.frame.width,
            accuracy: 0.5,
            "the text wraps at \(lineWidth) pt beside a body \(scroll.contentView.frame.width) pt wide"
        )

        // An overlay scroller floats over the text: the body has the card's
        // whole width again, and the text is laid out once for it.
        HUDTextPreparation.reset()
        scroll.scrollerStyle = .overlay
        scroll.tile()
        scroll.needsLayout = true
        scroll.layoutSubtreeIfNeeded()
        let overlay = Counts.read()
        XCTAssertEqual(scroll.contentView.frame.width, scroll.bounds.width, accuracy: 0.5, "an overlay scroller took width")
        let overlayWidth = container.containerSize.width + text.textContainerInset.width * 2
        XCTAssertEqual(
            overlayWidth,
            scroll.contentView.frame.width,
            accuracy: 0.5,
            "the text wraps at \(overlayWidth) pt in a body \(scroll.contentView.frame.width) pt wide"
        )
        XCTAssertEqual(overlay.ensureLayouts, 1, "the overlay scroller did not lay the text out exactly once: \(overlay)")
    }
}
