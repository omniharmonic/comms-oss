import CommsCore
import Foundation
import XCTest

/// Owner crash (Comms 0.3.4–0.3.7 on iPhone): tapping a notification aborted the app with
/// `-[UIApplication _performBlockAfterCATransactionCommitSynchronizes:]` (a main-thread-only
/// assertion) under `@objc closure #1 in CommsiOSDelegate.userNotificationCenter(_:didReceive:)`.
/// The delegate implemented the `async` variant as `nonisolated`, so the compiler-generated
/// thunk called UIKit's completion handler from the cooperative pool when the body returned;
/// UIKit then updated its snapshot / state-restoration archive off the main thread.
/// `NotificationTap.deliver` is the one path both app delegates use now: route on the main
/// actor, then complete on the main thread — whatever thread the system called in on.
final class NotificationTapTests: XCTestCase {
    func testCompletionRunsOnMainThreadWhenCalledFromBackground() {
        let done = expectation(description: "completion")
        let routed = expectation(description: "routed")
        DispatchQueue.global(qos: .userInitiated).async {
            NotificationTap.deliver(
                userInfo: ["type": "comms.message", "threadId": "th_abc"],
                route: { tap in
                    XCTAssertTrue(Thread.isMainThread, "routing must happen on the main thread")
                    XCTAssertEqual(tap.threadID, "th_abc")
                    routed.fulfill()
                },
                completion: {
                    XCTAssertTrue(Thread.isMainThread, "UIKit's didReceive completion handler must run on the main thread")
                    done.fulfill()
                })
        }
        wait(for: [routed, done], timeout: 5, enforceOrder: true)
    }

    func testCompletionRunsOnMainThreadWhenCalledFromMain() {
        let done = expectation(description: "completion")
        NotificationTap.deliver(userInfo: ["type": "comms.message", "threadId": "th_abc"], route: { _ in }, completion: {
            XCTAssertTrue(Thread.isMainThread)
            done.fulfill()
        })
        wait(for: [done], timeout: 5)
    }

    /// Anything but a well-formed `comms.message` payload still completes (on main) and routes
    /// nothing: the app stays where it is (the inbox on a cold launch).
    func testBadPayloadsCompleteWithoutRouting() {
        let payloads: [[AnyHashable: Any]] = [
            [:],
            ["type": "comms.test"],
            ["type": "comms.message"],
            ["type": "comms.message", "threadId": ""],
            ["type": "comms.message", "threadId": 42],
            ["type": "comms.message", "threadId": String(repeating: "x", count: 500)],
            ["type": 7, "threadId": "th_abc"],
            ["aps": ["alert": "x"]],
        ]
        for p in payloads {
            XCTAssertNil(NotificationTap(userInfo: p).threadID, "\(p.keys)")
            let done = expectation(description: "completion")
            DispatchQueue.global().async {
                NotificationTap.deliver(userInfo: p, route: { tap in XCTAssertNil(tap.threadID) }, completion: {
                    XCTAssertTrue(Thread.isMainThread)
                    done.fulfill()
                })
            }
            wait(for: [done], timeout: 5)
        }
    }

    @MainActor
    func testPushCenterIgnoresBadPayloadAndAcceptsGoodOne() {
        let push = CommsPushCenter(environment: nil)
        push.handleTap(NotificationTap(userInfo: ["type": "comms.test"]))
        XCTAssertNil(push.pendingThreadID)
        push.handleTap(NotificationTap(userInfo: ["type": "comms.message", "threadId": "th_abc"]))
        XCTAssertEqual(push.pendingThreadID, "th_abc")
    }

    /// Guard: neither app delegate goes back to the `async` didReceive / willPresent variants
    /// (their compiler-made completion runs off the main thread — the crash above).
    func testAppDelegatesDoNotUseAsyncNotificationVariants() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent() // CommsCoreTests
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() // repo
        for path in ["Apps/CommsiOS/CommsiOSApp.swift", "Apps/CommsMac/CommsMacApp.swift"] {
            let src = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(src.contains("didReceive response: UNNotificationResponse) async"), path)
            XCTAssertFalse(src.contains("willPresent notification: UNNotification) async"), path)
            XCTAssertTrue(src.contains("NotificationTap.deliver"), path)
        }
    }
}
