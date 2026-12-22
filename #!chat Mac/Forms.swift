import SwiftUI

/// The Settings window: a standard preferences form, labels on the left and controls on the
/// right, in a window just big enough to hold it.
struct SettingsView: View {
    @Environment(AppPreferences.self) private var prefs
    @Environment(ChatStore.self) private var store

    var body: some View {
        @Bindable var prefs = prefs
        Form {
            LabeledContent("Lines to keep in log:") {
                HStack(spacing: 4) {
                    TextField("Lines to keep in log", value: $prefs.maxLogLines, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                    Stepper("Lines to keep in log", value: $prefs.maxLogLines, in: 1...100000)
                        .labelsHidden()
                }
            }
            // Related checkboxes share a label and sit close together; groups get a little air.
            LabeledContent("Show:") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Image thumbnails", isOn: $prefs.showImageThumbnails)
                    Toggle("Joins, parts and quits in channels", isOn: $prefs.showJoinsAndParts)
                }
            }
            .padding(.top, 6)
            LabeledContent("Debug:") {
                Toggle("Log raw server traffic", isOn: $prefs.debugRawServerLog)
            }
            .padding(.top, 6)
        }
        .padding(.horizontal, 40)
        .padding(.vertical, 20)
        // A fixed size is what makes the window fit: anything that can stretch, and SwiftUI
        // gives the Settings window room to stretch into.
        .fixedSize()
        // Apply a lowered cap to stored logs immediately; otherwise memory is only
        // reclaimed on the next received message.
        .onChange(of: prefs.maxLogLines) { _, _ in store.trimLogs() }
    }
}

/// Add/Edit server form. `server == nil` creates a new server; otherwise edits in place.
struct ServerFormView: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let server: IRCServer?
    @State private var draft: ServerDraft

    init(server: IRCServer? = nil) {
        self.server = server
        _draft = State(initialValue: ServerDraft(server: server))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(server == nil ? "Add Server" : "Edit Server").font(.headline)
            Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow { Text("Name:"); TextField("Display name", text: $draft.settings.name).textFieldStyle(.roundedBorder) }
                GridRow { Text("Server:"); TextField("irc.example.net", text: $draft.settings.host).textFieldStyle(.roundedBorder) }
                GridRow { Text("Port:"); TextField(String(draft.usualPort), text: $draft.port).textFieldStyle(.roundedBorder) }
                GridRow { Text("Password:"); SecureField("Optional", text: $draft.settings.password).textFieldStyle(.roundedBorder) }
                GridRow { Text("Nickname:"); TextField("Optional (uses default if blank)", text: $draft.settings.nickname).textFieldStyle(.roundedBorder) }
                GridRow {
                    Text("Log in with SASL:")
                    Toggle("", isOn: $draft.settings.useSASL)
                        .labelsHidden()
                        .help("Logs the nickname in to its account with the password, instead of sending the password as the server’s. Needs both.")
                }
                GridRow {
                    Text("Use SSL/TLS:")
                    Toggle("", isOn: $draft.settings.useTLS).labelsHidden()
                }
                GridRow {
                    Text("Auto-connect on launch:")
                    Toggle("", isOn: $draft.settings.autoConnectOnLaunch).labelsHidden()
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    draft.save(editing: server, in: store)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.completeSettings == nil)
            }
        }
        .padding(16)
        .frame(width: 420)
    }
}

struct JoinChannelView: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let server: IRCServer
    @State private var name: String = ""
    /// As for /join: several channels separated by commas, with `#` added where there's no prefix.
    private var channels: [String] { MessageRouter.channelNames(name.filter { !$0.isWhitespace }) }
    private var canJoin: Bool { !channels.isEmpty }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Join Channel").font(.headline)
            HStack {
                Text("Channel:")
                TextField("#channel", text: $name)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Join") {
                    guard canJoin else { return }
                    store.joinChannels(channels, on: server)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canJoin)
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}

/// Asks for a new nickname on a connected server, starting from the one in use.
struct ChangeNicknameView: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let server: IRCServer
    @State private var nickname: String

    init(server: IRCServer) {
        self.server = server
        _nickname = State(initialValue: server.currentNick ?? "")
    }

    private var trimmed: String { nickname.trimmingCharacters(in: .whitespaces) }
    private var canChange: Bool { IRCName.isValidNickname(trimmed) && trimmed != server.currentNick }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Change Nickname").font(.headline)
            HStack {
                Text("Nickname:")
                TextField("Nickname", text: $nickname)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Change") {
                    store.changeNickname(to: trimmed, on: server)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canChange)
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}

/// Edit ▸ Paste and Edit: pasted text to edit before it goes. Return starts a new line, so
/// ⌘Return sends. It goes as if from the composer: a message a line, or a slash command.
struct PasteSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(text: String) {
        _text = State(initialValue: text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextEditor(text: $text)
                .font(.body)
                .frame(height: 160)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Send") {
                    // As in the composer, what couldn't go stays to try again.
                    if store.handleInputFromComposer(text) { dismiss() }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!(store.selectedItem?.canSend(text) ?? false))
            }
        }
        .padding(16)
        .frame(width: 480)
    }
}

struct TopicEditorView: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let channel: IRCChannel
    let server: IRCServer
    @State private var topicDraft: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Topic for \(channel.name)").font(.headline)
            TextEditor(text: $topicDraft)
                .font(.body)
                .frame(minHeight: 80, maxHeight: 200)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Set Topic") {
                    let topic = topicDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Setting the same topic again would announce a change to the whole channel.
                    if topic != (channel.topic ?? "") { store.setTopic(topic, of: channel, on: server) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear { topicDraft = channel.topic ?? "" }
    }
}
