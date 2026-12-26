import CommsClient
import CommsCore
import Foundation
import PrismAuth
import PrismTransport

/// `-CommsDemoServer <name>` (DEBUG demo, UI tests): what the made-up server turns out to be.
/// `noAccounts`: Comms is on and holds nothing; `emptyInbox`: only the inbox is empty.
public enum DemoServer: String, ServerChecker {
    case ready, unreachable, notPrism, tooOld, commsOff, noAccounts, emptyInbox

    public static var current: DemoServer? { UserDefaults.standard.string(forKey: "CommsDemoServer").flatMap(DemoServer.init) }

    public func check(_ origin: ServerOrigin) async -> ServerCheck {
        try? await Task.sleep(for: .milliseconds(300))
        return switch self {
        case .ready, .noAccounts, .emptyInbox: .ready
        case .unreachable: .unreachable
        case .notPrism: .notPrism
        case .tooOld: .tooOld
        case .commsOff: .commsOff
        }
    }

    public func apply(to backend: FixtureBackend) {
        switch self {
        case .commsOff: backend.setCapabilities(.failure(Self.commsDisabled))
        case .noAccounts: backend.setThreads([])
        case .emptyInbox: backend.setThreads(backend.currentThreads.filter { $0.folder != .inbox })
        default: break
        }
    }

    /// The server's answer on every Comms route while the module is off.
    public static let commsDisabled = PrismError.rejected(ServerFailure(status: 404, code: "comms_disabled", detail: nil, body: Data(#"{"error":"comms_disabled"}"#.utf8)))
}

/// Signs in to the demo server without a browser.
public struct DemoSigner: DeviceSigner {
    private let origin: ServerOrigin
    private let store: any TokenStore

    public init(origin: ServerOrigin, store: any TokenStore) {
        self.origin = origin
        self.store = store
    }

    public func signIn(label: String) async throws { try store.setToken("demo", for: origin) }
    public func signOut() async { try? store.removeToken(for: origin) }
}
