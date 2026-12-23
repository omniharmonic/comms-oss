import CommsClient
import Foundation

/// One way to call or reach someone from Comms' call menus (owner's choice 2026-11-22:
/// "Offer a menu"). Comms never places a call itself: every option is a URL the system
/// hands to FaceTime, Phone or the network's own app.
public struct CallOption: Hashable, Sendable, Identifiable {
    public enum Kind: Sendable, Hashable { case audio, video, app }

    public var title: String
    /// The number or address it goes to.
    public var detail: String?
    /// Whether another option in the same menus has this title (two FaceTime addresses, two
    /// phone numbers): the row then has to say which one it calls (`label`).
    public var titleRepeats = false
    public var systemImage: String
    public var url: URL
    public var kind: Kind
    /// The network the option belongs to: FaceTime is iMessage's call, Phone is SMS's, an
    /// app option is its handle's network.
    public var network: CommsNetwork?
    /// Whether that network is one the open conversation runs on (such options lead the menus).
    public var onThread: Bool

    public var id: String { "\(kind)|\(url.absoluteString)" }

    /// The menu row's text: the title, with the number or address it calls when the title
    /// alone would not tell two rows apart ("FaceTime · +15550102233", "FaceTime · maya@example.test").
    public var label: String {
        if titleRepeats, let detail { return "\(title) · \(detail)" }
        return title
    }

    public init(title: String, detail: String? = nil, systemImage: String, url: URL, kind: Kind, network: CommsNetwork? = nil, onThread: Bool = false) {
        self.title = title
        self.detail = detail
        self.systemImage = systemImage
        self.url = url
        self.kind = kind
        self.network = network
        self.onThread = onThread
    }
}

/// Where a number or address is known from (the server's `sources`, PrismKit `CommsContactPoint`).
enum ContactSource {
    static let imessage = "imessage", sms = "sms", whatsapp = "whatsapp", signal = "signal", email = "email", contact = "contact"
    static let known: Set<String> = [imessage, sms, whatsapp, signal, email, contact]

    /// The sources this app understands; nil when the server named none of them (an older
    /// server, or a future source): the value is then treated as it was before sources.
    static func known(_ sources: [String]?) -> Set<String>? {
        let k = Set(sources ?? []).intersection(known)
        return k.isEmpty ? nil : k
    }

    /// `a` then what `b` adds (order kept); nil when neither names any.
    static func union(_ a: [String]?, _ b: [String]?) -> [String]? {
        var out = a ?? []
        for s in b ?? [] where !out.contains(s) { out.append(s) }
        return out.isEmpty ? nil : out
    }
}

extension CommsContact {
    /// This contact with `other`'s phones, emails and handles added (deduplicated, this
    /// contact's first; a value both know keeps this contact's place and gains the other's
    /// sources and, when it has none, label). Details unions the thread's own contact with
    /// the person's: the person page can lack a DM counterpart's ghost facts the thread detail
    /// carries, and an empty person contact must never hide what the toolbar offers.
    public func merged(with other: CommsContact?) -> CommsContact {
        guard let other else { return self }
        func unite(_ mine: [CommsContactPoint], _ theirs: [CommsContactPoint], key: (CommsContactPoint) -> String) -> [CommsContactPoint] {
            var out = mine
            var at: [String: Int] = [:]
            for (i, p) in out.enumerated() where at[key(p)] == nil { at[key(p)] = i }
            for p in theirs {
                if let i = at[key(p)] {
                    out[i].sources = ContactSource.union(out[i].sources, p.sources)
                    if out[i].label == nil { out[i].label = p.label }
                } else {
                    at[key(p)] = out.count
                    out.append(p)
                }
            }
            return out
        }
        var handles = self.handles
        func hkey(_ h: CommsHandle) -> String { "\(h.network.wire)|\(h.kind.wire)|\(h.value.lowercased())" }
        var seen = Set(handles.map(hkey))
        for h in other.handles where seen.insert(hkey(h)).inserted { handles.append(h) }
        return CommsContact(phones: unite(phones, other.phones, key: Self.phoneKey), emails: unite(emails, other.emails, key: Self.emailKey), handles: handles)
    }

    static func phoneKey(_ p: CommsContactPoint) -> String { p.value.lowercased().filter { !" -().\u{00A0}".contains($0) } }
    static func emailKey(_ p: CommsContactPoint) -> String { p.value.trimmingCharacters(in: .whitespaces).lowercased() }
}

/// Builds the call menus from a contact (pure; contract §3).
///
/// Each option follows where its number or address is known from (`sources`, owner 2026-12):
/// - an iMessage number → FaceTime Audio, FaceTime, Phone; an iMessage address (it cannot be
///   dialled) → FaceTime Audio, FaceTime;
/// - an SMS number, or a number on the person note → Phone (no FaceTime);
/// - a WhatsApp / Signal number, a Telegram / Slack / … identity → "Open in <App>". None of
///   these networks documents a link that starts a call with a person (Telegram's call links
///   are for group video chats and conference calls only, core.telegram.org/api/links), so
///   the option opens the chat in the app, where its own call button is, and says so;
/// - a mail-only address → no call (the mail button takes it).
/// A value the server sent without sources (an older server) keeps every call it could take.
/// The same number or address listed twice is one, with its sources united: numbers compare
/// without their formatting, and one stored without its country code is the full number ending
/// in it; addresses compare without case. So there is at most one FaceTime and one FaceTime
/// Audio per distinct number or address, and when several remain each row names its own
/// (`CallOption.label`).
///
/// Order: options on the open conversation's networks first (in the conversation's network
/// order), then per phone FaceTime Audio, FaceTime, Phone; per email FaceTime Audio, FaceTime;
/// then the apps, each in the contact's order (the server lists the open chat's own first).
/// Deep links used — each from the network's own documentation:
/// - FaceTime / FaceTime Audio / Phone: Apple's `facetime://`, `facetime-audio://`, `tel:`.
/// - WhatsApp: `https://wa.me/<number>` (WhatsApp Help Center "click to chat").
/// - Telegram: `tg://resolve?domain=<username>` and `tg://resolve?phone=<number>`
///   (core.telegram.org/api/links), `tg://user?id=<id>` (Bot API mention links).
/// - Signal: `https://signal.me/#p/<+number>` (the link Signal's apps generate and open).
/// - Slack: `slack://user?team=<TEAM>&id=<USER>` (Slack deep-linking reference).
/// - X: `https://x.com/messages/compose?recipient_id=<id>` (X for Websites, DM button).
/// - Instagram: `https://ig.me/m/<username>` (Meta's Instagram Messaging "ig.me links").
/// - LinkedIn: `https://www.linkedin.com/in/<public id>` (the public profile URL; LinkedIn
///   documents no messaging link). Only for a public id (`username`), never a member URN.
/// Discord and Messenger have no documented link to a person, so they offer none.
public enum CallRoutes {
    public static func options(contact: CommsContact?, networks: [CommsNetwork] = []) -> [CallOption] {
        guard let contact else { return [] }
        var out: [CallOption] = []
        var seen = Set<String>()
        func add(_ o: CallOption?) { if let o, seen.insert(o.id).inserted { out.append(o) } }

        for (number, sources) in phonePoints(contact.phones) {
            let from = ContactSource.known(sources)
            if from?.contains(ContactSource.imessage) ?? true {
                add(url("facetime-audio://\(number)").map { CallOption(title: "FaceTime Audio", detail: number, systemImage: "phone", url: $0, kind: .audio, network: .imessage) })
                add(url("facetime://\(number)").map { CallOption(title: "FaceTime", detail: number, systemImage: "video", url: $0, kind: .video, network: .imessage) })
            }
            // An iMessage number is a phone number too (owner 2026-12-07); a WhatsApp / Signal-only one offers its app alone.
            if from.map({ !$0.isDisjoint(with: [ContactSource.imessage, ContactSource.sms, ContactSource.contact]) }) ?? true {
                add(url("tel:\(number)").map { CallOption(title: "Phone", detail: number, systemImage: "phone.arrow.up.right", url: $0, kind: .audio, network: .sms) })
            }
        }
        for (address, sources) in points(contact.emails, value: emailAddress) where ContactSource.known(sources)?.contains(ContactSource.imessage) ?? true {
            add(url("facetime-audio://\(address)").map { CallOption(title: "FaceTime Audio", detail: address, systemImage: "phone", url: $0, kind: .audio, network: .imessage) })
            add(url("facetime://\(address)").map { CallOption(title: "FaceTime", detail: address, systemImage: "video", url: $0, kind: .video, network: .imessage) })
        }
        for h in contact.handles { add(appOption(h)) }
        // The open conversation's networks first (in its order); everything else as built.
        func rank(_ o: CallOption) -> Int { o.network.flatMap { networks.firstIndex(of: $0) } ?? Int.max }
        let ordered = out.enumerated().sorted { a, b in
            let ra = rank(a.element), rb = rank(b.element)
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map { var o = $0.element; o.onThread = rank(o) != Int.max; return o }
        var titles: [String: Int] = [:]
        for o in ordered { titles[o.title, default: 0] += 1 }
        return ordered.map { var o = $0; o.titleRepeats = titles[o.title, default: 0] > 1; return o }
    }

    /// Valid numbers once each (the first one's place), sources united. A number stored
    /// without `+` ("303 555 0102" on a person note) is the same number as a full one ending
    /// in its digits ("+1 303 555 0102" from iMessage): the full number is the one kept, so
    /// the pair is not offered twice, once under a number that is missing its country code.
    private static func phonePoints(_ list: [CommsContactPoint]) -> [(String, [String]?)] {
        var out: [(value: String, sources: [String]?, bare: Bool)] = []
        for p in list {
            guard let v = phoneNumber(p.value) else { continue }
            let bare = !p.value.trimmingCharacters(in: .whitespaces).hasPrefix("+")
            let digits = v.dropFirst()
            if let i = out.firstIndex(where: { o in
                let theirs = o.value.dropFirst()
                return theirs == digits || (bare && theirs.hasSuffix(digits)) || (o.bare && digits.hasSuffix(theirs))
            }) {
                out[i].sources = ContactSource.union(out[i].sources, p.sources)
                if v.count > out[i].value.count { out[i].value = v; out[i].bare = bare }
                else if v == out[i].value, !bare { out[i].bare = false }
            } else {
                out.append((v, p.sources, bare))
            }
        }
        return out.map { ($0.value, $0.sources) }
    }

    /// Valid values once each (the first spelling's place), with the sources of every entry
    /// for the same value united; nil sources when no entry named any.
    private static func points(_ list: [CommsContactPoint], value: (String) -> String?) -> [(String, [String]?)] {
        var out: [(String, [String]?)] = []
        var at: [String: Int] = [:]
        for p in list {
            guard let v = value(p.value) else { continue }
            if let i = at[v.lowercased()] { out[i].1 = ContactSource.union(out[i].1, p.sources) }
            else { at[v.lowercased()] = out.count; out.append((v, p.sources)) }
        }
        return out
    }

    /// The audio button's menu: audio calls and the apps, the open conversation's first.
    public static func audio(_ options: [CallOption]) -> [CallOption] {
        let mine = options.filter { $0.kind != .video }
        return mine.filter(\.onThread) + mine.filter { !$0.onThread && $0.kind == .audio } + mine.filter { !$0.onThread && $0.kind == .app }
    }

    /// The video button's menu: video calls and the apps, the open conversation's first.
    public static func video(_ options: [CallOption]) -> [CallOption] {
        let mine = options.filter { $0.kind != .audio }
        return mine.filter(\.onThread) + mine.filter { !$0.onThread && $0.kind == .video } + mine.filter { !$0.onThread && $0.kind == .app }
    }

    /// The transcript toolbar's one menu: the open conversation's options first, then video
    /// calls, audio calls and the apps.
    public static func toolbar(_ options: [CallOption]) -> [CallOption] {
        func byKind(_ list: [CallOption]) -> [CallOption] {
            list.filter { $0.kind == .video } + list.filter { $0.kind == .audio } + list.filter { $0.kind == .app }
        }
        return byKind(options.filter(\.onThread)) + byKind(options.filter { !$0.onThread })
    }

    /// The first email address, for the Details card's mail button.
    public static func mail(contact: CommsContact?) -> URL? {
        contact?.emails.lazy.compactMap { emailAddress($0.value) }.first.flatMap { url("mailto:\($0)") }
    }

    // MARK: Apps

    static func appOption(_ h: CommsHandle) -> CallOption? {
        func app(_ name: String, _ link: URL?) -> CallOption? {
            link.map { CallOption(title: "Open in \(name)", detail: h.value, systemImage: "arrow.up.forward.app", url: $0, kind: .app, network: h.network) }
        }
        switch (h.network, h.kind) {
        case (.whatsapp, .phone):
            return phoneNumber(h.value).flatMap { app("WhatsApp", url("https://wa.me/\($0.dropFirst())")) }
        case (.unknown("signal"), .phone):
            return phoneNumber(h.value).flatMap { app("Signal", url("https://signal.me/#p/\($0)")) }
        case (.telegram, .username):
            let name = h.value.hasPrefix("@") ? String(h.value.dropFirst()) : h.value
            guard name.matchesWhole(#"[A-Za-z][A-Za-z0-9_]{3,31}"#) else { return nil }
            return app("Telegram", url("tg://resolve?domain=\(name)"))
        case (.telegram, .phone):
            return phoneNumber(h.value).flatMap { app("Telegram", url("tg://resolve?phone=\($0.dropFirst())")) }
        case (.telegram, .userId):
            return digits(h.value).flatMap { app("Telegram", url("tg://user?id=\($0)")) }
        case (.unknown("slack"), .userId):
            // The server writes Slack ids as "TEAM-USER" (bridge ghost localpart).
            let parts = h.value.uppercased().split(separator: "-")
            guard parts.count == 2, parts.allSatisfy({ $0.matchesWhole(#"[A-Z0-9]{2,32}"#) }),
                  parts[0].hasPrefix("T") || parts[0].hasPrefix("E") else { return nil }
            return app("Slack", url("slack://user?team=\(parts[0])&id=\(parts[1])"))
        case (.instagram, .username):
            let name = h.value.hasPrefix("@") ? String(h.value.dropFirst()) : h.value
            guard name.matchesWhole(#"[A-Za-z0-9._]{1,30}"#) else { return nil }
            return app("Instagram", url("https://ig.me/m/\(name)"))
        case (.linkedin, .username):
            guard h.value.matchesWhole(#"[A-Za-z0-9-]{3,100}"#) else { return nil }
            return app("LinkedIn", url("https://www.linkedin.com/in/\(h.value)"))
        case (.x, .userId):
            return digits(h.value).flatMap { app("X", url("https://x.com/messages/compose?recipient_id=\($0)")) }
        default:
            return nil
        }
    }

    // MARK: Values (strict: anything else offers nothing)

    /// `+` and 7–15 digits (E.164) from a stored number; spaces, dashes, dots and brackets dropped.
    static func phoneNumber(_ raw: String) -> String? {
        let kept = raw.filter { !" -().\u{00A0}".contains($0) }
        let body = kept.hasPrefix("+") ? kept.dropFirst() : Substring(kept)
        // E.164: no country code starts with 0 (a "00…" international prefix is not E.164).
        guard (7...15).contains(body.count), body.first != "0", body.allSatisfy(\.isASCII), body.allSatisfy(\.isNumber) else { return nil }
        return "+" + body
    }

    static func emailAddress(_ raw: String) -> String? {
        let v = raw.trimmingCharacters(in: .whitespaces)
        guard v.count <= 254, v.matchesWhole(CallLinks.email) else { return nil }
        return v
    }

    static func digits(_ raw: String) -> String? {
        (1...20).contains(raw.count) && raw.allSatisfy({ $0.isASCII && $0.isNumber }) ? raw : nil
    }

    static func url(_ s: String) -> URL? { URL(string: s) }
}

/// The exact URL shapes call menus may open — separate from message links (`SafeLinks`),
/// which open only http(s). Each is matched against the WHOLE string (`\A…\z`): what a
/// `CallOption` builds passes, any other host, path, query or trailing byte does not.
public enum CallLinks {
    static let e164 = #"\+[1-9][0-9]{6,14}"#
    /// No `%` in the local part: a percent-escape would be decoded differently from what
    /// the menu shows.
    static let email = #"[A-Za-z0-9._+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}"#
    static let shapes: [String] = [
        #"tel:"# + e164,
        #"facetime(-audio)?://("# + e164 + "|" + email + ")",
        #"mailto:"# + email,
        #"tg://resolve\?domain=[A-Za-z][A-Za-z0-9_]{3,31}"#,
        #"tg://resolve\?phone=[1-9][0-9]{6,14}"#,
        #"tg://user\?id=[0-9]{1,20}"#,
        #"slack://user\?team=[A-Z0-9]{2,32}&id=[A-Z0-9]{2,32}"#,
        #"https://wa\.me/[1-9][0-9]{6,14}"#,
        #"https://signal\.me/#p/"# + e164,
        #"https://x\.com/messages/compose\?recipient_id=[0-9]{1,20}"#,
        #"https://ig\.me/m/[A-Za-z0-9._]{1,30}"#,
        #"https://www\.linkedin\.com/in/[A-Za-z0-9-]{3,100}"#,
    ]

    public static func isAllowed(_ url: URL) -> Bool {
        let s = url.absoluteString
        return shapes.contains { s.matchesWhole($0) }
    }
}

extension StringProtocol {
    /// Whether the whole string (no trailing newline) matches `pattern`.
    func matchesWhole(_ pattern: String) -> Bool {
        range(of: #"\A(?:"# + pattern + #")\z"#, options: .regularExpression) != nil
    }
}
