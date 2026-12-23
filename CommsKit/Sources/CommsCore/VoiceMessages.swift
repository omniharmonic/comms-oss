import CommsClient
import Foundation
import Observation

// Voice messages beyond play / pause (owner request, 2026-12-06): a playback speed that is
// remembered, and transcripts so a voice message can be read instead of heard. This file holds
// the platform-free parts: the settings and their storage, the transcript model and its on-disk
// cache, and the transcriber interface. The engines (on this device, or the owner's own Whisper
// server) and the UI live in CommsUI.

// MARK: Playback speed

/// The speeds a voice message plays at, as WhatsApp and Telegram offer them. AVAudioPlayer
/// time-stretches, so the pitch stays the same at every speed.
public enum PlaybackSpeed: Double, CaseIterable, Codable, Hashable, Sendable {
    case normal = 1
    case faster = 1.25
    case fast = 1.5
    case double = 2

    /// The next speed on a tap of the speed pill (2× wraps back to 1×).
    public var next: PlaybackSpeed {
        let all = Self.allCases
        let i = all.firstIndex(of: self) ?? 0
        return all[(i + 1) % all.count]
    }

    /// "1×", "1.25×", "1.5×", "2×" (the pill and VoiceOver).
    public var label: String {
        switch self {
        case .normal: "1×"
        case .faster: "1.25×"
        case .fast: "1.5×"
        case .double: "2×"
        }
    }

    /// The nearest offered speed for a stored value (a hand-edited or future value never traps).
    public init(nearest value: Double) {
        self = Self.allCases.min(by: { abs($0.rawValue - value) < abs($1.rawValue - value) }) ?? .normal
    }
}

// MARK: Settings

/// Settings › Voice Messages. Stored on this device (UserDefaults, one JSON value), so each of
/// the owner's devices keeps its own choice.
public struct VoiceMessageSettings: Codable, Hashable, Sendable {
    /// Where transcripts are made.
    public enum Engine: String, Codable, CaseIterable, Hashable, Sendable {
        /// Apple's on-device speech model (macOS 26 / iOS 26 `SpeechTranscriber`): the audio never
        /// leaves this device. The default.
        case onDevice
        /// The owner's own Whisper-class server, spoken to with the OpenAI-compatible
        /// `POST …/audio/transcriptions` (whisper.cpp, faster-whisper / speaches, MLX). The audio
        /// goes to that server only. Off until a server address is entered.
        case server
    }

    public var playbackSpeed: PlaybackSpeed = .normal
    /// Off = no transcription at all (no "Transcript" button).
    public var transcriptionEnabled: Bool = true
    public var engine: Engine = .onDevice
    /// Transcribe every voice message as it appears, not only on a tap. Off by default: each
    /// transcript costs a download of the audio and some processing.
    public var autoTranscribe: Bool = false
    /// BCP-47 language ("en", "es", "pt-BR"); nil = automatic (the server detects it; on this
    /// device, the device's language).
    public var language: String? = nil
    /// The server engine's address: a base ("http://mac-studio.local:8000") or the full endpoint
    /// ("http://mac-studio.local:8080/inference" for whisper.cpp's own route).
    public var serverURL: String = ""
    /// The `model` form field (speaches: "Systran/faster-whisper-large-v3"; whisper.cpp ignores
    /// it). Empty = not sent.
    public var serverModel: String = ""

    public init() {}

    /// Decoded leniently: a missing or unknown key keeps its default, so a newer or older build's
    /// settings never reset everything.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VoiceMessageSettings()
        playbackSpeed = (try? c.decodeIfPresent(Double.self, forKey: .playbackSpeed)).map(PlaybackSpeed.init(nearest:)) ?? d.playbackSpeed
        transcriptionEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .transcriptionEnabled)) ?? d.transcriptionEnabled
        engine = (try? c.decodeIfPresent(Engine.self, forKey: .engine)) ?? d.engine
        autoTranscribe = (try? c.decodeIfPresent(Bool.self, forKey: .autoTranscribe)) ?? d.autoTranscribe
        language = (try? c.decodeIfPresent(String.self, forKey: .language))
        serverURL = (try? c.decodeIfPresent(String.self, forKey: .serverURL)) ?? d.serverURL
        serverModel = (try? c.decodeIfPresent(String.self, forKey: .serverModel)) ?? d.serverModel
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(playbackSpeed.rawValue, forKey: .playbackSpeed)
        try c.encode(transcriptionEnabled, forKey: .transcriptionEnabled)
        try c.encode(engine, forKey: .engine)
        try c.encode(autoTranscribe, forKey: .autoTranscribe)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encode(serverURL, forKey: .serverURL)
        try c.encode(serverModel, forKey: .serverModel)
    }

    enum CodingKeys: String, CodingKey {
        case playbackSpeed, transcriptionEnabled, engine, autoTranscribe, language, serverURL, serverModel
    }

    /// The server endpoint, when the server engine is chosen and its address is usable.
    public var serverEndpoint: TranscriptionEndpoint? {
        guard engine == .server, let url = TranscriptionEndpoint.url(from: serverURL) else { return nil }
        let model = serverModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return TranscriptionEndpoint(url: url, model: model.isEmpty ? nil : model)
    }
}

/// The shared, observable settings (the speed pill and Settings › Voice Messages both change
/// them; the player and the transcript store read them).
@MainActor @Observable
public final class VoiceMessagePreferences {
    public static let shared = VoiceMessagePreferences()
    public static let defaultsKey = "comms.voiceMessages"

    public var settings: VoiceMessageSettings {
        didSet { if settings != oldValue { save() } }
    }

    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let s = try? JSONDecoder().decode(VoiceMessageSettings.self, from: data) {
            settings = s
        } else {
            settings = VoiceMessageSettings()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

// MARK: Transcripts

/// What a voice message said.
public struct VoiceTranscript: Codable, Hashable, Sendable {
    public enum Engine: String, Codable, Hashable, Sendable {
        case onDevice, server
    }

    public var text: String
    /// As the engine gave it: a code ("en") or a name ("english"); nil = not known.
    public var language: String?
    public var engine: Engine
    public var createdAt: Date

    public init(text: String, language: String? = nil, engine: Engine, createdAt: Date = Date()) {
        self.text = text
        self.language = language
        self.engine = engine
        self.createdAt = createdAt
    }

    /// Nothing was said (silence, music): the transcript says so instead of an empty box.
    public var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// "English" for "en" or "english"; nil when unknown.
    public func languageName(locale: Locale = .current) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.count <= 3 || raw.contains("-") || raw.contains("_") {
            let code = String(raw.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? Substring(raw))
            if let name = locale.localizedString(forLanguageCode: code), name.lowercased() != code.lowercased() {
                return name.prefix(1).uppercased() + name.dropFirst()
            }
        }
        return raw.prefix(1).uppercased() + raw.dropFirst()
    }
}

/// One voice attachment's identity for transcripts: the message id and the attachment's place in
/// it. (Not the media token: tokens expire and are re-issued, the message id is stable.)
public enum VoiceTranscriptKey {
    public static func make(messageID: String, index: Int) -> String { "\(messageID)#\(index)" }

    /// The keys of a message's voice and audio attachments (those with media to transcribe).
    public static func keys(for message: CommsMessage) -> [String] {
        message.attachments.indices.compactMap { i in
            let a = message.attachments[i]
            return isTranscribable(a) ? make(messageID: message.id, index: i) : nil
        }
    }

    public static func isTranscribable(_ a: CommsAttachment) -> Bool {
        (a.kind == .voice || a.kind == .audio) && a.mediaToken != nil
    }
}

/// Where one voice message's transcript is.
public enum VoiceTranscriptState: Hashable, Sendable {
    case loading
    case ready(VoiceTranscript)
    /// Why it could not be made (shown under the waveform with Try Again).
    case failed(String)
}

/// What a voice bubble draws for its transcript. Hashable so a change re-measures the row.
public struct VoiceTranscriptDisplay: Hashable, Sendable {
    /// The transcript area is open under the waveform.
    public var expanded: Bool
    public var state: VoiceTranscriptState?

    public init(expanded: Bool = false, state: VoiceTranscriptState? = nil) {
        self.expanded = expanded
        self.state = state
    }

    public static let none = VoiceTranscriptDisplay()
}

/// Why a transcript could not be made. `message` is what the bubble says.
public enum VoiceTranscriptionError: Error, Equatable, Sendable {
    /// The server engine is chosen but has no usable address.
    case notConfigured
    /// The owner's server did not answer (off, asleep, not on this network).
    case unreachable
    /// The server answered with an error.
    case server(status: Int, detail: String?)
    /// The server's answer was not a transcript.
    case badResponse
    /// This device's speech model has no such language.
    case unsupportedLanguage(String)
    /// This device has no speech model (older OS, or the model could not be installed).
    case onDeviceUnavailable
    /// The audio could not be fetched or read.
    case audio(String)

    public var message: String {
        switch self {
        case .notConfigured: "Add your transcription server's address in Settings › Voice Messages."
        case .unreachable: "Couldn't reach your transcription server. Check that it's running and on this network."
        case .server(let status, let detail):
            if let detail, !detail.isEmpty { "Your transcription server couldn't transcribe this (\(status)): \(detail)" }
            else { "Your transcription server couldn't transcribe this (\(status))." }
        case .badResponse: "Your transcription server's answer wasn't a transcript."
        case .unsupportedLanguage(let l): "This device can't transcribe \(l) yet. Choose another language or use your server in Settings › Voice Messages."
        case .onDeviceUnavailable: "On-device transcription isn't available on this device. You can use your own server in Settings › Voice Messages."
        case .audio(let why): why
        }
    }
}

/// Makes a transcript from a voice message's playable audio (AAC/M4A, WAV, MP3 or CAF: the
/// server's playable rendition, the same bytes the player uses).
public protocol VoiceTranscriber: Sendable {
    var engine: VoiceTranscript.Engine { get }
    /// `language` is a BCP-47 hint; nil = detect (where the engine can).
    func transcribe(audio: Data, contentType: String, language: String?) async throws -> VoiceTranscript
}

// MARK: The owner's server (OpenAI-compatible)

/// An OpenAI-compatible speech-to-text endpoint on the owner's own machine:
/// `POST <url>` multipart/form-data with `file`, optional `model` and `language`, and
/// `response_format=verbose_json` (whose answer carries the detected language). Served by
/// faster-whisper / speaches (`/v1/audio/transcriptions`), whisper.cpp's `whisper-server`
/// (`/inference`, or `/v1/audio/transcriptions` with `--inference-path`), mlx-audio and others.
public struct TranscriptionEndpoint: Hashable, Sendable {
    public static let defaultPath = "/v1/audio/transcriptions"

    public var url: URL
    public var model: String?

    public init(url: URL, model: String? = nil) {
        self.url = url
        self.model = model
    }

    /// The endpoint for what the owner typed: a bare host gets `http://`; an address with no path
    /// gets `/v1/audio/transcriptions`; any other path is used as given. nil = not an address.
    public static func url(from text: String) -> URL? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(" ") else { return nil }
        if !s.contains("://") { s = "http://" + s }
        guard var c = URLComponents(string: s), let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty else { return nil }
        if c.path.isEmpty || c.path == "/" { c.path = defaultPath }
        return c.url
    }

    /// The request for `audio`; `boundary` is fixed by tests.
    public func request(audio: Data, contentType: String, language: String?, boundary: String = "comms-\(UUID().uuidString)") -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.timeoutInterval = 300
        r.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        let ext = Self.fileExtension(contentType: contentType)
        let type = contentType.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.\(ext)\"\r\nContent-Type: \(type.isEmpty ? "application/octet-stream" : type)\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n".utf8))
        if let model { field("model", model) }
        if let language, !language.isEmpty { field("language", Self.languageCode(language)) }
        field("response_format", "verbose_json")
        field("temperature", "0")
        body.append(Data("--\(boundary)--\r\n".utf8))
        r.httpBody = body
        return r
    }

    /// Whisper takes ISO-639-1 ("pt", not "pt-BR").
    static func languageCode(_ bcp47: String) -> String {
        String(bcp47.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? Substring(bcp47)).lowercased()
    }

    static func fileExtension(contentType: String) -> String {
        switch contentType.split(separator: ";").first.map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) ?? "" {
        case "audio/wav", "audio/x-wav", "audio/wave": "wav"
        case "audio/mpeg", "audio/mp3": "mp3"
        case "audio/x-caf": "caf"
        case "audio/ogg", "audio/opus", "application/ogg": "ogg"
        case "audio/flac", "audio/x-flac": "flac"
        default: "m4a"
        }
    }

    /// The transcript in a 2xx answer: `{"text": …, "language": …}` (json / verbose_json), or the
    /// bare text (response_format=text servers).
    public static func transcript(from data: Data, contentType: String?) throws -> VoiceTranscript {
        struct Body: Decodable { var text: String?; var language: String? }
        let isJSON = (contentType ?? "").lowercased().contains("json") || data.first.map { $0 == UInt8(ascii: "{") } == true
        if isJSON {
            guard let b = try? JSONDecoder().decode(Body.self, from: data), let text = b.text else { throw VoiceTranscriptionError.badResponse }
            return VoiceTranscript(text: text.trimmingCharacters(in: .whitespacesAndNewlines), language: b.language, engine: .server)
        }
        guard let text = String(data: data, encoding: .utf8) else { throw VoiceTranscriptionError.badResponse }
        return VoiceTranscript(text: text.trimmingCharacters(in: .whitespacesAndNewlines), engine: .server)
    }

    /// The server's own words for an error (`{"error": {"message": …}}`, `{"detail": …}`,
    /// `{"error": "…"}`), shortened.
    static func errorDetail(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let raw: String?
        if let e = obj["error"] as? [String: Any] { raw = e["message"] as? String }
        else if let e = obj["error"] as? String { raw = e }
        else if let d = obj["detail"] as? String { raw = d }
        else if let m = obj["message"] as? String { raw = m }
        else { raw = nil }
        guard let raw, !raw.isEmpty else { return nil }
        return raw.count > 160 ? String(raw.prefix(160)) + "…" : raw
    }
}

/// The server engine.
public struct ServerVoiceTranscriber: VoiceTranscriber {
    public let endpoint: TranscriptionEndpoint
    let session: URLSession

    public init(endpoint: TranscriptionEndpoint, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.session = session
    }

    public var engine: VoiceTranscript.Engine { .server }

    public func transcribe(audio: Data, contentType: String, language: String?) async throws -> VoiceTranscript {
        let request = endpoint.request(audio: audio, contentType: contentType, language: language)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch {
            throw VoiceTranscriptionError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw VoiceTranscriptionError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw VoiceTranscriptionError.server(status: http.statusCode, detail: TranscriptionEndpoint.errorDetail(data))
        }
        return try TranscriptionEndpoint.transcript(from: data, contentType: http.value(forHTTPHeaderField: "Content-Type"))
    }
}

// MARK: Cache

/// Transcripts kept on this device, so each voice message is transcribed once: one small JSON
/// file per message attachment in Application Support (iOS: complete file protection). Cleared on
/// sign-out and from Settings. Main-actor use only.
@MainActor
public final class VoiceTranscriptCache {
    public struct Record: Codable, Hashable, Sendable {
        public var key: String
        public var transcript: VoiceTranscript
        /// The owner hid it (it stays hidden next time); false = shown under the waveform.
        public var hidden: Bool

        public init(key: String, transcript: VoiceTranscript, hidden: Bool = false) {
            self.key = key
            self.transcript = transcript
            self.hidden = hidden
        }
    }

    public let directory: URL
    /// File names present (read once), so a message without a transcript costs no disk read.
    private var index: Set<String>?

    public init(directory: URL) {
        self.directory = directory
    }

    /// `Application Support/Comms/VoiceTranscripts`.
    public static func standard() -> VoiceTranscriptCache {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return VoiceTranscriptCache(directory: base.appendingPathComponent("Comms/VoiceTranscripts", isDirectory: true))
    }

    /// A stable, path-safe name for a key (message ids carry `$`, `:` and `!`).
    static func fileName(for key: String) -> String {
        var h: UInt64 = 14_695_981_039_346_656_037
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 1_099_511_628_211 }
        return String(format: "%016llx.json", h)
    }

    private func loadIndex() -> Set<String> {
        if let index { return index }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let set = Set(names.filter { $0.hasSuffix(".json") })
        index = set
        return set
    }

    public func record(for key: String) -> Record? {
        let name = Self.fileName(for: key)
        guard loadIndex().contains(name),
              let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
              let r = try? JSONDecoder().decode(Record.self, from: data),
              r.key == key else { return nil }
        return r
    }

    public func save(_ record: Record) {
        let name = Self.fileName(for: record.key)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(record)
            #if os(iOS)
            try data.write(to: directory.appendingPathComponent(name), options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: directory.appendingPathComponent(name), options: .atomic)
            #endif
            var set = loadIndex()
            set.insert(name)
            index = set
        } catch {
            // A transcript that could not be kept is made again next time; never an error.
        }
    }

    /// Forget every transcript (sign-out, Settings › Clear Transcripts).
    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
        index = []
    }

    public var count: Int { loadIndex().count }
}
