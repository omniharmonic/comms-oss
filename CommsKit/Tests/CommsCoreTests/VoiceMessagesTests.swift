import CommsClient
import Foundation
@testable import CommsCore
import XCTest

/// Voice messages (owner request, 2026-12-06): the remembered playback speed, the settings, the
/// owner's-server transcription contract and the on-device transcript cache. Synthetic.
@MainActor
final class VoiceMessagesTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "voice-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("voice-tests-\(UUID().uuidString)", isDirectory: true)
    }

    // MARK: Speed

    func testSpeedCyclesThroughTheFourSpeedsAndWraps() {
        XCTAssertEqual(PlaybackSpeed.allCases.map(\.rawValue), [1, 1.25, 1.5, 2])
        var s = PlaybackSpeed.normal
        var seen: [String] = []
        for _ in 0..<5 { seen.append(s.label); s = s.next }
        XCTAssertEqual(seen, ["1×", "1.25×", "1.5×", "2×", "1×"])
        XCTAssertEqual(PlaybackSpeed(nearest: 1.4), .fast)
        XCTAssertEqual(PlaybackSpeed(nearest: 9), .double)
        XCTAssertEqual(PlaybackSpeed(nearest: 0.5), .normal)
    }

    // MARK: Settings

    func testDefaultsArePrivateAndOptIn() {
        let s = VoiceMessageSettings()
        XCTAssertEqual(s.playbackSpeed, .normal)
        XCTAssertTrue(s.transcriptionEnabled, "the button is offered")
        XCTAssertFalse(s.autoTranscribe, "nothing is transcribed without a tap")
        XCTAssertEqual(s.engine, .onDevice, "audio stays on the device by default")
        XCTAssertNil(s.serverEndpoint, "no server is ever used until one is chosen and entered")
        XCTAssertNil(s.language)
    }

    func testSettingsAreRememberedOnThisDevice() {
        let d = defaults()
        let a = VoiceMessagePreferences(defaults: d)
        a.settings.playbackSpeed = .fast
        a.settings.engine = .server
        a.settings.serverURL = "mac-studio.local:8000"
        a.settings.language = "pt-BR"
        let b = VoiceMessagePreferences(defaults: d)
        XCTAssertEqual(b.settings.playbackSpeed, .fast)
        XCTAssertEqual(b.settings.engine, .server)
        XCTAssertEqual(b.settings.language, "pt-BR")
        XCTAssertEqual(b.settings.serverEndpoint?.url.absoluteString, "http://mac-studio.local:8000/v1/audio/transcriptions")
    }

    func testOldOrPartialSettingsKeepTheirDefaults() throws {
        let s = try JSONDecoder().decode(VoiceMessageSettings.self, from: Data(#"{"playbackSpeed":1.5,"engine":"somethingNew","future":true}"#.utf8))
        XCTAssertEqual(s.playbackSpeed, .fast)
        XCTAssertEqual(s.engine, .onDevice, "an unknown engine falls back to this device, never to a server")
        XCTAssertTrue(s.transcriptionEnabled)
    }

    func testAServerIsUsedOnlyWhenChosenAndAddressed() {
        var s = VoiceMessageSettings()
        s.serverURL = "http://studio.local:8000"
        XCTAssertNil(s.serverEndpoint, "an address alone does not switch engines")
        s.engine = .server
        XCTAssertNotNil(s.serverEndpoint)
        s.serverURL = "  "
        XCTAssertNil(s.serverEndpoint)
    }

    // MARK: Server endpoint

    func testEndpointAddresses() {
        func u(_ s: String) -> String? { TranscriptionEndpoint.url(from: s)?.absoluteString }
        XCTAssertEqual(u("http://mac-studio.local:8000"), "http://mac-studio.local:8000/v1/audio/transcriptions")
        XCTAssertEqual(u("mac-studio.local:8000/"), "http://mac-studio.local:8000/v1/audio/transcriptions")
        XCTAssertEqual(u("https://studio.tail1234.ts.net/v1/audio/transcriptions"), "https://studio.tail1234.ts.net/v1/audio/transcriptions")
        XCTAssertEqual(u("http://127.0.0.1:8080/inference"), "http://127.0.0.1:8080/inference", "whisper.cpp's own route is kept")
        XCTAssertNil(u(""))
        XCTAssertNil(u("ftp://studio.local"))
        XCTAssertNil(u("not an address"))
    }

    func testTheRequestIsOpenAICompatibleMultipart() throws {
        let e = TranscriptionEndpoint(url: URL(string: "http://studio.local:8000/v1/audio/transcriptions")!, model: "Systran/faster-whisper-large-v3")
        let audio = Data([0x00, 0x01, 0x02, 0xFF])
        let r = e.request(audio: audio, contentType: "audio/mp4", language: "pt-BR", boundary: "B")
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=B")
        let body = try XCTUnwrap(r.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("Content-Disposition: form-data; name=\"file\"; filename=\"voice.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n"))
        XCTAssertNotNil(body.range(of: audio), "the audio bytes are sent unchanged")
        XCTAssertTrue(text.contains("name=\"model\"\r\n\r\nSystran/faster-whisper-large-v3\r\n"))
        XCTAssertTrue(text.contains("name=\"language\"\r\n\r\npt\r\n"), "Whisper takes ISO-639-1")
        XCTAssertTrue(text.contains("name=\"response_format\"\r\n\r\nverbose_json\r\n"))
        XCTAssertTrue(text.hasSuffix("--B--\r\n"))

        // No model, automatic language: neither field is sent.
        let plain = TranscriptionEndpoint(url: e.url).request(audio: audio, contentType: "audio/wav", language: nil, boundary: "B")
        let t2 = String(decoding: plain.httpBody ?? Data(), as: UTF8.self)
        XCTAssertFalse(t2.contains("name=\"model\""))
        XCTAssertFalse(t2.contains("name=\"language\""))
        XCTAssertTrue(t2.contains("filename=\"voice.wav\""))
    }

    func testAnswersAreRead() throws {
        let verbose = try TranscriptionEndpoint.transcript(from: Data(#"{"task":"transcribe","language":"english","duration":3.2,"text":" Running late, see you at 7. ","segments":[]}"#.utf8), contentType: "application/json")
        XCTAssertEqual(verbose.text, "Running late, see you at 7.")
        XCTAssertEqual(verbose.language, "english")
        XCTAssertEqual(verbose.engine, .server)
        XCTAssertEqual(verbose.languageName(locale: Locale(identifier: "en_US")), "English")

        let json = try TranscriptionEndpoint.transcript(from: Data(#"{"text":"Hola"}"#.utf8), contentType: nil)
        XCTAssertEqual(json.text, "Hola")
        XCTAssertNil(json.language)

        let text = try TranscriptionEndpoint.transcript(from: Data("Just text\n".utf8), contentType: "text/plain")
        XCTAssertEqual(text.text, "Just text")

        let silent = try TranscriptionEndpoint.transcript(from: Data(#"{"text":"  "}"#.utf8), contentType: "application/json")
        XCTAssertTrue(silent.isEmpty)

        XCTAssertThrowsError(try TranscriptionEndpoint.transcript(from: Data(#"{"nope":1}"#.utf8), contentType: "application/json")) {
            XCTAssertEqual($0 as? VoiceTranscriptionError, .badResponse)
        }
        XCTAssertEqual(TranscriptionEndpoint.errorDetail(Data(#"{"error":{"message":"model not found"}}"#.utf8)), "model not found")
        XCTAssertEqual(TranscriptionEndpoint.errorDetail(Data(#"{"detail":"bad file"}"#.utf8)), "bad file")
    }

    func testLanguageNames() {
        let en = Locale(identifier: "en_US")
        XCTAssertEqual(VoiceTranscript(text: "x", language: "es", engine: .server).languageName(locale: en), "Spanish")
        XCTAssertEqual(VoiceTranscript(text: "x", language: "pt-BR", engine: .onDevice).languageName(locale: en), "Portuguese")
        XCTAssertNil(VoiceTranscript(text: "x", engine: .server).languageName(locale: en))
    }

    func testTheServerTranscriberSaysWhyItFailed() async throws {
        let endpoint = TranscriptionEndpoint(url: URL(string: "http://studio.test/v1/audio/transcriptions")!)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTranscriptionProtocol.self]
        let session = URLSession(configuration: config)
        let t = ServerVoiceTranscriber(endpoint: endpoint, session: session)

        StubTranscriptionProtocol.answer = .init(status: 200, type: "application/json", body: Data(#"{"text":"On my way","language":"en"}"#.utf8))
        let ok = try await t.transcribe(audio: Data([1, 2, 3]), contentType: "audio/mp4", language: nil)
        XCTAssertEqual(ok, VoiceTranscript(text: "On my way", language: "en", engine: .server, createdAt: ok.createdAt))
        XCTAssertEqual(StubTranscriptionProtocol.lastMethod, "POST")

        StubTranscriptionProtocol.answer = .init(status: 500, type: "application/json", body: Data(#"{"error":{"message":"CUDA out of memory"}}"#.utf8))
        do {
            _ = try await t.transcribe(audio: Data([1]), contentType: "audio/mp4", language: nil)
            XCTFail("a 500 is an error")
        } catch {
            XCTAssertEqual(error as? VoiceTranscriptionError, .server(status: 500, detail: "CUDA out of memory"))
            XCTAssertEqual((error as? VoiceTranscriptionError)?.message, "Your transcription server couldn't transcribe this (500): CUDA out of memory")
        }

        StubTranscriptionProtocol.answer = nil // connection refused
        do {
            _ = try await t.transcribe(audio: Data([1]), contentType: "audio/mp4", language: nil)
            XCTFail("no server is an error")
        } catch {
            XCTAssertEqual(error as? VoiceTranscriptionError, .unreachable)
        }
    }

    // MARK: Keys and cache

    func testKeysFollowTheMessageNotTheExpiringToken() throws {
        let json = #"{"id":"$ev:server","threadId":"t","channel":{"network":"whatsapp","accountLabel":null},"source":{"network":"whatsapp","eventId":"$ev","ref":"$ev"},"sender":{"id":"s","name":"Sam","avatar":null,"isSelf":false,"isOmni":false},"sentAt":"2026-11-22T10:00:00.000Z","body":null,"attachments":[{"kind":"image","mediaToken":"img"},{"kind":"voice","mediaToken":"tok1","durationMs":3000},{"kind":"audio","durationMs":1000}],"linkPreviews":[],"reactions":[],"delivery":null,"redacted":false}"#
        let m = try PrismJSON.decoder().decode(CommsMessage.self, from: Data(json.utf8))
        XCTAssertEqual(VoiceTranscriptKey.keys(for: m), ["$ev:server#1"], "only voice / audio with media; by position")
    }

    func testTheCacheKeepsEachTranscriptOnce() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = VoiceTranscriptCache(directory: dir)
        XCTAssertNil(cache.record(for: "$a:s#0"))
        let t = VoiceTranscript(text: "Hello", language: "en", engine: .onDevice, createdAt: Date(timeIntervalSince1970: 1_790_000_000))
        cache.save(.init(key: "$a:s#0", transcript: t))
        cache.save(.init(key: "$b:s#0", transcript: t, hidden: true))
        XCTAssertEqual(cache.count, 2)

        // A new cache over the same folder (the next launch) finds them.
        let again = VoiceTranscriptCache(directory: dir)
        XCTAssertEqual(again.record(for: "$a:s#0")?.transcript, t)
        XCTAssertEqual(again.record(for: "$b:s#0")?.hidden, true)
        XCTAssertNil(again.record(for: "$c:s#0"))

        again.removeAll()
        XCTAssertEqual(again.count, 0)
        XCTAssertNil(VoiceTranscriptCache(directory: dir).record(for: "$a:s#0"))
    }

    func testCacheFileNamesArePathSafe() {
        let name = VoiceTranscriptCache.fileName(for: "$weird/../id:with!chars#0")
        XCTAssertTrue(name.hasSuffix(".json"))
        XCTAssertFalse(name.contains("/"))
        XCTAssertEqual(name, VoiceTranscriptCache.fileName(for: "$weird/../id:with!chars#0"), "stable")
        XCTAssertNotEqual(name, VoiceTranscriptCache.fileName(for: "$weird/../id:with!chars#1"))
    }
}

/// Answers the server transcriber's requests in tests (nil answer = connection refused).
final class StubTranscriptionProtocol: URLProtocol {
    struct Answer: Sendable { var status: Int; var type: String; var body: Data }
    nonisolated(unsafe) static var answer: Answer?
    nonisolated(unsafe) static var lastMethod: String?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastMethod = request.httpMethod
        guard let a = Self.answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let r = HTTPURLResponse(url: request.url!, statusCode: a.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": a.type])!
        client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: a.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
