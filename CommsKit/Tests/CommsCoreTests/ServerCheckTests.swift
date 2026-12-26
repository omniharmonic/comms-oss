import CommsClient
import CommsCore
import CommsTestSupport
import Foundation
import PrismAuth
import PrismTransport
import XCTest

/// Answers requests by path from `routes`; a missing path fails as if nothing were there.
private final class StubServer: URLProtocol {
    struct Reply: Sendable { var status = 200; var body = ""; var headers: [String: String] = [:] }
    nonisolated(unsafe) static var routes: [String: Reply] = [:]
    nonisolated(unsafe) static var asked: [String] = []
    static let lock = NSLock()

    static func session(_ routes: [String: Reply]) -> URLSession {
        lock.withLock { self.routes = routes; asked = [] }
        return PrismURLSession.make { $0.protocolClasses = [StubServer.self] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let path = request.url!.path()
        let reply = Self.lock.withLock { Self.asked.append("\(request.httpMethod ?? "") \(path)"); return Self.routes[path] }
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "the check carries no credential")
        guard let reply else { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private struct FixedCheck: ServerChecker {
    let result: ServerCheck
    func check(_ origin: ServerOrigin) async -> ServerCheck { result }
}

/// Answers the given results in turn, then the last one again.
private actor ScriptedCheck: ServerChecker {
    private var results: [ServerCheck]
    init(_ results: [ServerCheck]) { self.results = results }
    func check(_ origin: ServerOrigin) async -> ServerCheck { results.count > 1 ? results.removeFirst() : results[0] }
}

private final class CountingSigner: DeviceSigner {
    private let store: InMemoryTokenStore
    private let origin: ServerOrigin
    private let lock = NSLock()
    nonisolated(unsafe) private var count = 0
    var signIns: Int { lock.withLock { count } }
    init(_ store: InMemoryTokenStore, _ origin: ServerOrigin) { self.store = store; self.origin = origin }
    func signIn(label: String) async throws { lock.withLock { count += 1 }; try store.setToken("pd_fake", for: origin) }
    func signOut() async { try? store.removeToken(for: origin) }
}

@MainActor
final class ServerCheckTests: XCTestCase {
    private let origin = try! ServerOrigin("https://prism.example.com")
    private typealias Reply = StubServer.Reply

    // The bodies are what the server's own code answers signed out (0.9.6 with COMMS_ENABLED on
    // and off, and 0.9.2, which has no Comms routes).
    private let version = Reply(body: #"{"version":"0.9.6","api":1,"license":"AGPL-3.0-only","source":"https://github.com/omniharmonic/prism"}"#)
    private let oldVersion = Reply(body: #"{"version":"0.9.2","api":1,"license":"AGPL-3.0-only","source":"https://github.com/omniharmonic/prism"}"#)
    private let forbidden = Reply(status: 403, body: #"{"error":"forbidden"}"#)
    private let disabled = Reply(status: 404, body: #"{"error":"comms_disabled"}"#)
    private let knownClient = Reply(status: 400, body: #"{"error":"invalid_request"}"#)
    private let unknownClient = Reply(status: 401, body: #"{"error":"invalid_client"}"#)

    private func check(_ routes: [String: Reply]) async -> ServerCheck {
        await LiveServerChecker(session: StubServer.session(routes)).check(origin)
    }

    // MARK: What is at the address

    func testAServerWithCommsOnIsReady() async {
        let r = await check(["/api/version": version, "/api/comms/capabilities": forbidden, "/auth/device/token": knownClient])
        XCTAssertEqual(r, .ready)
        XCTAssertEqual(StubServer.asked, ["GET /api/version", "GET /api/comms/capabilities", "POST /auth/device/token"])
    }

    func testCommsSwitchedOff() async {
        let r = await check(["/api/version": version, "/api/comms/capabilities": disabled, "/auth/device/token": unknownClient])
        XCTAssertEqual(r, .commsOff)
    }

    func testAServerWithoutCommsIsTooOldWhateverItsVersionSays() async {
        for v in [oldVersion, version] {
            let r = await check(["/api/version": v, "/api/comms/capabilities": forbidden, "/auth/device/token": unknownClient])
            XCTAssertEqual(r, .tooOld)
        }
    }

    func testAServerFromBeforeTheVersionRouteIsStillAPrismServer() async {
        let r = await check(["/api/version": forbidden, "/health": Reply(body: #"{"ok":true,"vault":true}"#),
                             "/api/comms/capabilities": forbidden, "/auth/device/token": unknownClient])
        XCTAssertEqual(r, .tooOld)
    }

    func testSomethingElseIsNotAPrismServer() async {
        let page = Reply(body: "<!doctype html><title>Hello</title>")
        for other in [page, Reply(status: 404, body: "Not Found"), Reply(status: 302, headers: ["Location": "https://login.example.com/"]), Reply(body: #"{"version":"3"}"#)] {
            let r = await check(["/api/version": other, "/health": page])
            XCTAssertEqual(r, .notPrism, other.body)
        }
    }

    func testNothingThereIsUnreachable() async {
        let nothing = await check([:])
        XCTAssertEqual(nothing, .unreachable)
        for status in [502, 503, 530] {
            let r = await check(["/api/version": Reply(status: status, body: "tunnel error")])
            XCTAssertEqual(r, .unreachable, "a tunnel whose Mac is off (\(status))")
        }
    }

    func testARateLimitDoesNotBlockSignIn() async {
        let r = await check(["/api/version": version, "/api/comms/capabilities": forbidden, "/auth/device/token": Reply(status: 429, body: #"{"error":"rate_limited"}"#)])
        XCTAssertEqual(r, .ready)
    }

    // MARK: What the session makes of it

    private func session(_ checker: any ServerChecker, backend: FixtureBackend, store: InMemoryTokenStore) -> (Session, CountingSigner) {
        let signer = CountingSigner(store, origin)
        return (Session(origin: origin, store: store, backendFactory: { _ in backend }, signer: signer, checker: checker,
                        drafts: DraftStore(), listCache: ThreadListCache()), signer)
    }

    func testEachProblemSaysWhatToDoAndNeverOpensTheBrowser() async throws {
        for (result, words) in [(ServerCheck.unreachable, "Can't reach this server"), (.notPrism, "no Prism Server at this address"), (.tooOld, "install line")] {
            let (s, signer) = session(FixedCheck(result: result), backend: try FixtureBackend(), store: InMemoryTokenStore())
            await s.signIn()
            guard case .failed(let message) = s.state else { XCTFail("\(result): \(s.state)"); continue }
            XCTAssertTrue(message.contains(words), message)
            XCTAssertEqual(signer.signIns, 0)
        }
    }

    func testAGoodServerSignsIn() async throws {
        let (s, signer) = session(FixedCheck(result: .ready), backend: try FixtureBackend(), store: InMemoryTokenStore())
        await s.signIn()
        XCTAssertEqual(s.state, .ready)
        XCTAssertEqual(signer.signIns, 1)
    }

    func testCommsOffBeforeSignInGoesOnOnceItIsOn() async throws {
        let (s, signer) = session(ScriptedCheck([.commsOff, .commsOff, .ready]), backend: try FixtureBackend(), store: InMemoryTokenStore())
        await s.signIn()
        XCTAssertEqual(s.state, .commsOff)
        XCTAssertFalse(s.shouldRememberOrigin)
        await s.retry()
        XCTAssertEqual(s.state, .commsOff, "still off: Try Again stays here")
        XCTAssertFalse(s.isRetrying)
        XCTAssertEqual(signer.signIns, 0)
        await s.retry()
        XCTAssertEqual(s.state, .ready)
        XCTAssertEqual(signer.signIns, 1)
        XCTAssertFalse(s.isRetrying)
    }

    func testCommsSwitchedOffAfterSignInKeepsTheToken() async throws {
        let store = InMemoryTokenStore()
        try store.setToken("pd_saved", for: origin)
        let backend = try FixtureBackend(capabilities: .failure(DemoServer.commsDisabled))
        let (s, signer) = session(FixedCheck(result: .ready), backend: backend, store: store)
        await s.restore()
        XCTAssertEqual(s.state, .commsOff)
        XCTAssertEqual(try store.token(for: origin), "pd_saved")
        backend.setCapabilities(.success(FixtureBackend.validCapabilities))
        await s.retry()
        XCTAssertEqual(s.state, .ready)
        XCTAssertEqual(signer.signIns, 0, "the saved sign-in still works")
    }

    // MARK: No conversations yet

    func testNoConversationsInAnyFolderMeansNoAccounts() async throws {
        let backend = try DemoBackend.make()
        backend.setThreads([])
        let store = ThreadListStore(backend: backend)
        await store.load()
        XCTAssertTrue(store.hasLoaded)
        XCTAssertTrue(store.hasNoConversationsAnywhere)
        XCTAssertEqual(Set(backend.threadQueries.map(\.folder)), Set(FilterState.folders))

        // The first messages arrive: Try Again (or the live stream) shows them.
        backend.setThreads(try DemoBackend.make().currentThreads)
        await store.load()
        XCTAssertFalse(store.hasNoConversationsAnywhere)
        XCTAssertFalse(store.threads.isEmpty)
    }

    func testAnEmptyInboxOnAWorkingServerIsJustEmpty() async throws {
        let backend = try DemoBackend.make()
        DemoServer.emptyInbox.apply(to: backend)
        XCTAssertFalse(backend.currentThreads.isEmpty)
        let store = ThreadListStore(backend: backend)
        await store.load()
        XCTAssertTrue(store.threads.isEmpty && store.pinned.isEmpty)
        XCTAssertNil(store.error)
        XCTAssertFalse(store.hasNoConversationsAnywhere)
    }

    func testAFailedLoadOrAFilterNeverClaimsNoAccounts() async throws {
        let backend = try DemoBackend.make()
        backend.setThreadsError(PrismError.unreachable("offline"))
        let store = ThreadListStore(backend: backend)
        await store.load()
        XCTAssertFalse(store.hasNoConversationsAnywhere)
        XCTAssertNotNil(store.error)

        backend.setThreadsError(DemoServer.commsDisabled)
        await store.load()
        XCTAssertTrue(store.error?.contains("set up Comms") == true, store.error ?? "nil")

        backend.setThreadsError(nil)
        backend.setThreads([])
        store.filter.unread = true
        await store.load()
        XCTAssertFalse(store.hasNoConversationsAnywhere, "a filter that matches nothing says so instead")
    }
}
