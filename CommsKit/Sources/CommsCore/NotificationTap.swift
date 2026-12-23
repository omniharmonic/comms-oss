import Foundation

/// A tapped notification's payload, reduced to what Comms routes on (ids only, never content).
public struct NotificationTap: Sendable, Equatable {
    /// The conversation to open; nil for anything that is not a well-formed `comms.message`.
    public let threadID: String?

    public init(userInfo: [AnyHashable: Any]) {
        guard (userInfo["type"] as? String) == "comms.message",
              let id = userInfo["threadId"] as? String, !id.isEmpty, id.count <= 200
        else { threadID = nil; return }
        threadID = id
    }

    /// The one way the app delegates handle `userNotificationCenter(_:didReceive:withCompletionHandler:)`:
    /// route the tap on the main actor, then call the system's completion handler — both on the
    /// main thread, whatever thread the system called in on.
    ///
    /// Why (owner crash, 0.3.4–0.3.7): the delegates used the `async` variant as `nonisolated`;
    /// the compiler-made thunk called UIKit's completion handler from the cooperative pool once
    /// the body returned, and UIKit then updated its app snapshot / state-restoration archive off
    /// the main thread (`_performBlockAfterCATransactionCommitSynchronizes:` asserts → abort).
    /// It hit taps that reach a backgrounded app (lock screen, Notification Center) — the ones
    /// for which UIKit refreshes the snapshot — not banners tapped in the foreground.
    public nonisolated static func deliver(userInfo: [AnyHashable: Any], route: @escaping @MainActor @Sendable (NotificationTap) -> Void,
                                           completion: @escaping @Sendable () -> Void) {
        let tap = NotificationTap(userInfo: userInfo)
        let work: @Sendable () -> Void = {
            MainActor.assumeIsolated { route(tap) }
            completion()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}
