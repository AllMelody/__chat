import Foundation
import Testing
@testable import __chat

/// Drives the service, with real clients, against scripted servers on the loopback interface.
@Suite(.timeLimit(.minutes(1)))
struct IRCConnectionServiceTests {
    private let service = IRCConnectionService(followsSystem: false)
    private let events = EventQueue()

    /// An IRCServer for each scripted one, which the service knows about.
    private func servers(for fakes: FakeIRCServer...) -> [IRCServer] {
        let servers = fakes.map { IRCServer(name: "test", host: "127.0.0.1", port: Int($0.port), password: nil, nickname: "alice") }
        service.servers = { servers }
        service.onEvent = { [events] event, _ in
            if case .lineReceived = event { return }
            events.continuation.yield(event)
        }
        return servers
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
        service.connect(server)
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
        service.connect(server)
        try await register(on: fake)
        channel.joined = true

        fake.hangUp()
        #expect(await events.next() == .disconnected(reason: "The server closed the connection"))
        #expect(!channel.joined)
        try await register(on: fake)
        #expect(server.connectionStatus == .connected)
        #expect(server.displayAttempt == 1)   // no pong yet: it may not last

        fake.hangUp()
        #expect(await events.next() == .disconnected(reason: "The server closed the connection"))
        #expect(server.connectionStatus == .reconnecting)
        #expect(server.displayAttempt == 2)
        #expect(server.log.map(\.text).suffix(2) == ["Connection to test lost (The server closed the connection)",
                                                     "Reconnecting to test in 10 seconds… (attempt 2)"])

        service.disconnect(server)
        #expect(server.connectionStatus == .disconnected)
        #expect(server.displayAttempt == 0)
        #expect(!server.shouldAutoReconnect)
    }

    @Test func `A pong makes a reconnect count as successful`() async throws {
        let fake = try await FakeIRCServer()
        let server = servers(for: fake)[0]
        service.connect(server)
        try await register(on: fake)
        fake.hangUp()
        _ = await events.next()
        try await register(on: fake)
        #expect(server.displayAttempt == 1)

        fake.send(":srv PONG srv :1")
        #expect(await events.next() == .pong)
        #expect(server.displayAttempt == 0)
    }

    @Test func `A server that turns us down isn't tried again`() async throws {
        let fake = try await FakeIRCServer()
        let server = servers(for: fake)[0]
        service.connect(server)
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
        service.connect(server)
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
            service.connect(server)
            try await register(on: fake)
        }
        let pasted = servers[0].getOrCreateChannel(named: "#busy"), other = servers[1].getOrCreateChannel(named: "#quiet")
        service.sendMessage((1...8).map { "line \($0)" }.joined(separator: "\n"), to: .channel(pasted), from: servers[0])
        #expect(pasted.log.count == 5)   // the rest wait their turn
        service.sendMessage("hello", to: .channel(other), from: servers[1])
        #expect(other.log.map(\.text) == ["hello"])
        #expect(try await quiet.nextLine() == "PRIVMSG #quiet hello")

        service.cancelQueuedLines(to: pasted.id, on: servers[0])
    }
}
