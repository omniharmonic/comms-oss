import Foundation
import PrismAuth

/// What answers at the address someone typed, found out before the browser sign-in opens (that
/// page could only say "Unknown client" when Comms is missing or switched off).
public enum ServerCheck: Equatable, Sendable {
    /// A Prism Server that signs Comms in.
    case ready
    /// Nothing answers, or only the tunnel in front of a sleeping Mac does.
    case unreachable
    /// Something answers, but it is not a Prism Server.
    case notPrism
    /// A Prism Server from before Comms.
    case tooOld
    /// A Prism Server with its messaging module switched off (`COMMS_ENABLED`).
    case commsOff
}

public protocol ServerChecker: Sendable {
    func check(_ origin: ServerOrigin) async -> ServerCheck
}

/// Asks the server itself, without a credential. Comms support is read from what the server does,
/// never from its version number:
///
/// 1. `GET /api/version` answers `{version, api, …}`; a server from before that route still has
///    `GET /health?live=1`.
/// 2. `GET /api/comms/capabilities`: 404 `comms_disabled` = the module is there and off.
///    Otherwise 403 to anyone signed out, with or without the module, so:
/// 3. `POST /auth/device/token` for the `comms-native` client, with no code (it can mint nothing):
///    `invalid_client` = this server has never heard of Comms.
public struct LiveServerChecker: ServerChecker {
    private let session: URLSession

    /// One for the app: a `URLSession` keeps its delegate until it is invalidated.
    private static let shared = PrismURLSession.make(requestTimeout: 15)

    /// `session` must not follow redirects.
    public init(session: URLSession? = nil) { self.session = session ?? Self.shared }

    public func check(_ origin: ServerOrigin) async -> ServerCheck {
        do {
            let version = try await answer(origin, "/api/version")
            // 5xx: a proxy or tunnel whose server does not answer.
            if version.status >= 500 { return .unreachable }
            if !version.isVersion {
                let health = try await answer(origin, "/health", query: [URLQueryItem(name: "live", value: "1")])
                if health.status >= 500 { return .unreachable }
                guard health.isHealth else { return .notPrism }
            }
            if try await answer(origin, "/api/comms/capabilities").error == "comms_disabled" { return .commsOff }
            let client = try await answer(origin, "/auth/device/token", form: [("grant_type", "authorization_code"), ("client_id", "comms-native")])
            // Anything else (a rate limit, say) is no reason to stand in the way of a sign-in.
            return client.error == "invalid_client" ? .tooOld : .ready
        } catch {
            return .unreachable
        }
    }

    private struct Answer {
        let status: Int
        let json: [String: Any]
        var error: String? { json["error"] as? String }
        var isVersion: Bool { status == 200 && json["version"] is String && json["api"] is Int }
        var isHealth: Bool { status == 200 && json["ok"] is Bool && (json["live"] is Bool || json["vault"] is Bool) }
    }

    private func answer(_ origin: ServerOrigin, _ path: String, query: [URLQueryItem] = [], form: [(String, String)]? = nil) async throws -> Answer {
        var request = URLRequest(url: try origin.url(path: path, query: query))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let form {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(FormEncoding.encode(form).utf8)
        }
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return Answer(status: (response as? HTTPURLResponse)?.statusCode ?? 0, json: json ?? [:])
    }
}
