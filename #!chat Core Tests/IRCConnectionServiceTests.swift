import Foundation
import Testing
@testable import __chat

/// Drives the service, with real clients, against scripted servers on the loopback interface.
@Suite(.timeLimit(.minutes(1)))
struct IRCConnectionServiceTests {
    private let service = IRCConnectionService(followsSystem: false)
    private let events = EventQueue()

    /// An IRCServer for each scripted one.
    private func servers(for fakes: FakeIRCServer...) -> [IRCServer] {
        service.onEvent = { [events] event, _ in
            if case .lineReceived = event { return }
            events.continuation.yield(event)
        }
        return fakes.map { IRCServer(name: "test", host: "127.0.0.1", port: Int($0.port), password: nil, nickname: "alice") }
    }

    /// Takes the service's next connection to `fake` through registration.
    private func register(on fake: FakeIRCServer) async throws {
        try await fake.accept()
        _ = try await fake.lines(3)
        fake.send(":srv 001 alice :Welcome")
        #expect(await events.next() == .registered(nickname: "alice"))
    }

    @Test func `Connecting registers, and what the server says is passed on as it came`() async throws {
        let fake = try await FakeIRCServer()
        let server = servers(for: fake)[0]
        service.connection(to: server).connect()
        #expect(server.connectionStatus == .connecting)
        try await register(on: fake)
        #expect(server.connectionStatus == .connected)
        #expect(server.shouldAutoReconnect)
        #expect(server.log.map(\.text) == ["Connecting to test (127.0.0.1:\(fake.port))"])

        fake.send(":bob!u@h JOIN #swift")
        #expect(await events.next() == .joined(channel: "#swift", nick: "bob", isSelf: false))
        fake.send(":bob!u@h PRIVMSG #swift :alice: hi")
        #expect(await events.next() == .channelMessage(channel: "#swift", .init(sender: "bob", text: "alice: hi")))
    }

    @Test func `A dropped connection is retried at once, and the next drop after a pause`() async throws {
        let fake = try await FakeIRCServer()
        let server = servers(for: fake)[0]
        let channel = server.getOrCreateChannel(named: "#swift")
        service.connection(to: server).connect()
        try await register(on: fake)
        channel.joined = true

        fake.hangUp()
        #expect(await events.next() == .disconnected(reason: "The server closed the connection"))
        #expect(!channel.joined)
        try await register(on: fake)
        #expect(server.connectionStatus == .connected)
        #expect(server.reconnectAttempt == 1)   // no pong yet: it may not last

        fake.hangUp()
        #expect(await events.next() == .disconnected(reason: "The server closed the connection"))
        #expect(server.connectionStatus == .reconnecting)
        #expect(server.reconnectAttempt == 2)
        #expect(server.log.map(\.text).suffix(2) == ["Connection to test lost (The server closed the connection)",
                                                     "Reconnecting to test in 10 seconds… (attempt 2)"])

        service.connection(to: server).disconnect()
        #expect(server.connectionStatus == .disconnected)
        #expect(server.reconnectAttempt == 0)
        #expect(!server.shouldAutoReconnect)
    }

    @Test func `A pong makes a reconnect count as successful`() async throws {
        let fake = try await FakeIRCServer()
        let server = servers(for: fake)[0]
        service.connection(to: server).connect()
        try await register(on: fake)
        fake.hangUp()
        _ = await events.next()
        try await register(on: fake)
        #expect(server.reconnectAttempt == 1)

        fake.send(":srv PONG srv :1")
        #expect(await events.next() == .pong)
        #expect(server.reconnectAttempt == 0)
    }

    @Test func `A server that turns us down isn't tried again`() async throws {
        let fake = try await FakeIRCServer()
        let server = servers(for: fake)[0]
        service.connection(to: server).connect()
        try await fake.accept()
        _ = try await fake.lines(3)
        fake.send(":srv 464 * :Password incorrect")
        #expect(await events.next() == .registrationFailed(reason: "Password incorrect"))
        #expect(server.connectionStatus == .disconnected)
        #expect(!server.shouldAutoReconnect)
        #expect(server.log.last?.text == "Failed to connect to test (Password incorrect)")
    }

    @Test func `A server that hangs up before we've registered is tried again`() async throws {
        let fake = try await FakeIRCServer()
        let server = servers(for: fake)[0]
        service.connection(to: server).connect()
        try await fake.accept()
        _ = try await fake.lines(3)
        fake.hangUp()
        #expect(await events.next() == .disconnected(reason: "The server closed the connection"))
        try await register(on: fake)
        #expect(server.connectionStatus == .connected)
        #expect(server.log.map(\.text).dropFirst() == ["Failed to connect to test (The server closed the connection)",
                                                       "Reconnecting to test (attempt 1)"])
    }

    @Test func `A long paste to one server doesn't hold up what's said on another`() async throws {
        let busy = try await FakeIRCServer(), quiet = try await FakeIRCServer()
        let servers = servers(for: busy, quiet)
        for (server, fake) in zip(servers, [busy, quiet]) {
            service.connection(to: server).connect()
            try await register(on: fake)
        }
        let pasted = servers[0].getOrCreateChannel(named: "#busy"), other = servers[1].getOrCreateChannel(named: "#quiet")
        service.connection(to: servers[0]).say((1...8).map { "line \($0)" }.joined(separator: "\n"), to: .channel(pasted))
        #expect(pasted.log.count == 5)   // the rest wait their turn
        service.connection(to: servers[1]).say("hello", to: .channel(other))
        #expect(other.log.map(\.text) == ["hello"])
        #expect(try await quiet.nextLine() == "PRIVMSG #quiet hello")

        // A line said meanwhile goes after them, and none go once the conversation is closed.
        service.connection(to: servers[0]).say("line 9", to: .channel(pasted))
        #expect(pasted.log.count == 5)
        service.connection(to: servers[0]).cancelLines(to: pasted.id)
        try await Task.sleep(for: .milliseconds(700))
        #expect(pasted.log.count == 5)
    }

    @Test func `The lines waiting go out in order, about two a second`() async throws {
        let fake = try await FakeIRCServer()
        let server = servers(for: fake)[0]
        service.connection(to: server).connect()
        try await register(on: fake)
        let channel = server.getOrCreateChannel(named: "#swift"), start = ContinuousClock.now
        service.connection(to: server).say((1...7).map { "line \($0)" }.joined(separator: "\n"), to: .channel(channel))
        for number in 1...7 { #expect(try await fake.nextLine() == "PRIVMSG #swift :line \(number)") }
        #expect(ContinuousClock.now - start >= .seconds(1))   // the last two had to wait
    }

    @Test func `Retries come at once, then after pauses that double, and never stop`() {
        #expect((1...8).map { ServerConnection.pause(beforeAttempt: $0) } ==
                [.zero, .seconds(10), .seconds(20), .seconds(40), .seconds(80), .seconds(160), .seconds(300), .seconds(300)])
        #expect(ServerConnection.pause(beforeAttempt: 100_000) == .seconds(300))
    }
}
