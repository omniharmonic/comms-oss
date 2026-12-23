import CommsClient
import CryptoKit
import Foundation
import Observation
import PrismAuth
import PrismTransport

/// What the owner had written in one conversation but not sent.
public struct ComposerDraft: Sendable, Equatable {
    public var text: String
    public var mentions: [ComposerMention]
    public var attachments: [OutgoingAttachment]
    public var context: ComposerContext

    public init(text: String = "", mentions: [ComposerMention] = [], attachments: [OutgoingAttachment] = [], context: ComposerContext = .init()) {
        self.text = text
        self.mentions = mentions
        self.attachments = attachments
        self.context = context
    }

    public var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty }

    /// One line for the conversation list.
    public var preview: String {
        let t = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { return t }
        switch attachments.count {
        case 0: return ""
        case 1:
            switch attachments[0].kind {
            case .image: return "Photo"
            case .video: return "Video"
            case .voice: return "Audio Message"
            case .file: return attachments[0].filename
            }
        case let n: return "\(n) Attachments"
        }
    }
}

/// Where a draft was going. Kept with the text, so a restored draft can never go somewhere the
/// owner did not choose: a private instruction to Omni comes back as one, a forum message keeps
/// its topic.
public struct ComposerContext: Codable, Sendable, Equatable {
    public var replyTo: CommsMessage?
    /// The channel picked in a merged conversation (nil = the conversation's default).
    public var channel: CommsChannelRef?
    /// A forum: the topic the message was going to.
    public var topicID: String?
    public var replyAll: Bool
    /// The field was in Omni mode; the text is an instruction to Omni, never a chat message.
    public var forOmni: Bool
    /// The messages that instruction is about.
    public var omniMessageIDs: [String]

    public init(replyTo: CommsMessage? = nil, channel: CommsChannelRef? = nil, topicID: String? = nil, replyAll: Bool = false, forOmni: Bool = false, omniMessageIDs: [String] = []) {
        self.replyTo = replyTo
        self.channel = channel
        self.topicID = topicID
        self.replyAll = replyAll
        self.forOmni = forOmni
        self.omniMessageIDs = omniMessageIDs
    }
}

/// The owner's unsent messages, one draft per conversation, for one signed-in server.
///
/// Drafts used to exist only as the composer view's own state: leaving the conversation (or the
/// app being closed) threw them away. Here they outlive the view, and the app: each conversation
/// has a folder under Application Support with its text and copies of its attachments.
///
/// - A draft is cleared when the owner empties the field or sends it.
/// - Sending moves it to `unsent` until the server has accepted it. If the app is closed first,
///   or the send failed and was never retried, the next launch puts it back in the composer.
///   Nothing is ever sent from here.
/// - Signing out, or signing in afresh, deletes every draft (they belong to that sign-in).
@MainActor @Observable
public final class DraftStore {
    /// "Draft: …" in the conversation list. Set when the owner leaves a conversation (as in
    /// Messages), not on every keystroke.
    public private(set) var previews: [String: String] = [:]
    /// Bumped when a draft changed underneath an open composer, which then starts again from it.
    public private(set) var revisions: [String: Int] = [:]

    @ObservationIgnored private var entries: [String: Entry] = [:]
    @ObservationIgnored private var dirty: Set<String> = []
    @ObservationIgnored private var pendingWrite: Task<Void, Never>?
    @ObservationIgnored private let directory: URL?
    @ObservationIgnored private let writeDelay: Duration
    @ObservationIgnored private let now: @MainActor () -> Date
    /// Disk work, in order: a flush waits for everything queued before it.
    @ObservationIgnored private let disk = DispatchQueue(label: "comms.drafts", qos: .userInitiated)

    private struct Entry {
        var current: ComposerDraft?
        /// Attachments of a draft read from disk, loaded when the conversation is opened.
        var stored: [StoredAttachment] = []
        /// Handed to the outbox, not yet accepted by the server.
        var unsent: [Unsent] = []
        /// Put back in the composer at launch; removed again if the conversation shows they
        /// did go out.
        var recovered: [Recovered] = []
    }

    private struct Unsent {
        var draft: ComposerDraft
        var clientID: String?
        var at: Date
    }

    private struct Recovered: Codable, Sendable {
        var text: String
        var clientID: String?
        var attachmentIDs: [UUID]
        var at: Date
    }

    /// `directory` nil keeps drafts in memory only (demo, previews).
    public init(directory: URL? = nil, writeDelay: Duration = .milliseconds(400), now: @escaping @MainActor () -> Date = { Date() }) {
        self.directory = directory
        self.writeDelay = writeDelay
        self.now = now
        load()
    }

    @ObservationIgnored private static var shared: [String: DraftStore] = [:]

    /// The one store for a server (a Mac may have several windows on it).
    public static func shared(for origin: ServerOrigin) -> DraftStore {
        if let s = shared[origin.value] { return s }
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let s = DraftStore(directory: base.appendingPathComponent("Comms/Drafts/\(key(origin.value))", isDirectory: true))
        shared[origin.value] = s
        return s
    }

    // MARK: Reading

    /// The draft to show when the conversation opens.
    public func draft(for threadID: String) -> ComposerDraft? {
        guard var e = entries[threadID], var d = e.current else { return nil }
        if !e.stored.isEmpty {
            d.attachments += e.stored.compactMap { materialize($0, threadID: threadID) }
            e.stored = []
            e.current = d.isEmpty ? nil : d
            entries[threadID] = e
        }
        return d.isEmpty ? nil : d
    }

    // MARK: Writing

    /// The composer changed. Empty = no draft.
    public func update(_ threadID: String, _ draft: ComposerDraft) {
        var e = entries[threadID] ?? Entry()
        let value = draft.isEmpty ? nil : draft
        guard e.current != value else { return }
        e.current = value
        if value == nil {
            e.stored = []
            e.recovered = []
            if previews[threadID] != nil { previews[threadID] = nil }
        }
        entries[threadID] = e
        touch(threadID)
    }

    /// Only where it is going changed (a reply started, another channel picked).
    public func update(_ threadID: String, context: ComposerContext) {
        guard var d = entries[threadID]?.current, d.context != context else { return }
        d.context = context
        entries[threadID]?.current = d
        touch(threadID)
    }

    /// The owner left the conversation: the list may show the draft now.
    public func publish(_ threadID: String) {
        let p = entries[threadID]?.current?.preview
        if previews[threadID] != p { previews[threadID] = p }
    }

    // MARK: Sending

    /// Send was pressed: keep a copy until the server has it.
    public func handOver(_ threadID: String, _ draft: ComposerDraft) {
        guard !draft.isEmpty else { return }
        entries[threadID, default: Entry()].unsent.append(Unsent(draft: draft, clientID: nil, at: now()))
        guard directory != nil else { return }
        write(threadID) // at once: the app may be closed the moment Send is pressed
    }

    /// The outbox gave the text of a handed-over draft its clientId.
    func queued(_ threadID: String, text: String, clientID: String) {
        guard let i = entries[threadID]?.unsent.firstIndex(where: {
            $0.clientID == nil && $0.draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == text
        }) else { return }
        entries[threadID]?.unsent[i].clientID = clientID
        touch(threadID)
    }

    /// The server accepted this message, or the owner deleted it: its copy goes.
    func settled(_ threadID: String, clientID: String) {
        guard var e = entries[threadID], !e.unsent.isEmpty else { return }
        for i in e.unsent.indices {
            if e.unsent[i].clientID == clientID { e.unsent[i].draft.text = "" }
            e.unsent[i].draft.attachments.removeAll { $0.id.uuidString.lowercased() == clientID }
        }
        e.unsent.removeAll(where: \.draft.isEmpty)
        entries[threadID] = e
        touch(threadID)
    }

    /// "Send Again as New Message": the same content under a new clientId.
    func renamed(_ threadID: String, from old: String, to new: PendingSend) {
        guard var e = entries[threadID] else { return }
        for i in e.unsent.indices {
            if e.unsent[i].clientID == old { e.unsent[i].clientID = new.clientID }
            if case .attachment(let a) = new.content, let j = e.unsent[i].draft.attachments.firstIndex(where: { $0.id.uuidString.lowercased() == old }) {
                e.unsent[i].draft.attachments[j] = a
            }
        }
        entries[threadID] = e
        touch(threadID)
    }

    /// The conversation loaded: a message put back at launch that did reach the server (the app
    /// was closed before the answer) leaves the composer, so it is not sent twice.
    func reconcile(_ threadID: String, messages: [CommsMessage]) {
        guard var e = entries[threadID], !e.recovered.isEmpty else { return }
        guard var d = draft(for: threadID) else { return }
        e = entries[threadID] ?? e
        let before = d
        let mine = messages.filter { $0.sender.isSelf && !$0.redacted }
        e.recovered = e.recovered.compactMap { r in
            var r = r
            let sent = Set(mine.compactMap { $0.clientId?.lowercased() })
            d.attachments.removeAll { r.attachmentIDs.contains($0.id) && sent.contains($0.id.uuidString.lowercased()) }
            let body = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let arrived = !body.isEmpty && (r.clientID.map(sent.contains) ?? false || mine.contains {
                $0.sentAt >= r.at.addingTimeInterval(-Outbox.echoClockSkew) && $0.body?.plain.trimmingCharacters(in: .whitespacesAndNewlines) == body
            })
            if arrived, let range = d.text.range(of: body) {
                d.text = d.text.replacingCharacters(in: range, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                d.mentions = []
                r.text = ""
            }
            return r
        }
        guard d != before else { return }
        e.current = d.isEmpty ? nil : d
        if d.isEmpty { e.recovered = [] }
        entries[threadID] = e
        if previews[threadID] != nil { publish(threadID) }
        revisions[threadID, default: 0] += 1
        touch(threadID)
    }

    // MARK: Lifecycle

    /// Write everything now (the app is going to the background or quitting).
    public func flush() {
        pendingWrite?.cancel()
        pendingWrite = nil
        writeDirty()
        disk.sync {}
    }

    /// Delete every draft (sign-out, or a new sign-in).
    public func clearAll() {
        pendingWrite?.cancel()
        pendingWrite = nil
        dirty = []
        entries = [:]
        previews = [:]
        guard let directory else { return }
        disk.sync { try? FileManager.default.removeItem(at: directory) }
    }

    private func touch(_ threadID: String) {
        guard directory != nil else { return }
        dirty.insert(threadID)
        guard pendingWrite == nil else { return }
        pendingWrite = Task { [weak self, writeDelay] in
            try? await Task.sleep(for: writeDelay)
            guard !Task.isCancelled, let self else { return }
            pendingWrite = nil
            writeDirty()
        }
    }

    // MARK: Disk

    private struct StoredAttachment: Codable, Sendable {
        var id: UUID
        var file: String
        var inMemory: Bool
        var kind, mime, filename: String
        var durationMs: Int?
        var waveform: [Int]?
        var pixelWidth, pixelHeight: Int?

        init(_ a: OutgoingAttachment) {
            id = a.id
            inMemory = !a.data.isEmpty
            let ext = a.fileURL?.pathExtension ?? (a.filename as NSString).pathExtension
            file = a.id.uuidString + (ext.isEmpty || ext.contains("/") ? "" : "." + ext)
            kind = a.kind.rawValue
            mime = a.mime
            filename = a.filename
            durationMs = a.durationMs
            waveform = a.waveform
            pixelWidth = a.pixelWidth
            pixelHeight = a.pixelHeight
        }
    }

    private struct StoredDraft: Codable, Sendable {
        var text: String
        var mentions: [ComposerMention]
        var attachments: [StoredAttachment]
        var context: ComposerContext
    }

    private struct StoredEntry: Codable, Sendable {
        struct Unsent: Codable, Sendable { var draft: StoredDraft; var clientID: String?; var at: Date }
        var threadID: String
        var current: StoredDraft?
        var unsent: [Unsent]
        var recovered: [Recovered]
    }

    static func key(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func folder(_ threadID: String) -> URL? { directory?.appendingPathComponent(Self.key(threadID), isDirectory: true) }

    private func writeDirty() {
        let ids = dirty
        dirty = []
        for id in ids { write(id) }
    }

    private func write(_ threadID: String) {
        guard let directory, let folder = folder(threadID) else { return }
        let e = entries[threadID] ?? Entry()
        guard e.current != nil || !e.unsent.isEmpty else {
            entries[threadID] = nil
            disk.async { try? FileManager.default.removeItem(at: folder) }
            return
        }
        func stored(_ d: ComposerDraft, extra: [StoredAttachment] = []) -> StoredDraft {
            StoredDraft(text: d.text, mentions: d.mentions, attachments: d.attachments.map(StoredAttachment.init) + extra, context: d.context)
        }
        let record = StoredEntry(threadID: threadID, current: e.current.map { stored($0, extra: e.stored) },
                                 unsent: e.unsent.map { .init(draft: stored($0.draft), clientID: $0.clientID, at: $0.at) }, recovered: e.recovered)
        guard let json = try? JSONEncoder().encode(record) else { return }
        let live = (e.current?.attachments ?? []) + e.unsent.flatMap(\.draft.attachments)
        let files = live.map { (name: StoredAttachment($0).file, data: $0.data, url: $0.fileURL) }
        let keep = Set(files.map(\.name) + e.stored.map(\.file) + [Self.recordName])
        disk.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            // Unsent words stay on this device: not in iCloud or computer backups.
            var root = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? root.setResourceValues(values)
            for f in files {
                let to = folder.appendingPathComponent(f.name)
                guard !fm.fileExists(atPath: to.path) else { continue }
                if f.data.isEmpty, let from = f.url { try? fm.copyItem(at: from, to: to) } else { try? f.data.write(to: to, options: Self.options) }
            }
            try? json.write(to: folder.appendingPathComponent(Self.recordName), options: Self.options)
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where !keep.contains(name) {
                try? fm.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }

    private nonisolated static let recordName = "draft.json"

    /// Readable once the device has been unlocked after a restart, not only while it is unlocked:
    /// the last words are written as the owner locks the phone.
    private nonisolated static var options: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        [.atomic]
        #endif
    }

    private func load() {
        guard let directory else { return }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
            let file = directory.appendingPathComponent(name).appendingPathComponent(Self.recordName)
            guard let data = try? Data(contentsOf: file), let r = try? JSONDecoder().decode(StoredEntry.self, from: data) else { continue }
            // What was being sent when the app closed comes first, then what was typed after it.
            var parts = r.unsent.map(\.draft)
            if let c = r.current { parts.append(c) }
            guard let first = parts.first else { continue }
            var e = Entry()
            // An instruction to Omni and a message are never joined: the one typed last wins the
            // field unless both have the same destination.
            let last = r.current ?? first
            let joined = parts.filter { $0.context.forOmni == last.context.forOmni }
            let text = joined.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
            e.current = ComposerDraft(text: text, mentions: joined.count == 1 ? joined[0].mentions : [], context: last.context)
            e.stored = joined.flatMap(\.attachments)
            e.recovered = r.recovered + r.unsent.map { Recovered(text: $0.draft.text, clientID: $0.clientID, attachmentIDs: $0.draft.attachments.map(\.id), at: $0.at) }
            entries[r.threadID] = e
            var shown = e.current ?? ComposerDraft()
            shown.attachments = e.stored.map { OutgoingAttachment(id: $0.id, kind: CommsOutgoingKind(rawValue: $0.kind) ?? .file, mime: $0.mime, filename: $0.filename) }
            previews[r.threadID] = shown.preview
        }
    }

    private func materialize(_ s: StoredAttachment, threadID: String) -> OutgoingAttachment? {
        guard let kind = CommsOutgoingKind(rawValue: s.kind), let from = folder(threadID)?.appendingPathComponent(s.file) else { return nil }
        // After the launch sweep of the temporary folder, so the copy made here is not swept.
        OutgoingFiles.sweepOnce()
        var data = Data()
        var url: URL?
        if s.inMemory {
            guard let d = try? Data(contentsOf: from), !d.isEmpty else { return nil }
            data = d
        } else {
            let copy = OutgoingFiles.newURL(extension: from.pathExtension)
            guard (try? FileManager.default.copyItem(at: from, to: copy)) != nil else { return nil }
            url = copy
        }
        return OutgoingAttachment(id: s.id, kind: kind, data: data, fileURL: url, mime: s.mime, filename: s.filename, durationMs: s.durationMs,
                                  waveform: s.waveform, pixelWidth: s.pixelWidth, pixelHeight: s.pixelHeight)
    }
}
