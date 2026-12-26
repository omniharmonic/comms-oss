import CommsCore
import SwiftUI

/// Words and links shared by the first-run screens.
enum ServerHelp {
    static let downloadURL = URL(string: "https://prism.pub/download/")!
    /// What to ask Claude Code for, on the Mac that runs Prism Server.
    static let setupPhrase = "set up Comms"

    struct Step: Identifiable {
        let id: Int
        let title: String
        let detail: String
    }

    static let steps = [
        Step(id: 1, title: "A Mac with Apple silicon", detail: "Running macOS 14 or later. Keep it on, so your messages keep coming in."),
        Step(id: 2, title: "Prism Server on that Mac", detail: "Download it and follow the steps on the page."),
        Step(id: 3, title: "Messaging switched on", detail: "On that Mac, ask Claude Code to “\(setupPhrase)”."),
    ]
}

/// "I don't have a Prism server yet": what Comms needs, in order, and how to get it.
struct ServerHelpSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .title2) private var numberWidth: CGFloat = 30

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Comms shows the conversations on your own Prism Server. You set it up once, on a Mac.")
                        .foregroundStyle(.secondary)
                    ForEach(ServerHelp.steps) { step in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Image(systemName: "\(step.id).circle.fill")
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: numberWidth)
                                .accessibilityLabel("Step \(step.id)")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(step.title).font(.headline)
                                Text(step.detail).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    Text("Then enter your server's address in Comms and sign in.")
                        .foregroundStyle(.secondary)
                    VStack(spacing: 12) {
                        Link(destination: ServerHelp.downloadURL) {
                            Text("Get Prism Server").font(.body.weight(.semibold)).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .accessibilityHint("Opens prism.pub in your browser")
                        .accessibilityIdentifier("server-help-download")
                        ShareLink(item: ServerHelp.downloadURL, subject: Text("Prism Server"), message: Text("Download Prism Server on your Mac")) {
                            Label("Send Link to Your Mac", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .accessibilityIdentifier("server-help-share")
                    }
                    .buttonBorderShape(.capsule)
                    .padding(.top, 4)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(24)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Get Started")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("server-help-done")
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 520)
        #endif
    }
}

/// The quiet way into `ServerHelpSheet` from the sign-in screen.
struct NoServerButton: View {
    @State private var showsHelp = false

    var body: some View {
        Button("I don't have a Prism server yet") { showsHelp = true }
            .font(.callout)
            #if os(macOS)
            .buttonStyle(.link)
            #endif
            .accessibilityIdentifier("no-server-button")
            .sheet(isPresented: $showsHelp) { ServerHelpSheet() }
    }
}

/// "On your Mac, ask Claude Code to: set up Comms", the phrase on a line of its own.
struct SetUpCommsHint: View {
    var body: some View {
        VStack(spacing: 6) {
            Text("On your Mac, ask Claude Code to:")
            Text(ServerHelp.setupPhrase)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("set-up-comms-hint")
    }
}

/// The server is a Prism Server, but its messaging module is off. Any sign-in is kept.
struct CommsOffView: View {
    let session: Session
    let tryAgain: () async -> Void
    let changeServer: () -> Void
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 40)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Messaging Isn't Switched On").font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Comms found your Prism Server, but its messaging is off.")
                    .font(.callout).foregroundStyle(.secondary)
                SetUpCommsHint().font(.callout).foregroundStyle(.secondary)
                Button {
                    Task { await tryAgain() }
                } label: {
                    ZStack {
                        Text("Try Again").opacity(session.isRetrying ? 0 : 1)
                        if session.isRetrying { ProgressView().controlSize(.small) }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(session.isRetrying)
                .accessibilityIdentifier("comms-off-retry")
                #if os(iOS)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                #endif
                .padding(.top, 6)
                Button("Change Server", action: changeServer)
                    .font(.callout)
                    .padding(.top, 6)
                    .accessibilityHint("Goes back so you can enter another server")
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 340)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
        // Back from the Mac: look again at once. Never without a sign-in: that would open the
        // browser sheet without a press.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, session.hasStoredToken { Task { await tryAgain() } }
        }
    }
}

/// The list of a server that holds no conversation at all yet.
struct NoAccountsView: View {
    let tryAgain: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Accounts Connected Yet", systemImage: "bubble.left.and.bubble.right")
        } description: {
            VStack(spacing: 12) {
                SetUpCommsHint()
                Text("If you just connected an account, give it a minute.")
            }
        } actions: {
            Button("Try Again") { Task { await tryAgain() } }
                .accessibilityIdentifier("no-accounts-retry")
        }
    }
}
