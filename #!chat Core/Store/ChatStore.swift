#if os(macOS)
import AppKit
#endif
import Foundation
import Observation

@Observable
final class ChatStore {
    // Services
    private let connectionService = IRCConnectionService()
    private let thumbnailService = ThumbnailService()
    private let keychain = KeychainService()
    private let notificationService = NotificationService()

    // Core data
    var servers: [IRCServer] = [] { didSet { persistServers() } }

    // Selection (server or channel id)
    var selectedItemID: UUID?

    /// The pictures to show under messages, by message ID.
    var messageThumbnails: [UUID: [MessageThumbnail]] { thumbnailService.thumbnails }

    // Bumped on every log mutation to guarantee view invalidation.
    // Works as a safety net when @Observable tracking breaks after sleep/wake.
    var logVersion: Int = 0
    
    // UI state
    var isPresentingAddServer: Bool = false
    var isPresentingEditServer: Bool = false
    var isPresentingJoinChannel: Bool = false
    var pendingJoinServerID: UUID?
    var isPresentingChangeNickname: Bool = false
    var pendingNicknameServerID: UUID?
    var pendingEditServerID: UUID?
    var isPresentingDeleteServer: Bool = false
    var pendingDeleteServerID: UUID?
    var isPresentingCloseConversation: Bool = false
    var pendingCloseConversationID: UUID?
    var isPresentingTopicEditor: Bool = false

    #if os(macOS)
    /// A Find command for the log on screen (Edit ▸ Find). Numbered, so that asking for the
    /// same thing twice counts twice.
    struct FindRequest: Equatable {
        var action: NSTextFinder.Action
        var number: Int
    }
    var findRequest: FindRequest?
    /// Edit ▸ Paste and Edit: the clipboard's text, in a sheet to edit it in before it's sent.
    var isPresentingPasteSheet = false
    var pendingPasteText = ""
    #endif
    
    // Preferences
    weak var preferences: AppPreferences?
    @ObservationIgnored private var badgeTask: Task<Void, Never>?
    @ObservationIgnored private var conversationsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var applicationObservers: [any NSObjectProtocol] = []
    
    init() {
        setupServices()
        loadServers()
        observeApplication()
        mirrorAttentionToBadge()
        saveConversationsAsTheyChange()
        // Unit tests run inside the app, which mustn't go connecting to servers meanwhile.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        // Delay auto-connect to ensure UI is ready
        Task { [weak self] in
            // This task is never cancelled, so the sleep cannot throw.
            try! await Task.sleep(for: .milliseconds(100))
            self?.autoConnectFlaggedServers()
        }
    }
    
    private func setupServices() {
        connectionService.onEvent = { [weak self] event, server in
            self?.handle(event, on: server)
        }
        connectionService.onLogAppended = { [weak self] message in
            self?.noteLogsChanged()
            if message.isPrivmsg { self?.addThumbnails(for: message) }
        }
        notificationService.onSelectConversation = { [weak self] serverID, name in
            guard let self, let server = self.server(withID: serverID),
                  let conversation = server.conversation(named: name) else { return }
            self.select(SidebarItem(server: server, conversation: conversation))
        }
    }

    /// Follows the app coming to the front, which counts as reading the conversation on
    /// screen, and quitting, when the servers are told goodbye.
    private func observeApplication() {
        let center = NotificationCenter.default
        applicationObservers = [
            center.addObserver(forName: Platform.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.markSelectionRead() }
            },
            center.addObserver(forName: Platform.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.connectionService.quitAllBeforeTermination() }
            },
        ]
    }

    // MARK: - Notifications

    /// Whether the user is plainly looking at a conversation: the app is in front, and it's
    /// the one selected.
    private func isOnScreen(_ itemID: UUID) -> Bool {
        Platform.isAppActive && selectedItemID == itemID
    }

    /// What's waiting that was meant for us: unread private messages, and unread mentions in
    /// channels.
    var attentionCount: Int {
        servers.flatMap(\.conversations).reduce(0) { $0 + $1.attentionCount }
    }

    /// Shows `attentionCount` as the app icon's badge. Observations emits the current value
    /// first, then every change.
    private func mirrorAttentionToBadge() {
        let counts = Observations { [weak self] in self?.attentionCount ?? 0 }
        badgeTask = Task {
            for await count in counts {
                Platform.showBadge(count)
            }
        }
    }

    /// Posts a notification about a message, unless the user is plainly already
    /// looking at the conversation (app active + conversation selected) or the message is
    /// old backlog replayed on reconnect (ZNC playback carries server-time) rather than
    /// live traffic.
    private func notify(_ title: String, about message: ChatMessage, in conversation: IRCConversation, on server: IRCServer) {
        guard Date().timeIntervalSince(message.time) < 60 else { return }
        if isOnScreen(conversation.id) { return }
        let sender = message.senderNick ?? "Someone"
        notificationService.post(
            title: title,
            subtitle: server.name,
            body: message.isAction ? "* \(sender) \(message.text)" : message.text,
            serverID: server.id,
            conversation: conversation.name
        )
    }

    /// Saves the servers again whenever a private conversation opens, closes or follows a
    /// rename, so that the ones open are there after a relaunch (IRCServerRecord). They come
    /// and go from many places, so they're watched rather than saved at each. Observations
    /// emits the current value first, which loading has just saved, then every change.
    private func saveConversationsAsTheyChange() {
        let peers = Observations { [weak self] in
            self?.servers.map { $0.privateConversations.map(\.name) } ?? []
        }
        conversationsSaveTask = Task { [weak self] in
            for await _ in peers.dropFirst() {
                self?.persistServers()
            }
        }
    }

    // MARK: - Thumbnails

    private func addThumbnails(for message: ChatMessage) {
        if preferences?.showImageThumbnails ?? false { thumbnailService.addThumbnails(for: message) }
    }

    /// Lets go of the pictures of messages that left a log: trimmed past the cap, or removed
    /// along with their conversation or server.
    private func discardThumbnails(for messages: [ChatMessage]) {
        thumbnailService.discardThumbnails(for: messages.map(\.id))
    }

    // MARK: - Connection Management
    
    /// Connects at the user's request (or for auto-connect on launch).
    func connect(_ server: IRCServer) {
        connection(to: server).connect()
    }
    
    /// Disconnects at the user's request. The server's channels and private conversations
    /// stay, with what was said in them; connecting again rejoins the channels.
    func disconnect(_ server: IRCServer) {
        connection(to: server).disconnect()
    }

    private func connection(to server: IRCServer) -> ServerConnection {
        connectionService.connection(to: server)
    }

    // MARK: - Channels

    /// Joins channels at the user's request and shows the first, which is where the join's
    /// outcome appears. `keys` go with `names` in order, as far as they reach.
    func joinChannels(_ names: [String], keys: [String] = [], on server: IRCServer) {
        guard server.isConnected else {
            log("Not connected.", in: whereToShow(somethingAbout: nil, on: server))
            return
        }
        for (index, name) in names.enumerated() {
            let key = index < keys.count ? keys[index] : nil
            connection(to: server).send(.join(name, key: key))
            let channel = server.getOrCreateChannel(named: name)
            if let key { channel.key = key }
            // Asked for, the join is news, even into a channel a reconnect is rejoining.
            channel.isRejoining = false
        }
        if let first = names.first, let channel = server.channel(named: first) {
            select(SidebarItem(server: server, conversation: channel))
        }
    }

    /// Shows the private conversation with `nick`, starting one if there isn't any.
    func openPrivateConversation(with nick: String, on server: IRCServer) {
        if let ownNick = server.currentNick, IRCName.equal(nick, ownNick) { return }
        select(SidebarItem(server: server, conversation: server.getOrCreatePrivateConversation(with: nick)))
    }

    /// Asks the server who `nick` is, as /whois does. Asked for, the answer shows where the
    /// user is looking (AnswerWindow).
    func whois(_ nick: String, on server: IRCServer) {
        guard server.isConnected else {
            log("Not connected.", in: whereToShow(somethingAbout: nil, on: server))
            return
        }
        server.answerWindow.userSent()
        connection(to: server).send(.whois(nick))
    }

    func setTopic(_ topic: String, on channel: IRCChannel) {
        guard let server = servers.first(where: { $0.channels.contains(where: { $0.id == channel.id }) }) else { return }
        guard server.isConnected else {
            log("Not connected.", in: channel)
            return
        }
        connection(to: server).send(.topic(channel.name, topic))
    }

    /// Asks the user to confirm before `closeConversation` runs: its shortcut, ⌘W, is easy to
    /// hit by mistake, and the conversation's log goes with it.
    func requestClosing(_ conversation: SidebarItem) {
        pendingCloseConversationID = conversation.id
        isPresentingCloseConversation = true
    }

    /// Leaves a channel, or closes a private conversation, and takes it off the sidebar.
    func closeConversation(_ item: SidebarItem) {
        guard let conversation = item.conversation else { preconditionFailure("A server isn't a conversation") }
        // "Parted" is logged when the server confirms. A channel we're no longer in (kicked, or
        // disconnected) just closes.
        if let channel = item.channel, channel.joined { connection(to: item.server).send(.part(channel.name)) }
        remove(conversation, from: item.server)
        if !(conversation is IRCChannel) { log("Closed conversation with \(conversation.name)", in: item.server) }
    }

    /// Takes a conversation off the sidebar, along with everything kept for it.
    private func remove(_ conversation: IRCConversation, from server: IRCServer) {
        connection(to: server).cancelLines(to: conversation)
        discardThumbnails(for: conversation.log)
        server.remove(conversation)
        persistServers()   // it won't be there the next time
        // If it was on screen, show the server.
        if selectionIsGone { selectedItemID = server.id }
    }

    /// Something was selected, and it's gone. (Nothing selected is no loss: on an iPhone, that's
    /// the list of conversations on screen, which should stay there.)
    private var selectionIsGone: Bool { selectedItemID != nil && selectedItem == nil }
    
    // MARK: - Server CRUD
    
    func addServer(name: String, host: String, port: Int, password: String?, useTLS: Bool, useSASL: Bool = false, autoConnectOnLaunch: Bool = false, nickname: String? = nil) {
        let server = IRCServer(name: name, host: host, port: port, password: password, useTLS: useTLS, useSASL: useSASL, autoConnectOnLaunch: autoConnectOnLaunch, nickname: nickname)
        try! syncKeychain(password: password, for: server.id)
        servers.append(server)
        selectedItemID = server.id
    }
    
    func updateServer(id: UUID, name: String, host: String, port: Int, password: String?, useTLS: Bool, useSASL: Bool = false, autoConnectOnLaunch: Bool, nickname: String? = nil) {
        guard let idx = servers.firstIndex(where: { $0.id == id }) else { return }
        let s = servers[idx]
        s.name = name
        s.host = host
        s.port = port
        s.password = password
        s.useTLS = useTLS
        s.useSASL = useSASL
        s.autoConnectOnLaunch = autoConnectOnLaunch
        s.nickname = nickname
        try! syncKeychain(password: password, for: id)
        // Force persistence because didSet on `servers` doesn't trigger for in-place mutation
        persistServers()
    }
    
    /// Asks the user to confirm before `deleteServer` runs: deleting can't be undone, and it
    /// also removes the server's password from the Keychain.
    func requestDeletion(of server: IRCServer) {
        pendingDeleteServerID = server.id
        isPresentingDeleteServer = true
    }

    /// Asks the user for a new nickname on `server`, for `changeNickname` to ask the server for.
    func requestNicknameChange(on server: IRCServer) {
        pendingNicknameServerID = server.id
        isPresentingChangeNickname = true
    }

    /// Asks the server for a new nickname, as /nick does; it confirms the change, or refuses it,
    /// in a reply. It's for this connection: connecting again uses the server's Nickname setting.
    func changeNickname(to nick: String, on server: IRCServer) {
        let here = whereToShow(somethingAbout: nil, on: server)
        guard server.isConnected else {
            log("Not connected.", in: here)
            return
        }
        guard IRCName.isValidNickname(nick) else {
            log("Invalid nickname.", in: here)
            return
        }
        connection(to: server).send(.nick(nick))
        log("Changing nick to \(nick)…", in: here)
    }

    func deleteServer(_ server: IRCServer) {
        connectionService.removeConnection(to: server)
        try! keychain.delete(for: server.id)
        servers.removeAll { $0.id == server.id }
        for owner in logOwners(of: server) { discardThumbnails(for: owner.log) }
        if selectionIsGone { selectedItemID = servers.first?.id }
    }
    
    func server(withID id: UUID?) -> IRCServer? {
        guard let id else { return nil }
        return servers.first(where: { $0.id == id })
    }

    /// Every sidebar row in display order: each server followed by its channels and PMs.
    var sidebarItems: [SidebarItem] {
        servers.flatMap { s in
            [SidebarItem(server: s)] + s.conversations.map { SidebarItem(server: s, conversation: $0) }
        }
    }

    /// The sidebar row with this id, unless what it showed has gone away.
    func sidebarItem(withID id: UUID?) -> SidebarItem? {
        guard let id else { return nil }
        return sidebarItems.first { $0.id == id }
    }

    /// The selected sidebar row, unless what it showed has gone away.
    var selectedItem: SidebarItem? { sidebarItem(withID: selectedItemID) }

    /// Selects a sidebar row. Entering a conversation counts as reading it, so its
    /// unread badge clears.
    func select(_ item: SidebarItem) {
        selectedItemID = item.id
        item.conversation?.markRead()
    }

    /// The app came to the front: the conversation selected is on screen again, and read.
    private func markSelectionRead() {
        if let selectedItem { select(selectedItem) }
    }

    /// Whom Tab completes to in the conversation on screen: a channel's members, or the
    /// other side of a private conversation.
    var nickCompletionCandidates: [String] {
        guard let selection = selectedItem, let conversation = selection.conversation else { return [] }
        guard let channel = selection.channel else { return [conversation.name] }
        return NickCompletion.candidates(members: channel.users, log: channel.log, ownNick: selection.server.currentNick)
    }

    #if os(macOS)
    /// Passes a Find command on to the log view.
    func find(_ action: NSTextFinder.Action) {
        findRequest = FindRequest(action: action, number: (findRequest?.number ?? 0) + 1)
    }
    #endif

    /// Moves the sidebar selection by `offset` (wrapping).
    func navigateSidebar(by offset: Int) {
        let all = sidebarItems
        guard !all.isEmpty else { return }
        guard let currentID = selectedItemID,
              let currentIndex = all.firstIndex(where: { $0.id == currentID }) else {
            selectedItemID = all.first?.id
            return
        }
        select(all[(currentIndex + offset + all.count) % all.count])
    }

    // MARK: - Log Trimming

    /// Pure trim step (static so it can be unit-tested, like `MessageRouter.parse`): once a
    /// log grows past `cap + slack`, returns the kept tail of exactly `cap` messages plus the
    /// dropped overflow; returns nil while within bounds. The slack batches the O(n) front
    /// removal so it doesn't run on every single append once a log sits at the cap.
    static func trimOverflow(of log: [ChatMessage], cap: Int, slack: Int) -> (kept: [ChatMessage], dropped: [ChatMessage])? {
        let cap = max(1, cap)
        guard log.count > cap + max(0, slack) else { return nil }
        return (kept: Array(log.suffix(cap)), dropped: Array(log.prefix(log.count - cap)))
    }

    /// Everything on a server with a log: itself, and its conversations.
    private func logOwners(of server: IRCServer) -> [any LogOwner] {
        [server] + server.conversations
    }

    /// Enforces the maxLogLines preference on every log array (server, channel, PM) and
    /// releases thumbnail state for the dropped messages. Without this, logs and thumbnails
    /// grew without bound for the lifetime of the process — only the *display* was capped.
    /// Cheap when nothing overflowed (one count check per log), so it runs on every log
    /// mutation via noteLogsChanged().
    func trimLogs() {
        let cap = max(1, preferences?.maxLogLines ?? AppPreferences.defaultMaxLogLines)
        let slack = max(32, cap / 10)
        for owner in servers.flatMap(logOwners) {
            // Assign back only when something was dropped, so @Observable setters (and the
            // SwiftUI invalidation they trigger) fire only on real changes.
            guard let (kept, dropped) = Self.trimOverflow(of: owner.log, cap: cap, slack: slack) else { continue }
            owner.log = kept
            discardThumbnails(for: dropped)
        }
    }

    /// Single funnel for "some log array was mutated": bumps the view-invalidation counter
    /// and enforces the log cap. Every append path ends up here, directly or via a delegate
    /// callback.
    private func noteLogsChanged() {
        logVersion &+= 1
        trimLogs()
    }

    /// Adds a status line to the log of a server or conversation.
    private func log(_ text: String, in owner: any LogOwner, at time: Date = Date(), isReply: Bool = false) {
        owner.log.append(ChatMessage(time: time, text: text, isReply: isReply))
        noteLogsChanged()
    }

    // MARK: - Persistence
    
    private let serversPersistenceKey = "PersistedServers.v1"
    
    private func persistServers() {
        // Records are plain strings/ints/UUIDs, so encoding can't fail short of a programming error.
        let data = try! JSONEncoder().encode(servers.map { $0.toRecord() })
        UserDefaults.standard.set(data, forKey: serversPersistenceKey)
    }

    /// Writes the password to the Keychain, or deletes the entry if password is nil/empty.
    private func syncKeychain(password: String?, for id: UUID) throws(KeychainError) {
        if let password, !password.isEmpty {
            try keychain.save(password: password, for: id)
        } else {
            try keychain.delete(for: id)
        }
    }

    private func loadServers() {
        guard let data = UserDefaults.standard.data(forKey: serversPersistenceKey) else { return }
        // A list that won't decode is a bug to fix, not data to replace: crash rather than let
        // the `servers` didSet persist an empty list over the user's servers.
        let records = try! JSONDecoder().decode([IRCServerRecord].self, from: data)
        servers = records.map { record in
            let server = IRCServer(from: record)
            server.password = try! keychain.password(for: record.id)
            return server
        }
        selectedItemID = servers.first?.id
    }
    
    private func autoConnectFlaggedServers() {
        for s in servers where s.autoConnectOnLaunch {
            connect(s)
        }
    }
    
    // MARK: - Connection Events

    /// Applies what a server said to the model. The connection's own ups and downs are
    /// ServerConnection's, which has seen to its part already.
    private func handle(_ event: IRCEvent, on server: IRCServer) {
        switch event {
        case .registrationFailed, .disconnected, .pong:
            break   // nothing more to do
        case .lineReceived(let line):
            if preferences?.debugRawServerLog ?? false { log("RECV: \(line)", in: server) }
        case .messageOfTheDay(let text):
            log("MOTD:\n\(text)", in: server)
        case .channelMessage(let name, let message), .privateMessage(let name, let message):
            receive(message, in: name, on: server)
        case .notice(let sender, let channel, let text, let time):
            showNotice(text, from: sender, to: channel, time: time, on: server)
        case .registered(let nick):
            serverDidRegister(server, as: nick)
        case .nicknameChanged(let nick):
            serverDidChangeNick(server, to: nick)
        case .errorReply(let subject, let text):
            showErrorReply(text, about: subject, on: server)
        case .reply(let arguments, let isGreeting):
            showReply(arguments, isGreeting: isGreeting, on: server)
        case .joined(let channel, let nick, let isSelf):
            userJoined(nick, channel: channel, isSelf: isSelf, on: server)
        case .parted(let channel, let nick, let reason, let isSelf):
            userLeft(nick, channel: channel, reason: reason, isSelf: isSelf, on: server)
        case .kicked(let channel, let nick, let kicker, let reason, let isSelf):
            userKicked(nick, from: channel, by: kicker, reason: reason, isSelf: isSelf, on: server)
        case .nickChanged(let oldNick, let newNick):
            userChangedNick(from: oldNick, to: newNick, on: server)
        case .quit(let nick, let reason):
            userQuit(nick, reason: reason, on: server)
        case .topic(let channel, let topic, let setBy):
            topicChanged(to: topic, in: channel, by: setBy, on: server)
        case .names(let channelName, let nicks):
            server.channel(named: channelName)?.setUsers(nicks)
        case .modeChanged(let target, let modes, let setter):
            modeChanged(modes, on: target, by: setter, server: server)
        case .invited(let channel, let sender):
            log("\(sender) invited you to \(channel)", in: whereToShow(somethingAbout: nil, on: server))
        }
    }

    private func serverDidRegister(_ server: IRCServer, as nick: String) {
        // Before the channels are joined, which is when a bouncer replays them.
        server.replayCutoff.connectionRegistered()
        server.currentNick = nick

        log("\(server.reconnectAttempt > 0 ? "Reconnected" : "Registered") as \(nick)", in: server)

        for channel in server.channels where !channel.wasKicked {
            // Back into a channel we were in before the connection dropped: on iOS that's every
            // return from the background, and the log has the join from the first time.
            channel.isRejoining = channel.hasBeenJoined
            connection(to: server).send(.join(channel.name, key: channel.key))
        }
    }

    /// Where to show something the server said so that the user sees it: in the conversation
    /// it's about, or else in the one they're looking at on that server, or else in the
    /// server log.
    private func whereToShow(somethingAbout subject: String?, on server: IRCServer) -> any LogOwner {
        if let subject, let conversation = server.conversation(named: subject) { return conversation }
        if let selectedItem, selectedItem.server === server { return selectedItem.logOwner }
        return server
    }

    private func showErrorReply(_ text: String, about subject: String?, on server: IRCServer) {
        log((subject.map { "\($0): " } ?? "") + text, in: whereToShow(somethingAbout: subject, on: server))
    }

    /// Shows a reply that answers what the user sent, such as a line of WHOIS, where they'll
    /// see it. Replies nobody here asked for go to the server log: the server's greeting, and
    /// answers to other clients on the same bouncer connection (see AnswerWindow).
    private func showReply(_ arguments: [String], isGreeting: Bool, on server: IRCServer) {
        let answersUser = !isGreeting && server.answerWindow.isAnswer()
        log(arguments.joined(separator: " "), in: answersUser ? whereToShow(somethingAbout: arguments.first, on: server) : server, isReply: true)
    }

    /// Files a NOTICE where it belongs: with its channel, or in the private conversation
    /// that's open with its sender, or else, like most of what services and the server
    /// itself have to say, in the server log.
    private func showNotice(_ text: String, from sender: String?, to channel: String?, time: Date?, on server: IRCServer) {
        if let time, server.replayCutoff.isReplay(time, isRegistered: server.isConnected) { return }
        let origin = sender.map { " from \($0)" } ?? ""
        let time = time ?? Date()
        let conversation = channel.flatMap(server.conversation(named:)) ?? sender.flatMap(server.conversation(named:))
        if let conversation {
            log("NOTICE\(origin): \(text)", in: conversation, at: time)
            if !isOnScreen(conversation.id) { conversation.unreadCount += 1 }
        } else {
            // "NOTICE from NickServ: …", "NOTICE from bot to #chan: …", or just "NOTICE: …"
            let target = channel.map { " to \($0)" } ?? ""
            log("NOTICE\(origin)\(target): \(text)", in: server, at: time)
        }
    }

    /// Logs a mode change in its channel. One on anything else is on us, for the server log.
    private func modeChanged(_ modes: String, on target: String, by setter: String?, server: IRCServer) {
        let who = setter ?? "The server"
        if let channel = server.channel(named: target) {
            log("\(who) set mode \(modes)", in: channel)
        } else {
            log("\(who) set mode \(modes) on \(target)", in: server)
        }
    }

    private func serverDidChangeNick(_ server: IRCServer, to nick: String) {
        let text = "You are now known as \(nick)"
        // Like anyone's rename, ours shows in the channels we're in, and our entry in their
        // member lists follows it.
        for channel in server.channels where channel.joined {
            if let oldNick = server.currentNick { channel.updateUserNick(from: oldNick, to: nick) }
            log(text, in: channel)
        }
        server.currentNick = nick
        log(text, in: server)
    }

    /// Files a PRIVMSG in the conversation called `name`: a channel, or whoever we're talking to.
    /// It starts one if there isn't any.
    private func receive(_ received: IRCEvent.Message, in name: String, on server: IRCServer) {
        let message = logEntry(for: received, in: name, on: server)
        // Before anything else, so a replayed line doesn't reopen a closed private conversation.
        if isReplayOfLogged(message, in: name, on: server) { return }

        // Nothing to de-duplicate: lines this client sends never come back from the server
        // (see ServerConnection.send); isFromMe ones were sent from elsewhere, and mark what
        // came before them read (countUnread). Nothing that arrives in front of the user
        // counts as unread.
        let conversation = server.getOrCreateConversation(named: name)
        conversation.log.append(message)
        addThumbnails(for: message)
        let sender = message.senderNick ?? "Someone"
        if conversation is IRCChannel {
            if message.isHighlight { notify("\(sender) mentioned you in \(conversation.name)", about: message, in: conversation, on: server) }
        } else if !message.isFromMe {
            // A private message is meant for us, so every one is worth a notification.
            notify("Message from \(sender)", about: message, in: conversation, on: server)
        }
        conversation.countUnread(message, isOnScreen: isOnScreen(conversation.id))
        noteLogsChanged()
    }

    /// The log entry for a received PRIVMSG. Someone else's that mentions our nickname is a
    /// highlight. Server time, when present, dates bouncer backlog to when it was originally sent.
    private func logEntry(for message: IRCEvent.Message, in name: String, on server: IRCServer) -> ChatMessage {
        let mentionsUs = server.currentNick.map { Formatting.mentionsNick($0, in: message.text) } ?? false
        return ChatMessage(time: message.time ?? Date(), text: message.text, senderNick: message.sender, isPrivmsg: true,
                           isFromMe: message.isOwn, isHighlight: !message.isOwn && mentionsUs, isAction: message.isAction,
                           statusTarget: message.statusPrefix.map { "\($0)\(name)" }, hasServerTime: message.time != nil)
    }

    /// Whether `message` is a bouncer's replay of a line the log has from before (ReplayCutoff),
    /// such as one of our own we logged as we sent it.
    private func isReplayOfLogged(_ message: ChatMessage, in name: String, on server: IRCServer) -> Bool {
        guard message.hasServerTime else { return false }
        if server.replayCutoff.isReplay(message.time, isRegistered: server.isConnected) { return true }
        guard message.isFromMe, let conversation = server.conversation(named: name) else { return false }
        return ReplayCutoff.echoesSentLine(message, in: conversation.log)
    }

    /// Whether channels log other people's comings and goings (a preference; off by default).
    private var showsJoinsAndParts: Bool { preferences?.showJoinsAndParts ?? false }

    private func userJoined(_ nick: String, channel name: String, isSelf: Bool, on server: IRCServer) {
        guard isSelf else {
            guard let channel = server.channel(named: name) else { return }
            channel.addUserIfNotPresent(nick)
            if showsJoinsAndParts { log("\(nick) joined", in: channel) }
            return
        }
        // The member list follows in the NAMES reply the server sends with every join.
        let channel = server.getOrCreateChannel(named: name)
        channel.joined = true
        channel.wasKicked = false
        channel.isSaved = true
        persistServers()
        let isRejoin = channel.isRejoining
        channel.isRejoining = false
        channel.hasBeenJoined = true
        guard !isRejoin else { return }
        log("Joined \(name)", in: channel)
        log("Joined \(name)", in: server)
    }

    private func userLeft(_ nick: String, channel name: String, reason: String?, isSelf: Bool, on server: IRCServer) {
        let channel = server.channel(named: name)
        if isSelf {
            // Usually closed already, when the part was ours to begin with.
            if let channel { remove(channel, from: server) }
            log("Parted \(name)", in: server)
        } else if let channel {
            channel.removeUser(nick)
            if showsJoinsAndParts { log("\(nick) left" + (reason.map { " (\($0))" } ?? ""), in: channel) }
        }
    }

    private func userKicked(_ nick: String, from name: String, by kicker: String?, reason: String?, isSelf: Bool, on server: IRCServer) {
        guard let channel = server.channel(named: name) else { return }

        let details = (kicker.map { " by \($0)" } ?? "") + (reason.map { " (\($0))" } ?? "")
        if isSelf {
            // Keep the channel and its log so the user can read back and /join again.
            channel.joined = false
            channel.wasKicked = true
            channel.isSaved = false
            persistServers()
            channel.removeAllUsers()
            log("You were kicked from \(name)\(details)", in: channel)
            log("You were kicked from \(name)\(details)", in: server)
        } else {
            channel.removeUser(nick)
            log("\(nick) was kicked\(details)", in: channel)
        }
    }

    private func topicChanged(to topic: String, in name: String, by nick: String?, on server: IRCServer) {
        guard let channel = server.channel(named: name) else { return }

        // The topic every join brings (no setter): logged when it's new to the log, or the
        // user asked for it with /topic, but not again on each rejoin after a reconnect.
        let newTopic = topic.isEmpty ? nil : topic
        let isNews = nick != nil || newTopic != channel.topic || server.answerWindow.isAnswer()
        channel.topic = newTopic
        if isNews { log(nick.map { "\($0) changed the topic to: \(topic)" } ?? "Topic: \(topic)", in: channel) }
    }

    private func userChangedNick(from oldNick: String, to newNick: String, on server: IRCServer) {
        let text = "\(oldNick) is now known as \(newNick)"
        for channel in server.channels where channel.hasUser(oldNick) {
            channel.updateUserNick(from: oldNick, to: newNick)
            log(text, in: channel)
        }

        // A private conversation with them follows, so messages go to the right nick.
        if let (pm, absorbed) = server.renamePrivateConversation(from: oldNick, to: newNick) {
            if let absorbed {
                connection(to: server).redirectLines(from: absorbed, to: pm)
                if selectedItemID == absorbed.id { selectedItemID = pm.id }
                if isOnScreen(pm.id) { pm.markRead() }
            }
            log(text, in: pm)
        }
    }

    /// Someone left the network: out of every member list they go. It's said where they were
    /// talking to us, and, when comings and goings are logged, in the channels we shared;
    /// not in the server log, which a busy network's quits would fill.
    private func userQuit(_ nick: String, reason: String?, on server: IRCServer) {
        let text = "\(nick) has quit" + (reason.map { " (\($0))" } ?? "")
        for channel in server.channels where channel.hasUser(nick) {
            channel.removeUser(nick)
            if showsJoinsAndParts { log(text, in: channel) }
        }
        if let pm = server.privateConversation(with: nick) { log(text, in: pm) }
    }
}

// MARK: - Composer Commands

extension ChatStore {
    /// Carries out a line typed into the composer: text goes to the selected conversation, and
    /// slash commands act on the selected server or channel. Runs through the same operations
    /// as the menus, so a `/part` or `/quit` tidies up the same way. Feedback shows up in the
    /// conversation the user is looking at.
    ///
    /// Returns false when a message couldn't be sent (when not connected, say), so the
    /// composer keeps it.
    func handleInputFromComposer(_ text: String) -> Bool {
        guard let selection = selectedItem else { return false }
        let server = selection.server
        let connection = server.isConnected ? connection(to: server) : nil
        func feedback(_ text: String) { log(text, in: selection.logOwner) }

        let input = MessageRouter.parse(text)
        // The server may answer a command, or a line to someone who's away; what's said in a
        // channel it doesn't answer, so chatting there doesn't keep the window open.
        let isChannelTalk = switch input {
        case .text, .me, .nowPlaying: selection.channel != nil
        default: false
        }
        if !isChannelTalk { server.answerWindow.userSent() }

        switch input {
        case .text(let body):
            guard !body.isEmpty else { return true }
            return send(body, to: selection)

        case .me(let action):
            return send(action, asAction: true, to: selection)

        case .nowPlaying:
            guard conversationReady(in: selection) != nil else { return false }
            Task { await sendNowPlaying(to: selection) }

        case .join(let channels, let keys):
            guard connection != nil else { feedback("Not connected."); break }
            joinChannels(channels, keys: keys, on: server)

        case .part(let name):
            if let name {
                guard let channel = server.channel(named: name) else { feedback("Not in \(name)."); break }
                closeConversation(SidebarItem(server: server, conversation: channel))
            } else if selection.channel != nil {
                closeConversation(selection)
            } else {
                feedback("Select a channel to part.")
            }

        case .nick(let nick):
            changeNickname(to: nick, on: server)

        case .msg(let target, let message):
            guard connection != nil else { feedback("Not connected."); return false }
            say(message, to: target, on: server)

        case .query(let nick, let message):
            guard !IRCName.isChannel(nick) else { feedback("Usage: /query <nickname> [message]"); break }
            if let message {
                guard connection != nil else { feedback("Not connected."); return false }
                say(message, to: nick, on: server)
            }
            openPrivateConversation(with: nick, on: server)

        case .quit:
            disconnect(server)

        case .names:
            guard let channel = selection.channel else { feedback("Select a channel to list names."); break }
            guard let connection else { feedback("Not connected."); break }
            connection.send(.names(channel.name))

        case .topic(let newTopic):
            guard let channel = selection.channel else { feedback("Select a channel to set or view the topic."); break }
            guard let connection else { feedback("Not connected."); break }
            // With no new topic, this asks the server for the current one.
            connection.send(.topic(channel.name, newTopic))

        case .raw(let line):
            guard let connection else { feedback("Not connected."); break }
            // The server answers, or objects, in a reply.
            if let message = IRCMessage(line) { connection.send(message) }

        case .usage(let command):
            switch command {
            case "join":  feedback("Usage: /join <channel> [key]")
            case "nick":  feedback("Usage: /nick <nickname>")
            case "msg":   feedback("Usage: /msg <target> <message>")
            case "query": feedback("Usage: /query <nickname> [message]")
            case "me":    feedback("Usage: /me <action>")
            case "raw":   feedback("Usage: /raw <line for the server>")
            default:      feedback("Usage: /\(command)")
            }
        }
        return true
    }

    /// Says something to anyone, for `/msg` and `/query`: in the conversation with them, which
    /// starts with it if there isn't one yet.
    private func say(_ text: String, to name: String, on server: IRCServer) {
        connection(to: server).say(text.trimmingCharacters(in: .whitespaces), in: server.getOrCreateConversation(named: name))
    }

    /// Sends a message (with `asAction`, a `/me`) to the selected conversation, or says why it
    /// can't go yet.
    private func send(_ text: String, asAction: Bool = false, to selection: SidebarItem) -> Bool {
        guard let conversation = conversationReady(in: selection) else { return false }
        connection(to: selection.server).say(text, asAction: asAction, in: conversation)
        return true
    }

    /// The selected conversation, if a line can go there now; nil after saying why it can't.
    private func conversationReady(in selection: SidebarItem) -> IRCConversation? {
        if selection.isReadyToChat { return selection.conversation }
        let problem = if !selection.isConversation {
            "Select a channel or private conversation first."
        } else if !selection.server.isConnected {
            "Not connected."
        } else {
            "Not in \(selection.name)."
        }
        log(problem, in: selection.logOwner)
        return nil
    }

    /// `/np`: says what Music is playing, as an action, in the conversation it was typed in.
    /// Asking takes a moment, and the first time waits on the system's permission prompt.
    private func sendNowPlaying(to selection: SidebarItem) async {
        switch await NowPlaying.current() {
        case .playing(let track): _ = send(NowPlaying.action(for: track), asAction: true, to: selection)
        case .nothing: log("Nothing is playing in Music.", in: selection.logOwner)
        case .notAllowed: log(NowPlaying.notAllowedFeedback, in: selection.logOwner)
        case .failed(let reason): log("Couldn't ask Music: \(reason)", in: selection.logOwner)
        }
    }
}
