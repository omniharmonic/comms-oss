import CommsCore
import PrismModels
import SwiftUI

/// One attachment as Messages draws it:
/// - image / video / sticker: the picture at its aspect ratio (capped to the media box),
///   clipped by the bubble shape, tail included (the picture fills the tail too); video adds
///   a play glyph; a sticker has no bubble;
/// - voice / audio: a bubble with a play circle, a waveform and the duration;
/// - file / location / unknown: a bubble with an icon and a label.
/// Bytes come from the environment's `MediaLoader` (authenticated backend), never a URL.
public struct MediaBubble: View {
    let attachment: CommsAttachment
    let fill: BubbleFill
    let tail: Bool
    /// A voice message's transcript key (`VoiceTranscriptKey`); nil = no transcript offered
    /// (Omni's media drafts).
    let transcriptKey: String?

    @Environment(\.bubbleMetrics) private var metrics
    @Environment(\.bubbleMaxWidth) private var maxWidth
    @Environment(\.colorScheme) private var scheme

    public init(_ attachment: CommsAttachment, fill: BubbleFill, tail: Bool, transcriptKey: String? = nil) {
        self.attachment = attachment
        self.fill = fill
        self.tail = tail
        self.transcriptKey = transcriptKey
    }

    var outgoing: Bool { fill != .incoming }

    public var body: some View {
        switch attachment.kind {
        case .image, .video:
            picture
        case .sticker:
            MediaImageView(token: attachment.mediaToken ?? attachment.thumbToken, placeholder: .clear)
                .scaledToFit()
                .frame(width: min(120, mediaSize.width), height: min(120, mediaSize.width) / max(aspect, 0.1))
        case .voice, .audio:
            VoiceBubble(attachment: attachment, fill: fill, tail: tail, transcriptKey: transcriptKey)
        case .file:
            labelBubble(symbol: "doc.fill", title: attachment.name ?? "File", subtitle: attachment.size.map(Self.byteString))
        case .location:
            labelBubble(symbol: "mappin.circle.fill", title: "Location", subtitle: attachment.geo)
        case .unknown:
            labelBubble(symbol: "paperclip", title: attachment.name ?? "Attachment", subtitle: nil)
        }
    }

    var aspect: CGFloat {
        guard let w = attachment.w, let h = attachment.h, w > 0, h > 0 else { return 4.0 / 3.0 }
        return CGFloat(w) / CGFloat(h)
    }

    /// The picture's size: as wide as the media box allows, at the attachment's aspect ratio,
    /// then shrunk to the max height.
    var mediaSize: CGSize {
        let boxW = min(metrics.mediaMaxWidth, maxWidth ?? metrics.mediaMaxWidth)
        var size = CGSize(width: boxW, height: boxW / aspect)
        if size.height > metrics.mediaMaxHeight {
            size = CGSize(width: metrics.mediaMaxHeight * aspect, height: metrics.mediaMaxHeight)
        }
        return CGSize(width: size.width.rounded(), height: size.height.rounded())
    }

    private var picture: some View {
        let size = mediaSize
        let drop = tail ? metrics.tailDrop : 0
        // A video's frame is its thumbnail. Without one, a file typed as a movie is a plain tile
        // (its bytes are not a picture to decode); an untyped or image-typed one is tried as before.
        let movie = attachment.mime.map { !$0.hasPrefix("image/") } ?? false
        let token = attachment.kind == .video ? (attachment.thumbToken ?? (movie ? nil : attachment.mediaToken)) : (attachment.mediaToken ?? attachment.thumbToken)
        return MediaImageView(token: token, placeholder: BubblePalette(scheme: scheme).incomingFill)
            .frame(width: size.width, height: size.height + drop)
            .clipShape(BubbleShape(tail: tail, outgoing: outgoing, radius: metrics.radius, bottomInset: drop))
            .overlay {
                if attachment.kind == .video {
                    Image(systemName: "play.fill")
                        .font(.system(size: metrics.bodySize * 1.2, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: metrics.minHeight * 1.4, height: metrics.minHeight * 1.4)
                        .background(Circle().fill(.black.opacity(0.4)))
                        .padding(.bottom, drop)
                }
            }
            .padding(.bottom, -drop)
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .onTapGesture { MediaViewer.shared.open(attachment) }
            .accessibilityLabel(attachment.kind == .video ? "Video" : "Photo")
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(MediaViewer.openHint)
            .accessibilityAction { MediaViewer.shared.open(attachment) }
    }

    private func labelBubble(symbol: String, title: String, subtitle: String?) -> some View {
        let palette = BubblePalette(scheme: scheme)
        let text = palette.text(outgoing: outgoing)
        return HStack(spacing: metrics.padH * 0.7) {
            Image(systemName: symbol)
                .font(.system(size: metrics.bodySize * 1.6))
                .foregroundStyle(outgoing ? AnyShapeStyle(text) : AnyShapeStyle(palette.secondary))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: metrics.bodySize, weight: .semibold)).lineLimit(2)
                if let subtitle {
                    Text(subtitle).font(.system(size: metrics.bodySize - 2)).opacity(0.7).lineLimit(1)
                }
            }
            .foregroundStyle(text)
        }
        .padding(.horizontal, metrics.padH)
        .padding(.vertical, metrics.padV)
        .frame(minHeight: metrics.minHeight)
        .background(BubbleFillView(shape: BubbleShape(tail: tail, outgoing: outgoing, radius: metrics.radius), fill: fill))
    }

    static func byteString(_ n: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }
}

/// Audio message: play circle, waveform, duration (UX spec §5). The waveform is drawn from
/// a stable hash of the media token until real levels are available. Tap plays it in place
/// (`VoicePlayer`): the button becomes pause, the waveform fills as it plays and the time counts
/// down, as in Messages.
///
/// Voice messages (owner request, 2026-12-06):
/// - while a message is playing or paused, a speed pill (1× / 1.25× / 1.5× / 2×) sits before the
///   time; a tap moves to the next speed, at once and for every message after it;
/// - a transcript button at the trailing edge shows what was said under the waveform (made on
///   this device or by the owner's own server, `VoiceTranscriptStore`), with a spinner while it
///   is made and the reason plus Try Again when it could not be.
struct VoiceBubble: View {
    let attachment: CommsAttachment
    let fill: BubbleFill
    let tail: Bool
    var transcriptKey: String? = nil

    @Environment(\.bubbleMetrics) private var metrics
    @Environment(\.colorScheme) private var scheme
    @Environment(\.voiceTranscripts) private var transcriptDisplays
    private let player = VoicePlayer.shared
    private let transcripts = VoiceTranscriptStore.shared

    var outgoing: Bool { fill != .incoming }

    /// The transcript as the row was measured with it.
    var transcript: VoiceTranscriptDisplay { transcriptKey.flatMap { transcriptDisplays[$0] } ?? .none }
    var offersTranscript: Bool { transcriptKey != nil && transcripts.isEnabled && VoiceTranscriptKey.isTranscribable(attachment) }

    var body: some View {
        let palette = BubblePalette(scheme: scheme)
        let ink = outgoing ? Color.white : palette.secondary
        let current = player.isCurrent(attachment)
        let playing = current && player.isPlaying
        let shown = transcript.expanded && offersTranscript
        VStack(alignment: .leading, spacing: metrics.padV * 0.6) {
            controls(ink: ink, current: current, playing: playing)
            if shown {
                transcriptView(palette: palette)
                    .padding(.leading, metrics.padV * 0.4)
                    .padding(.bottom, metrics.padV * 0.2)
            }
        }
        .padding(.leading, metrics.padV)
        .padding(.trailing, metrics.padH)
        .padding(.vertical, metrics.padV * 0.8)
        .frame(width: metrics.voiceWidth, alignment: .leading)
        .frame(minHeight: metrics.minHeight * 1.2)
        .background(BubbleFillView(shape: BubbleShape(tail: tail, outgoing: outgoing, radius: metrics.radius), fill: fill))
        .task(id: transcriptKey) {
            if let transcriptKey, offersTranscript { transcripts.bubbleAppeared(key: transcriptKey, attachment: attachment) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Audio message, \(Self.duration(attachment.durationMs))")
        .accessibilityValue(Self.accessibilityValue(shown ? transcript.state : nil))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(playing ? "Pauses" : "Plays")
        .accessibilityAction { player.toggle(attachment) }
        .accessibilityActions {
            if current {
                Button("Playback speed \(player.speed.label)") { player.cycleSpeed() }
            }
            if offersTranscript, let transcriptKey {
                Button(shown ? "Hide transcript" : "Show transcript") { transcripts.toggle(key: transcriptKey, attachment: attachment) }
            }
        }
    }

    private func controls(ink: Color, current: Bool, playing: Bool) -> some View {
        let circle = metrics.minHeight * 0.75
        let loading = current && player.isLoading
        return HStack(spacing: metrics.padH * 0.6) {
            ZStack {
                Circle().fill(outgoing ? Color.white : Tokens.color.accent.color)
                if loading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(outgoing ? outgoingInk : Color.white)
                } else {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: circle * 0.42, weight: .bold))
                        .foregroundStyle(outgoing ? outgoingInk : Color.white)
                        .offset(x: playing ? 0 : circle * 0.04)
                }
            }
            .frame(width: circle, height: circle)
            Waveform(seed: attachment.mediaToken ?? "", color: ink.opacity(outgoing ? 0.9 : 0.8),
                     played: current ? player.progress : 0, unplayed: ink.opacity(outgoing ? 0.45 : 0.35))
                .frame(height: metrics.minHeight * 0.5)
            if current && !loading {
                SpeedPill(speed: player.speed, ink: ink, size: metrics.bodySize - 4) { player.cycleSpeed() }
            }
            Text(Self.duration(current && player.remaining != nil ? Int((player.remaining ?? 0) * 1000) : attachment.durationMs))
                .font(.system(size: metrics.bodySize - 2).monospacedDigit())
                .foregroundStyle(ink)
                .fixedSize()
            if offersTranscript, let transcriptKey {
                Button {
                    transcripts.toggle(key: transcriptKey, attachment: attachment)
                } label: {
                    Image(systemName: transcript.expanded ? "quote.bubble.fill" : "quote.bubble")
                        .font(.system(size: metrics.bodySize - 2, weight: .semibold))
                        .foregroundStyle(ink)
                        .frame(minWidth: 20, minHeight: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(transcript.expanded ? "Hide Transcript" : "Show Transcript")
                // Without a label VoiceOver reads the symbol's name ("Bubble").
                .accessibilityLabel(transcript.expanded ? "Hide Transcript" : "Show Transcript")
                .accessibilityIdentifier("voice-transcript-button")
            }
        }
        // Only the controls play: a tap on the transcript text below does not.
        .contentShape(Rectangle())
        .onTapGesture { player.toggle(attachment) }
    }

    @ViewBuilder
    private func transcriptView(palette: BubblePalette) -> some View {
        let text = palette.text(outgoing: outgoing)
        let size = metrics.bodySize - 1
        switch transcript.state {
        case .ready(let t) where t.isEmpty:
            Text("No speech in this message.")
                .font(.system(size: size).italic())
                .foregroundStyle(text.opacity(0.7))
        case .ready(let t):
            VStack(alignment: .leading, spacing: 2) {
                Text(t.text)
                    .font(.system(size: size))
                    .foregroundStyle(text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let caption = Self.caption(t) {
                    Text(caption)
                        .font(.system(size: metrics.bodySize - 4))
                        .foregroundStyle(text.opacity(0.6))
                }
            }
        case .failed(let why):
            VStack(alignment: .leading, spacing: 4) {
                Text(why)
                    .font(.system(size: metrics.bodySize - 3))
                    .foregroundStyle(text.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
                if let transcriptKey {
                    Button("Try Again") { transcripts.retry(key: transcriptKey, attachment: attachment) }
                        .font(.system(size: metrics.bodySize - 3, weight: .semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(outgoing ? Color.white : Tokens.color.accent.color)
                }
            }
        case .loading, nil:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Transcribing…")
                    .font(.system(size: metrics.bodySize - 3))
                    .foregroundStyle(text.opacity(0.7))
            }
        }
    }

    /// "Transcribed on this device · English" under the text.
    static func caption(_ t: VoiceTranscript) -> String? {
        let place = t.engine == .onDevice ? "Transcribed on this device" : "Transcribed by your server"
        if let language = t.languageName() { return "\(place) · \(language)" }
        return place
    }

    static func accessibilityValue(_ state: VoiceTranscriptState?) -> String {
        switch state {
        case .ready(let t) where t.isEmpty: "Transcript: no speech"
        case .ready(let t): "Transcript: \(t.text)"
        case .failed(let why): why
        case .loading: "Transcribing"
        case nil: ""
        }
    }

    private var outgoingInk: Color {
        if case .outgoing(let shade) = fill { return shade.mac.color }
        return Tokens.color.accent.color
    }

    static func duration(_ ms: Int?) -> String {
        let s = max(0, (ms ?? 0) / 1000)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// The playback speed pill on a playing voice message (WhatsApp / Telegram style): "1.5×" in a
/// capsule; a tap moves to the next speed.
struct SpeedPill: View {
    let speed: PlaybackSpeed
    let ink: Color
    let size: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(speed.label)
                .font(.system(size: size, weight: .bold).monospacedDigit())
                .foregroundStyle(ink)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(ink.opacity(0.18)))
                .fixedSize()
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Playback Speed")
        .accessibilityLabel("Playback speed \(speed.label)")
        .accessibilityIdentifier("voice-speed-pill")
    }
}

struct Waveform: View {
    let seed: String
    let color: Color
    /// 0 … 1 played: bars before it are `color`, after it `unplayed` (when playing).
    var played: Double = 0
    var unplayed: Color? = nil

    var body: some View {
        GeometryReader { geo in
            let bars = max(8, Int(geo.size.width / 3.5))
            let levels = Self.levels(seed: seed, count: bars)
            let cut = played > 0 ? Int((Double(bars) * played).rounded(.up)) : bars
            HStack(alignment: .center, spacing: 1.5) {
                ForEach(0..<bars, id: \.self) { i in
                    Capsule().fill(i < cut || unplayed == nil ? color : unplayed!).frame(height: max(2, geo.size.height * levels[i]))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    static func levels(seed: String, count: Int) -> [CGFloat] {
        var h: UInt64 = 1469598103934665603
        for b in seed.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return (0..<count).map { _ in
            h = h &* 6364136223846793005 &+ 1442695040888963407
            return 0.2 + 0.8 * CGFloat((h >> 33) % 1000) / 1000
        }
    }
}
