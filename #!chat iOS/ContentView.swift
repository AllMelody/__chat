import SwiftUI

/// The servers and their conversations in a sidebar, and the one selected beside it, or, on
/// most iPhones and in most orientations, one at a time.
struct ContentView: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// Open to begin with, and stated rather than automatic, so that it says what's on screen.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// What's typed and not sent yet. One for the app, as on the Mac: it stays while the user
    /// looks at another conversation.
    @State private var draft = ""
    @State private var isPresentingSettings = false
    @State private var channelsToJoin = ""
    /// What's typed in the nickname alert; until then it shows the nickname in use.
    @State private var newNickname: String?

    var body: some View {
        NavigationSplitView(columnVisibility: sidebarVisibility) {
            SidebarView(isPresentingSettings: $isPresentingSettings)
        } detail: {
            Group {
                if let item = store.selectedItem {
                    ConversationView(item: item, draft: $draft)
                        .id(item.id)
                } else {
                    ContentUnavailableView("No Conversation Selected", systemImage: "bubble.left.and.bubble.right")
                }
            }
            // Only side by side: one at a time, the edge swipe already goes back to the list.
            .modifier(SidebarEdgeSwipe(isEnabled: horizontalSizeClass == .regular) {
                withAnimation { columnVisibility = .all }
            })
        }
        .sheet(item: sheet) { prompt in
            switch prompt {
            case .addServer: ServerFormView()
            case .editServer(let server): ServerFormView(server: server)
            case .editTopic(let channel, let server): TopicEditorView(channel: channel, server: server)
            case .joinChannel, .changeNickname, .deleteServer, .partChannel, .closeConversation: EmptyView()   // the alerts below
            }
        }
        .sheet(isPresented: $isPresentingSettings) { SettingsView() }
        .alert("Join Channel", isPresented: isPresented(\.serverToJoinOn), presenting: store.prompt?.serverToJoinOn) { server in
            TextField("#channel", text: $channelsToJoin)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Join") { joinChannels(on: server) }
            Button("Cancel", role: .cancel) { channelsToJoin = "" }
        }
        .alert("Change Nickname", isPresented: isPresented(\.serverToRenameOn), presenting: store.prompt?.serverToRenameOn) { server in
            TextField("Nickname", text: Binding { newNickname ?? server.currentNick ?? "" } set: { newNickname = $0 })
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Change") { changeNickname(on: server) }
            Button("Cancel", role: .cancel) { newNickname = nil }
        }
        .alert("Delete Server?", isPresented: isPresented(\.serverToDelete), presenting: store.prompt?.serverToDelete) { server in
            Button("Delete", role: .destructive) { store.deleteServer(server) }
        } message: { server in
            Text("“\(server.name)” and its saved password will be removed. This can’t be undone.")
        }
        .alert("Part Channel?", isPresented: isPresented(\.channelToPart), presenting: store.prompt?.channelToPart) { item in
            Button("Part", role: .destructive) { store.closeConversation(item) }
        } message: { item in
            Text("You’ll leave \(item.name), and its messages will be cleared.")
        }
        .alert("Close Conversation?", isPresented: isPresented(\.conversationToClose), presenting: store.prompt?.conversationToClose) { item in
            Button("Close", role: .destructive) { store.closeConversation(item) }
        } message: { item in
            Text("Your messages with \(item.name) will be cleared.")
        }
    }

    /// What the user is being asked, when that's in a sheet rather than an alert.
    private var sheet: Binding<ChatStore.Prompt?> {
        Binding {
            switch store.prompt {
            case .addServer, .editServer, .editTopic: store.prompt
            default: nil
            }
        } set: { store.prompt = $0 }
    }

    /// Whether an alert is up: while the prompt is about its `subject`.
    private func isPresented<Subject>(_ subject: KeyPath<ChatStore.Prompt, Subject?>) -> Binding<Bool> {
        Binding { store.prompt?[keyPath: subject] != nil } set: { if !$0 { store.prompt = nil } }
    }

    /// The sidebar as the split view shows it, and as it changes it while the app is in front.
    /// In the background the system lays the app out narrow for a moment, one thing at a time,
    /// and the split view then has the sidebar closed: taken at its word, it would stay closed
    /// on coming back to a screen wide enough for both.
    private var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding {
            columnVisibility
        } set: { visibility in
            if Platform.isAppActive { columnVisibility = visibility }
        }
    }

    /// Asks for the nickname typed, unless it's the one in use. One that isn't a nickname gets
    /// said so in the log.
    private func changeNickname(on server: IRCServer) {
        let nick = newNickname?.trimmingCharacters(in: .whitespaces)
        newNickname = nil
        guard let nick, nick != server.currentNick else { return }
        store.changeNickname(to: nick, on: server)
    }

    /// As for /join: several channels separated by commas, with `#` added where there's no prefix.
    private func joinChannels(on server: IRCServer) {
        let channels = MessageRouter.channelNames(channelsToJoin.filter { !$0.isWhitespace })
        channelsToJoin = ""
        guard !channels.isEmpty else { return }
        store.joinChannels(channels, on: server)
    }
}

/// A swipe in from the left edge shows the sidebar where the split view has hidden it, in a
/// window too narrow for both side by side.
///
/// A deliberate exception to iOS conventions, which the rest of the app follows: the system's
/// split view, like Mail's, only opens a hidden sidebar from its toolbar button. Only a mostly
/// sideways drag that starts at the edge counts, so scrolling and selecting text in the log go
/// on as before.
private struct SidebarEdgeSwipe: ViewModifier {
    let isEnabled: Bool
    let showSidebar: () -> Void

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 20)
                .onChanged { drag in
                    guard drag.startLocation.x < 24, drag.translation.width > 50,
                          abs(drag.translation.height) < drag.translation.width else { return }
                    showSidebar()
                },
            isEnabled: isEnabled
        )
    }
}
