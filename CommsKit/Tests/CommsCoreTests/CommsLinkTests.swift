import CommsCore
import Foundation
import XCTest

/// `comms://thread/<id>`: the one link other apps may open Comms with. It opens a conversation
/// and nothing else.
@MainActor
final class CommsLinkTests: XCTestCase {
    private func id(_ s: String) -> String? { URL(string: s).flatMap(CommsLink.threadID(from:)) }

    func testAThreadLinkNamesItsConversation() {
        XCTAssertEqual(id("comms://thread/th_3f9a0c12"), "th_3f9a0c12")
        XCTAssertEqual(id("COMMS://Thread/th_Ab.c:d-e_1"), "th_Ab.c:d-e_1", "scheme and route in any case; the id as written")
        XCTAssertEqual(CommsLink.thread("th_3f9a0c12")?.absoluteString, "comms://thread/th_3f9a0c12")
        XCTAssertEqual(CommsLink.thread("th_3f9a0c12").flatMap(CommsLink.threadID(from:)), "th_3f9a0c12")
        XCTAssertNil(CommsLink.thread("th_a b"))
        XCTAssertNil(CommsLink.thread("apr_1"))
    }

    func testEverythingElseIsIgnored() {
        for bad in [
            "comms://auth/callback?code=abc&state=xyz",      // sign-in's redirect is not ours to read
            "comms://thread/", "comms://thread", "comms://", "comms:thread/th_a", "comms:///thread/th_a",
            "comms://thread/th_", "comms://thread/abc", "comms://thread/apr_fx_1",
            "comms://thread/th_a/approve", "comms://thread/th_a/", "comms://thread//th_a",
            "comms://thread/th_a?text=hello", "comms://thread/th_a?send=1", "comms://thread/th_a#draft",
            "comms://thread/th_a%2Fapprove", "comms://thread/th_a%20b", "comms://thread/th_%00",
            "comms://user@thread/th_a", "comms://thread:80/th_a", "comms://threads/th_a", "comms://approve/th_a",
            "omni://thread/th_a", "https://thread/th_a", "https://example.test/comms://thread/th_a",
            "comms://thread/th_" + String(repeating: "a", count: 198),
        ] {
            XCTAssertNil(id(bad), bad)
        }
        XCTAssertNotNil(id("comms://thread/th_" + String(repeating: "a", count: 197)), "200 characters is the longest id")
    }

    func testADraftLinkNamesItsConversationAndDraft() {
        func target(_ s: String) -> CommsLink.Target? { URL(string: s).flatMap(CommsLink.target(from:)) }
        XCTAssertEqual(target("comms://thread/th_3f9a/draft/apr_0123abcd"), CommsLink.Target(threadID: "th_3f9a", draftID: "apr_0123abcd"))
        XCTAssertEqual(target("comms://thread/th_3f9a"), CommsLink.Target(threadID: "th_3f9a"))
        XCTAssertEqual(id("comms://thread/th_3f9a/draft/apr_1"), "th_3f9a", "the conversation it opens")
        XCTAssertEqual(CommsLink.draft("apr_1", in: "th_3f9a")?.absoluteString, "comms://thread/th_3f9a/draft/apr_1")
        XCTAssertNil(CommsLink.draft("apr_1", in: "x"))
        XCTAssertNil(CommsLink.draft("1", in: "th_a"))
        for bad in [
            "comms://thread/th_a/draft/", "comms://thread/th_a/draft", "comms://thread/th_a/draft/apr_",
            "comms://thread/th_a/draft/abc", "comms://thread/th_a/draft/th_b", "comms://thread/th_a/Draft/apr_1",
            "comms://thread/th_a/drafts/apr_1", "comms://thread/th_a/draft/apr_1/", "comms://thread/th_a/draft/apr_1/approve",
            "comms://thread/th_a/draft/apr_1?send=1", "comms://thread/th_a/draft/apr_1#send", "comms://thread/th_a/draft/apr_1.x",
            "comms://thread/th_a/draft/apr_1%2Fsend", "comms://thread/th_a/draft/apr_1:x", "comms://thread//draft/apr_1",
            "comms://thread/th_a/draft/apr_" + String(repeating: "a", count: 97),
        ] {
            XCTAssertNil(target(bad), bad)
        }
        XCTAssertNotNil(target("comms://thread/th_a/draft/apr_" + String(repeating: "a", count: 96)), "100 characters is the longest approval id")
    }

    func testALinkAsksForTheConversationLikeANotificationTap() {
        let push = CommsPushCenter(environment: nil, platform: .ios)
        XCTAssertFalse(push.open(link: URL(string: "comms://auth/callback?code=abc")!))
        XCTAssertFalse(push.open(link: URL(string: "comms://thread/th_a?text=hi")!))
        XCTAssertNil(push.pendingThreadID, "a refused link leaves nothing behind")
        XCTAssertTrue(push.open(link: URL(string: "comms://thread/th_abc")!))
        XCTAssertEqual(push.pendingThreadID, "th_abc")
        XCTAssertNil(push.pendingDraftID)
        XCTAssertTrue(push.open(link: URL(string: "comms://thread/th_abc/draft/apr_9")!))
        XCTAssertEqual(push.pendingThreadID, "th_abc")
        XCTAssertEqual(push.pendingDraftID, "apr_9", "the draft to show there")
        XCTAssertFalse(push.open(link: URL(string: "comms://thread/th_abc/draft/apr_9/approve")!))
        XCTAssertEqual(push.pendingDraftID, "apr_9", "a refused link changes nothing")
        push.handleTap(userInfo: ["type": "comms.message", "threadId": "th_n"])
        XCTAssertNil(push.pendingDraftID, "a notification tap names no draft")
    }
}
