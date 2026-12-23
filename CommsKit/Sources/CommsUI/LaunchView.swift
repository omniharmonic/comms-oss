import CommsClient
import CommsCore
import SwiftUI

/// What a signed-in launch shows while the saved sign-in is checked: the main window's own
/// first screen, with the conversations of the last visit (or their placeholders). The sign-in
/// screen used to appear here on every launch.
///
/// Read-only: nothing opens until the server has confirmed the sign-in.
struct LaunchView: View {
    let threads: [CommsThread]
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    private var pinned: [CommsThread] { ThreadListStore.pinOrdered(threads.filter(\.pinned)) }

    var body: some View {
        #if os(iOS)
        if sizeClass == .regular {
            NavigationSplitView { phoneList } detail: { detail }
        } else {
            NavigationStack { phoneList }
        }
        #else
        NavigationSplitView {
            list
                .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 400)
                .searchable(text: .constant(""), placement: .sidebar, prompt: "Search")
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
        }
        .toolbar(removing: .title)
        .frame(minWidth: MainWindow.minSize.width, minHeight: MainWindow.minSize.height)
        #endif
    }

    private var detail: some View { ContentUnavailableView("No Conversation Selected", systemImage: "message") }

    private var list: some View {
        ScrollView {
            if threads.isEmpty {
                ThreadListPlaceholder()
            } else {
                SidebarContent(pinned: pinned, threads: threads.filter { !$0.pinned }, selection: nil, now: .now, onSelect: { _ in }, onReachEnd: {})
                    .allowsHitTesting(false)
            }
        }
        .scrollDisabled(threads.isEmpty)
        .accessibilityIdentifier("launch-list")
    }

    #if os(iOS)
    /// The list screen's chrome (`PhoneThreadList`), its buttons not yet available.
    private var phoneList: some View {
        list
            .navigationTitle("Comms")
            .navigationBarTitleDisplayMode(pinned.isEmpty ? .large : .inline)
            .searchable(text: .constant(""), prompt: "Search")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Folders", systemImage: "folder") {}.disabled(true) }
                ToolbarItem(placement: .topBarTrailing) { Button("Filter", systemImage: "line.3.horizontal.decrease") {}.disabled(true) }
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.fixed, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) { Button("New Message", systemImage: "square.and.pencil") {}.disabled(true) }
            }
    }
    #endif
}
