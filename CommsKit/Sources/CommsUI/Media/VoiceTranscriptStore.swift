import CommsClient
import CommsCore
import Foundation
import Observation

/// Transcripts of voice messages, so the owner can read one instead of listening (owner request,
/// 2026-12-06). One store for the app (bubbles live in AppKit / UIKit cells, as `VoicePlayer`):
///
/// - a tap on the bubble's transcript button shows the transcript under the waveform, making it
///   first if this device has none (the audio is the server's playable rendition, fetched with
///   the same `MediaFetcher` the player uses);
/// - each message is transcribed once: the result is kept on this device
///   (`VoiceTranscriptCache`) and shown from there next time, also after a relaunch;
/// - with Auto-Transcribe on, a voice message is transcribed as soon as its bubble appears and
///   shown open;
/// - one transcription runs at a time (the on-device model is heavy; a server is one machine);
///   a tap goes ahead of the auto queue;
/// - a failure says why under the waveform, with Try Again.
///
/// The transcript rows read `display(for:)` when they are laid out, and `revision` tells the
/// transcript views to lay them out again (the row's height changes when a transcript opens).
@MainActor @Observable
public final class VoiceTranscriptStore {
    public static let shared = VoiceTranscriptStore()

    /// Bumped on every change a bubble draws (observed by the transcript views).
    public private(set) var revision = 0

    /// Set by `.mediaViewer()` with the signed-in backend's fetcher (as for `VoicePlayer`).
    @ObservationIgnored public var fetcher: MediaFetcher = .none
    /// The engine for the current settings (nil = none usable). Tests replace it.
    @ObservationIgnored var makeTranscriber: @MainActor (VoiceMessageSettings) -> (any VoiceTranscriber)?
    @ObservationIgnored let preferences: VoiceMessagePreferences
    @ObservationIgnored let cache: VoiceTranscriptCache
    /// At most this many transcriptions at once.
    @ObservationIgnored var maxConcurrent = 1

    private struct Entry {
        var expanded = false
        var state: VoiceTranscriptState?
        /// The disk cache was consulted for this key.
        var checkedCache = false
    }

    private struct Job {
        let key: String
        let attachment: CommsAttachment
    }

    @ObservationIgnored private var entries: [String: Entry] = [:]
    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var running: [String: Task<Void, Never>] = [:]
    /// Each clear starts a new generation; a job finishing for an older one is dropped.
    @ObservationIgnored private var generation = 0

    public init(preferences: VoiceMessagePreferences = .shared, cache: VoiceTranscriptCache = .standard()) {
        self.preferences = preferences
        self.cache = cache
        self.makeTranscriber = { VoiceTranscriptStore.defaultTranscriber($0) }
    }

    var settings: VoiceMessageSettings { preferences.settings }

    /// Whether the bubbles offer transcripts at all.
    public var isEnabled: Bool { preferences.settings.transcriptionEnabled }

    // MARK: Reading

    /// What the bubble with this key draws. Reads the disk cache the first time a key is asked
    /// for, so a transcript made yesterday is there when the row is first measured.
    public func display(for key: String) -> VoiceTranscriptDisplay {
        if entries[key]?.checkedCache != true { loadCached(key) }
        guard let e = entries[key] else { return .none }
        return VoiceTranscriptDisplay(expanded: e.expanded && isEnabled, state: e.state)
    }

    /// The displays of a message's voice attachments that draw anything (empty for most rows).
    public func displays(for message: CommsMessage) -> [String: VoiceTranscriptDisplay] {
        guard isEnabled else { return [:] }
        var out: [String: VoiceTranscriptDisplay] = [:]
        for key in VoiceTranscriptKey.keys(for: message) {
            let d = display(for: key)
            if d != .none { out[key] = d }
        }
        return out
    }

    private func loadCached(_ key: String) {
        var e = entries[key] ?? Entry()
        e.checkedCache = true
        if e.state == nil, let r = cache.record(for: key) {
            e.state = .ready(r.transcript)
            e.expanded = !r.hidden
        }
        entries[key] = e
    }

    // MARK: Actions

    /// The transcript button: show (making it first if needed) or hide.
    public func toggle(key: String, attachment: CommsAttachment) {
        if entries[key]?.checkedCache != true { loadCached(key) }
        var e = entries[key] ?? Entry(checkedCache: true)
        if e.expanded {
            e.expanded = false
            entries[key] = e
            remember(key)
            changed()
            return
        }
        e.expanded = true
        entries[key] = e
        switch e.state {
        case .ready:
            remember(key)
        case .loading:
            prioritise(key)
        case .failed, nil:
            enqueue(Job(key: key, attachment: attachment), first: true)
        }
        changed()
    }

    /// Try Again after a failure.
    public func retry(key: String, attachment: CommsAttachment) {
        var e = entries[key] ?? Entry(checkedCache: true)
        e.expanded = true
        e.state = nil
        entries[key] = e
        enqueue(Job(key: key, attachment: attachment), first: true)
        changed()
    }

    /// A voice bubble came on screen: with Auto-Transcribe on, transcribe it (shown open).
    public func bubbleAppeared(key: String, attachment: CommsAttachment) {
        guard isEnabled, settings.autoTranscribe, VoiceTranscriptKey.isTranscribable(attachment) else { return }
        if entries[key]?.checkedCache != true { loadCached(key) }
        var e = entries[key] ?? Entry(checkedCache: true)
        // Made already (shown or hidden as the owner left it), being made, or failed (no retry loop).
        guard e.state == nil else { return }
        e.expanded = true
        entries[key] = e
        enqueue(Job(key: key, attachment: attachment), first: false)
        changed()
    }

    /// Forget every transcript, here and on disk (sign-out, Settings › Clear Transcripts).
    public func clearAll() {
        generation += 1
        for t in running.values { t.cancel() }
        running = [:]
        queue = []
        entries = [:]
        cache.removeAll()
        changed()
    }

    // MARK: Work

    private func enqueue(_ job: Job, first: Bool) {
        guard running[job.key] == nil else { return }
        queue.removeAll { $0.key == job.key }
        var e = entries[job.key] ?? Entry(checkedCache: true)
        e.state = .loading
        entries[job.key] = e
        if first { queue.insert(job, at: 0) } else { queue.append(job) }
        pump()
    }

    private func prioritise(_ key: String) {
        guard let i = queue.firstIndex(where: { $0.key == key }) else { return }
        let job = queue.remove(at: i)
        queue.insert(job, at: 0)
    }

    private func pump() {
        while running.count < maxConcurrent, !queue.isEmpty {
            let job = queue.removeFirst()
            start(job)
        }
    }

    private func start(_ job: Job) {
        let gen = generation
        let settings = self.settings
        let fetcher = self.fetcher
        let transcriber = makeTranscriber(settings)
        running[job.key] = Task { [weak self] in
            let result: VoiceTranscriptState
            if let transcriber {
                do {
                    guard let token = job.attachment.mediaToken else { throw VoiceTranscriptionError.audio("This audio message is no longer available.") }
                    let (data, type) = try await Self.audio(token: token, fetcher: fetcher)
                    let t = try await transcriber.transcribe(audio: data, contentType: type, language: settings.language)
                    result = .ready(t)
                } catch is CancellationError {
                    return
                } catch let e as VoiceTranscriptionError {
                    result = .failed(e.message)
                } catch {
                    result = .failed(Self.message(for: error))
                }
            } else {
                result = .failed((settings.engine == .server ? VoiceTranscriptionError.notConfigured : .onDeviceUnavailable).message)
            }
            self?.finish(job.key, result, generation: gen)
        }
    }

    private func finish(_ key: String, _ result: VoiceTranscriptState, generation gen: Int) {
        guard gen == generation else { return }
        running[key] = nil
        var e = entries[key] ?? Entry(checkedCache: true)
        e.state = result
        entries[key] = e
        if case .ready = result { remember(key) }
        changed()
        pump()
    }

    /// Keep a made transcript (and whether it is hidden) on disk.
    private func remember(_ key: String) {
        guard let e = entries[key], case .ready(let t) = e.state else { return }
        cache.save(.init(key: key, transcript: t, hidden: !e.expanded))
    }

    private func changed() { revision &+= 1 }

    /// The playable bytes (the player's fetch: an expired token is exchanged once).
    static func audio(token: String, fetcher: MediaFetcher) async throws -> (Data, String) {
        do {
            return try await VoicePlayer.fetchPlayable(token: token, fetcher: fetcher)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Say it the player's way ("no longer available", "check your connection", ffmpeg…).
            throw VoiceTranscriptionError.audio(VoicePlayer.message(for: error).replacingOccurrences(of: "play this audio message", with: "transcribe this audio message"))
        }
    }

    static func message(for error: any Error) -> String {
        if error is URLError { return VoiceTranscriptionError.unreachable.message }
        return "Couldn't transcribe this audio message."
    }

    /// The engine the settings choose: this device's speech model, or the owner's server.
    static func defaultTranscriber(_ s: VoiceMessageSettings) -> (any VoiceTranscriber)? {
        switch s.engine {
        case .server:
            return s.serverEndpoint.map { ServerVoiceTranscriber(endpoint: $0) }
        case .onDevice:
            return OnDeviceVoiceTranscriber.make(language: s.language)
        }
    }
}
