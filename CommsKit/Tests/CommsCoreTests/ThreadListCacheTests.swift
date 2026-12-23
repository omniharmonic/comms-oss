import CommsClient
import CommsTestSupport
import Foundation
@testable import CommsCore
import PrismAuth
import PrismTransport
import XCTest

/// The remembered first screen: there at the next launch, gone with the sign-in.
@MainActor
final class ThreadListCacheTests: XCTestCase {
    private var file: URL!
    private let origin = try! ServerOrigin("https://prism.example.com")

    override func setUp() async throws { file = FileManager.default.temporaryDirectory.appendingPathComponent("comms-list-\(UUID().uuidString)/list.json") }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    private func rows() async throws -> [CommsThread] { try await DemoBackend.make().threads(CommsThreadQuery()).threads }

    func testTheNextLaunchStartsWithTheLastList() async throws {
        let backend = try DemoBackend.make()
        let cache = ThreadListCache(file: file)
        let store = ThreadListStore(backend: backend, cache: cache)
        XCTAssertFalse(store.hasLoaded)
        await store.load()
        XCTAssertTrue(store.hasLoaded)
        cache.flush()

        let next = ThreadListStore(backend: backend, cache: ThreadListCache(file: file))
        XCTAssertFalse(next.hasLoaded, "remembered, not confirmed")
        XCTAssertFalse(next.threads.isEmpty)
        XCTAssertEqual(next.pinned.map(\.id), store.pinned.map(\.id))
        XCTAssertEqual(next.threads.map(\.id), store.threads.map(\.id))
    }

    /// Offline at launch: the remembered rows stay.
    func testAFailedLoadKeepsTheRememberedRows() async throws {
        let backend = try DemoBackend.make()
        let cache = ThreadListCache(file: file)
        cache.save(try await rows())
        let store = ThreadListStore(backend: backend, cache: cache)
        let shown = store.threads.map(\.id)
        backend.setThreadsError(URLError(.notConnectedToInternet))
        await store.load()
        XCTAssertEqual(store.threads.map(\.id), shown)
        XCTAssertNotNil(store.error)
    }

    func testAFilteredListIsNotRemembered() async throws {
        let cache = ThreadListCache(file: file)
        let store = ThreadListStore(backend: try DemoBackend.make(), cache: cache)
        store.filter.unread = true
        await store.loadTask?.value
        XCTAssertEqual(cache.threads(), [])
    }

    func testUnreadableFileIsAnEmptyList() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(ThreadListCache(file: file).threads(), [])
    }

    func testARejectedSignInForgetsTheList() async throws {
        let tokens = InMemoryTokenStore()
        try tokens.setToken("t", for: origin)
        let cache = ThreadListCache(file: file)
        cache.save(try await rows())
        let backend = try FixtureBackend(capabilities: .failure(PrismError.signedOut))
        let session = Session(origin: origin, store: tokens, backendFactory: { _ in backend }, drafts: DraftStore(), listCache: cache)
        await session.restore()
        XCTAssertEqual(session.state, .signedOut)
        XCTAssertEqual(ThreadListCache(file: file).threads(), [])
    }

    func testSigningOutForgetsTheList() async throws {
        let tokens = InMemoryTokenStore()
        try tokens.setToken("t", for: origin)
        let cache = ThreadListCache(file: file)
        let backend = try DemoBackend.make()
        let session = Session(origin: origin, store: tokens, backendFactory: { _ in backend }, drafts: DraftStore(), listCache: cache)
        await session.restore()
        cache.save(try await rows())
        await session.signOut()
        XCTAssertEqual(ThreadListCache(file: file).threads(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
