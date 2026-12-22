import Foundation
import Testing
@testable import __chat

struct IRCPrivateConversationTests {
    private let server = IRCServer(name: "n", host: "h", port: 6697, password: nil)

    private func line(_ text: String, at time: TimeInterval) -> ChatMessage {
        ChatMessage(time: Date(timeIntervalSince1970: time), text: text)
    }

    @Test func `A conversation follows a rename`() throws {
        let alice = server.getOrCreatePrivateConversation(with: "alice")
        let (renamed, absorbed) = try #require(server.renamePrivateConversation(from: "ALICE", to: "alice_away"))
        #expect(renamed === alice)
        #expect(absorbed == nil)
        #expect(server.privateConversations.map(\.nickname) == ["alice_away"])
        #expect(server.renamePrivateConversation(from: "nobody", to: "somebody") == nil)
    }

    @Test func `A change of case is no other conversation`() throws {
        let alice = server.getOrCreatePrivateConversation(with: "alice")
        let (renamed, absorbed) = try #require(server.renamePrivateConversation(from: "alice", to: "Alice"))
        #expect(renamed === alice)
        #expect(absorbed == nil)
        #expect(server.privateConversations.map(\.nickname) == ["Alice"])
    }

    @Test func `Renamed to someone we have a conversation with, the two become one`() throws {
        let old = server.getOrCreatePrivateConversation(with: "alice")
        _ = server.getOrCreatePrivateConversation(with: "bob")
        let current = server.getOrCreatePrivateConversation(with: "alice_")
        old.log = [line("a1", at: 1), line("a4", at: 4), line("a6", at: 6)]
        old.unreadCount = 2
        // Out of order by time, as lines are when a bouncer's clock is behind ours: they stay so.
        current.log = [line("b3", at: 3), line("b2", at: 2), line("b5", at: 5)]
        current.unreadCount = 1

        let (renamed, absorbed) = try #require(server.renamePrivateConversation(from: "alice_", to: "Alice"))
        #expect(renamed === current)
        #expect(absorbed === old)
        #expect(server.privateConversations.map(\.nickname) == ["bob", "Alice"])
        #expect(current.log.map(\.text) == ["a1", "b3", "b2", "a4", "b5", "a6"])
        #expect(current.unreadCount == 3)
    }
}
