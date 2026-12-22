import Foundation
import Testing
@testable import __chat

struct IRCServerRecordTests {
    @Test func `What an earlier version didn't save yet gets its default`() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","host":"h","port":6697}"#
        let server = IRCServer(from: try JSONDecoder().decode(IRCServerRecord.self, from: Data(json.utf8)))
        #expect(server.settings == ServerSettings(name: "n", host: "h", useTLS: false))
    }

    @Test func `Settings are saved where they always were`() throws {
        let json = ##"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"n","host":"h","port":7000,"useTLS":true,"useSASL":true,"autoConnectOnLaunch":true,"nickname":"me","channels":["#swift"],"privateConversations":["bob"]}"##
        let record = try JSONDecoder().decode(IRCServerRecord.self, from: Data(json.utf8))
        #expect(record.settings == ServerSettings(name: "n", host: "h", port: 7000, useSASL: true, autoConnectOnLaunch: true, nickname: "me"))
        let saved = try JSONEncoder().encode(IRCServer(from: record).toRecord())
        // The channel comes back to be joined again, and so is saved again.
        #expect(try JSONSerialization.jsonObject(with: saved) as? NSDictionary == JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
    }

    @Test func `The password isn't saved with the rest`() throws {
        let server = IRCServer(settings: .init(name: "n", host: "h", password: "secret", nickname: "me"))
        let saved = String(decoding: try JSONEncoder().encode(server.toRecord()), as: UTF8.self)
        #expect(!saved.contains("secret"))
        #expect(saved.contains(#""nickname":"me""#))
    }

    @Test func `The channels we were in and the SASL setting come back`() throws {
        let server = IRCServer(settings: .init(name: "n", host: "h", useSASL: true))
        server.getOrCreateChannel(named: "#swift").isSaved = true
        server.getOrCreateChannel(named: "#kicked").wasKicked = true   // never saved, or no longer
        _ = server.getOrCreateChannel(named: "#not-let-in")

        let restored = IRCServer(from: try JSONDecoder().decode(IRCServerRecord.self, from: JSONEncoder().encode(server.toRecord())))
        #expect(restored.settings.useSASL)
        #expect(restored.channels.map(\.name) == ["#swift"])
        // They're listed to be joined, not joined yet.
        #expect(restored.channels.allSatisfy { $0.isSaved && !$0.joined })
    }

    @Test func `A server with no channels to rejoin saves no list`() throws {
        let server = IRCServer(settings: .init(name: "n", host: "h"))
        _ = server.getOrCreateChannel(named: "#not-let-in")
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(server.toRecord())) as? [String: Any])
        #expect(object["channels"] == nil)
        #expect(IRCServer(from: server.toRecord()).channels.isEmpty)
    }

    @Test func `The private conversations open come back, without what was said`() throws {
        let server = IRCServer(settings: .init(name: "n", host: "h"))
        server.getOrCreatePrivateConversation(with: "*status").log.append(ChatMessage(time: Date(), text: "Disconnected from IRC"))
        _ = server.getOrCreatePrivateConversation(with: "Melody")

        let restored = IRCServer(from: try JSONDecoder().decode(IRCServerRecord.self, from: JSONEncoder().encode(server.toRecord())))
        #expect(restored.privateConversations.map(\.name) == ["*status", "Melody"])
        #expect(restored.privateConversations.allSatisfy { $0.log.isEmpty })
    }

    @Test func `A private conversation saved twice comes back once`() {
        let record = IRCServerRecord(id: UUID(), settings: .init(name: "n", host: "h"), privateConversations: ["alice", "bob", "Alice"])
        #expect(IRCServer(from: record).privateConversations.map(\.name) == ["alice", "bob"])
    }

    @Test func `A server with no private conversations saves no list`() throws {
        let server = IRCServer(settings: .init(name: "n", host: "h"))
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(server.toRecord())) as? [String: Any])
        #expect(object["privateConversations"] == nil)
        #expect(IRCServer(from: server.toRecord()).privateConversations.isEmpty)
    }
}
