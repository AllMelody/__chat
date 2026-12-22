import Foundation

/// Keeps one server connected, from when the user asks for it until they disconnect. All there
/// is to that is here: the client, the server's status, timeouts, keep-alive, retries, and the
/// lines waiting to go out. What the server says is passed on as it came.
final class ServerConnection {
    let server: IRCServer
    private unowned let service: IRCConnectionService

    /// There while the server is connecting or connected. Each attempt gets a new one.
    private var client: IRCClient?
    /// Gives up on an attempt that takes too long.
    private var timeout: Task<Void, any Error>?
    /// Waits to make the next attempt.
    private var retry: Task<Void, any Error>?
    /// Waits to ask the server whether it's still there.
    private var keepAlive: Task<Void, any Error>?
    /// Keep-alive PINGs sent since the server last answered one. Counting these, not the time
    /// since the last PONG, means a timer that fires late (a napping app, a busy Mac) only
    /// gives the server longer; it can't make a healthy connection look dead.
    private var unansweredPings = 0

    init(to server: IRCServer, service: IRCConnectionService) {
        self.server = server
        self.service = service
    }

    // MARK: - Connecting

    /// Connects at the user's request (or for auto-connect on launch, or once a connection that
    /// was closed can come back), which also makes the server eligible for automatic reconnects,
    /// with their pauses starting over.
    func connect() {
        server.shouldAutoReconnect = true
        server.reconnectAttempt = 0
        makeAttempt()
    }

    /// Disconnects at the user's request, for good.
    func disconnect() {
        log("Disconnecting from \(server.name)…")
        close(sayingGoodbye: true)
        server.reconnectAttempt = 0
        server.shouldAutoReconnect = false
        log("Disconnected from \(server.name)")
    }

    /// Drops the connection, or the wait for the next attempt, until `resume`.
    func suspend(reason: String) {
        guard client != nil || retry != nil else { return }
        log(reason)
        // No waiting for the server to answer: there may be no time for it, or no network.
        close()
    }

    /// Connects again, if the server should be connected and nothing is under way.
    func resume() {
        if server.shouldAutoReconnect, client == nil, retry == nil { connect() }
    }

    /// Says goodbye as the app quits. `completion` runs, on whatever thread, once that has been
    /// written out, or there turned out to be nobody to say it to.
    func quit(completion: @escaping @Sendable () -> Void) {
        guard let client else { return completion() }
        client.quit(completion: completion)
        self.client = nil
    }

    private static let defaultNick = "Guest\(Int.random(in: 1000...9999))"

    private func makeAttempt() {
        guard client == nil else { return }
        retry?.cancel()   // this is the attempt it was waiting to make
        retry = nil
        server.connectionStatus = .connecting
        log(server.reconnectAttempt > 0 ?
            "Reconnecting to \(server.name) (attempt \(server.reconnectAttempt))" :
            "Connecting to \(server.name) (\(server.host):\(server.port))")

        // The nickname the user set for the server, else the one we last had there.
        let nick = [server.nickname, server.currentNick].lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .first(where: IRCName.isValidNickname) ?? Self.defaultNick
        let client = IRCClient(host: server.host, port: server.port, useTLS: server.useTLS,
                               nickname: nick, password: server.password, usesSASL: server.useSASL)
        client.onEvent = { [weak self] in self?.handle($0) }
        self.client = client
        timeout = after(.seconds(30)) {
            $0.didEnd("Connection to \($0.server.name) timed out", status: .connectionTimeout)
        }
        client.connect()
    }

    /// Lets go of the connection, whatever state it's in, and of all that's under way for it.
    private func close(sayingGoodbye: Bool = false) {
        for task in [timeout, retry, keepAlive, sending] { task?.cancel() }
        (timeout, retry, keepAlive, sending) = (nil, nil, nil, nil)
        waitingLines = []
        if sayingGoodbye { client?.quit() } else { client?.close() }
        client = nil
        server.connectionStatus = .disconnected
        // Off the server, we're in no channel; rejoining brings fresh member lists.
        for channel in server.channels {
            channel.joined = false
            channel.removeAllUsers()
        }
    }

    /// The connection ended by itself: says `what` happened, and tries again, unless the server
    /// isn't to be brought back (IRCServer.shouldAutoReconnect).
    private func didEnd(_ what: String, status: IRCServer.ConnectionStatus = .disconnected) {
        close()
        server.connectionStatus = status
        log(what)
        // Without a network, retrying would only lengthen the pauses. Its return reconnects.
        guard server.shouldAutoReconnect, !service.isOffline else { return }

        server.connectionStatus = .reconnecting
        server.reconnectAttempt += 1
        let pause = Self.pause(beforeAttempt: server.reconnectAttempt)
        // An immediate retry is announced by makeAttempt() alone.
        if pause > .zero {
            let time = pause.formatted(.units(allowed: [.minutes, .seconds], width: .wide))
            log("Reconnecting to \(server.name) in \(time)… (attempt \(server.reconnectAttempt))")
        }
        retry = after(pause) { $0.makeAttempt() }
    }

    private static let firstPause: Duration = .seconds(10)
    private static let longestPause: Duration = .seconds(300)

    /// How long to wait before an attempt at reconnecting: the first is made at once, the second
    /// after `firstPause`, and each later one after twice the pause before it, up to
    /// `longestPause`. It never gives up: an outage can last longer than any number of
    /// attempts, and the user can always cancel.
    static func pause(beforeAttempt attempt: Int) -> Duration {
        guard attempt > 1 else { return .zero }
        var pause = firstPause
        for _ in 2..<attempt where pause < longestPause { pause *= 2 }
        return min(pause, longestPause)
    }

    /// Has `action` done after `delay`, unless the task is cancelled first.
    private func after(_ delay: Duration, _ action: @escaping (ServerConnection) -> Void) -> Task<Void, any Error> {
        Task { [weak self] in
            // Both only throw on cancellation, which simply ends the task. It can come after the
            // sleep is over but before we're back on the main actor.
            try await Task.sleep(for: delay)
            try Task.checkCancellation()
            if let self { action(self) }
        }
    }

    // MARK: - Connected

    /// Does the connection's part of what a client reports, and passes it on. Clients report in
    /// order, and go quiet once closed, so it's always the one we have.
    private func handle(_ event: IRCEvent) {
        switch event {
        case .registered:
            timeout?.cancel()
            server.connectionStatus = .connected
            unansweredPings = 0
            checkHealthLater()

        case .registrationFailed(let reason):
            // The server turned us down (bad password, banned, no usable nickname): retrying
            // can't change its answer, so wait for the user to connect again.
            server.shouldAutoReconnect = false
            didEnd("Failed to connect to \(server.name) (\(reason))")

        case .disconnected(let reason):
            if server.isConnected {
                didEnd("Connection to \(server.name) lost (\(reason))", status: .connectionTimeout)
            } else {
                didEnd("Failed to connect to \(server.name) (\(reason))")
            }

        case .pong:
            unansweredPings = 0
            // The first keep-alive round trip, a minute after registering, is what makes a
            // reconnect count as successful: the next drop is retried at once again. A server
            // that drops us right after the welcome is redialed after longer and longer pauses.
            server.reconnectAttempt = 0

        default:
            break
        }

        service.onEvent(event, server)
    }

    private func checkHealthLater() {
        keepAlive = after(.seconds(60)) { $0.checkHealth() }
    }

    private func checkHealth() {
        // Two PINGs in a row have gone unanswered: nobody's there.
        guard unansweredPings < 2 else {
            return didEnd("Connection to \(server.name) lost (ping timeout)", status: .connectionTimeout)
        }
        unansweredPings += 1
        send(.ping("\(Date.now.timeIntervalSince1970)"))
        checkHealthLater()
    }

    /// Adds a line on how the connection is doing to the server's log.
    private func log(_ text: String) {
        let message = ChatMessage(time: Date(), text: text)
        server.log.append(message)
        service.onLogAppended(message)
    }

    // MARK: - Sending

    /// Sends the server a command, if it's connected.
    func send(_ message: IRCMessage) {
        // A failed write ends the connection, which arrives as a .disconnected event.
        client?.send(message)
    }

    /// A line for people to read, waiting to go out.
    private struct Line {
        var text: String
        var isAction: Bool
        var target: MessageTarget
    }

    // Flood protection. A server cuts off who sends too much at once, so of a long paste a few
    // lines go out at once, and the others one by one.
    private static let burstLimit = 5
    private static let sendInterval: Duration = .milliseconds(500)
    private var waitingLines: [Line] = []
    /// Waits to send more of them.
    private var sending: Task<Void, any Error>?
    /// How far ahead of the clock the lines sent so far reach, at one `sendInterval` each.
    /// That's within `burstLimit` intervals, so the allowance for a burst comes back only as
    /// fast as lines may go out one by one.
    private var floodHorizon: ContinuousClock.Instant = .now

    /// Says `text` in a channel or private conversation, one line at a time; with `asAction`,
    /// each line goes out as a `/me` action. Lines too long for IRC are split, so everyone gets
    /// the same lines we show.
    func say(_ text: String, asAction isAction: Bool = false, to target: MessageTarget) {
        guard let client else { return }
        let maximumLength = IRCMessage.maximumTextLength(to: target.name, from: client.nickname, asAction: isAction)
        // isNewline covers \n, \r and the single-Character \r\n, so no stray \r ends up
        // inside an outgoing IRC line. Blank lines are left out.
        waitingLines += text.split(whereSeparator: \.isNewline)
            .filter { !$0.allSatisfy(\.isWhitespace) }
            .flatMap { IRCMessage.split(String($0), maximumLength: maximumLength) }
            .map { Line(text: $0, isAction: isAction, target: target) }
        if sending == nil { sendWaitingLines() }
    }

    /// Sends the lines the server will take now, and sees to the others later.
    private func sendWaitingLines() {
        sending = nil
        while let line = waitingLines.first {
            guard floodHorizon + Self.sendInterval <= .now + Self.sendInterval * Self.burstLimit else {
                sending = after(Self.sendInterval) { $0.sendWaitingLines() }
                return
            }
            waitingLines.removeFirst()
            send(line)
            floodHorizon = max(floodHorizon, .now) + Self.sendInterval
        }
    }

    private func send(_ line: Line) {
        // Show our own line right away: the server never sends it back to us, because we
        // don't request IRCv3 echo-message. (znc.in/self-message is something else: it makes
        // a bouncer relay what we send from our *other* clients, which arrives as isOwn.)
        let message = ChatMessage(time: Date(), text: line.text, senderNick: client?.nickname, isPrivmsg: true, isFromMe: true, isAction: line.isAction)
        switch line.target {
        case .channel(let channel): channel.log.append(message)
        case .privateConversation(let pm): pm.log.append(message)
        }
        service.onLogAppended(message)
        send(line.isAction ? .action(to: line.target.name, line.text) : .privateMessage(to: line.target.name, line.text))
    }

    /// Forgets the lines still waiting to go to a conversation that's being closed.
    func cancelLines(to conversationID: UUID) {
        waitingLines.removeAll { $0.target.id == conversationID }
    }

    /// Has the lines still waiting to go to one conversation go to `target`, which has taken it in.
    func redirectLines(from conversationID: UUID, to target: MessageTarget) {
        for index in waitingLines.indices where waitingLines[index].target.id == conversationID {
            waitingLines[index].target = target
        }
    }
}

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
