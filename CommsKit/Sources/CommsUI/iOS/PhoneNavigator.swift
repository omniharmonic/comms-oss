import Observation
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The one owner of "open this conversation" in the iPhone / iPad app (`PhoneMainView`).
///
/// Owner bug (0.3.6, hit twice): opening a conversation from a person screen (Details' contact
/// card, a member's card) went to the new conversation but left the person sheet up, blank,
/// until swiped away. On iPhone Details is the transcript's `.inspector`, i.e. a sheet whose
/// `isPresented` lives in that transcript; replacing the navigation path in the same update
/// tore the transcript down while its sheet was still presented, so the sheet lost its content
/// and its binding and stayed up empty. Closing Details in the same update (11ccee0) did not
/// help: the close was lost with the view.
///
/// So the order is fixed here, once, for every route: ask every presented screen to close
/// (`closeRequest`), wait until UIKit has really finished dismissing (nothing presented over the
/// window but the search controller), and only then navigate — on a later runloop turn. With
/// nothing presented the navigation is immediate. A presentation that will not go within
/// `timeout` is dismissed through UIKit as a last resort.
@MainActor @Observable
public final class PhoneNavigator {
    /// What the navigator needs from the presentation layer (UIKit in the app, fakes in tests).
    public struct Presentation {
        /// Something is presented over the window (a sheet, a cover, an inspector sheet).
        public var isPresenting: @MainActor () -> Bool
        /// Dismisses whatever is presented; calls back when done.
        public var dismissAll: @MainActor (@escaping @MainActor () -> Void) -> Void

        public init(isPresenting: @escaping @MainActor () -> Bool, dismissAll: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void) {
            self.isPresenting = isPresenting
            self.dismissAll = dismissAll
        }
    }

    /// Bumped to ask every presented screen (Details, People to Tidy, Needs You, compose…) to close.
    public private(set) var closeRequest = 0
    /// The conversation waiting for the presentations to finish closing (nil = none).
    public private(set) var pendingID: String?
    /// Where to go now: the app applies it to its path / selection (`seq` tells repeats apart).
    public private(set) var destination: Destination?

    public struct Destination: Equatable, Sendable {
        public var id: String
        public var seq: Int
    }

    @ObservationIgnored var navigate: @MainActor (String) -> Void
    @ObservationIgnored let presentation: Presentation
    @ObservationIgnored let poll: Duration
    @ObservationIgnored let timeout: Duration
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(presentation: Presentation, poll: Duration = .milliseconds(30), timeout: Duration = .milliseconds(1500),
                navigate: @escaping @MainActor (String) -> Void = { _ in }) {
        self.presentation = presentation
        self.poll = poll
        self.timeout = timeout
        self.navigate = navigate
    }

    /// Opens a conversation: close what is presented first, then navigate.
    public func open(_ id: String) {
        task?.cancel()
        guard presentation.isPresenting() else {
            pendingID = nil
            go(id)
            return
        }
        pendingID = id
        closeRequest += 1
        task = Task { [weak self] in
            guard let self else { return }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while presentation.isPresenting(), clock.now < deadline {
                try? await Task.sleep(for: poll)
                if Task.isCancelled { return }
            }
            if presentation.isPresenting() {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    presentation.dismissAll { done.resume() }
                }
                if Task.isCancelled { return }
            }
            // The next runloop turn: the dismissal's own SwiftUI update has landed.
            await Task.yield()
            if Task.isCancelled { return }
            pendingID = nil
            go(id)
        }
    }

    private func go(_ id: String) {
        destination = Destination(id: id, seq: (destination?.seq ?? 0) + 1)
        navigate(id)
    }

    /// The action person screens call (`\.openConversation`).
    public var action: OpenConversationAction {
        OpenConversationAction { [weak self] id in self?.open(id) }
    }
}

extension EnvironmentValues {
    /// The app's navigator (iOS); presented screens close on its `closeRequest`.
    @Entry public var phoneNavigator: PhoneNavigator? = nil
}

extension View {
    /// Closes this presentation when the app's navigator is about to open a conversation.
    func closesOnNavigation(_ navigator: PhoneNavigator?, _ close: @escaping () -> Void) -> some View {
        onChange(of: navigator?.closeRequest ?? 0) { _, _ in close() }
    }
}

#if os(iOS)
extension PhoneNavigator.Presentation {
    /// The real thing: the foreground window's chain of presented controllers, ignoring the
    /// search controller (an active `.searchable` presents one; it is not a screen to close).
    @MainActor public static let uiKit = PhoneNavigator.Presentation(
        isPresenting: { topPresented() != nil },
        dismissAll: { done in
            guard let p = topPresented(), let presenter = p.presentingViewController else { done(); return }
            presenter.dismiss(animated: true) { done() }
        })

    @MainActor private static func topPresented() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let root = (scene?.keyWindow ?? scene?.windows.first)?.rootViewController else { return nil }
        // The first presented controller that is not the search controller (one being
        // dismissed still counts: the point is to wait until it is gone).
        var vc = root
        while let p = vc.presentedViewController {
            if !(p is UISearchController) { return p }
            vc = p
        }
        return nil
    }
}
#endif
