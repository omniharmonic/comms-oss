import Testing
@testable import CommsUI

/// The owner's blank-sheet bug (0.3.6): opening a conversation from a person screen must close
/// what is presented first and navigate only once it is gone.
@MainActor
struct PhoneNavigatorTests {
    @MainActor final class FakePresentation {
        var presented = false
        var forced = 0
        var value: PhoneNavigator.Presentation {
            PhoneNavigator.Presentation(isPresenting: { self.presented }, dismissAll: { done in self.forced += 1; self.presented = false; done() })
        }
    }

    @Test func nothingPresentedNavigatesAtOnce() {
        let fake = FakePresentation()
        var went: [String] = []
        let nav = PhoneNavigator(presentation: fake.value) { went.append($0) }
        nav.open("a")
        #expect(went == ["a"])
        #expect(nav.closeRequest == 0, "nothing to close")
        #expect(nav.destination?.id == "a")
    }

    @Test func presentedScreenClosesBeforeNavigating() async throws {
        let fake = FakePresentation()
        fake.presented = true
        var went: [String] = []
        let nav = PhoneNavigator(presentation: fake.value, poll: .milliseconds(5), timeout: .seconds(5)) { went.append($0) }
        nav.open("b")
        #expect(nav.closeRequest == 1, "presented screens are asked to close")
        #expect(went.isEmpty, "no navigation while the sheet is still up")
        #expect(nav.pendingID == "b")
        try await Task.sleep(for: .milliseconds(40))
        #expect(went.isEmpty, "still waiting for the dismissal")
        fake.presented = false // the sheet finished dismissing
        for _ in 0..<100 where went.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(went == ["b"])
        #expect(fake.forced == 0, "closed by itself, not forced")
        #expect(nav.pendingID == nil)
    }

    @Test func stuckPresentationIsDismissedThenNavigates() async throws {
        let fake = FakePresentation()
        fake.presented = true
        var went: [String] = []
        let nav = PhoneNavigator(presentation: fake.value, poll: .milliseconds(5), timeout: .milliseconds(30)) { went.append($0) }
        nav.open("c")
        for _ in 0..<200 where went.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(fake.forced == 1, "a sheet that will not close is dismissed")
        #expect(went == ["c"])
    }

    @Test func laterOpenWins() async throws {
        let fake = FakePresentation()
        fake.presented = true
        var went: [String] = []
        let nav = PhoneNavigator(presentation: fake.value, poll: .milliseconds(5), timeout: .seconds(5)) { went.append($0) }
        nav.open("x")
        nav.open("y")
        fake.presented = false
        for _ in 0..<100 where went.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(went == ["y"], "only the last request navigates")
    }
}
