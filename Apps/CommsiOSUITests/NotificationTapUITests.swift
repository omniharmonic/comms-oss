import XCTest

/// Owner crash (0.3.4–0.3.7): tapping a notification while Comms was in the background aborted
/// the app (UIKit's didReceive completion handler ran off the main thread). This drives the
/// real path on a simulator: demo app as the notification delegate → background it → a
/// `simctl push` banner → tap it → the app must come back, alive, on that conversation.
///
/// The push comes from the host (a UI test cannot send one), so the test only runs when the
/// runner says a pusher is going: `TEST_RUNNER_COMMS_PUSH_TAP=1` and, from the host while the
/// test waits, `xcrun simctl push <udid> com.example.comms <payload.json>` in a loop.
@MainActor
final class NotificationTapUITests: XCTestCase {
    func testTappingABackgroundNotificationOpensTheThreadWithoutCrashing() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["COMMS_PUSH_TAP"] == "1", "needs a host pusher: run with TEST_RUNNER_COMMS_PUSH_TAP=1")
        let app = XCUIApplication()
        app.launchArguments = ["-CommsDemo", "YES", "-CommsAppearance", "light", "-CommsDemoNotifications", "YES"]
        app.launch()

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // The permission alert (SpringBoard's, or hosted in the app on some systems).
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let allow = [springboard.alerts.buttons["Allow"], springboard.buttons["Allow"], app.alerts.buttons["Allow"]].first { $0.exists }
            if let allow { allow.tap(); break }
            usleep(250_000)
        }
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Jamie Abbott,'")).firstMatch
            .waitForExistence(timeout: 15), "the demo list")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.wait(for: .runningBackgroundSuspended, timeout: 10))

        // The host's push ("Comms test" banner) — tap it from the home screen.
        let banner = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Notification tap test'")).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 90), "the pushed banner")
        banner.tap()

        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "the app comes back")
        // The crash happened right after the tap; give it time to happen, then check it did not.
        XCTAssertTrue(app.buttons["composer-plus"].waitForExistence(timeout: 10), "the tapped conversation opened")
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "still alive after the tap")
        XCTAssertTrue(app.buttons["composer-plus"].exists)
    }
}
