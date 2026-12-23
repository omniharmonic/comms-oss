import CommsClient
import CommsTestSupport
import Foundation
@testable import CommsCore
import PrismAuth
import PrismTransport
import XCTest

/// Unsent drafts: per conversation, across relaunches, through sends that work and fail.
/// A "relaunch" is a second `DraftStore` over the same folder.
@MainActor
final class DraftStoreTests: XCTestCase {
    private var dir: URL!
    private let base = PrismJSON.parseDate("2026-12-22T14:00:00Z")!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("comms-drafts-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func open() -> DraftStore { DraftStore(directory: dir, now: { [base] in base.addingTimeInterval(60) }) }

    private func backend(network: String = "telegram", ids: [String] = ["th_o", "th_p"]) throws -> FixtureBackend {
        let b = try FixtureBackend()
        for id in ids {
            var t = FixtureMessages.thread(id: id, title: id, network: network)
            t.channels[0].capabilities = CommsChannelCapabilities(reply: true, attachments: true, send: true)
            b.upsertThread(t)
            b.setMessagePages([nil: FixtureMessages.page([
                FixtureMessages.message(id: "m-\(id)", threadID: id, network: network, sender: "Olu", at: base, text: "Hi"),
            ], before: nil, hasMore: false)], threadID: id)
        }
        b.setSendEcho(.none)
        return b
    }

    private func transcript(_ b: FixtureBackend, _ drafts: DraftStore, _ id: String = "th_o") async -> TimelineStore {
        let s = TimelineStore(backend: b, threadID: id, outbox: Outbox(backend: b, drafts: drafts), now: { [base] in base.addingTimeInterval(60) })
        await s.loadLatest()
        return s
    }

    /// What Send does in the composer.
    private func press(_ s: TimelineStore, _ d: ComposerDraft) async {
        s.outbox.drafts.handOver(s.threadID, d)
        s.outbox.drafts.update(s.threadID, ComposerDraft())
        await s.sendComposed(text: d.text, attachments: d.attachments, mentions: d.mentions)
    }

    // MARK: Keeping

    func testDraftsSurviveARelaunchPerConversation() throws {
        let a = open()
        a.update("th_o", ComposerDraft(text: "Half a thought", mentions: [ComposerMention(userID: "u1", name: "Olu", location: 0)]))
        a.update("th_p", ComposerDraft(text: "Another"))
        a.flush()
        XCTAssertEqual(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, "unsent words stay on this device")
        let b = open()
        XCTAssertEqual(b.draft(for: "th_o")?.text, "Half a thought")
        XCTAssertEqual(b.draft(for: "th_o")?.mentions.first?.userID, "u1")
        XCTAssertEqual(b.draft(for: "th_p")?.text, "Another")
        XCTAssertNil(b.draft(for: "th_q"), "never in another conversation")
        XCTAssertEqual(b.previews, ["th_o": "Half a thought", "th_p": "Another"], "the list shows both at launch")
    }

    /// The app is killed with no warning: what was typed more than a moment ago is on disk.
    func testDraftsAreWrittenWithoutAFlush() async throws {
        let a = DraftStore(directory: dir, writeDelay: .milliseconds(10))
        a.update("th_o", ComposerDraft(text: "Typed"))
        for _ in 0..<100 where open().draft(for: "th_o") == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(open().draft(for: "th_o")?.text, "Typed")
    }

    func testEmptyingTheFieldRemovesTheDraftAndItsFiles() throws {
        let a = open()
        a.update("th_o", ComposerDraft(text: "x"))
        a.publish("th_o")
        a.flush()
        a.update("th_o", ComposerDraft(text: "  \n"))
        XCTAssertNil(a.previews["th_o"])
        a.flush()
        XCTAssertNil(open().draft(for: "th_o"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    func testAttachmentsAndDestinationSurviveARelaunch() throws {
        let file = OutgoingFiles.newURL(extension: "pdf")
        try Data(repeating: 7, count: 4096).write(to: file)
        let photo = OutgoingAttachment(kind: .image, data: Data([1, 2, 3]), mime: "image/jpeg", filename: "Photo.jpg", pixelWidth: 4, pixelHeight: 3)
        let doc = OutgoingAttachment(kind: .file, fileURL: file, mime: "application/pdf", filename: "Plan.pdf")
        let reply = FixtureMessages.message(id: "m1", threadID: "th_o", network: "telegram", sender: "Olu", at: base, text: "Hi")
        let context = ComposerContext(replyTo: reply, channel: CommsChannelRef(network: .telegram), topicID: "t7", replyAll: true)
        let a = open()
        a.update("th_o", ComposerDraft(text: "Here", attachments: [photo, doc], context: context))
        a.flush()
        doc.deleteFile() // the temporary folder is swept at every launch

        let d = try XCTUnwrap(open().draft(for: "th_o"))
        XCTAssertEqual(d.context, context)
        XCTAssertEqual(d.attachments.map(\.id), [photo.id, doc.id])
        XCTAssertEqual(d.attachments[0], photo)
        let restored = try XCTUnwrap(d.attachments[1].fileURL)
        XCTAssertEqual(try Data(contentsOf: restored).count, 4096)
        XCTAssertEqual(d.attachments[1].byteCount, 4096)
        d.attachments[1].deleteFile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: restored.path), "a restored file is an ordinary outgoing file")
    }

    func testTheListShowsADraftOnlyAfterLeaving() {
        let a = open()
        a.update("th_o", ComposerDraft(text: "Half a\nthought"))
        XCTAssertNil(a.previews["th_o"])
        a.publish("th_o")
        XCTAssertEqual(a.previews["th_o"], "Half a thought")
    }

    // MARK: Sending

    func testASuccessfulSendClearsTheDraft() async throws {
        let b = try backend()
        let a = open()
        let s = await transcript(b, a)
        a.update("th_o", ComposerDraft(text: "On my way"))
        await press(s, ComposerDraft(text: "On my way"))
        XCTAssertEqual(b.sendCalls.count, 1)
        a.flush()
        XCTAssertNil(a.draft(for: "th_o"))
        XCTAssertNil(open().draft(for: "th_o"), "nothing comes back after a relaunch")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    func testAFailedSendComesBackAfterARelaunchAndNothingIsSentByItself() async throws {
        let b = try backend()
        b.setSendHandler { _ in throw CommsError.sendFailed(CommsSendFailure(reason: .unreachable)) }
        let a = open()
        let s = await transcript(b, a)
        let photo = OutgoingAttachment(kind: .image, data: Data([1, 2, 3]), mime: "image/jpeg", filename: "Photo.jpg")
        await press(s, ComposerDraft(text: "Did it go?", attachments: [photo]))
        XCTAssertEqual(s.pendingSends.count, 2, "Not Delivered bubbles while the app runs")
        XCTAssertNil(a.draft(for: "th_o"), "not in the composer as well")
        // Typed after it.
        a.update("th_o", ComposerDraft(text: "And this"))
        a.flush()
        let calls = b.sendCalls.count

        let next = open()
        let d = try XCTUnwrap(next.draft(for: "th_o"))
        XCTAssertEqual(d.text, "Did it go?\nAnd this")
        XCTAssertEqual(d.attachments.map(\.id), [photo.id])
        _ = await transcript(b, next)
        XCTAssertEqual(b.sendCalls.count, calls, "restoring never sends")
    }

    func testDeletingAFailedMessageForgetsIt() async throws {
        let b = try backend()
        b.setSendHandler { _ in throw CommsError.sendFailed(CommsSendFailure(reason: .unreachable)) }
        let a = open()
        let s = await transcript(b, a)
        await press(s, ComposerDraft(text: "Never mind"))
        s.discardSend(clientID: try XCTUnwrap(s.pendingSends.first?.clientID))
        a.flush()
        XCTAssertNil(open().draft(for: "th_o"))
    }

    /// The app was closed between Send and the server's answer, but the message did arrive.
    func testARecoveredDraftThatHadArrivedIsNotOfferedTwice() async throws {
        let b = try backend()
        let a = open()
        a.handOver("th_o", ComposerDraft(text: "On my way"))
        a.update("th_o", ComposerDraft(text: "typed since"))
        a.flush()
        b.setMessagePages([nil: FixtureMessages.page([
            FixtureMessages.message(id: "srv", threadID: "th_o", network: "telegram", outgoing: true, at: base.addingTimeInterval(62), text: "On my way"),
        ], before: nil, hasMore: false)], threadID: "th_o")

        let next = open()
        XCTAssertEqual(next.draft(for: "th_o")?.text, "On my way\ntyped since")
        _ = await transcript(b, next)
        XCTAssertEqual(next.draft(for: "th_o")?.text, "typed since")
        XCTAssertEqual(next.revisions["th_o"], 1, "an open composer starts again from it")
    }

    func testAnOldIdenticalMessageDoesNotEatADraft() async throws {
        let b = try backend()
        b.setMessagePages([nil: FixtureMessages.page([
            FixtureMessages.message(id: "old", threadID: "th_o", network: "telegram", outgoing: true, at: base.addingTimeInterval(-3600), text: "OK"),
        ], before: nil, hasMore: false)], threadID: "th_o")
        let a = open()
        a.handOver("th_o", ComposerDraft(text: "OK"))
        a.flush()
        let next = open()
        _ = await transcript(b, next)
        XCTAssertEqual(next.draft(for: "th_o")?.text, "OK")
    }

    // MARK: Omni

    /// A private instruction and a chat message are never joined into one text.
    func testAnOmniInstructionIsNeverJoinedToAMessage() throws {
        let a = open()
        a.handOver("th_o", ComposerDraft(text: "Dinner at 7?"))
        a.update("th_o", ComposerDraft(text: "tell her I'm tired", context: ComposerContext(forOmni: true, omniMessageIDs: ["m1"])))
        a.flush()
        let d = try XCTUnwrap(open().draft(for: "th_o"))
        XCTAssertEqual(d.text, "tell her I'm tired")
        XCTAssertTrue(d.context.forOmni)
        XCTAssertEqual(d.context.omniMessageIDs, ["m1"])
    }

    // MARK: Destination

    func testAForumDraftKeepsItsTopic() async throws {
        let b = try FixtureBackend()
        DemoForum.install(on: b, before: base)
        let forum = try XCTUnwrap(b.currentThread(id: DemoForum.threadID))
        let first = TimelineStore(backend: b, threadID: forum.id, thread: forum)
        await first.loadLatest()
        let chosen = try XCTUnwrap(first.topics.last { $0.id != first.composeTopic?.id })
        first.composingChanged(true)
        first.pickComposeTopic(chosen.id)
        let saved = first.composerContext
        XCTAssertEqual(saved.topicID, chosen.id)

        let again = TimelineStore(backend: b, threadID: forum.id, thread: forum)
        again.restoreComposer(saved)
        again.composingChanged(true)
        XCTAssertEqual(again.sendTopic?.id, chosen.id, "also before the forum has loaded")
        await again.loadLatest()
        XCTAssertEqual(again.sendTopic?.id, chosen.id)
    }

    // MARK: Accounts

    func testSigningOutAndSigningInAfreshDeleteEveryDraft() async throws {
        let origin = try ServerOrigin("https://prism.example.com")
        let tokens = InMemoryTokenStore()
        struct Signer: DeviceSigner {
            let tokens: InMemoryTokenStore, origin: ServerOrigin
            func signIn(label: String) async throws { try tokens.setToken("pd_fake", for: origin) }
            func signOut() async { try? tokens.removeToken(for: origin) }
        }
        let a = open()
        let session = Session(origin: origin, store: tokens, backendFactory: { _ in try! FixtureBackend() }, signer: Signer(tokens: tokens, origin: origin), drafts: a)
        await session.signIn()
        a.update("th_o", ComposerDraft(text: "Private"))
        a.publish("th_o")
        a.flush()
        await session.restore()
        XCTAssertEqual(a.draft(for: "th_o")?.text, "Private", "a relaunch with the saved sign-in keeps them")
        await session.signOut()
        XCTAssertNil(a.draft(for: "th_o"))
        XCTAssertTrue(a.previews.isEmpty)
        XCTAssertNil(open().draft(for: "th_o"))

        a.update("th_o", ComposerDraft(text: "Left behind")) // the token died, then someone signs in
        a.flush()
        await session.signIn()
        XCTAssertNil(open().draft(for: "th_o"))
    }
}
