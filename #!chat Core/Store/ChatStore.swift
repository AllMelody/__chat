#if os(macOS)
import AppKit
#endif
import Foundation
import Observation

@Observable
final class ChatStore {
    // Services
    private let connectionService = IRCConnectionService()
    private let imageCache = ImageCacheService()
    private let keychain = KeychainService()
    private let notificationService = NotificationService()

    // Core data
    var servers: [IRCServer] = [] { didSet { persistServers() } }

    // Selection (server or channel id)
    var selectedItemID: UUID?

    // Thumbnail data - stored here so @Observable triggers view updates
    var messageThumbnails: [UUID: [MessageThumbnail]] = [:]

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
    weak var preferences: AppPreferences? { didSet { mirrorPreferencesToServices() } }
    @ObservationIgnored private var preferencesMirrorTask: Task<Void, Never>?
    @ObservationIgnored private var badgeTask: Task<Void, Never>?
    @ObservationIgnored private var conversationsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var applicationObservers: [any NSObjectProtocol] = []
    /// For each server, whether its replies answer what the user sent from here.
    @ObservationIgnored private var answerWindows: [UUID: AnswerWindow] = [:]
    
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
        connectionService.onCanReconnect = { [weak self] in
            self?.reconnectServers()
        }
        connectionService.configureServerLookup { [weak self] serverID in
            self?.servers.first { $0.id == serverID }
        }
        imageCache.onThumbnailUpdated = { [weak self] messageID, thumbnails in
            self?.messageThumbnails[messageID] = thumbnails
        }
        notificationService.onSelectConversation = { [weak self] serverID, name in
            guard let self, let server = self.server(withID: serverID),
                  let item = self.conversation(named: name, on: server) else { return }
            self.select(item)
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
        servers.reduce(0) { total, server in
            total + server.channels.reduce(0) { $0 + $1.mentionCount }
                + server.privateConversations.reduce(0) { $0 + $1.unreadCount }
        }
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
    private func notify(_ title: String, about message: ChatMessage, in conversation: SidebarItem) {
        guard Date().timeIntervalSince(message.time) < 60 else { return }
        if isOnScreen(conversation.id) { return }
        let sender = message.senderNick ?? "Someone"
        notificationService.post(
            title: title,
            subtitle: conversation.server.name,
            body: message.isAction ? "* \(sender) \(message.text)" : message.text,
            serverID: conversation.server.id,
            conversation: conversation.name
        )
    }

    /// Saves the servers again whenever a private conversation opens, closes or follows a
    /// rename, so that the ones open are there after a relaunch (IRCServerRecord). They come
    /// and go from many places, so they're watched rather than saved at each. Observations
    /// emits the current value first, which loading has just saved, then every change.
    private func saveConversationsAsTheyChange() {
        let peers = Observations { [weak self] in
            self?.servers.map { $0.privateConversations.map(\.nickname) } ?? []
        }
        conversationsSaveTask = Task { [weak self] in
            for await _ in peers.dropFirst() {
                self?.persistServers()
            }
        }
    }

    /// Keeps preference values that backing services mirror (currently the raw-traffic debug
    /// log) in sync. Observations emits the current value first, then every change.
    private func mirrorPreferencesToServices() {
        preferencesMirrorTask?.cancel()
        guard let preferences else { return }
        let debugRawServerLog = Observations { [weak preferences] in
            preferences?.debugRawServerLog ?? false
        }
        preferencesMirrorTask = Task { [weak self] in
            for await value in debugRawServerLog {
                self?.connectionService.debugRawServerLog = value
            }
        }
    }
    
    // MARK: - Thumbnails

    private func scanMessageForThumbnails(_ message: ChatMessage) {
        imageCache.scanMessageForThumbnails(message, showImageThumbnails: preferences?.showImageThumbnails ?? false)
    }
    
    // MARK: - Connection Management
    
    /// Connects at the user's request (or for auto-connect on launch), which also makes the
    /// server eligible for automatic reconnects, with their pauses starting over.
    func connect(_ server: IRCServer) {
        server.shouldAutoReconnect = true
        connectionService.resetReconnectionAttempts(for: server)
        connectionService.connect(server)
    }
    
    /// Disconnects at the user's request. The server's channels and private conversations
    /// stay, with what was said in them; connecting again rejoins the channels.
    func disconnect(_ server: IRCServer) {
        connectionService.disconnect(server)
    }

    // MARK: - Channels

    /// Joins channels at the user's request and shows the first, which is where the join's
    /// outcome appears. `keys` go with `names` in order, as far as they reach.
    func joinChannels(_ names: [String], keys: [String] = [], on server: IRCServer) {
        for (index, name) in names.enumerated() {
            // Asked for, the join is news, even into a channel a reconnect is rejoining.
            server.channel(named: name)?.isRejoining = false
            connectionService.joinChannel(name, key: index < keys.count ? keys[index] : nil, on: server)
        }
        if let first = names.first, let channel = server.channel(named: first) {
            select(SidebarItem(server: server, kind: .channel(channel)))
        }
    }

    /// Shows the private conversation with `nick`, starting one if there isn't any.
    func openPrivateConversation(with nick: String, on server: IRCServer) {
        if let ownNick = server.currentNick, IRCName.equal(nick, ownNick) { return }
        let pm = server.getOrCreatePrivateConversation(with: nick)
        select(SidebarItem(server: server, kind: .privateConversation(pm)))
    }

    /// Asks the server who `nick` is, as /whois does. Asked for, the answer shows where the
    /// user is looking (AnswerWindow).
    func whois(_ nick: String, on server: IRCServer) {
        guard connectionService.isRegistered(server.id), let client = connectionService.clients[server.id] else {
            log("Not connected.", in: whereToShow(somethingAbout: nil, on: server))
            return
        }
        answerWindows[server.id, default: AnswerWindow()].userSent()
        client.send(.whois(nick))
    }

    /// Leaves a channel and closes it. One we're no longer in (kicked, or disconnected) just
    /// closes.
    func partChannel(_ channel: IRCChannel) {
        guard let server = servers.first(where: { $0.channels.contains(where: { $0.id == channel.id }) }) else { return }
        // "Parted" is logged when the server confirms.
        if channel.joined { connectionService.partChannel(named: channel.name, on: server) }
        remove(channel, from: server)
    }

    func setTopic(_ topic: String, on channel: IRCChannel) {
        guard let server = servers.first(where: { $0.channels.contains(where: { $0.id == channel.id }) }) else { return }
        guard connectionService.isRegistered(server.id) else {
            log("Not connected.", in: SidebarItem(server: server, kind: .channel(channel)))
            return
        }
        connectionService.sendTopicChange(topic, for: channel.name, on: server)
    }

    func closePrivateConversation(_ pm: IRCPrivateConversation, from server: IRCServer) {
        connectionService.cancelQueuedLines(to: pm.id, on: server)
        discardThumbnails(for: pm.log)
        server.privateConversations.removeAll { $0.id == pm.id }
        server.log.append(ChatMessage(time: Date(), text: "Closed conversation with \(pm.nickname)"))
        noteLogsChanged()
        selectServerIfSelectionIsGone(server)
    }

    /// Asks the user to confirm before `closeConversation` runs: its shortcut, ⌘W, is easy to
    /// hit by mistake, and the conversation's log goes with it.
    func requestClosing(_ conversation: SidebarItem) {
        pendingCloseConversationID = conversation.id
        isPresentingCloseConversation = true
    }

    /// Parts a channel or closes a private conversation.
    func closeConversation(_ conversation: SidebarItem) {
        switch conversation.kind {
        case .server: preconditionFailure("A server isn't a conversation")
        case .channel(let channel): partChannel(channel)
        case .privateConversation(let pm): closePrivateConversation(pm, from: conversation.server)
        }
    }

    /// Takes a channel off the sidebar, along with everything kept for it.
    private func remove(_ channel: IRCChannel, from server: IRCServer) {
        connectionService.cancelQueuedLines(to: channel.id, on: server)
        discardThumbnails(for: channel.log)
        server.channels.removeAll { $0.id == channel.id }
        persistServers()   // it's no longer one to join again
        selectServerIfSelectionIsGone(server)
    }

    /// After one of `server`'s conversations closes: if it was on screen, show the server.
    private func selectServerIfSelectionIsGone(_ server: IRCServer) {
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
        guard connectionService.isRegistered(server.id), let client = connectionService.clients[server.id] else {
            log("Not connected.", in: here)
            return
        }
        guard IRCName.isValidNickname(nick) else {
            log("Invalid nickname.", in: here)
            return
        }
        client.send(.nick(nick))
        log("Changing nick to \(nick)…", in: here)
    }

    func deleteServer(_ server: IRCServer) {
        connectionService.disconnect(server)
        try! keychain.delete(for: server.id)
        servers.removeAll { $0.id == server.id }
        // Every log this server owned is going away; release their thumbnail state.
        discardThumbnails(for: server.log)
        for channel in server.channels { discardThumbnails(for: channel.log) }
        for pm in server.privateConversations { discardThumbnails(for: pm.log) }
        if selectionIsGone { selectedItemID = servers.first?.id }
    }
    
    func server(withID id: UUID?) -> IRCServer? {
        guard let id else { return nil }
        return servers.first(where: { $0.id == id })
    }

    /// Every sidebar row in display order: each server followed by its channels and PMs.
    var sidebarItems: [SidebarItem] {
        servers.flatMap { s in
            [SidebarItem(server: s, kind: .server)] +
            s.channels.map { SidebarItem(server: s, kind: .channel($0)) } +
            s.privateConversations.map { SidebarItem(server: s, kind: .privateConversation($0)) }
        }
    }

    /// The sidebar row with this id, unless what it showed has gone away.
    func sidebarItem(withID id: UUID?) -> SidebarItem? {
        guard let id else { return nil }
        return sidebarItems.first { $0.id == id }
    }

    /// The selected sidebar row, unless what it showed has gone away.
    var selectedItem: SidebarItem? { sidebarItem(withID: selectedItemID) }

    /// The sidebar row of the channel or private conversation called `name` on `server`.
    private func conversation(named name: String, on server: IRCServer) -> SidebarItem? {
        if let channel = server.channel(named: name) {
            return SidebarItem(server: server, kind: .channel(channel))
        }
        if let pm = server.privateConversation(with: name) {
            return SidebarItem(server: server, kind: .privateConversation(pm))
        }
        return nil
    }

    /// Selects a sidebar row. Entering a conversation counts as reading it, so its
    /// unread badge clears.
    func select(_ item: SidebarItem) {
        selectedItemID = item.id
        switch item.kind {
        case .channel(let channel):
            channel.unreadCount = 0
            channel.mentionCount = 0
        case .privateConversation(let pm): pm.unreadCount = 0
        case .server: break
        }
    }

    /// The app came to the front: the conversation selected is on screen again, and read.
    private func markSelectionRead() {
        if let selectedItem { select(selectedItem) }
    }

    /// Whom Tab completes to in the conversation on screen: a channel's members, or the
    /// other side of a private conversation.
    var nickCompletionCandidates: [String] {
        guard let selection = selectedItem else { return [] }
        switch selection.kind {
        case .server:
            return []
        case .channel(let channel):
            return NickCompletion.candidates(members: channel.users, log: channel.log, ownNick: selection.server.currentNick)
        case .privateConversation(let pm):
            return [pm.nickname]
        }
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

    /// Enforces the maxLogLines preference on every log array (server, channel, PM) and
    /// releases thumbnail state for the dropped messages. Without this, logs and thumbnails
    /// grew without bound for the lifetime of the process — only the *display* was capped.
    /// Cheap when nothing overflowed (one count check per log), so it runs on every log
    /// mutation via noteLogsChanged().
    func trimLogs() {
        let cap = max(1, preferences?.maxLogLines ?? AppPreferences.defaultMaxLogLines)
        let slack = max(32, cap / 10)
        // Assign back only when something was dropped, so @Observable setters (and the
        // SwiftUI invalidation they trigger) fire only on real changes.
        func apply(_ log: [ChatMessage], _ assign: ([ChatMessage]) -> Void) {
            guard let t = Self.trimOverflow(of: log, cap: cap, slack: slack) else { return }
            assign(t.kept)
            discardThumbnails(for: t.dropped)
        }
        for server in servers {
            apply(server.log) { server.log = $0 }
            for channel in server.channels { apply(channel.log) { channel.log = $0 } }
            for pm in server.privateConversations { apply(pm.log) { pm.log = $0 } }
        }
    }

    /// Single funnel for "some log array was mutated": bumps the view-invalidation counter
    /// and enforces the log cap. Every append path ends up here, directly or via a delegate
    /// callback.
    private func noteLogsChanged() {
        logVersion &+= 1
        trimLogs()
    }

    /// Adds a status line to the log a sidebar row shows.
    private func log(_ text: String, in item: SidebarItem, isReply: Bool = false) {
        let message = ChatMessage(time: Date(), text: text, isReply: isReply)
        switch item.kind {
        case .server: item.server.log.append(message)
        case .channel(let channel): channel.log.append(message)
        case .privateConversation(let pm): pm.log.append(message)
        }
        noteLogsChanged()
    }

    /// Drops per-message thumbnail state — both the @Observable mirror driving the views and
    /// the copy inside ImageCacheService — for messages that left a log (trimmed past the cap,
    /// or removed along with their channel/PM/server).
    private func discardThumbnails(for messages: [ChatMessage]) {
        guard !messages.isEmpty else { return }
        for message in messages {
            messageThumbnails.removeValue(forKey: message.id)
        }
        imageCache.discardThumbnails(for: messages.map(\.id))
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
        var migrated = false
        let loaded: [IRCServer] = records.map { record in
            let server = IRCServer(from: record)
            // Migration: legacy records carried a plaintext password. Move it to the Keychain.
            if let legacy = record.password, !legacy.isEmpty {
                try! keychain.save(password: legacy, for: record.id)
                migrated = true
            }
            // Load the (possibly just-migrated) password from the Keychain into memory.
            server.password = try! keychain.password(for: record.id)
            return server
        }
        servers = loaded
        selectedItemID = servers.first?.id
        // After a migration, make sure the legacy plaintext password is dropped from UserDefaults.
        // Assigning `servers` already triggers didSet -> persistServers() (and encode(to:) omits the
        // password), so this is belt-and-suspenders that also states the migration intent explicitly.
        if migrated { persistServers() }
    }
    
    private func autoConnectFlaggedServers() {
        for s in servers where s.autoConnectOnLaunch {
            connect(s)
        }
    }
    
    // MARK: - Connection Events

    /// Applies one event from the connection service to the model.
    private func handle(_ event: IRCConnectionService.Event, on server: IRCServer) {
        switch event {
        case .logAppended(let message):
            noteLogsChanged()
            if message.isPrivmsg {
                scanMessageForThumbnails(message)
            }
        case .messageReceived(let message, let target):
            receive(message, for: target, on: server)
        case .notice(let sender, let channel, let text, let time):
            showNotice(text, from: sender, to: channel, time: time, on: server)
        case .registered(let nick):
            serverDidRegister(server, as: nick)
        case .registrationFailed(let reason):
            serverFailedToRegister(server, reason: reason)
        case .disconnected(let reason):
            serverDidDisconnect(server, reason: reason)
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

    /// After a wake from sleep, a network outage, or (on iOS) a long time in the background,
    /// reconnects the servers that should be connected.
    private func reconnectServers() {
        let disconnectedStates: [IRCServer.ConnectionStatus] = [.disconnected, .connectionTimeout]
        for server in servers where server.shouldAutoReconnect && disconnectedStates.contains(server.connectionStatus) {
            connect(server)
        }
    }

    private func serverDidDisconnect(_ server: IRCServer, reason: String) {
        connectionService.cancelConnectionTimeout(for: server)

        server.connectionStatus = .connectionTimeout
        server.log.append(ChatMessage(time: Date(), text: "Connection to \(server.name) lost (\(reason))"))
        noteLogsChanged()

        if server.shouldAutoReconnect {
            connectionService.scheduleReconnection(for: server)
        }
    }

    private func serverDidRegister(_ server: IRCServer, as nick: String) {
        connectionService.cancelConnectionTimeout(for: server)
        server.connectionStatus = .connected
        // Before the channels are joined, which is when a bouncer replays them.
        server.replayCutoff.connectionRegistered()
        server.currentNick = nick

        let statusText = server.displayAttempt > 0 ?
            "Reconnected as \(nick)" :
            "Registered as \(nick)"
        server.log.append(ChatMessage(time: Date(), text: statusText))
        noteLogsChanged()

        // Reconnection attempts reset only once the connection proves stable (its first PONG,
        // see IRCConnectionService), so a server that drops us right after the welcome is
        // redialed after longer and longer pauses, not at once every time.
        server.shouldAutoReconnect = true

        for channel in server.channels where !channel.wasKicked {
            // Back into a channel we were in before the connection dropped: on iOS that's every
            // return from the background, and the log has the join from the first time.
            channel.isRejoining = channel.hasBeenJoined
            connectionService.joinChannel(channel.name, key: channel.key, on: server)
        }

        connectionService.startPingMonitoring(for: server)
    }

    private func serverFailedToRegister(_ server: IRCServer, reason: String) {
        connectionService.cancelConnectionTimeout(for: server)

        server.log.append(ChatMessage(time: Date(), text: "Failed to connect to \(server.name) (\(reason))"))
        noteLogsChanged()

        if server.shouldAutoReconnect {
            connectionService.scheduleReconnection(for: server)
        }
    }

    /// Where to show something the server said so that the user sees it: in the conversation
    /// it's about, or else in the one they're looking at on that server, or else in the
    /// server log.
    private func whereToShow(somethingAbout subject: String?, on server: IRCServer) -> SidebarItem {
        if let subject, let conversation = conversation(named: subject, on: server) { return conversation }
        if let selected = selectedItem, selected.server.id == server.id { return selected }
        return SidebarItem(server: server, kind: .server)
    }

    private func showErrorReply(_ text: String, about subject: String?, on server: IRCServer) {
        log((subject.map { "\($0): " } ?? "") + text, in: whereToShow(somethingAbout: subject, on: server))
    }

    /// Shows a reply that answers what the user sent, such as a line of WHOIS, where they'll
    /// see it. Replies nobody here asked for go to the server log: the server's greeting, and
    /// answers to other clients on the same bouncer connection (see AnswerWindow).
    private func showReply(_ arguments: [String], isGreeting: Bool, on server: IRCServer) {
        let answersUser = !isGreeting && answerWindows[server.id, default: AnswerWindow()].isAnswer()
        let destination = answersUser
            ? whereToShow(somethingAbout: arguments.first, on: server)
            : SidebarItem(server: server, kind: .server)
        log(arguments.joined(separator: " "), in: destination, isReply: true)
    }

    /// Files a NOTICE where it belongs: with its channel, or in the private conversation
    /// that's open with its sender, or else, like most of what services and the server
    /// itself have to say, in the server log.
    private func showNotice(_ text: String, from sender: String?, to channel: String?, time: Date?, on server: IRCServer) {
        if let time, server.replayCutoff.isReplay(time, isRegistered: server.isConnected) { return }
        let origin = sender.map { " from \($0)" } ?? ""
        let time = time ?? Date()
        if let channel, let channelObj = server.channel(named: channel) {
            channelObj.log.append(ChatMessage(time: time, text: "NOTICE\(origin): \(text)"))
            if !isOnScreen(channelObj.id) { channelObj.unreadCount += 1 }
        } else if let sender, let pm = server.privateConversation(with: sender) {
            pm.log.append(ChatMessage(time: time, text: "NOTICE\(origin): \(text)"))
            if !isOnScreen(pm.id) { pm.unreadCount += 1 }
        } else {
            // "NOTICE from NickServ: …", "NOTICE from bot to #chan: …", or just "NOTICE: …"
            let target = channel.map { " to \($0)" } ?? ""
            server.log.append(ChatMessage(time: time, text: "NOTICE\(origin)\(target): \(text)"))
        }
        noteLogsChanged()
    }

    /// Logs a mode change in its channel. One on anything else is on us, for the server log.
    private func modeChanged(_ modes: String, on target: String, by setter: String?, server: IRCServer) {
        let who = setter ?? "The server"
        if let channel = server.channel(named: target) {
            log("\(who) set mode \(modes)", in: SidebarItem(server: server, kind: .channel(channel)))
        } else {
            log("\(who) set mode \(modes) on \(target)", in: SidebarItem(server: server, kind: .server))
        }
    }

    private func serverDidChangeNick(_ server: IRCServer, to nick: String) {
        let message = ChatMessage(time: Date(), text: "You are now known as \(nick)")
        // Like anyone's rename, ours shows in the channels we're in, and our entry in their
        // member lists follows it.
        for channel in server.channels where channel.joined {
            if let oldNick = server.currentNick { channel.updateUserNick(from: oldNick, to: nick) }
            channel.log.append(message)
        }
        server.currentNick = nick
        server.log.append(message)
        noteLogsChanged()
    }

    private func receive(_ message: ChatMessage, for target: IncomingTarget, on server: IRCServer) {
        // Before anything else, so a replayed line doesn't reopen a closed private conversation.
        if isReplayOfLogged(message, for: target, on: server) { return }
        switch target {
        case .server:
            server.log.append(message)

        // Nothing to de-duplicate: lines this client sends never come back from the server
        // (see IRCConnectionService.sendSingleLine); isFromMe ones were sent from elsewhere,
        // and mark what came before them read (countUnread). Nothing that arrives in front of
        // the user counts as unread.
        case .channel(let name):
            let channel = server.getOrCreateChannel(named: name)
            channel.log.append(message)
            scanMessageForThumbnails(message)
            if message.isHighlight {
                notify("\(message.senderNick ?? "Someone") mentioned you in \(channel.name)", about: message,
                       in: SidebarItem(server: server, kind: .channel(channel)))
            }

            channel.countUnread(message, isOnScreen: isOnScreen(channel.id))

        case .privateConversation(let peer):
            let pm = server.getOrCreatePrivateConversation(with: peer)
            pm.log.append(message)
            scanMessageForThumbnails(message)
            // A private message is meant for us, so every one is worth a notification.
            if !message.isFromMe {
                notify("Message from \(peer)", about: message, in: SidebarItem(server: server, kind: .privateConversation(pm)))
            }

            pm.countUnread(message, isOnScreen: isOnScreen(pm.id))
        }
        noteLogsChanged()
    }

    /// Whether `message` is a bouncer's replay of a line the log has from before (ReplayCutoff),
    /// such as one of our own we logged as we sent it.
    private func isReplayOfLogged(_ message: ChatMessage, for target: IncomingTarget, on server: IRCServer) -> Bool {
        guard message.hasServerTime else { return false }
        if server.replayCutoff.isReplay(message.time, isRegistered: server.isConnected) { return true }
        guard message.isFromMe else { return false }
        let log: [ChatMessage]? = switch target {
        case .server: server.log
        case .channel(let name): server.channel(named: name)?.log
        case .privateConversation(let peer): server.privateConversation(with: peer)?.log
        }
        return log.map { ReplayCutoff.echoesSentLine(message, in: $0) } ?? false
    }

    /// Whether channels log other people's comings and goings (a preference; off by default).
    private var showsJoinsAndParts: Bool { preferences?.showJoinsAndParts ?? false }

    private func userJoined(_ nick: String, channel: String, isSelf: Bool, on server: IRCServer) {
        guard isSelf else {
            guard let channelObj = server.channel(named: channel) else { return }
            channelObj.addUserIfNotPresent(nick)
            if showsJoinsAndParts { log("\(nick) joined", in: SidebarItem(server: server, kind: .channel(channelObj))) }
            return
        }
        // The member list follows in the NAMES reply the server sends with every join.
        let channelObj = server.getOrCreateChannel(named: channel)
        channelObj.joined = true
        channelObj.wasKicked = false
        channelObj.isSaved = true
        persistServers()
        let isRejoin = channelObj.isRejoining
        channelObj.isRejoining = false
        channelObj.hasBeenJoined = true
        guard !isRejoin else { return }
        let message = ChatMessage(time: Date(), text: "Joined \(channel)")
        channelObj.log.append(message)
        server.log.append(message)
        noteLogsChanged()
    }

    private func userLeft(_ nick: String, channel: String, reason: String?, isSelf: Bool, on server: IRCServer) {
        if isSelf {
            // Usually closed already, when the part was ours to begin with.
            if let channelObj = server.channel(named: channel) { remove(channelObj, from: server) }
            server.log.append(ChatMessage(time: Date(), text: "Parted \(channel)"))
            noteLogsChanged()
        } else if let channelObj = server.channel(named: channel) {
            channelObj.removeUser(nick)
            if showsJoinsAndParts {
                log("\(nick) left" + (reason.map { " (\($0))" } ?? ""), in: SidebarItem(server: server, kind: .channel(channelObj)))
            }
        }
    }

    private func userKicked(_ nick: String, from channel: String, by kicker: String?, reason: String?, isSelf: Bool, on server: IRCServer) {
        guard let channelObj = server.channel(named: channel) else { return }

        let details = (kicker.map { " by \($0)" } ?? "") + (reason.map { " (\($0))" } ?? "")
        if isSelf {
            // Keep the channel and its log so the user can read back and /join again.
            channelObj.joined = false
            channelObj.wasKicked = true
            channelObj.isSaved = false
            persistServers()
            channelObj.removeAllUsers()
            let message = ChatMessage(time: Date(), text: "You were kicked from \(channel)\(details)")
            channelObj.log.append(message)
            server.log.append(message)
        } else {
            channelObj.removeUser(nick)
            channelObj.log.append(ChatMessage(time: Date(), text: "\(nick) was kicked\(details)"))
        }
        noteLogsChanged()
    }

    private func topicChanged(to topic: String, in channel: String, by nick: String?, on server: IRCServer) {
        guard let channelObj = server.channel(named: channel) else { return }

        // The topic every join brings (no setter): logged when it's new to the log, or the
        // user asked for it with /topic, but not again on each rejoin after a reconnect.
        let newTopic = topic.isEmpty ? nil : topic
        let isNews = nick != nil || newTopic != channelObj.topic
            || answerWindows[server.id, default: AnswerWindow()].isAnswer()
        channelObj.topic = newTopic
        guard isNews else { return }
        let logText = nick.map { "\($0) changed the topic to: \(topic)" } ?? "Topic: \(topic)"
        channelObj.log.append(ChatMessage(time: Date(), text: logText))
        noteLogsChanged()
    }

    private func userChangedNick(from oldNick: String, to newNick: String, on server: IRCServer) {
        let nickMessage = ChatMessage(time: Date(), text: "\(oldNick) is now known as \(newNick)")

        // Update nick in channels and log where the user is present
        for channel in server.channels {
            if channel.hasUser(oldNick) {
                channel.updateUserNick(from: oldNick, to: newNick)
                channel.log.append(nickMessage)
            }
        }

        // Update nick in PM conversations so messages go to the right target
        if let (pm, absorbed) = server.renamePrivateConversation(from: oldNick, to: newNick) {
            if let absorbed {
                connectionService.redirectQueuedLines(from: absorbed.id, to: .privateConversation(pm), on: server)
                if selectedItemID == absorbed.id { selectedItemID = pm.id }
                if isOnScreen(pm.id) { pm.unreadCount = 0 }
            }
            pm.log.append(nickMessage)
        }

        noteLogsChanged()
    }

    /// Someone left the network: out of every member list they go. It's said where they were
    /// talking to us, and, when comings and goings are logged, in the channels we shared;
    /// not in the server log, which a busy network's quits would fill.
    private func userQuit(_ nick: String, reason: String?, on server: IRCServer) {
        let quitText = reason.map { " (\($0))" } ?? ""
        let logMessage = ChatMessage(time: Date(), text: "\(nick) has quit\(quitText)")

        var logs = 0
        for channel in server.channels where channel.hasUser(nick) {
            channel.removeUser(nick)
            if showsJoinsAndParts {
                channel.log.append(logMessage)
                logs += 1
            }
        }

        // Log quit in PM conversation so the user knows their DM partner left
        if let pm = server.privateConversation(with: nick) {
            pm.log.append(logMessage)
            logs += 1
        }

        if logs > 0 { noteLogsChanged() }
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
        let client = connectionService.isRegistered(server.id) ? connectionService.clients[server.id] : nil
        func feedback(_ text: String) { log(text, in: selection) }

        let input = MessageRouter.parse(text)
        // The server may answer a command, or a line to someone who's away; what's said in a
        // channel it doesn't answer, so chatting there doesn't keep the window open.
        let isChannelTalk = switch input {
        case .text, .me, .nowPlaying: selection.channel != nil
        default: false
        }
        if !isChannelTalk { answerWindows[server.id, default: AnswerWindow()].userSent() }

        switch input {
        case .text(let body):
            guard !body.isEmpty else { return true }
            return send(body, to: selection)

        case .me(let action):
            return send(action, asAction: true, to: selection)

        case .nowPlaying:
            guard sendTarget(for: selection) != nil else { return false }
            Task { await sendNowPlaying(to: selection) }

        case .join(let channels, let keys):
            guard client != nil else { feedback("Not connected."); break }
            joinChannels(channels, keys: keys, on: server)

        case .part(let name):
            if let name {
                guard let channel = server.channel(named: name) else { feedback("Not in \(name)."); break }
                partChannel(channel)
            } else if let channel = selection.channel {
                partChannel(channel)
            } else {
                feedback("Select a channel to part.")
            }

        case .nick(let nick):
            changeNickname(to: nick, on: server)

        case .msg(let target, let message):
            guard client != nil else { feedback("Not connected."); return false }
            connectionService.sendMessageToTarget(message, targetName: target, from: server)

        case .query(let nick, let message):
            guard !IRCName.isChannel(nick) else { feedback("Usage: /query <nickname> [message]"); break }
            if let message {
                guard client != nil else { feedback("Not connected."); return false }
                connectionService.sendMessageToTarget(message, targetName: nick, from: server)
            }
            openPrivateConversation(with: nick, on: server)

        case .quit:
            disconnect(server)

        case .names:
            guard let channel = selection.channel else { feedback("Select a channel to list names."); break }
            guard let client else { feedback("Not connected."); break }
            client.send(.names(channel.name))

        case .topic(let newTopic):
            guard let channel = selection.channel else { feedback("Select a channel to set or view the topic."); break }
            guard let client else { feedback("Not connected."); break }
            // With no new topic, this asks the server for the current one.
            client.send(.topic(channel.name, newTopic))

        case .raw(let line):
            guard let client else { feedback("Not connected."); break }
            // The server answers, or objects, in a reply.
            if let message = IRCMessage(line) { client.send(message) }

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

    /// Sends a message (with `asAction`, a `/me`) to the selected conversation, or says why it
    /// can't go yet.
    private func send(_ text: String, asAction: Bool = false, to selection: SidebarItem) -> Bool {
        guard let target = sendTarget(for: selection) else { return false }
        connectionService.sendMessage(text, asAction: asAction, to: target, from: selection.server)
        return true
    }

    /// Where a line for the selected conversation goes now, or nil after saying why it can't.
    private func sendTarget(for selection: SidebarItem) -> MessageTarget? {
        guard let target = selection.messageTarget else {
            log("Select a channel or private conversation first.", in: selection)
            return nil
        }
        guard connectionService.isRegistered(selection.server.id) else {
            log("Not connected.", in: selection)
            return nil
        }
        if let channel = selection.channel, !channel.joined {
            log("Not in \(channel.name).", in: selection)
            return nil
        }
        return target
    }

    /// `/np`: says what Music is playing, as an action, in the conversation it was typed in.
    /// Asking takes a moment, and the first time waits on the system's permission prompt.
    private func sendNowPlaying(to selection: SidebarItem) async {
        switch await NowPlaying.current() {
        case .playing(let track): _ = send(NowPlaying.action(for: track), asAction: true, to: selection)
        case .nothing: log("Nothing is playing in Music.", in: selection)
        case .notAllowed: log(NowPlaying.notAllowedFeedback, in: selection)
        case .failed(let reason): log("Couldn't ask Music: \(reason)", in: selection)
        }
    }
}
