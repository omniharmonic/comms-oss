import CommsCore
import SwiftUI

/// The conversation list before its first answer, when nothing is remembered from last time:
/// quiet row shapes exactly where the rows will be, so content replaces them without a jump.
struct ThreadListPlaceholder: View {
    var rows = 12
    @State private var breathing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Name and preview widths, varied as real text is.
    private static let widths: [(CGFloat, CGFloat)] = [(0.42, 0.88), (0.30, 0.64), (0.52, 0.94), (0.36, 0.76), (0.46, 0.58), (0.28, 0.84)]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<rows, id: \.self) { i in
                row(Self.widths[i % Self.widths.count])
                    .opacity(max(0.15, 1 - Double(i) * 0.09))
            }
        }
        .padding(.horizontal, ListMetrics.sidebarInset)
        .opacity(breathing ? 0.5 : 1)
        // A slow connection: the shapes breathe, so the wait never looks like a hang.
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).delay(0.8).repeatForever(autoreverses: true)) { breathing = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading conversations")
        .accessibilityIdentifier("list-placeholder")
    }

    private func row(_ w: (CGFloat, CGFloat)) -> some View {
        HStack(spacing: 0) {
            Circle().frame(width: ListMetrics.avatar, height: ListMetrics.avatar)
                .padding(.leading, ListMetrics.gutter)
                .padding(.trailing, ListMetrics.avatarToText)
            GeometryReader { g in
                VStack(alignment: .leading, spacing: ListMetrics.previewSize * 0.6) {
                    bar(g.size.width * w.0, ListMetrics.nameSize * 0.7)
                    bar(g.size.width * w.1, ListMetrics.previewSize * 0.7)
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }
        }
        .foregroundStyle(.quaternary)
        .padding(.trailing, ListMetrics.rowTrailing)
        .frame(height: ListMetrics.rowHeight)
    }

    private func bar(_ width: CGFloat, _ height: CGFloat) -> some View {
        Capsule().frame(width: width, height: height)
    }
}
