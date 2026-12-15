import AppKit
import DotCore
import XCTest
@testable import Dot

/// A stream hands the island a card for every delta. The island publishes the
/// draft at most once per display frame, at the start of the frame, and
/// publishes anything that is not a longer draft at once.
@MainActor
final class HUDRewriteDraftCoalescingTests: XCTestCase {
    private func streamingCard() -> RewriteCard {
        var card = RewriteCard(original: HUDPreview.transcript, choices: RewriteStyle.builtIns, destination: "Mail")
        card.phase = .rewriting(styleID: RewriteStyle.concise.id, title: RewriteStyle.concise.title)
        return card
    }

    /// An island on a transcript with a request running, whose frames the
    /// test drives.
    private func streamingIsland() -> (HUD, RewriteCard) {
        _ = NSApplication.shared
        let hud = HUD(offscreen: true)
        hud.showTranscript(text: HUDPreview.transcript, delivery: .pasted, elapsed: "0:07", destination: "Mail")
        hud.setRewrite(RewriteCard(original: HUDPreview.transcript, choices: RewriteStyle.builtIns, destination: "Mail"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        hud.debugStopRenderLoop()
        let card = streamingCard()
        hud.setRewrite(card)
        return (hud, card)
    }

    func testDeltasBetweenFramesArePublishedOnceAtTheNextFrame() {
        var (hud, card) = streamingIsland()
        defer { hud.hide() }
        XCTAssertEqual(hud.debugModel.rewrite, card, "the start of the request was held")
        let published = hud.debugRewritePublications
        var draft = ""
        for (index, word) in ["Dot", "records", "the", "microphone", "and"].enumerated() {
            draft += (index == 0 ? "" : " ") + word
            card.appendDraft(draft, at: 10 + Double(index) * 0.004)
            hud.setRewrite(card)
        }
        XCTAssertEqual(hud.debugRewritePublications, published, "a delta was published between frames")
        XCTAssertEqual(hud.debugModel.rewrite?.draft, "", "the model moved before the frame")

        hud.debugTick(now: CACurrentMediaTime())
        XCTAssertEqual(hud.debugRewritePublications, published + 1, "the frame did not publish the deltas exactly once")
        XCTAssertEqual(hud.debugModel.rewrite, card, "the frame did not publish the newest card")

        hud.debugTick(now: CACurrentMediaTime() + 1.0 / 60)
        XCTAssertEqual(hud.debugRewritePublications, published + 1, "a frame with no delta published again")
    }

    func testTheFinishedVersionIsPublishedAtOnce() {
        var (hud, card) = streamingIsland()
        defer { hud.hide() }
        card.appendDraft("Dot records", at: 10)
        hud.setRewrite(card)
        let published = hud.debugRewritePublications
        var done = card
        done.append(id: 1, style: .concise, text: "Dot records the microphone.")
        hud.setRewrite(done)
        XCTAssertEqual(hud.debugRewritePublications, published + 1, "the finished version waited for a frame")
        XCTAssertEqual(hud.debugModel.rewrite, done)

        hud.debugTick(now: CACurrentMediaTime())
        XCTAssertEqual(hud.debugModel.rewrite, done, "a held draft came back over the finished version")
        XCTAssertEqual(hud.debugRewritePublications, published + 1)
    }

    func testAHeldDraftDoesNotLandOnTheNextCard() {
        var (hud, card) = streamingIsland()
        defer { hud.hide() }
        card.appendDraft("Words for the last take", at: 10)
        hud.setRewrite(card)
        hud.showTranscript(text: "The next take.", delivery: .pasted, elapsed: "0:02", destination: "Notes")
        let next = hud.debugModel.rewrite
        hud.debugTick(now: CACurrentMediaTime())
        XCTAssertEqual(hud.debugModel.rewrite, next, "the last take's draft landed on the next card")
        XCTAssertNotEqual(hud.debugModel.rewrite?.draft, "Words for the last take")
    }

    func testOnlyALongerDraftOfTheSameRequestIsHeld() {
        var current = streamingCard()
        current.appendDraft("Dot", at: 1)
        var longer = current
        longer.appendDraft("Dot records", at: 1.01)
        XCTAssertTrue(HUD.extendsDraft(of: current, to: longer))

        var other = longer
        let style = RewriteStyle.builtIns.first { $0.id != RewriteStyle.concise.id }!
        other.phase = .rewriting(styleID: style.id, title: style.title)
        XCTAssertFalse(HUD.extendsDraft(of: current, to: other), "a different request was held")

        var noted = longer
        noted.note = "A note"
        XCTAssertFalse(HUD.extendsDraft(of: current, to: noted), "a note was held")

        var cleared = current
        cleared.clearDraft()
        XCTAssertFalse(HUD.extendsDraft(of: current, to: cleared), "a cleared draft was held")

        var done = longer
        done.append(id: 1, style: .concise, text: "Dot records.")
        XCTAssertFalse(HUD.extendsDraft(of: current, to: done), "the finished version was held")
    }
}
