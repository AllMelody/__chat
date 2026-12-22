import AppKit
import SwiftUI

struct ContentView: View {
    @Environment(ChatStore.self) private var store
    @Environment(AppPreferences.self) private var prefs
    @Environment(\.controlActiveState) private var activeState

    @State private var draft = ""
    /// Bumped to ask the composer to take keyboard focus.
    @State private var composerFocusRequest = 0

    private var onePixel: CGFloat { 1 / (NSScreen.main?.backingScaleFactor ?? 2) }

    private func focusComposer() {
        composerFocusRequest += 1
    }

    var body: some View {
        AutosavingSplitView(left: { leftPane }, right: { rightPane }, autosaveName: "MainSplitRightWidth")
            .onAppear { focusComposer() }
            .onChange(of: activeState) { _, new in if new == .key { focusComposer() } }
            .onChange(of: store.selectedItemID) { _, _ in focusComposer() }
            .sheet(item: sheet) { prompt in
                switch prompt {
                case .addServer: ServerFormView()
                case .editServer(let server): ServerFormView(server: server)
                case .joinChannel(let server): JoinChannelView(server: server)
                case .changeNickname(let server): ChangeNicknameView(server: server)
                case .editTopic(let channel, let server): TopicEditorView(channel: channel, server: server)
                case .pasteAndEdit(let text): PasteSheet(text: text)
                case .deleteServer, .partChannel, .closeConversation: EmptyView()   // the dialogs below
                }
            }
            .confirmationDialog("Delete Server?", isPresented: isPresented(\.serverToDelete), presenting: store.prompt?.serverToDelete) { server in
                Button("Delete", role: .destructive) { store.deleteServer(server) }
            } message: { server in
                Text("“\(server.name)” and its saved password will be removed. This can’t be undone.")
            }
            .confirmationDialog("Part Channel?", isPresented: isPresented(\.channelToPart), presenting: store.prompt?.channelToPart) { item in
                Button("Part") { store.closeConversation(item) }
            } message: { item in
                Text("You’ll leave \(item.name), and its messages will be cleared.")
            }
            .confirmationDialog("Close Conversation?", isPresented: isPresented(\.conversationToClose), presenting: store.prompt?.conversationToClose) { item in
                Button("Close") { store.closeConversation(item) }
            } message: { item in
                Text("Your messages with \(item.name) will be cleared.")
            }
            // Lets the menu commands tell when this window is key, rather than Settings, say.
            .focusedSceneValue(store)
    }

    /// What the user is being asked, when that's in a sheet rather than a dialog.
    private var sheet: Binding<ChatStore.Prompt?> {
        Binding {
            switch store.prompt {
            case .deleteServer, .partChannel, .closeConversation: nil
            case let prompt: prompt
            }
        } set: { store.prompt = $0 }
    }

    /// Whether a dialog is up: while the prompt is about its `subject`.
    private func isPresented<Subject>(_ subject: KeyPath<ChatStore.Prompt, Subject?>) -> Binding<Bool> {
        Binding { store.prompt?[keyPath: subject] != nil } set: { if !$0 { store.prompt = nil } }
    }

    // MARK: - Left Pane
    private var leftPane: some View {
        VStack(spacing: 0) {
            if let item = store.selectedItem, let channel = item.channel, let topic = channel.topic {
                Text(topic)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .onTapGesture { store.ask(.editTopic(of: channel, on: item.server)) }
                Divider()
            }
            // No leading padding here: the log's left gutter comes from the text view's
            // container inset, so highlight washes can run edge to edge.
            LogTextView(logVersion: store.logVersion, selectionToken: store.selectedItemID, messages: currentMessages, thumbnails: prefs.showImageThumbnails ? store.messageThumbnails : [:],
                        playsAnimatedThumbnails: activeState == .key, findRequest: store.findRequest, onFindBarClosed: focusComposer)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, 2)

            Divider()
            ComposerTextField(text: $draft, placeholder: "Type a message…", focusRequest: composerFocusRequest,
                              completions: { store.nickCompletionCandidates }) {
                // Not sendable yet, with nobody to read it (SidebarItem.canSend): the line stays,
                // with the beep of a key that can't do anything here, rather than "Not connected."
                // in the log. An empty line just does nothing, as before.
                if !draft.isEmpty, let item = store.selectedItem, !item.canSend(draft) {
                    NSSound.beep()
                    return false
                }
                guard store.handleInputFromComposer(draft) else { return false }
                draft = ""
                return true
            }
            .padding(.leading, 6)
            .padding(.trailing, 4)
            .padding(.bottom, 2)
            .frame(height: 26)
        }
    }

    // MARK: - Right Pane
    private var rightPane: some View {
        AutosavingSplitView(left: {
            List {
                ForEach(currentUsers, id: \.self) { nick in
                    Text(nick)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        // Double-click someone to talk to them privately.
                        .onTapGesture(count: 2) {
                            if let server = store.selectedItem?.server { store.openPrivateConversation(with: nick, on: server) }
                        }
                        .contextMenu {
                            if let server = store.selectedItem?.server {
                                Button("Private Message") { store.openPrivateConversation(with: nick, on: server) }
                                    .disabled(server.currentNick.map { IRCName.equal(nick, $0) } ?? false)
                                Button("Whois") { store.whois(nick, on: server) }
                            }
                        }
                }
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, sidebarRowHeight)
        }, right: {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if store.servers.isEmpty {
                        Spacer()
                        Text("No servers configured.")
                            .frame(maxWidth: .infinity, alignment: .center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        Spacer()
                        Button("Add Server…") { store.ask(.addServer) }
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(6)
                    }
                    ForEach(store.servers) { server in
                        ServerRow(server: server)
                        separator()
                        ForEach(server.conversations) { conversation in
                            ConversationRow(conversation: conversation, server: server)
                            if conversation !== server.conversations.last { separator() }
                        }
                    }
                    Color.clear.frame(height: 12)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // For the rows, whichever macOS hands a split view's panes the environment.
                .environment(store)
                .environment(\.controlActiveState, activeState)
            }
            .contextMenu { Button("Add Server…") { store.ask(.addServer) } }
        }, autosaveName: "RightPaneSplitHeight", isVertical: false)
    }

    private func separator() -> some View { Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: onePixel) }

    // MARK: - Data accessors
    /// All of the stored log, which ChatStore.trimLogs keeps near the preferred length by
    /// dropping a batch of old lines now and then. Showing a window of exactly that length
    /// instead would lose a line at the top for each one gained, an edit of the whole text
    /// every time.
    private var currentMessages: [ChatMessage] {
        store.selectedItem?.logOwner.log ?? []
    }
    /// The channel's members, which it keeps in order.
    private var currentUsers: [String] {
        store.selectedItem?.channel?.users ?? []
    }
}
