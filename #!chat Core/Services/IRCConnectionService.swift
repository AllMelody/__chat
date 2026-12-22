#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Network

/// Keeps servers connected. It owns an IRCClient for each, and all there is to a connection's
/// life: its status, timeouts, keep-alive, retries, and the lines waiting to go out. What the
/// server says it passes on as it came. Everything here, including IRCClient's events and all
/// IRCServer model mutation, runs on the main actor.
final class IRCConnectionService {
    /// Receives every event from every server, in order, once the service has done its own part.
    var onEvent: (IRCEvent, IRCServer) -> Void = { _, _ in }
    /// Called when the service has added a line to a log: one we sent, a failure to send, or how
    /// a connection is doing.
    var onLogAppended: (ChatMessage) -> Void = { _ in }
    /// Every server there is, connected or not. Must be set before connecting.
    var servers: () -> [IRCServer] = { [] }

    // Clients and connection state
    private(set) var clients: [UUID: IRCClient] = [:]
    private var connectionTimeouts: [UUID: Task<Void, any Error>] = [:]
    private var pingTasks: [UUID: Task<Void, any Error>] = [:]
    /// Keep-alive PINGs sent to each server since it last answered one. Counting these, not
    /// the time since the last PONG, means a timer that fires late (a napping app, a busy
    /// Mac) only gives the server longer; it can't make a healthy connection look dead.
    private var unansweredPings: [UUID: Int] = [:]

    // Message send queues (flood protection). Each server has its own, as each has its own
    // patience: a long paste to one doesn't hold up what's said on another.
    private var sendQueues: [UUID: SendQueue] = [:]
    private let burstLimit = 5
    private let queueInterval: Duration = .milliseconds(500)

    private struct SendQueue {
        var lines: [QueuedLine] = []
        /// Sends the lines, one every `queueInterval`, while there are any.
        var task: Task<Void, any Error>?
        /// How far ahead of the clock the lines sent so far reach, at one `queueInterval` each.
        /// Lines go out at once while that's within `burstLimit` intervals of now, so the
        /// allowance for a burst comes back only as fast as the queue would have sent.
        var floodHorizon: ContinuousClock.Instant = .now
    }

    /// A line waiting its turn in a server's queue.
    private struct QueuedLine {
        var text: String
        var isAction: Bool
        var target: MessageTarget
    }

    // Reconnection handling
    private var reconnection = ReconnectionPolicy.default
    private var reconnectTasks: [UUID: Task<Void, any Error>] = [:]

    // Network monitoring for immediate disconnect detection
    private var pathMonitorTask: Task<Void, Never>?

    // Default nick
    private let defaultNick = "Guest\(Int.random(in: 1000...9999))"

    // For client events and teardown, which only know a server's ID
    private func server(withID serverID: UUID) -> IRCServer? {
        servers().first { $0.id == serverID }
    }

    #if os(macOS)
    // Typed-notification tokens deregister themselves when released.
    private var sleepObserver: NotificationCenter.ObservationToken?
    private var wakeObserver: NotificationCenter.ObservationToken?
    #else
    private var lifecycleObservers: [any NSObjectProtocol] = []
    /// The extra time iOS gives the app after it leaves the screen, while that lasts.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Set when the connections closed for the app being in the background; they come back
    /// with it.
    private var closedInBackground = false
    #endif

    /// Tests pass false: how this computer's network is doing, or whether it sleeps, is nothing
    /// to a server on the loopback interface.
    init(followsSystem: Bool = true) {
        guard followsSystem else { return }
        setupNetworkMonitoring()
        #if os(macOS)
        setupSleepWakeMonitoring()
        #else
        setupBackgroundMonitoring()
        #endif
    }

    deinit {
        pathMonitorTask?.cancel()
        // Cancel all connect timeouts
        for task in connectionTimeouts.values {
            task.cancel()
        }
        // Cancel all ping tasks
        for task in pingTasks.values {
            task.cancel()
        }
        for queue in sendQueues.values {
            queue.task?.cancel()
        }
        for task in reconnectTasks.values {
            task.cancel()
        }
    }

    #if os(macOS)
    // MARK: - Sleep/Wake Monitoring

    private func setupSleepWakeMonitoring() {
        let center = NSWorkspace.shared.notificationCenter

        sleepObserver = center.addObserver(of: NSWorkspace.shared, for: NSWorkspace.WillSleepMessage.self) { [weak self] _ in
            // No waiting for server responses before the system sleeps: just close the sockets.
            self?.suspendConnections(reason: "Going to sleep")
        }

        wakeObserver = center.addObserver(of: NSWorkspace.shared, for: NSWorkspace.DidWakeMessage.self) { [weak self] _ in
            self?.reconnectServers()
        }
    }
    #else
    // MARK: - Background Monitoring

    /// iOS suspends an app soon after it leaves the screen, and its connections die with it,
    /// so the app stays connected only while it's in front: a quick trip to another app keeps
    /// the connections, and a longer one closes them until the app comes back.
    private func setupBackgroundMonitoring() {
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleEnteredBackground() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleWillEnterForeground() }
            },
        ]
    }

    /// Asks for time to stay connected in the background, and closes the connections when it
    /// runs out, or at once without any.
    private func handleEnteredBackground() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Stay connected") { [weak self] in
            self?.closeForBackground()
        }
        if backgroundTask == .invalid { closeForBackground() }
    }

    private func closeForBackground() {
        // Like going to sleep: no time to wait for answers, so just close the sockets.
        suspendConnections(reason: "In the background")
        closedInBackground = true
        endBackgroundTask()
    }

    private func handleWillEnterForeground() {
        endBackgroundTask()
        if closedInBackground {
            closedInBackground = false
            reconnectServers()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif

    /// Drops every connection, and any retry waiting to happen, until the Mac wakes (the app
    /// returns, on iOS) or the network returns, and `reconnectServers` brings them back.
    private func suspendConnections(reason: String) {
        for serverID in Set(clients.keys).union(reconnectTasks.keys) {
            if let server = server(withID: serverID) {
                logToServer(reason, on: server)
            }
            tearDownConnection(for: serverID)
        }
    }

    /// Connects the servers that should be connected and aren't.
    private func reconnectServers() {
        for server in servers() where server.shouldAutoReconnect && [.disconnected, .connectionTimeout].contains(server.connectionStatus) {
            connect(server)
        }
    }

    /// Full per-server teardown for the "close everything now" paths (sleep, network
    /// loss, a dead or timed-out connection, the connection ending on its own): cancel
    /// reconnection, ping monitoring and the connect-timeout timer, mark
    /// the model disconnected, close the client, and drop per-server bookkeeping,
    /// including lines still waiting to be sent there.
    /// One shared checklist so the paths can't drift apart (network loss used to skip
    /// the timers, leaking a live connect-timeout that could double-schedule reconnects).
    private func tearDownConnection(for serverID: UUID) {
        cancelReconnection(for: serverID)
        pingTasks.removeValue(forKey: serverID)?.cancel()
        unansweredPings.removeValue(forKey: serverID)
        connectionTimeouts.removeValue(forKey: serverID)?.cancel()
        clearSendQueue(for: serverID)

        if let server = server(withID: serverID) {
            if [.connecting, .connected, .reconnecting].contains(server.connectionStatus) {
                server.connectionStatus = .disconnected
            }
            leaveAllChannels(on: server)
        }

        if let client = clients.removeValue(forKey: serverID) {
            client.close()
        }
    }

    /// Off the server, we're in no channel; rejoining brings fresh member lists.
    private func leaveAllChannels(on server: IRCServer) {
        for channel in server.channels {
            channel.joined = false
            channel.removeAllUsers()
        }
    }

    /// Forgets the lines still waiting to go to a server.
    private func clearSendQueue(for serverID: UUID) {
        sendQueues[serverID]?.task?.cancel()
        sendQueues[serverID]?.task = nil
        sendQueues[serverID]?.lines = []
    }

    // MARK: - Network Monitoring

    /// Set while the network is down. Nothing retries then; the network's return does.
    private var isOffline = false

    private func setupNetworkMonitoring() {
        // Iterating the monitor starts it; cancelling the task stops it.
        pathMonitorTask = Task { [weak self] in
            for await path in NWPathMonitor() {
                guard let self else { return }
                if path.status == .satisfied {
                    if self.isOffline {
                        self.isOffline = false
                        self.reconnectServers()
                    }
                } else {
                    self.isOffline = true
                    self.suspendConnections(reason: "Network unavailable")
                }
            }
        }
    }

    // MARK: - Connection Management

    /// Connects at the user's request (or for auto-connect on launch, or once a connection that
    /// was closed can come back), which also makes the server eligible for automatic reconnects,
    /// with their pauses starting over.
    func connect(_ server: IRCServer) {
        server.shouldAutoReconnect = true
        resetReconnectionAttempts(for: server)
        openConnection(to: server)
    }

    private func openConnection(to server: IRCServer) {
        guard server.connectionStatus != .connecting && server.connectionStatus != .connected else {
            return
        }
        cancelReconnection(for: server.id)   // this is the attempt a pending retry would have made
        server.connectionStatus = .connecting
        
        let statusText = server.displayAttempt > 0 ?
            "Reconnecting to \(server.name) (attempt \(server.displayAttempt))" :
            "Connecting to \(server.name) (\(server.host):\(server.port))"
        logToServer(statusText, on: server)

        // Per-server nick: explicit server nickname, else last-known currentNick, else the app
        // default, else "Guest". First candidate that is a valid nickname wins.
        let nick = [server.nickname, server.currentNick, defaultNick]
            .lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .first(where: IRCName.isValidNickname) ?? "Guest"
        let client = IRCClient(host: server.host, port: server.port, useTLS: server.useTLS,
                               nickname: nick, password: server.password, usesSASL: server.useSASL)
        client.onEvent = { [weak self, weak client, serverID = server.id] event in
            guard let self, let client else { return }
            self.handle(event, from: client, serverID: serverID)
        }
        clients[server.id]?.close()   // a replaced client must not keep reporting
        clients[server.id] = client
        
        // Set up connection timeout
        setupConnectionTimeout(for: server)
        
        client.connect()
    }

    func disconnect(_ server: IRCServer) {
        logToServer("Disconnecting from \(server.name)…", on: server)
        
        // Cancel any timers
        cancelConnectionTimeout(for: server)
        cancelReconnection(for: server.id)
        stopPingMonitoring(for: server)
        
        clients.removeValue(forKey: server.id)?.quit()
        clearSendQueue(for: server.id)
        leaveAllChannels(on: server)
        server.connectionStatus = .disconnected
        server.displayAttempt = 0
        server.shouldAutoReconnect = false
        
        logToServer("Disconnected from \(server.name)", on: server)
    }

    /// Says goodbye to every server as the app quits, and waits, though not for long, until
    /// the QUITs have been written out: the process is gone as soon as this returns.
    func quitAllBeforeTermination() {
        let written = DispatchGroup()
        for client in clients.values {
            written.enter()
            client.quit { written.leave() }
        }
        clients.removeAll()
        _ = written.wait(timeout: .now() + .seconds(1))
    }
    
    private func setupConnectionTimeout(for server: IRCServer) {
        cancelConnectionTimeout(for: server)
        
        // Task.sleep only throws on cancellation, which simply ends the task.
        connectionTimeouts[server.id] = Task { [weak self] in
            try await Task.sleep(for: .seconds(30))
            try Task.checkCancellation()
            self?.connectionTimeouts[server.id] = nil
            self?.handleConnectionTimeout(for: server)
        }
    }
    
    private func cancelConnectionTimeout(for server: IRCServer) {
        connectionTimeouts.removeValue(forKey: server.id)?.cancel()
    }
    
    private func handleConnectionTimeout(for server: IRCServer) {
        // Everything that ends an attempt cancels its timeout, so this is a stuck attempt.
        guard server.connectionStatus == .connecting else { return }

        logToServer("Connection to \(server.name) timed out", on: server)
        server.connectionStatus = .connectionTimeout
        tearDownConnection(for: server.id)
        scheduleReconnection(for: server)
    }
    
    /// Retries the connection as the reconnection policy says: the first attempt right away,
    /// later ones after longer and longer pauses, until one works or the user cancels. Does
    /// nothing for a server that isn't to be brought back (IRCServer.shouldAutoReconnect). The
    /// connect itself always runs as a task of its own, so it never starts in the middle of
    /// handling whatever ended the previous connection.
    private func scheduleReconnection(for server: IRCServer) {
        guard server.shouldAutoReconnect else { return }
        cancelReconnection(for: server.id)
        // Retrying without a network would only lengthen the pauses. The network's return
        // reconnects the server instead.
        guard !isOffline else { return }

        let (attempt, delay) = reconnection.nextAttempt(for: server.id)
        server.connectionStatus = .reconnecting
        server.displayAttempt = attempt
        // An immediate retry is announced by openConnection() alone.
        if delay > .zero {
            let pause = delay.formatted(.units(allowed: [.minutes, .seconds], width: .wide))
            logToServer("Reconnecting to \(server.name) in \(pause)… (attempt \(attempt))", on: server)
        }

        // Task.sleep only throws on cancellation, which simply ends the task.
        reconnectTasks[server.id] = Task { [weak self] in
            if delay > .zero { try await Task.sleep(for: delay) }
            // A cancel can land after the sleep finished but before we resumed on main.
            try Task.checkCancellation()
            guard let self else { return }
            self.reconnectTasks[server.id] = nil
            self.openConnection(to: server)
        }
    }

    private func cancelReconnection(for serverID: UUID) {
        reconnectTasks.removeValue(forKey: serverID)?.cancel()
    }

    private func resetReconnectionAttempts(for server: IRCServer) {
        reconnection.reset(for: server.id)
        server.displayAttempt = 0
    }
    
    private func startPingMonitoring(for server: IRCServer) {
        stopPingMonitoring(for: server)
        unansweredPings[server.id] = 0

        guard clients[server.id] != nil else { return }

        // Task.sleep only throws on cancellation, which ends the loop.
        pingTasks[server.id] = Task { [weak self] in
            while true {
                try await Task.sleep(for: .seconds(60))
                try Task.checkCancellation()
                guard let self else { return }
                self.checkConnectionHealth(for: server)
            }
        }
    }

    private func stopPingMonitoring(for server: IRCServer) {
        pingTasks.removeValue(forKey: server.id)?.cancel()
        unansweredPings.removeValue(forKey: server.id)
    }
    
    private func checkConnectionHealth(for server: IRCServer) {
        guard server.connectionStatus == .connected,
              let client = clients[server.id] else { return }
        
        // Two PINGs in a row have gone unanswered: nobody's there.
        if unansweredPings[server.id, default: 0] >= 2 {
            handleConnectionDead(for: server)
            return
        }
        
        unansweredPings[server.id, default: 0] += 1
        client.send(.ping("\(Date.now.timeIntervalSince1970)"))
    }
    
    private func handleConnectionDead(for server: IRCServer) {
        // Idempotency guard - prevent duplicate handling
        guard server.connectionStatus == .connected || server.connectionStatus == .connecting else { return }

        server.connectionStatus = .connectionTimeout

        logToServer("Connection to \(server.name) lost (ping timeout)", on: server)
        tearDownConnection(for: server.id)
        scheduleReconnection(for: server)
    }

    // MARK: - Channel Operations
    
    func joinChannel(_ name: String, key: String? = nil, on server: IRCServer) {
        guard let client = clients[server.id], client.isRegistered else {
            handleSendFailure(for: server, reason: "Cannot join channel: Not connected")
            return
        }

        client.send(.join(name, key: key))
        let channel = server.getOrCreateChannel(named: name)
        if let key { channel.key = key }
    }

    /// Takes us out of a channel. The server confirms with a PART of our own.
    func partChannel(named name: String, on server: IRCServer) {
        clients[server.id]?.send(.part(name))
    }
    
    // MARK: - Topic

    func sendTopicChange(_ newTopic: String, for channelName: String, on server: IRCServer) {
        guard let client = clients[server.id], isRegistered(server.id) else { return }
        client.send(.topic(channelName, newTopic))
    }

    // MARK: - Messaging

    /// Send a message to an arbitrary nick or channel (used by /msg command)
    /// Creates a PM conversation if needed
    func sendMessageToTarget(_ text: String, targetName: String, from server: IRCServer) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard isRegistered(server.id) else {
            handleSendFailure(for: server, reason: "Not connected")
            return
        }

        if IRCName.isChannel(targetName) {
            // Channel message - find or create channel
            let channel = server.getOrCreateChannel(named: targetName)
            sendMessage(trimmed, to: .channel(channel), from: server)
        } else {
            // Private message - find or create PM conversation
            let pm = server.getOrCreatePrivateConversation(with: targetName)
            sendMessage(trimmed, to: .privateConversation(pm), from: server)
        }
    }

    /// Sends `text` to a channel or private conversation, one line at a time through the flood
    /// queue; with `asAction`, each line goes out as a `/me` action. Lines too long for IRC are
    /// split, so everyone gets the same lines we show.
    func sendMessage(_ text: String, asAction isAction: Bool = false, to target: MessageTarget, from server: IRCServer) {
        guard let client = clients[server.id], client.isRegistered else {
            handleSendFailure(for: server, target: target, reason: "Not connected")
            return
        }
        let maximumLength = IRCMessage.maximumTextLength(to: target.name, from: client.nickname, asAction: isAction)
        // isNewline covers \n, \r and the single-Character \r\n, so no stray \r ends up
        // inside an outgoing IRC line. Blank lines are left out.
        let lines = text.split(whereSeparator: \.isNewline)
            .filter { !$0.allSatisfy(\.isWhitespace) }
            .flatMap { IRCMessage.split(String($0), maximumLength: maximumLength) }
        guard !lines.isEmpty else { return }
        enqueueLines(lines, isAction: isAction, to: target, from: server)
    }

    private func sendSingleLine(_ text: String, isAction: Bool, to target: MessageTarget, from server: IRCServer) {
        // The connection can drop while lines wait in the queue.
        guard let client = clients[server.id], client.isRegistered else {
            handleSendFailure(for: server, target: target, reason: "Not connected")
            return
        }

        // Show our own line right away: the server never sends it back to us, because we
        // don't request IRCv3 echo-message. (znc.in/self-message is something else: it makes
        // a bouncer relay what we send from our *other* clients, which arrives as isOwn.)
        let msg = ChatMessage(time: Date(), text: text, senderNick: client.nickname, isPrivmsg: true, isFromMe: true, isAction: isAction)
        switch target {
        case .channel(let channel): channel.log.append(msg)
        case .privateConversation(let pm): pm.log.append(msg)
        }
        onLogAppended(msg)
        // A failed write ends the connection, which arrives as a .disconnected event.
        client.send(isAction ? .action(to: target.name, text) : .privateMessage(to: target.name, text))
        sendQueues[server.id, default: SendQueue()].floodHorizon = floodHorizon(for: server.id) + queueInterval
    }

    /// `SendQueue.floodHorizon`, or now, once the clock has caught up with it.
    private func floodHorizon(for serverID: UUID) -> ContinuousClock.Instant {
        max(sendQueues[serverID]?.floodHorizon ?? .now, .now)
    }

    /// Whether one more line can go out right now without outrunning the server's patience.
    private func hasBurstAllowance(for serverID: UUID) -> Bool {
        floodHorizon(for: serverID) + queueInterval <= .now + queueInterval * burstLimit
    }

    private func enqueueLines(_ lines: [String], isAction: Bool, to target: MessageTarget, from server: IRCServer) {
        for line in lines {
            // Never ahead of lines already waiting: they'd arrive out of order.
            if sendQueues[server.id]?.lines.isEmpty ?? true, hasBurstAllowance(for: server.id) {
                sendSingleLine(line, isAction: isAction, to: target, from: server)
            } else {
                sendQueues[server.id, default: SendQueue()].lines.append(QueuedLine(text: line, isAction: isAction, target: target))
            }
        }

        if let queue = sendQueues[server.id], !queue.lines.isEmpty, queue.task == nil {
            // Sends one queued line per interval until sendNextQueuedLine() empties the queue and
            // clears its task. Task.sleep only throws on cancellation, which ends the loop.
            sendQueues[server.id]?.task = Task { [weak self, queueInterval] in
                while true {
                    try await Task.sleep(for: queueInterval)
                    try Task.checkCancellation()
                    guard let self else { return }
                    self.sendNextQueuedLine(on: server)
                    if self.sendQueues[server.id]?.task == nil { return }
                }
            }
        }
    }

    /// Forgets lines still waiting to go to a conversation that's being closed.
    func cancelQueuedLines(to conversationID: UUID, on server: IRCServer) {
        sendQueues[server.id]?.lines.removeAll { $0.target.id == conversationID }
        if sendQueues[server.id]?.lines.isEmpty ?? true { clearSendQueue(for: server.id) }
    }

    /// Has lines still waiting to go to one conversation go to `target`, which has taken it in.
    func redirectQueuedLines(from conversationID: UUID, to target: MessageTarget, on server: IRCServer) {
        for (index, line) in (sendQueues[server.id]?.lines ?? []).enumerated() where line.target.id == conversationID {
            sendQueues[server.id]?.lines[index].target = target
        }
    }

    private func sendNextQueuedLine(on server: IRCServer) {
        if let line = sendQueues[server.id]?.lines.first {
            sendQueues[server.id]?.lines.removeFirst()
            sendSingleLine(line.text, isAction: line.isAction, to: line.target, from: server)
        }
        if sendQueues[server.id]?.lines.isEmpty ?? true { clearSendQueue(for: server.id) }
    }

    /// Appends a status line to the server log and reports it — the shared
    /// tail of every "something happened on this connection" message.
    private func logToServer(_ text: String, on server: IRCServer) {
        let msg = ChatMessage(time: Date(), text: text)
        server.log.append(msg)
        onLogAppended(msg)
    }

    private func handleSendFailure(for server: IRCServer, target: MessageTarget? = nil, reason: String) {
        let msg = ChatMessage(time: Date(), text: "Failed to send message: \(reason)")

        // Log to the appropriate target so the user sees the error where they're looking
        switch target {
        case .channel(let channel):
            channel.log.append(msg)
        case .privateConversation(let pm):
            pm.log.append(msg)
        case .none:
            server.log.append(msg)
        }

        onLogAppended(msg)
    }
    
    // MARK: - Helper Methods

    /// Whether the server's connection has completed registration.
    func isRegistered(_ serverID: UUID) -> Bool {
        clients[serverID]?.isRegistered ?? false
    }

    // MARK: - Client Events

    /// Does the connection's part of one event from a server's IRCClient, and passes it on.
    /// Clients report on the main actor, in order, and go quiet once closed, so every event here
    /// is from the live connection.
    private func handle(_ event: IRCEvent, from client: IRCClient, serverID: UUID) {
        guard let server = server(withID: serverID) else { return }

        switch event {
        case .registered:
            cancelConnectionTimeout(for: server)
            server.connectionStatus = .connected
            startPingMonitoring(for: server)

        case .registrationFailed(let reason):
            // The server turned us down (bad password, banned, no usable nickname): retrying
            // can't change its answer, so wait for the user to connect again.
            server.shouldAutoReconnect = false
            connectionDidEnd(on: server, wasRegistered: false, reason: reason)

        case .disconnected(let reason):
            connectionDidEnd(on: server, wasRegistered: client.isRegistered, reason: reason)

        case .pong:
            unansweredPings[serverID] = 0
            // The first keep-alive round trip, a minute after registering, is what makes a
            // reconnect count as successful: the next drop is retried at once again. A server
            // that drops us right after the welcome is redialed after longer and longer pauses.
            if server.displayAttempt > 0 { resetReconnectionAttempts(for: server) }

        default:
            break
        }

        onEvent(event, server)
    }

    /// A connection ended by itself: lost, or, before registration completed, refused, cut off
    /// or turned down by the server.
    private func connectionDidEnd(on server: IRCServer, wasRegistered: Bool, reason: String) {
        tearDownConnection(for: server.id)
        if wasRegistered {
            server.connectionStatus = .connectionTimeout
            logToServer("Connection to \(server.name) lost (\(reason))", on: server)
        } else {
            logToServer("Failed to connect to \(server.name) (\(reason))", on: server)
        }
        scheduleReconnection(for: server)
    }
}

// MARK: - Supporting Types

/// A conversation messages can be sent to.
enum MessageTarget {
    case channel(IRCChannel)
    case privateConversation(IRCPrivateConversation)

    /// The channel or nick the messages are addressed to.
    var name: String {
        switch self {
        case .channel(let channel): channel.name
        case .privateConversation(let pm): pm.nickname
        }
    }

    /// The conversation's sidebar ID.
    var id: UUID {
        switch self {
        case .channel(let channel): channel.id
        case .privateConversation(let pm): pm.id
        }
    }
}
