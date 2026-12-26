import XCTest

/// First run, over the demo (`-CommsDemoServer`): every way a stranger can arrive without a
/// working server says what is missing. Nothing touches the network.
/// Screenshots go to the test report, and to TEST_RUNNER_COMMS_SHOTS=<folder> when it is set.
@MainActor
final class FirstRunUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws { continueAfterFailure = false }

    private func launch(_ server: String, signedOut: Bool = true, appearance: String = "light", extra: [String] = []) {
        app = XCUIApplication()
        app.launchArguments = ["-CommsDemo", "YES", "-CommsAppearance", appearance, "-CommsDemoServer", server]
            + (signedOut ? ["-CommsDemoSignIn", "YES"] : []) + extra
        app.launch()
    }

    private func snap(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["COMMS_SHOTS"] else { return }
        try? shot.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    private func signIn() {
        let button = app.buttons["sign-in-button"]
        XCTAssertTrue(button.waitForExistence(timeout: 15), "the sign-in screen")
        button.tap()
    }

    func testNoServerYetLight() { noServerYet("light") }
    func testNoServerYetDark() { noServerYet("dark") }

    private func noServerYet(_ appearance: String) {
        launch("ready", appearance: appearance)
        let help = app.buttons["no-server-button"]
        XCTAssertTrue(help.waitForExistence(timeout: 15))
        snap("welcome-\(appearance)")
        help.tap()
        XCTAssertTrue(app.descendants(matching: .any)["server-help-download"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["server-help-share"].firstMatch.isHittable)
        snap("help-sheet-\(appearance)")
        app.buttons["server-help-done"].tap()
        XCTAssertTrue(help.waitForExistence(timeout: 5))
    }

    func testLargestTextStillReachesEverything() {
        launch("ready", extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let help = app.buttons["no-server-button"]
        XCTAssertTrue(help.waitForExistence(timeout: 15))
        snap("welcome-largest-text")
        for _ in 0..<6 where !help.isHittable { app.scrollViews.firstMatch.swipeUp() }
        help.tap()
        let share = app.descendants(matching: .any)["server-help-share"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        snap("help-sheet-largest-text")
        for _ in 0..<8 where !share.isHittable { app.swipeUp() }
        XCTAssertTrue(share.isHittable)
        snap("help-sheet-largest-text-end")
    }

    func testEachWrongAddressSaysWhy() {
        for (server, words) in [("unreachable", "Can't reach this server"), ("notPrism", "no Prism Server"), ("tooOld", "install line")] {
            launch(server)
            signIn()
            let message = app.staticTexts["sign-in-message"]
            let says = expectation(for: NSPredicate(format: "label CONTAINS %@", words), evaluatedWith: message)
            wait(for: [says], timeout: 10)
            snap("address-\(server)-light")
            app.terminate()
        }
        launch("tooOld", appearance: "dark")
        signIn()
        XCTAssertTrue(app.staticTexts["sign-in-message"].waitForExistence(timeout: 10))
        snap("address-tooOld-dark")
    }

    func testMessagingOff() {
        for appearance in ["light", "dark"] {
            launch("commsOff", appearance: appearance)
            signIn()
            let retry = app.buttons["comms-off-retry"]
            XCTAssertTrue(retry.waitForExistence(timeout: 10))
            snap("messaging-off-\(appearance)")
            retry.tap()
            XCTAssertTrue(retry.waitForExistence(timeout: 5), "still off")
            app.buttons["Change Server"].tap()
            XCTAssertTrue(app.buttons["sign-in-button"].waitForExistence(timeout: 10), "back to the address")
            app.terminate()
        }
        // The same with a sign-in from before it was switched off.
        launch("commsOff", signedOut: false)
        XCTAssertTrue(app.buttons["comms-off-retry"].waitForExistence(timeout: 15))
    }

    func testNoAccountsYet() {
        for appearance in ["light", "dark"] {
            launch("noAccounts", appearance: appearance)
            signIn()
            let retry = app.buttons["no-accounts-retry"]
            XCTAssertTrue(retry.waitForExistence(timeout: 15))
            snap("no-accounts-\(appearance)")
            retry.tap()
            XCTAssertTrue(retry.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    func testAnEmptyInboxIsNotAProblem() {
        launch("emptyInbox")
        signIn()
        XCTAssertTrue(app.staticTexts["No Conversations"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["no-accounts-retry"].exists)
        snap("empty-inbox-light")
    }
}
