import CommsCore
import CommsTestSupport
import CommsUI
import PrismModels
import SwiftUI
import XCTest

/// Link previews Prism fetches (`message.link`): a known sender's link shows the fetched card (a
/// bare URL folds into it); a stranger's link is plain text (nothing to tap), and nothing extra
/// is drawn before a known preview arrives or without a store. Mac and iOS sizes, light and
/// dark. Synthetic data only.
@MainActor
final class LinkPreviewBubbleTests: XCTestCase {
    typealias M = MessageFactory
    static let url = "https://example.org/article"
    let page = CommsLinkPreview(url: url, title: "A synthetic article title for the card", description: "About it", siteName: "example.org", imageToken: "tok_og")

    func message(_ id: String, text: String, auto: Bool, outgoing: Bool = false) -> CommsMessage {
        var m = M.message(id: id, outgoing: outgoing, text: text)
        m.link = CommsLinkCandidate(url: Self.url, auto: auto)
        return m
    }

    func store(ready ids: [String] = []) async throws -> (LinkPreviewStore, FixtureBackend) {
        let backend = try FixtureBackend()
        let store = LinkPreviewStore(backend: backend)
        for i in ids {
            backend.setLinkPreview(CommsLinkPreviewResult(preview: page, state: .ready), messageID: i)
            await store.load(message(i, text: "x", auto: true), tap: false)
        }
        return (store, backend)
    }

    func bubble(_ m: CommsMessage, _ store: LinkPreviewStore?, metrics: BubbleMetrics = .mac) -> some View {
        MessageBubble(message: m, position: .single, isGroup: false)
            .environment(\.linkPreviews, store)
            .environment(\.bubbleMetrics, metrics)
    }

    func testAKnownSendersFetchedPreviewFoldsABareURL() async throws {
        let (s, _) = try await store(ready: ["$k"])
        Snapshot.assert(bubble(message("$k", text: Self.url, auto: true, outgoing: true), s), named: "linkFetchedPreview")
        Snapshot.assert(bubble(message("$k", text: Self.url, auto: true, outgoing: true), s, metrics: .iOS), named: "linkFetchedPreview-iOSMetrics")
    }

    /// Before a known sender's preview arrives, for a stranger's link (no tap card), and with no
    /// store at all, the bubble is just the text: same render as a message without `link`.
    func testNothingExtraBeforeAKnownPreviewArrivesOrWithoutAStore() async throws {
        let (s, _) = try await store()
        let plain = M.message(id: "$p", text: "have a look \(Self.url)")
        let base = try XCTUnwrap(Snapshot.render(bubble(plain, nil), width: 420, scheme: .light))
        for v in [AnyView(bubble(message("$p", text: "have a look \(Self.url)", auto: true), s)),
                  AnyView(bubble(message("$p", text: "have a look \(Self.url)", auto: false), s)),
                  AnyView(bubble(message("$p", text: "have a look \(Self.url)", auto: false), nil))] {
            let img = try XCTUnwrap(Snapshot.render(v, width: 420, scheme: .light))
            XCTAssertEqual(img.height, base.height)
        }
    }
}
