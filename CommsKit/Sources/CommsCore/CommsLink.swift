import Foundation

/// The links other apps may open Comms with (owner 2026-12-07, so the Omni app can offer "Open
/// in Comms" on a draft card):
/// - `comms://thread/<thread id>` opens that conversation;
/// - `comms://thread/<thread id>/draft/<approval id>` opens it with that Omni draft in front
///   (owner 2026-12-09: "Open in Comms" should show the proposed message, not only the chat).
///
/// They only ever OPEN. They carry no text and no action: there is no query, no fragment and no
/// other path to put one in, and a link with any of them is ignored whole. The approval id only
/// names which waiting draft to show; it is shown exactly as the server lists it, and approving it
/// still takes Review & Send plus Face ID / Touch ID. Nothing is sent, approved or changed by
/// following a link. Anything else under the `comms` scheme is ignored too
/// (`comms://auth/callback` is the sign-in redirect, which the system's sign-in session receives
/// itself).
public enum CommsLink {
    public static let scheme = "comms"

    /// What a link asks for: a conversation, and maybe one of its Omni drafts.
    public struct Target: Equatable, Sendable {
        public let threadID: String
        public let draftID: String?
        public init(threadID: String, draftID: String? = nil) {
            self.threadID = threadID
            self.draftID = draftID
        }
    }

    /// The link for a conversation; nil for an id `threadID(from:)` would not accept.
    public static func thread(_ id: String) -> URL? {
        guard isThreadID(id) else { return nil }
        return URL(string: "\(scheme)://thread/\(id)")
    }

    /// The link for one Omni draft in a conversation; nil for an id `target(from:)` would not accept.
    public static func draft(_ approvalID: String, in threadID: String) -> URL? {
        guard isThreadID(threadID), isApprovalID(approvalID) else { return nil }
        return URL(string: "\(scheme)://thread/\(threadID)/draft/\(approvalID)")
    }

    /// The conversation a link names, or nil (not this route, or not exactly this shape).
    public static func threadID(from url: URL) -> String? { target(from: url)?.threadID }

    /// The conversation (and draft) a link names, or nil (not exactly one of the two shapes).
    public static func target(from url: URL) -> Target? {
        let s = url.absoluteString
        let prefix = "\(scheme)://thread/"
        // The whole string, as written: no percent-escapes, query, fragment, user, port or
        // further path can hide in what is left after the prefix.
        guard s.count <= prefix.count + maxIDLength + draftSegment.count + maxApprovalIDLength, s.lowercased().hasPrefix(prefix) else { return nil }
        let rest = s.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        switch rest.count {
        case 1:
            return isThreadID(rest[0]) ? Target(threadID: rest[0]) : nil
        case 3:
            guard rest[1] == "draft", isThreadID(rest[0]), isApprovalID(rest[2]) else { return nil }
            return Target(threadID: rest[0], draftID: rest[2])
        default:
            return nil
        }
    }

    static let maxIDLength = 200
    static let maxApprovalIDLength = 100
    private static let draftSegment = "/draft/"

    /// A server thread id: `th_` and 1–197 of `A–Z a–z 0–9 _ . : -` (the characters the client
    /// accepts in a request path, `CommsClient.segment`), never only dots.
    static func isThreadID(_ id: String) -> Bool {
        guard id.hasPrefix("th_"), id.utf8.count > 3, id.utf8.count <= maxIDLength else { return false }
        return id.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x2E || c == 0x3A || c == 0x2D
        }
    }

    /// An Omni approval id: `apr_` and 1–96 of `A–Z a–z 0–9 _ -` (the server mints `apr_<hex>`).
    static func isApprovalID(_ id: String) -> Bool {
        guard id.hasPrefix("apr_"), id.utf8.count > 4, id.utf8.count <= maxApprovalIDLength else { return false }
        return id.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x2D
        }
    }
}
