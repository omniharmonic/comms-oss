import CommsClient
import CommsTestSupport
import Foundation
import OmniClient
import PrismModels
import PrismTransport
@testable import CommsCore
import XCTest

/// Omni in Comms (D9): `@Omni` is private, drafts need Approve & Send of the exact text after the
/// owner proves presence, Edit / Refine / Discard never send.
@MainActor
final class OmniStoreTests: XCTestCase {
    private let th = "th_o"

    private func make(presence: Bool = true) throws -> (OmniStore, FixtureBackend) {
        let backend = try FixtureBackend()
        backend.upsertThread(FixtureMessages.thread(id: th, title: "Alex"))
        backend.setSendEcho(.none)
        backend.omni.setAvailable(true)
        backend.omni.setDelay(.milliseconds(10))
        return (OmniStore(backend: backend, presence: FixedPresence(presence), pollInterval: .milliseconds(10), maxPolls: 50), backend)
    }

    func testAtOmniIsAnInstructionNotAMessage() {
        XCTAssertTrue(OmniStore.addressesOmni("@Omni say yes"))
        XCTAssertTrue(OmniStore.addressesOmni("@omni"))
        XCTAssertFalse(OmniStore.addressesOmni("@Omnibus is late"))
        XCTAssertFalse(OmniStore.addressesOmni("hi @Omni"))
        XCTAssertEqual(OmniStore.instruction(from: "@Omni, say yes to Thursday"), "say yes to Thursday")
        XCTAssertEqual(OmniStore.instruction(from: "draft a reply"), "draft a reply")
    }

    func testAskProducesADraftAndSendsNothing() async throws {
        let (store, backend) = try make()
        store.beginAsk(threadID: th, about: "$m1")
        XCTAssertTrue(store.omniComposer.contains(th))
        await store.ask(threadID: th, text: "@Omni say yes")
        XCTAssertFalse(store.omniComposer.contains(th), "the composer is back to messages")
        XCTAssertEqual(backend.omni.asks.map(\.instruction), ["say yes"])
        XCTAssertEqual(backend.omni.asks.first?.messageIDs, ["$m1"], "the message he pointed at")
        await store.pollSettled(th)
        XCTAssertFalse(store.isDrafting(th))
        XCTAssertEqual(store.drafts(th).count, 1)
        XCTAssertEqual(store.reply(th)?.reply.text, "Here's a draft for you to check.")
        XCTAssertTrue(backend.sendCalls.isEmpty, "Omni never sends")
    }

    func testApproveAndSendNeedsPresenceThenSendsTheExactText() async throws {
        let (store, backend) = try make(presence: false)
        let draft = backend.omni.addDraft(threadID: th, body: "Thursday works")
        await store.load(th)
        let sent = await store.approve(draft, threadID: th)
        XCTAssertFalse(sent)
        XCTAssertTrue(backend.omni.decisions.isEmpty, "no presence, no decision")
        XCTAssertTrue(backend.sendCalls.isEmpty)

        let (store2, backend2) = try make(presence: true)
        let d2 = backend2.omni.addDraft(threadID: th, body: "Thursday works")
        await store2.load(th)
        let ok = await store2.approve(d2, threadID: th)
        XCTAssertTrue(ok)
        XCTAssertEqual(backend2.omni.decisions.map(\.decision), ["send"])
        XCTAssertEqual(backend2.omni.decisions.first?.digest, d2.digest, "the digest of the draft he saw")
        XCTAssertEqual(backend2.sendCalls.map(\.text), ["Thursday works"])
        XCTAssertTrue(store2.drafts(th).isEmpty, "sent: no longer pending")
    }

    func testAChangedDraftIsRefused() async throws {
        let (store, backend) = try make()
        let shown = backend.omni.addDraft(threadID: th, body: "v1")
        await store.load(th)
        // A copy whose text differs from the server's draft (its digest is not the server's):
        // refused, nothing sent.
        let stale = FixtureOmni.approval(id: shown.id, threadID: th, body: "edited locally")
        let ok = await store.approve(stale, threadID: th)
        XCTAssertFalse(ok)
        XCTAssertTrue(backend.sendCalls.isEmpty)
        XCTAssertEqual(store.notices[th]?.text, "This draft changed. Review it again before sending.")
    }

    func testDiscardRefineAndEditNeverSend() async throws {
        let (store, backend) = try make()
        let a = backend.omni.addDraft(threadID: th, body: "One")
        let b = backend.omni.addDraft(threadID: th, body: "Two")
        let c = backend.omni.addDraft(threadID: th, body: "Three")
        await store.load(th)
        await store.discard(a, threadID: th)
        await store.refine(b, threadID: th, feedback: "shorter")
        await store.pollSettled(th)
        await store.edit(c, threadID: th)
        XCTAssertEqual(store.composerInsert[th], "Three", "Edit moves the text into the composer")
        XCTAssertEqual(backend.omni.decisions.map(\.decision), ["cancel", "revise", "cancel"])
        XCTAssertEqual(backend.omni.decisions[1].feedback, "shorter")
        XCTAssertTrue(backend.sendCalls.isEmpty)
        XCTAssertEqual(store.drafts(th).map { CommsDraft($0)?.body }, ["Two (shorter)"], "Refine brought a new draft")
    }

    func testNeedsYouListsPendingProposals() async throws {
        let (store, backend) = try make()
        backend.omni.addDraft(threadID: th, body: "A")
        backend.omni.addDraft(threadID: "th_2", body: "B")
        await store.loadNeedsYou()
        XCTAssertEqual(store.needsYou.count, 2)
    }

    func testUnavailableOffersNothing() async throws {
        let (store, backend) = try make()
        backend.omni.setAvailable(false)
        await store.ask(threadID: th, text: "@Omni hi")
        await store.loadNeedsYou()
        XCTAssertTrue(backend.omni.asks.isEmpty)
        XCTAssertTrue(store.needsYou.isEmpty)
    }

    // MARK: Review fix round 1

    func testEditMovesTextOnlyAfterTheDraftIsTakenBack() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addDraft(threadID: th, body: "Already approved elsewhere")
        await store.load(th)
        // The Omni app approved it a moment earlier.
        _ = try await backend.decide(draft: d, .send, feedback: nil, idempotencyKey: .random())
        await store.edit(d, threadID: th)
        XCTAssertNil(store.composerInsert[th], "no second copy of an already-decided draft in the composer")
        XCTAssertNotNil(store.notices[th])
    }

    func testAtOmniIsNeverSentToTheChat() async throws {
        let backend = try FixtureBackend()
        var thread = FixtureMessages.thread(id: th, title: "Alex")
        thread.channels[0].capabilities = CommsChannelCapabilities(reply: true, attachments: true, send: true)
        backend.upsertThread(thread)
        backend.setMessagePages([nil: FixtureMessages.page([], before: nil, hasMore: false)], threadID: th)
        let timeline = TimelineStore(backend: backend, threadID: th)
        await timeline.loadLatest()
        await timeline.send(text: "@Omni tell him no, politely")
        await timeline.send(text: "  @omni: anything")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(backend.sendCalls.isEmpty, "Omni off or on, @Omni text never reaches the chat")
        await timeline.send(text: "@Omnibus at 6")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(backend.sendCalls.map(\.text), ["@Omnibus at 6"])
    }

    func testAvailabilityIsObservedAndUnknownMeansUnavailable() async throws {
        let backend = try FixtureBackend()
        let store = OmniStore(backend: backend, presence: FixedPresence(true))
        XCTAssertFalse(store.isAvailable, "unknown = unavailable (and @Omni is then blocked, not sent)")
        backend.omni.setAvailable(true)
        await store.loadNeedsYou()
        XCTAssertTrue(store.isAvailable)
    }

    func testAddressesOmniForms() {
        for t in ["@Omni. hi", "@Omni— hi", "@Omni? x", "@Omni! x", "\t@Omni x", "  \n@omni", "@OMNI;x"] {
            XCTAssertTrue(OmniStore.addressesOmni(t), t)
        }
        for t in ["@Omnibus", "@Omni2", "x @Omni", "omni"] { XCTAssertFalse(OmniStore.addressesOmni(t), t) }
        XCTAssertEqual(OmniStore.instruction(from: "@Omni— say yes"), "say yes")
    }

    func testEditRefusesHiddenCharacters() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addDraft(threadID: th, body: "Fine\u{E0100}")
        await store.load(th)
        await store.edit(d, threadID: th)
        XCTAssertNil(store.composerInsert[th], "never moved into the composer")
        XCTAssertTrue(backend.omni.decisions.isEmpty)
    }

    func testApproveRefusesHiddenCharacters() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addDraft(threadID: th, body: "Fine\u{E0100}")
        await store.load(th)
        let ok = await store.approve(d, threadID: th)
        XCTAssertFalse(ok)
        XCTAssertTrue(backend.omni.decisions.isEmpty, "refused before anything is decided")
        XCTAssertTrue(backend.sendCalls.isEmpty)
    }

    // MARK: Media drafts (Omni media in Comms)

    static let picture = CommsMedia(kind: "image", token: "tok_pic", mime: "image/png", w: 1024, h: 768, size: 210_000)
    static let video = CommsMedia(kind: "video", token: "tok_vid", mime: "video/mp4", w: 1280, h: 720, durationMs: 12_000, size: 4_200_000)

    func testMediaDraftAndNoteExposeTheirMedia() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addMediaDraft(threadID: th, caption: "The trail at sunset", media: Self.picture)
        let second = CommsMedia(kind: "image", token: "tok_pic2", mime: "image/jpeg", w: 800, h: 800, size: 90_000)
        backend.omni.setNote(threadID: th, text: "I made two versions.", media: [Self.picture, second])
        await store.load(th)
        XCTAssertEqual(CommsDraft(d)?.hasMedia, true)
        XCTAssertEqual(store.media(for: d.id), Self.picture, "the picture of the pending draft")
        XCTAssertNil(store.media(for: "apr_unknown"))
        XCTAssertEqual(store.replyMedia(th), [Self.picture, second], "the note's pictures")
        XCTAssertEqual(store.replyMedia("th_other"), [])
    }

    func testMediaOnlyDraftIsApprovedAndNoCaptionNoticeIsShown() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addMediaDraft(threadID: th, caption: "", media: Self.video)
        await store.load(th)
        XCTAssertEqual(CommsDraft(d)?.body, "")
        let ok = await store.approve(d, threadID: th)
        XCTAssertTrue(ok, "an empty caption is fine with a picture")
        XCTAssertEqual(backend.omni.decisions.map(\.decision), ["send"])
        XCTAssertEqual(backend.omni.decisions.first?.digest, d.digest)
        XCTAssertEqual(backend.omni.mediaSends, [d.id])
        XCTAssertTrue(backend.sendCalls.isEmpty, "no caption, no text message")
        XCTAssertNil(store.notices[th], "nothing to type: there was no caption")
    }

    func testCaptionNotSentTellsHimToTypeIt() async throws {
        let (store, backend) = try make()
        backend.omni.setCaptionFailure("http_422")
        let d = backend.omni.addMediaDraft(threadID: th, caption: "The trail at sunset", media: Self.picture)
        await store.load(th)
        let ok = await store.approve(d, threadID: th)
        XCTAssertTrue(ok, "the picture is out: the draft is sent")
        XCTAssertEqual(store.notices[th]?.text, "Picture sent. The caption wasn't — type it yourself.")
    }

    func testCaptionOutcomeUnknownDoesNotSayTypeIt() async throws {
        let (store, backend) = try make()
        backend.omni.setCaptionFailure("executor_error")
        let d = backend.omni.addMediaDraft(threadID: th, caption: "The trail at sunset", media: Self.picture)
        await store.load(th)
        _ = await store.approve(d, threadID: th)
        let text = try XCTUnwrap(store.notices[th]?.text)
        XCTAssertFalse(text.localizedCaseInsensitiveContains("type it"), "it may have gone out: never ask him to send it again")
    }

    func testCaptionSentShowsNoNotice() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addMediaDraft(threadID: th, caption: "The trail at sunset", media: Self.picture)
        await store.load(th)
        let ok = await store.approve(d, threadID: th)
        XCTAssertTrue(ok)
        XCTAssertEqual(backend.sendCalls.map(\.text), ["The trail at sunset"])
        XCTAssertNil(store.notices[th])
    }

    func testMediaDraftWhosePictureIsUnknownIsNotApproved() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addMediaDraft(threadID: th, caption: "Look", media: Self.picture, listMedia: false)
        await store.load(th)
        let ok = await store.approve(d, threadID: th)
        XCTAssertFalse(ok, "he never saw the picture")
        XCTAssertTrue(backend.omni.decisions.isEmpty)
        XCTAssertEqual(store.notices[th]?.text, "This picture isn't loaded. Review it again before sending.")
    }

    func testVideoDraftWhoseVideoIsUnknownSaysVideo() async throws {
        let (store, backend) = try make()
        let video = CommsMedia(kind: "video", token: "tok_vid", mime: "video/mp4", w: 1280, h: 720, durationMs: 12_000, size: 4_200_000)
        let d = backend.omni.addMediaDraft(threadID: th, caption: "", media: video, listMedia: false)
        await store.load(th)
        XCTAssertTrue(d.draftMediaIsVideo)
        let ok = await store.approve(d, threadID: th)
        XCTAssertFalse(ok)
        XCTAssertTrue(backend.omni.decisions.isEmpty)
        XCTAssertEqual(store.notices[th]?.text, "This video isn't loaded. Review it again before sending.")
    }

    // MARK: Drafts decided elsewhere (owner 2026-12-06: a draft rejected in the Omni app "stayed
    // stuck" in Comms; since Prism #269 the Omni app can also approve or cancel a Comms draft)

    /// What the Omni app does: the same decide route, another key.
    private func decideElsewhere(_ backend: FixtureBackend, _ d: Approval, _ decision: ApprovalDecisionKind) async throws {
        _ = try await backend.decide(draft: d, decision, feedback: nil, idempotencyKey: .random())
    }

    func testComingToTheFrontDropsADraftDecidedElsewhere() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addDraft(threadID: th, body: "Thursday works")
        await store.load(th)
        await store.loadNeedsYou()
        XCTAssertEqual(store.needsYou.map(\.id), [d.id])
        XCTAssertNil(store.setActive(true), "already in front: nothing to do")
        XCTAssertNil(store.setActive(false))
        try await decideElsewhere(backend, d, .cancel)
        XCTAssertEqual(store.drafts(th).map(\.id), [d.id], "not told yet")
        await store.setActive(true)?.value
        XCTAssertTrue(store.needsYou.isEmpty)
        XCTAssertTrue(store.drafts(th).isEmpty, "the conversation's bubble goes too")
        XCTAssertTrue(backend.sendCalls.isEmpty)
    }

    func testNeedsYouReloadAlsoClearsTheConversationsBubble() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addDraft(threadID: th, body: "Thursday works")
        await store.load(th)
        try await decideElsewhere(backend, d, .cancel)
        await store.loadNeedsYou()
        XCTAssertTrue(store.drafts(th).isEmpty)
    }

    func testTimersRefreshOnlyWhileOnScreenAndInFront() async throws {
        let backend = try FixtureBackend()
        backend.upsertThread(FixtureMessages.thread(id: th, title: "Alex"))
        backend.omni.setAvailable(true)
        let store = OmniStore(backend: backend, presence: FixedPresence(true), pollInterval: .milliseconds(10), maxPolls: 50, refreshInterval: .milliseconds(20))
        let d = backend.omni.addDraft(threadID: th, body: "Thursday works")
        await store.load(th)
        await store.loadNeedsYou()
        // Not in front: the timers ask nothing.
        store.setActive(false)
        let page = Task { await store.keepNeedsYouFresh() }
        let transcript = Task { await store.keepFresh(self.th) }
        try await decideElsewhere(backend, d, .cancel)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(store.needsYou.map(\.id), [d.id])
        XCTAssertEqual(store.drafts(th).map(\.id), [d.id])
        page.cancel(); transcript.cancel()
        await page.value; await transcript.value

        // In front, the conversation on screen: its timer alone clears both.
        let d2 = backend.omni.addDraft(threadID: th, body: "Friday then")
        await store.setActive(true)?.value
        XCTAssertEqual(store.drafts(th).map(\.id), [d2.id])
        let t2 = Task { await store.keepFresh(self.th) }
        try await decideElsewhere(backend, d2, .send)
        for _ in 0..<100 where !store.drafts(th).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(store.drafts(th).isEmpty)
        XCTAssertTrue(store.needsYou.isEmpty, "Needs You follows the conversation")
        t2.cancel(); await t2.value

        // Needs You on screen: its timer clears the page (and the bubble).
        let d3 = backend.omni.addDraft(threadID: th, body: "Saturday")
        await store.refresh()
        XCTAssertEqual(store.needsYou.map(\.id), [d3.id])
        let t3 = Task { await store.keepNeedsYouFresh() }
        try await decideElsewhere(backend, d3, .cancel)
        for _ in 0..<100 where !store.needsYou.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(store.needsYou.isEmpty)
        t3.cancel(); await t3.value
    }

    func testAStreamEventOnAConversationWithADraftReadsItAgain() async throws {
        let (store, backend) = try make()
        // No draft waiting: an ordinary event asks nothing.
        await store.load(th)
        XCTAssertNil(store.apply(CommsEvent(id: "e0", kind: .threadUpdated, payload: ["threadId": .string(th)])))
        let d = backend.omni.addDraft(threadID: th, body: "Thursday works")
        await store.load(th)
        await store.loadNeedsYou()
        // Approved in the Omni app: the message it sent arrives on the stream.
        try await decideElsewhere(backend, d, .send)
        await store.apply(CommsEvent(id: "e1", kind: .threadUpdated, payload: ["threadId": .string(th)]))?.value
        XCTAssertTrue(store.drafts(th).isEmpty)
        XCTAssertTrue(store.needsYou.isEmpty)
        XCTAssertNil(store.apply(CommsEvent(id: "e2", kind: .threadUpdated, payload: ["threadId": "th_other"])), "a conversation this window never read")
    }

    func testADraftChangeInAConversationNeverOpenedReloadsNeedsYou() async throws {
        let (store, backend) = try make()
        await store.loadNeedsYou()
        XCTAssertTrue(store.needsYou.isEmpty)
        // Omni proposed a draft for a conversation this window has not read.
        let d = backend.omni.addDraft(threadID: "th_other", body: "See you Friday")
        await store.apply(CommsEvent(id: "o1", kind: .threadUpdated, payload: ["threadId": "th_other", "reason": "omni"]))?.value
        XCTAssertEqual(store.needsYou.map(\.id), [d.id], "it is listed without opening the conversation or waiting for the timer")
        // Decided elsewhere: gone again on the next such event.
        try await decideElsewhere(backend, d, .cancel)
        await store.apply(CommsEvent(id: "o2", kind: .threadUpdated, payload: ["threadId": "th_other", "reason": "omni"]))?.value
        XCTAssertTrue(store.needsYou.isEmpty)
        // Any other event about a conversation never read still asks nothing.
        XCTAssertNil(store.apply(CommsEvent(id: "o3", kind: .threadUpdated, payload: ["threadId": "th_other", "reason": "tidy"])))
        XCTAssertNil(store.apply(CommsEvent(id: "o4", kind: .threadUpdated, payload: ["threadId": "th_other"])))
    }

    func testApprovingADraftDecidedElsewhereRemovesItAndSendsNothing() async throws {
        let (store, backend) = try make()
        let d = backend.omni.addDraft(threadID: th, body: "Thursday works")
        await store.load(th)
        await store.loadNeedsYou()
        try await decideElsewhere(backend, d, .cancel)
        let sent = await store.approve(d, threadID: th)
        XCTAssertFalse(sent)
        XCTAssertTrue(backend.sendCalls.isEmpty, "nothing is sent, and nothing is retried")
        XCTAssertTrue(store.drafts(th).isEmpty)
        XCTAssertTrue(store.needsYou.isEmpty)
        XCTAssertEqual(store.notices[th]?.text, "This draft was already handled. Check the conversation before writing it again.")
        XCTAssertTrue(store.deciding.isEmpty)
    }

    func testWhichServerAnswersMeanSettledElsewhere() {
        func failure(_ status: Int, _ code: String) -> ServerFailure { ServerFailure(status: status, code: code, detail: nil, body: Data()) }
        for e in [PrismError.conflict(failure(409, "already_decided")), .conflict(failure(409, "in_progress")),
                  .rejected(failure(404, "not_found")), .rejected(failure(410, "expired"))] {
            XCTAssertTrue(OmniStore.isSettledElsewhere(e), "\(e)")
            XCTAssertFalse(OmniStore.message(for: e).contains("went wrong"), "a plain sentence, not an error")
        }
        // The draft stays for these: he can still act on it.
        for e in [PrismError.conflict(failure(409, "digest_mismatch")), .conflict(failure(409, "target_changed")),
                  .rejected(failure(503, "executor_unavailable")), .unreachable("offline")] as [any Error] {
            XCTAssertFalse(OmniStore.isSettledElsewhere(e), "\(e)")
        }
        XCTAssertFalse(OmniStore.isSettledElsewhere(CommsOmniError.disabled))
    }

    func testLiveBackendAsksForOmniMedia() {
        XCTAssertEqual(PrismChatBackend.featureHeaders, ["X-Comms-Features": "omni-media"])
    }

    /// "Open in Comms" on an Omni draft card: the link's draft is shown in its conversation, once,
    /// and showing it decides and sends nothing.
    func testALinkedDraftIsShownOnceAndNothingIsDecided() async throws {
        let (store, backend) = try make()
        let mine = backend.omni.addDraft(threadID: th, body: "Thursday works")
        let telegram = backend.omni.addProposal(kind: "message", payload: ["roomId": "!tg:example.org", "body": "On my way"], summary: "Reply to Sam")
        store.focus(draft: mine.id, in: th)
        XCTAssertNil(store.takeFocusedDraft(for: "th_other"), "another conversation's transcript does not take it")
        XCTAssertEqual(store.takeFocusedDraft(for: th), mine.id)
        XCTAssertNil(store.takeFocusedDraft(for: th), "shown once")
        let shown = await store.waitingApproval(mine.id)
        XCTAssertEqual(shown?.id, mine.id)
        XCTAssertEqual(shown.flatMap(CommsDraft.init)?.body, "Thursday works", "the server's own text")
        // A room-only draft (not a Comms draft) is still found, to be shown read-only.
        let other = await store.waitingApproval(telegram.id)
        XCTAssertEqual(other?.id, telegram.id)
        XCTAssertNil(other.flatMap(CommsDraft.init))
        // A draft no longer waiting: a notice, nothing else.
        let gone = await store.waitingApproval("apr_gone")
        XCTAssertNil(gone)
        store.noteDraftGone(th)
        XCTAssertNotNil(store.notices[th])
        XCTAssertTrue(backend.omni.decisions.isEmpty, "showing a draft decides nothing")
        XCTAssertTrue(backend.sendCalls.isEmpty, "and sends nothing")
    }
}
