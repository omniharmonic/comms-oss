import CommsClient
import CommsCore
import Foundation
import os

/// Link previews like the server's contract: `linkPreview` answers what was programmed for the
/// message id (else "no preview"), refuses a non-tap ask for a message programmed as tap-only,
/// and records every call. Synthetic.
public final class FixtureLinkPreviewState: @unchecked Sendable {
    struct State {
        var available = false
        var results: [String: CommsLinkPreviewResult] = [:]
        var tapOnly: Set<String> = []
        var error: (any Error)?
        var delay: Duration?
        var calls: [(messageID: String, tap: Bool)] = []
    }
    let lock = OSAllocatedUnfairLock(initialState: State())
}

/// The server's 403 `tap_required` as the fixture throws it.
public struct FixtureTapRequired: Error, Equatable { public init() {} }

extension FixtureBackend {
    public var linkPreviewsAvailable: Bool { linkPreviewState.lock.withLock { $0.available } }
    public func setLinkPreviewsAvailable(_ on: Bool) { linkPreviewState.lock.withLock { $0.available = on } }
    /// What `linkPreview` answers for `messageID`; `tapOnly` = a stranger's link (403 without a tap).
    public func setLinkPreview(_ result: CommsLinkPreviewResult, messageID: String, tapOnly: Bool = false) {
        linkPreviewState.lock.withLock {
            $0.results[messageID] = result
            if tapOnly { $0.tapOnly.insert(messageID) } else { $0.tapOnly.remove(messageID) }
        }
    }
    public func setLinkPreviewError(_ error: (any Error)?) { linkPreviewState.lock.withLock { $0.error = error } }
    public func setLinkPreviewDelay(_ delay: Duration?) { linkPreviewState.lock.withLock { $0.delay = delay } }
    /// Every `linkPreview` call (message id, tap), as made.
    public var linkPreviewCalls: [(messageID: String, tap: Bool)] { linkPreviewState.lock.withLock { $0.calls } }

    public func linkPreview(threadID: String, messageID: String, tap: Bool) async throws -> CommsLinkPreviewResult {
        let (delay, error, tapOnly, result) = linkPreviewState.lock.withLock { s in
            s.calls.append((messageID, tap))
            return (s.delay, s.error, s.tapOnly.contains(messageID), s.results[messageID])
        }
        if let delay { try await Task.sleep(for: delay) }
        if let error { throw error }
        if tapOnly && !tap { throw FixtureTapRequired() }
        return result ?? CommsLinkPreviewResult(preview: nil, state: .none)
    }
}
