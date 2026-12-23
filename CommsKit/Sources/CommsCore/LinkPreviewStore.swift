import CommsClient
import Foundation
import Observation

/// Link previews Prism fetches for one open conversation (`message.link`): only a known
/// sender's link (`auto`) is ever asked for; a stranger's link stays plain text, because the
/// server fetches previews for known people only (Prism #244). At most one request per message
/// is in flight; a failure that may be passing (no network, the server busy) goes back to
/// `.idle` so it can be asked again, while "no preview" / "refused" is final for the session.
@MainActor @Observable
public final class LinkPreviewStore {
    public enum Entry: Equatable, Sendable {
        case idle
        case loading
        case ready(CommsLinkPreview)
        /// The server has no preview for it (or will not fetch it): nothing to draw.
        /// (Not `.none`: assigned through a dictionary subscript that would read as `Optional.none`.)
        case unavailable
    }

    public private(set) var entries: [String: Entry] = [:]
    @ObservationIgnored private let backend: any ChatBackend

    public init(backend: any ChatBackend) {
        self.backend = backend
    }

    public func entry(for messageID: String) -> Entry { entries[messageID] ?? .idle }

    /// Load `message`'s link preview. Only a known sender's link (`auto`) is asked for, tap or
    /// not: a stranger's link is never fetched (the server would refuse it anyway).
    public func load(_ message: CommsMessage, tap: Bool) async {
        guard let link = message.link, link.auto else { return }
        guard entry(for: message.id) == .idle else { return }
        entries[message.id] = .loading
        do {
            let r = try await backend.linkPreview(threadID: message.threadId, messageID: message.id, tap: tap)
            if let p = r.preview, r.state == .ready { entries[message.id] = .ready(p) } else { entries[message.id] = .unavailable }
        } catch {
            entries[message.id] = .idle
        }
    }
}
