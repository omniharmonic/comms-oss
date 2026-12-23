import SwiftUI

/// The shared sizes behind every tappable control, so buttons with the same job are the same size.
enum ControlMetrics {
    #if os(iOS)
    /// HIG, Buttons: a hit region of at least 44 × 44 pt, however small the glyph.
    static let minimumHit: CGFloat = 44
    /// The blue send capsule, in the composer, the audio recorder and New Message alike.
    static let send = CGSize(width: 38, height: 28)
    static let sendGlyph: CGFloat = 15
    #else
    /// A pointer needs less room than a finger; 28 pt is the Mac composer's control height.
    static let minimumHit: CGFloat = 28
    static let send = CGSize(width: 28, height: 20)
    static let sendGlyph: CGFloat = 11
    #endif
}

extension View {
    /// Grow the tappable area to the platform's minimum without moving anything: put it on a
    /// button's label, after its visible size.
    func hitTarget(width: CGFloat, height: CGFloat) -> some View {
        let h = max(0, (ControlMetrics.minimumHit - width) / 2)
        let v = max(0, (ControlMetrics.minimumHit - height) / 2)
        return padding(.horizontal, h).padding(.vertical, v)
            .contentShape(.rect)
            .padding(.horizontal, -h).padding(.vertical, -v)
    }
}

/// The send capsule (or Omni's, tinted): one size and one press feel everywhere.
struct SendCapsule: View {
    var systemImage = "arrow.up"
    var tint: Color
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: ControlMetrics.sendGlyph, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: ControlMetrics.send.width, height: ControlMetrics.send.height)
                .background(isEnabled ? tint : Color.gray.opacity(0.4), in: .capsule)
                .hitTarget(width: ControlMetrics.send.width, height: ControlMetrics.send.height)
        }
        .buttonStyle(.pressable)
    }
}

/// Custom-drawn controls answer the finger as system ones do: they dim while pressed.
struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.55 : 1)
    }
}

extension ButtonStyle where Self == PressableButtonStyle {
    static var pressable: PressableButtonStyle { PressableButtonStyle() }
}

/// A spinner only for a wait long enough to notice: a fast answer never flashes one.
struct QuietProgress: View {
    var controlSize: ControlSize = .small
    @State private var shown = false

    var body: some View {
        ProgressView()
            .controlSize(controlSize)
            .opacity(shown ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(400))
                withAnimation(.easeIn(duration: 0.2)) { shown = true }
            }
    }
}
