import CommsClient
import CommsCore
import Foundation
import PrismModels
import PrismTransport
@testable import CommsUI
import XCTest

/// Voice messages (owner request, 2026-12-06): a remembered playback speed, and transcripts made
/// once, kept on the device, shown under the waveform. Synthetic; the transcriber is a fake.
@MainActor
final class VoiceMessageFeatureTests: XCTestCase {
    private func preferences() -> VoiceMessagePreferences {
        let name = "voice-ui-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return VoiceMessagePreferences(defaults: d)
    }

    private var dirs: [URL] = []
    private func cache() -> VoiceTranscriptCache {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voice-ui-tests-\(UUID().uuidString)", isDirectory: true)
        dirs.append(dir)
        return VoiceTranscriptCache(directory: dir)
    }

    override func tearDown() async throws {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    private func attachment(_ token: String) throws -> CommsAttachment {
        try PrismJSON.decoder().decode(CommsAttachment.self, from: Data(#"{"kind":"voice","mediaToken":"\#(token)","durationMs":500}"#.utf8))
    }

    private func store(prefs: VoiceMessagePreferences, cache: VoiceTranscriptCache, fake: FakeTranscriber) -> VoiceTranscriptStore {
        let s = VoiceTranscriptStore(preferences: prefs, cache: cache)
        s.fetcher = MediaFetcher(fetch: { _ in XCTFail("the original bytes are never sent"); return (Data(), "audio/ogg") },
                                 playableAudio: { _ in (VoicePlayerTests.wav(), "audio/wav") })
        s.makeTranscriber = { _ in fake }
        return s
    }

    private func settle(_ s: VoiceTranscriptStore, _ key: String) async {
        for _ in 0..<300 {
            if case .loading? = s.display(for: key).state { try? await Task.sleep(for: .milliseconds(10)) } else { return }
        }
    }

    // MARK: Speed

    func testSpeedIsAppliedToWhatPlaysAndRemembered() async throws {
        let prefs = preferences()
        let p = VoicePlayer(preferences: prefs)
        p.fetcher = MediaFetcher(fetch: { _ in (Data(), "") }, playableAudio: { _ in (VoicePlayerTests.wav(seconds: 2), "audio/wav") })
        XCTAssertEqual(p.speed, .normal)
        let a = try attachment("tok_speed")
        p.toggle(a)
        for _ in 0..<200 where p.isLoading { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(p.isPlaying)
        XCTAssertEqual(p.playerRate, 1)

        p.cycleSpeed()
        XCTAssertEqual(p.speed, .faster)
        XCTAssertEqual(p.playerRate, 1.25, "at once, on what is playing")
        p.cycleSpeed()
        p.cycleSpeed()
        XCTAssertEqual(p.playerRate, 2)
        XCTAssertEqual(prefs.settings.playbackSpeed, .double, "remembered")

        // The next message starts at the remembered speed.
        p.toggle(try attachment("tok_next"))
        for _ in 0..<200 where p.isLoading { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(p.playerRate, 2)
        p.cycleSpeed()
        XCTAssertEqual(p.speed, .normal, "2× wraps to 1×")
        p.stop()
    }

    // MARK: Transcripts

    func testATapTranscribesOnceAndShowsItUnderTheWaveform() async throws {
        let fake = FakeTranscriber(text: "Running late, see you at seven.")
        let s = store(prefs: preferences(), cache: cache(), fake: fake)
        let a = try attachment("tok_1")
        let key = VoiceTranscriptKey.make(messageID: "$m1", index: 0)
        XCTAssertEqual(s.display(for: key), .none, "nothing until asked")

        let before = s.revision
        s.toggle(key: key, attachment: a)
        XCTAssertGreaterThan(s.revision, before, "the row re-lays out")
        XCTAssertEqual(s.display(for: key), VoiceTranscriptDisplay(expanded: true, state: .loading))
        await settle(s, key)
        guard case .ready(let t)? = s.display(for: key).state else { return XCTFail("ready") }
        XCTAssertEqual(t.text, "Running late, see you at seven.")
        XCTAssertTrue(s.display(for: key).expanded)
        XCTAssertEqual(fake.calls.count, 1)
        XCTAssertEqual(fake.calls.first?.type, "audio/wav", "the playable rendition")

        // Hide and show again: no second transcription.
        s.toggle(key: key, attachment: a)
        XCTAssertFalse(s.display(for: key).expanded)
        s.toggle(key: key, attachment: a)
        XCTAssertTrue(s.display(for: key).expanded)
        XCTAssertEqual(fake.calls.count, 1)
    }

    func testATranscriptIsKeptForTheNextLaunchWithItsShownState() async throws {
        let c = cache()
        let fake = FakeTranscriber(text: "Hello")
        let first = store(prefs: preferences(), cache: c, fake: fake)
        let a = try attachment("tok_keep")
        let key = VoiceTranscriptKey.make(messageID: "$keep", index: 0)
        first.toggle(key: key, attachment: a)
        await settle(first, key)
        first.toggle(key: key, attachment: a) // hidden

        let next = store(prefs: preferences(), cache: VoiceTranscriptCache(directory: c.directory), fake: fake)
        let d = next.display(for: key)
        XCTAssertFalse(d.expanded, "stays hidden as it was left")
        guard case .ready(let t)? = d.state else { return XCTFail("from the cache") }
        XCTAssertEqual(t.text, "Hello")
        next.toggle(key: key, attachment: a)
        XCTAssertTrue(next.display(for: key).expanded)
        XCTAssertEqual(fake.calls.count, 1, "never transcribed twice")
    }

    func testAFailureSaysWhyAndCanBeTriedAgain() async throws {
        let fake = FakeTranscriber(text: "Second time lucky", failFirst: .unreachable)
        let s = store(prefs: preferences(), cache: cache(), fake: fake)
        let a = try attachment("tok_fail")
        let key = VoiceTranscriptKey.make(messageID: "$fail", index: 0)
        s.toggle(key: key, attachment: a)
        await settle(s, key)
        XCTAssertEqual(s.display(for: key).state, .failed(VoiceTranscriptionError.unreachable.message))
        s.retry(key: key, attachment: a)
        await settle(s, key)
        guard case .ready(let t)? = s.display(for: key).state else { return XCTFail("ready after retry") }
        XCTAssertEqual(t.text, "Second time lucky")
    }

    func testNoServerAddressSaysWhereToAddOne() async throws {
        let prefs = preferences()
        prefs.settings.engine = .server
        let s = VoiceTranscriptStore(preferences: prefs, cache: cache())
        s.fetcher = MediaFetcher(fetch: { _ in (Data(), "") }, playableAudio: { _ in (VoicePlayerTests.wav(), "audio/wav") })
        let key = VoiceTranscriptKey.make(messageID: "$nos", index: 0)
        s.toggle(key: key, attachment: try attachment("tok_nos"))
        await settle(s, key)
        XCTAssertEqual(s.display(for: key).state, .failed(VoiceTranscriptionError.notConfigured.message))
    }

    func testAutoTranscribeOnlyWhenTurnedOn() async throws {
        let prefs = preferences()
        let fake = FakeTranscriber(text: "Auto")
        let s = store(prefs: prefs, cache: cache(), fake: fake)
        let a = try attachment("tok_auto")
        let key = VoiceTranscriptKey.make(messageID: "$auto", index: 0)
        s.bubbleAppeared(key: key, attachment: a)
        XCTAssertEqual(s.display(for: key), .none, "off by default: nothing is sent anywhere")

        prefs.settings.autoTranscribe = true
        s.bubbleAppeared(key: key, attachment: a)
        s.bubbleAppeared(key: key, attachment: a) // measured and drawn: still one job
        await settle(s, key)
        XCTAssertTrue(s.display(for: key).expanded)
        XCTAssertEqual(fake.calls.count, 1)
    }

    func testOneAtATimeAndATapGoesFirst() async throws {
        let prefs = preferences()
        prefs.settings.autoTranscribe = true
        let fake = FakeTranscriber(text: "x", delay: .milliseconds(40))
        let s = store(prefs: prefs, cache: cache(), fake: fake)
        // Echo the token as the "audio", so the fake sees which message it got.
        s.fetcher = MediaFetcher(fetch: { _ in (Data(), "") }, playableAudio: { token in (Data("audio-\(token.dropFirst(4))".utf8), "audio/wav") })
        let keys = (0..<3).map { VoiceTranscriptKey.make(messageID: "$q\($0)", index: 0) }
        for (i, k) in keys.enumerated() { s.bubbleAppeared(key: k, attachment: try attachment("tok_q\(i)")) }
        let tapped = VoiceTranscriptKey.make(messageID: "$tap", index: 0)
        s.toggle(key: tapped, attachment: try attachment("tok_tap"))
        for k in keys + [tapped] { await settle(s, k) }
        XCTAssertEqual(fake.maxInFlight, 1)
        XCTAssertEqual(fake.calls.count, 4)
        XCTAssertEqual(fake.tokens, ["q0", "tap", "q1", "q2"].map { "audio-\($0)" }, "the tap jumps the auto queue")
    }

    func testClearingForgetsEverything() async throws {
        let c = cache()
        let fake = FakeTranscriber(text: "Gone soon")
        let s = store(prefs: preferences(), cache: c, fake: fake)
        let key = VoiceTranscriptKey.make(messageID: "$clear", index: 0)
        s.toggle(key: key, attachment: try attachment("tok_clear"))
        await settle(s, key)
        XCTAssertEqual(c.count, 1)
        s.clearAll()
        XCTAssertEqual(s.display(for: key), .none)
        XCTAssertEqual(c.count, 0)
    }

    func testTurningTranscriptsOffHidesThem() async throws {
        let prefs = preferences()
        let fake = FakeTranscriber(text: "Hidden")
        let s = store(prefs: prefs, cache: cache(), fake: fake)
        let key = VoiceTranscriptKey.make(messageID: "$off", index: 0)
        s.toggle(key: key, attachment: try attachment("tok_off"))
        await settle(s, key)
        prefs.settings.transcriptionEnabled = false
        XCTAssertFalse(s.display(for: key).expanded)
    }

    // MARK: Layout

    func testATranscriptIsPartOfTheRowsLayoutContext() throws {
        let json = #"{"id":"$v","threadId":"t","channel":{"network":"whatsapp","accountLabel":null},"source":{"network":"whatsapp","eventId":"$v","ref":"$v"},"sender":{"id":"s","name":"Sam","avatar":null,"isSelf":false,"isOmni":false},"sentAt":"2026-11-22T10:00:00.000Z","body":null,"attachments":[{"kind":"voice","mediaToken":"tok","durationMs":3000}],"linkPreviews":[],"reactions":[],"delivery":null,"redacted":false}"#
        let m = try PrismJSON.decoder().decode(CommsMessage.self, from: Data(json.utf8))
        let rows: [TranscriptRow] = [.message(m, .single, showSenderName: false, showAvatar: false)]
        let shown = VoiceTranscriptDisplay(expanded: true, state: .ready(VoiceTranscript(text: "Hi", engine: .onDevice, createdAt: Date(timeIntervalSince1970: 0))))
        #if os(macOS)
        let closed = TranscriptTableController.contexts(for: rows, isGroup: false, metrics: .mac)
        let open = TranscriptTableController.contexts(for: rows, isGroup: false, metrics: .mac, voice: { _ in ["$v#0": shown] })
        XCTAssertNotEqual(closed, open, "a transcript opening changes the row's layout key")
        XCTAssertEqual(open.first?.voice["$v#0"], shown)
        #endif
        XCTAssertEqual(VoiceBubble.accessibilityValue(shown.state), "Transcript: Hi")
        XCTAssertEqual(MessageBubble.transcriptAccessibilityValue(["$v#0": shown]), "Transcript: Hi")
        XCTAssertEqual(VoiceBubble.caption(VoiceTranscript(text: "Hi", language: "en", engine: .server)), "Transcribed by your server · English")
    }
}

/// A transcriber that records what it was asked, optionally failing once or taking its time.
final class FakeTranscriber: VoiceTranscriber, @unchecked Sendable {
    struct Call { let order: Int; let type: String }
    private let lock = NSLock()
    private let text: String
    private var failFirst: VoiceTranscriptionError?
    private let delay: Duration?
    private var _calls: [Call] = []
    private var _tokens: [String] = []
    private var inFlight = 0
    private var _maxInFlight = 0

    init(text: String, failFirst: VoiceTranscriptionError? = nil, delay: Duration? = nil) {
        self.text = text
        self.failFirst = failFirst
        self.delay = delay
    }

    var engine: VoiceTranscript.Engine { .onDevice }
    var calls: [Call] { lock.withLock { _calls } }
    /// The audio each call got, as `audio-<token without tok_>` (the fake fetcher echoes it).
    var tokens: [String] { lock.withLock { _tokens } }
    var maxInFlight: Int { lock.withLock { _maxInFlight } }

    func transcribe(audio: Data, contentType: String, language: String?) async throws -> VoiceTranscript {
        let fail: VoiceTranscriptionError? = lock.withLock {
            _calls.append(Call(order: _calls.count, type: contentType))
            if let tag = String(data: audio, encoding: .utf8), tag.hasPrefix("audio-") { _tokens.append(tag) }
            inFlight += 1
            _maxInFlight = max(_maxInFlight, inFlight)
            let f = failFirst
            failFirst = nil
            return f
        }
        defer { lock.withLock { inFlight -= 1 } }
        if let delay { try await Task.sleep(for: delay) }
        if let fail { throw fail }
        return VoiceTranscript(text: text, engine: .onDevice)
    }
}
