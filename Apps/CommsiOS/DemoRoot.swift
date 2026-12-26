#if DEBUG
import CommsClient
import CommsCore
import CommsTestSupport
import CommsUI
import PrismAuth
import SwiftUI

/// DEBUG-only: `-CommsDemo YES` / `COMMS_DEMO=1`. None of this is compiled into Release.
enum DemoMode {
    static var isEnabled: Bool { LaunchMode.resolve(demoAllowed: true) == .demo }

    /// `-CommsSimulatedRecorder YES` (UI tests): audio messages record made-up levels, no microphone.
    static var simulatedRecorder: Bool { UserDefaults.standard.bool(forKey: "CommsSimulatedRecorder") }

    /// `-CommsDemoOmni YES` (UI tests): Omni in Comms over the fixture; Approve & Send's Face ID
    /// check is answered yes (the simulator has no enrolled face). Never in Release.
    static var omni: Bool { UserDefaults.standard.bool(forKey: "CommsDemoOmni") }
    /// `-CommsDemoOpen <thread id>`: launch into that conversation (screenshots without taps).
    static var openThread: String? { UserDefaults.standard.string(forKey: "CommsDemoOpen") }
    /// `-CommsDemoDraft <text>` with `-CommsDemoDraftIn <thread id>`: an unsent draft there.
    @MainActor static let drafts: DraftStore = {
        let d = DraftStore()
        if let text = UserDefaults.standard.string(forKey: "CommsDemoDraft"), let id = UserDefaults.standard.string(forKey: "CommsDemoDraftIn") {
            d.update(id, ComposerDraft(text: text))
            d.publish(id)
        }
        return d
    }()
    static var omniLongDraft: Bool { UserDefaults.standard.bool(forKey: "CommsDemoOmniLongDraft") }

    /// `-CommsDemoNotifications YES` (the notification-tap UI test): the demo app still becomes
    /// the notification delegate and asks for permission, so a `simctl push` banner can be tapped.
    /// Never registers with APNs.
    static var notifications: Bool { UserDefaults.standard.bool(forKey: "CommsDemoNotifications") }

    /// `-CommsAppearance dark|light` (UI tests capture both appearances on one simulator).
    static var colorScheme: ColorScheme? {
        switch UserDefaults.standard.string(forKey: "CommsAppearance") {
        case "dark": .dark
        case "light": .light
        default: nil
        }
    }
}

/// The production app (`PhoneMainView`) over the fixture backend, with a "Demo" injector at
/// the top of Details for live events. Labelled as a preview in the list.
struct DemoRoot: View {
    @State private var backend = try? DemoBackend.make(omni: DemoMode.omni, longDraft: DemoMode.omniLongDraft)
    @State private var simulator: DemoSimulator?

    var body: some View {
        if DemoLaunch<PhoneMainView>.isEnabled {
            DemoLaunch { session, backend in PhoneMainView(backend: backend, presence: FixedPresence(true), drafts: session.drafts, listCache: session.listCache) }
                .preferredColorScheme(DemoMode.colorScheme)
        } else if let backend {
            let simulator = self.simulator ?? DemoSimulator(backend: backend)
            PhoneMainView(backend: backend, presence: FixedPresence(true), drafts: DemoMode.drafts, detailsAccessory: { id in
                AnyView(DemoInjector(simulator: simulator, threadID: id))
            })
            .onAppear {
                if self.simulator == nil { self.simulator = simulator }
                if let id = DemoMode.openThread { CommsPushCenter.shared.pendingThreadID = id }
            }
            // In the home-indicator strip, clear of the glass bars (its orange tinted them).
            .overlay {
                ZStack(alignment: .bottom) {
                    Color.clear
                    Text("DEMO")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.orange, in: .capsule)
                        .padding(.bottom, 1)
                        .accessibilityIdentifier("preview-badge")
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
            .preferredColorScheme(DemoMode.colorScheme)
            .environment(\.simulatedVoiceRecorder, DemoMode.simulatedRecorder)
        } else {
            ContentUnavailableView("Demo fixtures missing", systemImage: "exclamationmark.triangle")
        }
    }
}

/// DEBUG preview only: inject live events into the open conversation.
private struct DemoInjector: View {
    let simulator: DemoSimulator
    let threadID: String

    var body: some View {
        Menu {
            Button("Inject Message") { simulator.injectMessage(threadID: threadID) }
            Button("Inject Reaction") { simulator.injectReaction(threadID: threadID) }
        } label: {
            Label("Demo", systemImage: "wand.and.stars")
        }
        .accessibilityIdentifier("demo-menu")
    }
}
/// DEBUG only: `-CommsDemoLaunch <seconds>` starts the way a signed-in launch does (a saved server
/// and sign-in, whose answer takes that long); `-CommsDemoOffline YES` answers that the server
/// can't be reached; `-CommsDemoSignIn YES` starts signed out; `-CommsDemoServer <DemoServer>` is
/// what the server turns out to be. Nothing touches the network or the keychain.
struct DemoLaunch<Main: View>: View {
    @ViewBuilder let main: (Session, any ChatBackend) -> Main

    static var isEnabled: Bool { seconds != nil || UserDefaults.standard.bool(forKey: "CommsDemoOffline") || signedOut || DemoServer.current != nil }
    private static var signedOut: Bool { UserDefaults.standard.bool(forKey: "CommsDemoSignIn") }
    private static var seconds: Double? { UserDefaults.standard.string(forKey: "CommsDemoLaunch").flatMap(Double.init) }

    init(@ViewBuilder main: @escaping (Session, any ChatBackend) -> Main) {
        self.main = main
        if !Self.signedOut { UserDefaults.standard.register(defaults: ["comms.serverOrigin": "https://prism.example.com"]) }
    }

    /// `-CommsDemoRemembered YES`: a second launch, with the list of the last visit.
    private static var cache: ThreadListCache {
        let c = ThreadListCache()
        if UserDefaults.standard.bool(forKey: "CommsDemoRemembered"), let b = try? DemoBackend.make() { c.save(b.currentThreads) }
        return c
    }

    var body: some View {
        RootView(defaultOrigin: "https://prism.example.com", makeSession: { origin in
            let tokens = InMemoryTokenStore()
            if !Self.signedOut { try? tokens.setToken("demo", for: origin) }
            return Session(origin: origin, store: tokens, backendFactory: { _ in
                let b = try! DemoBackend.make()
                if let s = Self.seconds { b.setCapabilitiesDelay(.seconds(s)) }
                if UserDefaults.standard.bool(forKey: "CommsDemoOffline") { b.setCapabilities(.failure(URLError(.notConnectedToInternet))) }
                DemoServer.current?.apply(to: b)
                return b
            }, signer: DemoSigner(origin: origin, store: tokens), checker: DemoServer.current ?? .ready, drafts: DraftStore(), listCache: Self.cache)
        }, ready: { session in AnyView(Group { if let b = session.backend { main(session, b) } }) })
    }
}
#endif
