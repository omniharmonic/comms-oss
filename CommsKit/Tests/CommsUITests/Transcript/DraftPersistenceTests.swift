#if os(macOS)
import AppKit
import CommsClient
import CommsCore
import CommsTestSupport
@testable import CommsUI
import SwiftUI
import XCTest

/// The owner's report (2026-12-22): "my draft not saving". Typed into the real composer in a
/// real window: leaving the conversation and coming back must show the same text, and another
/// conversation must never show it.
@MainActor
final class DraftPersistenceTests: XCTestCase {
    private var window: NSWindow?

    override func tearDown() async throws {
        window?.close()
        window = nil
    }

    func testDraftSurvivesSwitchingConversations() async throws {
        let backend = try DemoBackend.make()
        let threads = try await sendable(backend)
        let a = try XCTUnwrap(threads.first)
        let b = try XCTUnwrap(threads.dropFirst().first)
        let outbox = Outbox(backend: backend)

        let first = try await open(a, backend: backend, outbox: outbox)
        try type("Half a thought", into: first)
        let typed = try await eventually { self.field(in: first)?.stringValue == "Half a thought" }
        XCTAssertTrue(typed)

        let other = try await open(b, backend: backend, outbox: outbox)
        XCTAssertEqual(field(in: other)?.stringValue, "", "a draft never shows in another conversation")

        let back = try await open(a, backend: backend, outbox: outbox)
        let restored = try await eventually { self.field(in: back)?.stringValue == "Half a thought" }
        XCTAssertTrue(restored, "came back to \"\(field(in: back)?.stringValue ?? "no field")\"")
    }

    /// Quit and open again: a new outbox and store over the same folder.
    func testDraftSurvivesARelaunch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("comms-drafts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = try DemoBackend.make()
        let a = try await sendable(backend)[0]
        let drafts = DraftStore(directory: dir)
        try type("Before the app was killed", into: try await open(a, backend: backend, outbox: Outbox(backend: backend, drafts: drafts)))
        _ = try await eventually { drafts.draft(for: a.id) != nil }
        drafts.flush()

        let back = try await open(a, backend: backend, outbox: Outbox(backend: backend, drafts: DraftStore(directory: dir)))
        let restored = try await eventually { self.field(in: back)?.stringValue == "Before the app was killed" }
        XCTAssertTrue(restored)
    }

    /// Edit on an Omni draft while something is already typed: both are kept.
    func testEditingAnOmniDraftKeepsWhatWasTyped() async throws {
        let backend = try DemoBackend.make(omni: true)
        let a = try await sendable(backend)[0]
        let outbox = Outbox(backend: backend)
        let omni = OmniStore(backend: backend)
        let host = try await open(a, backend: backend, outbox: outbox, omni: omni)
        try type("Mine", into: host)
        _ = try await eventually { outbox.drafts.draft(for: a.id)?.text == "Mine" }
        omni.composerInsert[a.id] = "Omni's draft"
        let both = try await eventually { outbox.drafts.draft(for: a.id)?.text == "Mine\n\nOmni's draft" }
        XCTAssertTrue(both, "got \(outbox.drafts.draft(for: a.id)?.text ?? "nothing")")

        // Set while the composer was not on screen: shown when it opens.
        let b = try await sendable(backend)[1]
        omni.composerInsert[b.id] = "For later"
        _ = try await open(b, backend: backend, outbox: outbox, omni: omni)
        let shown = try await eventually { outbox.drafts.draft(for: b.id)?.text == "For later" }
        XCTAssertTrue(shown)
    }

    /// An instruction written in Omni mode comes back in Omni mode, not as a chat message.
    func testAnOmniInstructionComesBackAsOne() async throws {
        let backend = try DemoBackend.make(omni: true)
        let a = try await sendable(backend)[0]
        let drafts = DraftStore()
        drafts.update(a.id, ComposerDraft(text: "say no kindly", context: ComposerContext(forOmni: true, omniMessageIDs: ["m9"])))
        let omni = OmniStore(backend: backend)
        _ = try await open(a, backend: backend, outbox: Outbox(backend: backend, drafts: drafts), omni: omni)
        let on = try await eventually { omni.omniComposer.contains(a.id) }
        XCTAssertTrue(on)
        XCTAssertEqual(omni.askContext[a.id], ["m9"])
        // No Omni here any more: the text names Omni, which the composer refuses to send to the chat.
        let host = try await open(a, backend: backend, outbox: Outbox(backend: backend, drafts: drafts))
        let blocked = try await eventually { self.field(in: host)?.stringValue == "@Omni say no kindly" }
        XCTAssertTrue(blocked, "got \(field(in: host)?.stringValue ?? "nothing")")
    }

    // MARK: Helpers

    private func sendable(_ backend: any ChatBackend) async throws -> [CommsThread] {
        try await backend.threads(CommsThreadQuery()).threads.filter { $0.channels.first?.capabilities?.send == true && $0.networks.first != .email }
    }

    func open(_ thread: CommsThread, backend: any ChatBackend, outbox: Outbox, omni: OmniStore? = nil) async throws -> NSView {
        let store = TimelineStore(backend: backend, threadID: thread.id, thread: thread, outbox: outbox)
        await store.loadLatest()
        let host = NSHostingView(rootView: TranscriptComposer(store: store, dropInbox: nil).id(thread.id).environment(\.omniStore, omni).frame(width: 600, height: 200))
        let w = window ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        w.orderFront(nil)
        window = w
        _ = try await eventually { self.field(in: host) != nil }
        return host
    }

    private func field(in root: NSView) -> NSTextField? {
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        return all(root).lazy.compactMap { $0 as? NSTextField }.first { $0.isEditable }
    }

    private func type(_ text: String, into root: NSView) throws {
        let f = try XCTUnwrap(field(in: root))
        window?.makeFirstResponder(f)
        let editor = try XCTUnwrap(f.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: 0))
    }

    private func eventually(_ check: () -> Bool) async throws -> Bool {
        for _ in 0..<100 {
            window?.contentView?.layoutSubtreeIfNeeded()
            if check() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}
#endif
