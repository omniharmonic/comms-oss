import CommsClient
import CommsTestSupport
import Foundation
@testable import CommsCore
import XCTest

/// Link previews Prism fetches (`message.link`): only known senders' links are asked for (a
/// stranger's never, not even on a tap); one request per message; a passing failure can be
/// tried again. Synthetic.
@MainActor
final class LinkPreviewStoreTests: XCTestCase {
    func message(_ id: String, auto: Bool) -> CommsMessage {
        var m = FixtureMessages.message(id: id, at: Date(timeIntervalSince1970: 1_790_000_000), text: "see https://a.example/x")
        m.link = CommsLinkCandidate(url: "https://a.example/x", auto: auto)
        return m
    }
    let page = CommsLinkPreview(url: "https://a.example/x", title: "A page", description: "About it", siteName: "A", imageToken: nil)

    func testAutoLoadsOnceEvenWhenAskedTwice() async throws {
        let backend = try FixtureBackend()
        backend.setLinkPreview(CommsLinkPreviewResult(preview: page, state: .ready), messageID: "$a")
        backend.setLinkPreviewDelay(.milliseconds(30))
        let store = LinkPreviewStore(backend: backend)
        let m = message("$a", auto: true)
        async let one: Void = store.load(m, tap: false)
        async let two: Void = store.load(m, tap: false)
        _ = await (one, two)
        XCTAssertEqual(store.entry(for: "$a"), .ready(page))
        XCTAssertEqual(backend.linkPreviewCalls.count, 1)
        XCTAssertEqual(backend.linkPreviewCalls.first?.tap, false)
    }

    func testAStrangersLinkIsNeverAskedForEvenOnATap() async throws {
        let backend = try FixtureBackend()
        backend.setLinkPreview(CommsLinkPreviewResult(preview: page, state: .ready), messageID: "$s", tapOnly: true)
        let store = LinkPreviewStore(backend: backend)
        let m = message("$s", auto: false)
        await store.load(m, tap: false)
        await store.load(m, tap: true)
        XCTAssertEqual(backend.linkPreviewCalls.count, 0)
        XCTAssertEqual(store.entry(for: "$s"), .idle)
    }

    func testNoPreviewIsFinalAndNotRefetched() async throws {
        let backend = try FixtureBackend()
        backend.setLinkPreview(CommsLinkPreviewResult(preview: nil, state: .refused), messageID: "$r")
        let store = LinkPreviewStore(backend: backend)
        let m = message("$r", auto: true)
        await store.load(m, tap: true)
        XCTAssertEqual(store.entry(for: "$r"), .unavailable)
        await store.load(m, tap: true)
        XCTAssertEqual(backend.linkPreviewCalls.count, 1)
    }

    func testAFailureGoesBackToIdleSoATapCanRetry() async throws {
        let backend = try FixtureBackend()
        backend.setLinkPreviewError(URLError(.notConnectedToInternet))
        let store = LinkPreviewStore(backend: backend)
        let m = message("$e", auto: true)
        await store.load(m, tap: true)
        XCTAssertEqual(store.entry(for: "$e"), .idle)
        backend.setLinkPreviewError(nil)
        backend.setLinkPreview(CommsLinkPreviewResult(preview: page, state: .ready), messageID: "$e")
        await store.load(m, tap: true)
        XCTAssertEqual(store.entry(for: "$e"), .ready(page))
        XCTAssertEqual(backend.linkPreviewCalls.count, 2)
    }

    func testAMessageWithoutALinkMakesNoCall() async throws {
        let backend = try FixtureBackend()
        let store = LinkPreviewStore(backend: backend)
        await store.load(FixtureMessages.message(id: "$n", at: Date(), text: "plain"), tap: true)
        XCTAssertEqual(backend.linkPreviewCalls.count, 0)
    }

    func testEveryTimelineHasItsOwnStore() throws {
        let backend = try FixtureBackend()
        let t = TimelineStore(backend: backend, threadID: "th_1")
        XCTAssertEqual(t.linkPreviews.entry(for: "$x"), .idle)
    }
}
