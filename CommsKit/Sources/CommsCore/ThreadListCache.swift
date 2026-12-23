import CommsClient
import Foundation
import PrismAuth
import PrismTransport

/// The first screen of the conversation list as it was last seen, so a launch shows it at once
/// instead of an empty window (ARCHITECTURE §8.3: a cache of thread summaries, wiped any time).
///
/// One small file per server. It belongs to the sign-in: signing out, a rejected sign-in and a
/// fresh sign-in all delete it.
@MainActor
public final class ThreadListCache {
    /// More rows than any screen shows; the server's answer replaces them.
    static let limit = 40

    private let file: URL?
    private var rows: [CommsThread]?
    private let disk = DispatchQueue(label: "comms.thread-list-cache", qos: .utility)

    private struct Stored: Codable, Sendable { var version = 1; var threads: [CommsThread] }

    /// `file` nil keeps the rows in memory only (demo, tests).
    public init(file: URL? = nil) { self.file = file }

    private static var shared: [String: ThreadListCache] = [:]

    public static func shared(for origin: ServerOrigin) -> ThreadListCache {
        if let c = shared[origin.value] { return c }
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let c = ThreadListCache(file: base.appendingPathComponent("Comms/ThreadList/\(DraftStore.key(origin.value)).json"))
        shared[origin.value] = c
        return c
    }

    /// The rows of the last visit, pins included; empty when there are none or they cannot be read.
    public func threads() -> [CommsThread] {
        if let rows { return rows }
        let read = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? PrismJSON.decoder().decode(Stored.self, from: $0) }?.threads ?? []
        rows = read
        return read
    }

    public func save(_ threads: [CommsThread]) {
        let kept = Array(threads.prefix(Self.limit))
        guard kept != rows else { return }
        rows = kept
        guard let file else { return }
        let stored = Stored(threads: kept)
        disk.async {
            guard let data = try? PrismJSON.encoder().encode(stored) else { return }
            var dir = file.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            #if os(iOS)
            try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try? data.write(to: file, options: .atomic)
            #endif
        }
    }

    public func clear() {
        rows = []
        guard let file else { return }
        disk.sync { try? FileManager.default.removeItem(at: file) }
    }

    /// Wait for queued writes (tests, quitting).
    public func flush() { disk.sync {} }
}
