import CommsClient
import CommsCore
import CommsTestSupport
@testable import CommsUI
import PrismModels
import SwiftUI
import XCTest

/// Omni in Comms (PRD §5.7, D9), light and dark at Mac sizes: the dashed draft bubble with its
/// actions, the composer as Omni's instruction field, "Omni is drafting…", the private note, and
/// Needs you. Hosted renders (glass and real text fields).
@MainActor
final class OmniSnapshotTests: XCTestCase {
    static let width: CGFloat = 460
    let th = "th_snap"

    private func omniStore(drafts: [String] = [], composer: Bool = false) throws -> OmniStore {
        let backend = try FixtureBackend()
        backend.omni.setAvailable(true)
        for d in drafts { backend.omni.addDraft(threadID: th, body: d, summary: "Reply to Alex") }
        let store = OmniStore(backend: backend, presence: FixedPresence(true))
        if composer { store.beginAsk(threadID: th) }
        return store
    }

    func testDraftBubble() {
        Snapshot.assertHosted(OmniDraftBubble(text: "Thursday at 3 works for me — see you then!").padding(.vertical, 12),
                              named: "omniDraftBubble", width: Self.width)
    }

    func testStatusChipAndNote() {
        let v = VStack(spacing: 12) {
            OmniNoteCard(title: "Catch Up", text: "• Alex asked whether Thursday works for the grant call.\n• Nothing else needs you.")
            OmniStatusChip()
        }
        .padding(.vertical, 12)
        Snapshot.assertHosted(v, named: "omniNoteAndChip", width: Self.width)
    }

    func testComposerOmniMode() async throws {
        let omni = try omniStore(composer: true)
        let bar = ComposerBar(network: .whatsapp, canSend: true, omniThreadID: th, draft: "Say yes to Thursday and ask for the agenda")
            .padding(.vertical, 12)
            .environment(\.omniStore, omni)
        Snapshot.assertHosted(bar, named: "composerOmniMode", width: Self.width)
    }

    func testComposerAtOmniTyped() async throws {
        let omni = try omniStore()
        let bar = ComposerBar(network: .whatsapp, canSend: true, omniThreadID: th, draft: "@Omni draft a polite no")
            .padding(.vertical, 12)
            .environment(\.omniStore, omni)
        Snapshot.assertHosted(bar, named: "composerAtOmni", width: Self.width)
    }

    func testNeedsYou() {
        let items = [
            FixtureOmni.approval(id: "apr_1", threadID: th, body: "Thursday at 3 works for me.", summary: "Reply to Alex"),
            FixtureOmni.approval(id: "apr_2", threadID: "th_2", body: "Happy to join — I'll bring the budget.", summary: "Reply to Trail Crew"),
        ]
        Snapshot.assertHosted(NeedsYouList(items: items) { _ in }.frame(width: 300).padding(.vertical, 12), named: "omniNeedsYou", width: 320)
    }

    func testMenuOffersAskOmniOnlyWithOmni() {
        let m = FixtureMessages.message(id: "m1", threadID: th, at: Date(timeIntervalSince1970: 1_800_000_000), text: "Are you free Thursday?")
        let without = MessageMenuItem.groups(for: m, interactions: .none, platformSelect: true).flatMap { $0 }.map(\.kind)
        XCTAssertFalse(without.contains(.askOmni))
        let with = MessageInteractions(askOmni: { _ in })
        XCTAssertEqual(MessageMenuItem.groups(for: m, interactions: with, platformSelect: true).last?.map(\.kind), [.askOmni])
    }
}

/// Review fix round 1 (C1, I2).
@MainActor
final class OmniReviewSnapshotTests: XCTestCase {
    static let iPhoneWidth: CGFloat = 390
    static let longDraft = (1...14).map { "Paragraph \($0): Thanks for the details about the grant call — Thursday at 3 works, and I'll bring the budget sheet." }
        .joined(separator: "\n\n") + "\n\nThe end: https://example.invalid/never-unseen"

    /// A long draft at iPhone width: a capped, scrolling preview; no Approve & Send inline, only
    /// "Review & Send…".
    func testLongDraftIsCappedAndNotYetApprovable() {
        Snapshot.assertHosted(OmniDraftBubble(text: Self.longDraft).padding(.vertical, 12), named: "omniLongDraft", width: Self.iPhoneWidth)
    }

    /// Round 2: the review sheet, the only place with Approve & Send (disabled: not read through yet).
    func testDraftReviewSheet() {
        Snapshot.assertHosted(DraftReview(text: Self.longDraft, recipient: "Alex", network: .whatsapp, embedded: false, onEdit: {}, onRefine: { _ in }),
                              named: "omniDraftReview", width: Self.iPhoneWidth)
    }

    /// Round 3: a short draft — the sheet is only as tall as its content; the bubble is the
    /// network's outgoing colour; Edit / Refine… / Approve & Send in one row.
    func testDraftReviewSheetShortDraft() {
        Snapshot.assertHosted(DraftReview(text: "Thursday at 3 works for me — see you then!", recipient: "Alice Example", network: .imessage,
                                          embedded: false, onEdit: {}, onRefine: { _ in }),
                              named: "omniDraftReviewShort", width: Self.iPhoneWidth)
    }

    /// A draft with hidden characters: the sheet says why and never enables Approve & Send.
    func testDraftReviewRefusesHiddenCharacters() {
        Snapshot.assertHosted(DraftReview(text: "Sure\u{E0100}, Thursday works.", embedded: false).frame(height: 300), named: "omniDraftReviewHidden", width: Self.iPhoneWidth)
    }

    /// `@Omni …` without Omni: blocked with a reason, no send arrow (it is never sent to the chat).
    func testAtOmniWithoutOmniIsBlocked() {
        Snapshot.assertHosted(ComposerBar(network: .whatsapp, canSend: true, omniThreadID: "th_x", draft: "@Omni tell him no").padding(.vertical, 12),
                              named: "composerAtOmniWithoutOmni", width: 460)
    }
}

/// Omni media in Comms: a draft that carries a picture or a video, its review sheet, and Omni's
/// note with pictures. Media comes from `MediaLoader.placeholder` (synthetic art).
@MainActor
final class OmniMediaSnapshotTests: XCTestCase {
    static let picture = CommsMedia(kind: "image", token: "tok_pic", mime: "image/png", w: 1024, h: 768, size: 210_000)
    static let video = CommsMedia(kind: "video", token: "tok_vid", mime: "video/mp4", w: 1280, h: 720, durationMs: 12_000, size: 4_200_000)

    private func media<V: View>(_ v: V) -> some View {
        v.environment(\.mediaLoader, .placeholder).environment(\.bubbleMetrics, .mac)
    }

    func testDraftBubbleWithPictureAndCaption() {
        Snapshot.assertHosted(media(OmniDraftBubble(text: "The trail at sunset 🌄", media: Self.picture, network: .whatsapp).padding(.vertical, 12)),
                              named: "omniMediaDraftBubble", width: OmniSnapshotTests.width)
    }

    /// A video without a poster frame: a plain tile with the play button, its type and size.
    func testDraftBubbleVideoTile() {
        Snapshot.assertHosted(media(OmniDraftBubble(text: "", media: Self.video, network: .whatsapp).padding(.vertical, 12)),
                              named: "omniVideoDraftBubble", width: OmniSnapshotTests.width)
    }

    /// The review sheet at the Mac sheet's width: the picture above the caption.
    func testDraftReviewWithPicture() {
        Snapshot.assertHosted(media(DraftReview(text: "The trail at sunset 🌄", media: Self.picture, hasMedia: true, recipient: "Alex", network: .whatsapp,
                                                embedded: false, onRefine: { _ in })),
                              named: "omniMediaDraftReview", width: 480)
    }

    func testNoteCardWithTwoPictures() {
        let second = CommsMedia(kind: "image", token: "tok_pic2", mime: "image/jpeg", w: 800, h: 800, size: 90_000)
        Snapshot.assertHosted(media(OmniNoteCard(title: "Omni", text: "I made two versions: a wide one and a square one.", media: [Self.picture, second]).padding(.vertical, 12)),
                              named: "omniNoteWithPictures", width: OmniSnapshotTests.width)
    }

    /// A picture draft: approvable once the picture has loaded (an empty caption needs no reading);
    /// never while its picture is unknown.
    func testMediaGateForApproval() {
        XCTAssertTrue(DraftReview.mediaGate(hasMedia: true, media: Self.picture, loaded: true))
        XCTAssertFalse(DraftReview.mediaGate(hasMedia: true, media: Self.picture, loaded: false))
        XCTAssertFalse(DraftReview.mediaGate(hasMedia: true, media: nil, loaded: true), "no picture to look at")
        XCTAssertTrue(DraftReview.mediaGate(hasMedia: false, media: nil, loaded: false), "a text draft has no picture to wait for")
        XCTAssertTrue(DraftReview.captionGate(text: "", hasMedia: true, problem: nil, read: false), "no caption to read")
        XCTAssertFalse(DraftReview.captionGate(text: "Look", hasMedia: true, problem: nil, read: false), "the caption must be read")
        XCTAssertFalse(DraftReview.captionGate(text: "", hasMedia: false, problem: "The draft is empty.", read: true))
    }

    /// A media draft whose picture or video is no longer listed (file gone): no endless spinner,
    /// a plain "no longer available" line, and Approve stays disabled (`mediaGate`).
    func testMediaStatusWhenTheFileIsGone() {
        XCTAssertEqual(DraftReview.mediaStatus(media: nil, isVideo: false, failed: false), "This picture is no longer available. Discard this draft.")
        XCTAssertEqual(DraftReview.mediaStatus(media: nil, isVideo: true, failed: false), "This video is no longer available. Discard this draft.")
        XCTAssertEqual(DraftReview.mediaStatus(media: Self.picture, isVideo: false, failed: false), "Loading the picture…")
        XCTAssertEqual(DraftReview.mediaStatus(media: Self.video, isVideo: false, failed: false), "Loading the video…")
        XCTAssertEqual(DraftReview.mediaStatus(media: Self.video, isVideo: false, failed: true), "Couldn't load the video. Close and try again.")
        XCTAssertEqual(DraftReview.mediaStatus(media: Self.picture, isVideo: false, failed: true), "Couldn't load the picture. Close and try again.")
        XCTAssertFalse(DraftReview.mediaGate(hasMedia: true, media: nil, loaded: false))
    }

    func testDraftReviewPictureGone() {
        Snapshot.assertHosted(media(DraftReview(text: "The trail at sunset 🌄", hasMedia: true, recipient: "Alex", network: .whatsapp,
                                                embedded: false, onRefine: { _ in })),
                              named: "omniMediaDraftReviewPictureGone", width: 480)
    }

    func testDraftReviewVideoGone() {
        Snapshot.assertHosted(media(DraftReview(text: "", hasMedia: true, isVideo: true, recipient: "Alex", network: .whatsapp,
                                                embedded: false, onRefine: { _ in })),
                              named: "omniMediaDraftReviewVideoGone", width: 480)
    }

    func testVideoDetailShowsTypeAndSize() {
        XCTAssertEqual(OmniMediaView.detail(Self.video), "MP4 video · 0:12 · 4.2 MB")
    }
}
