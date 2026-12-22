import Testing
@testable import __chat

struct ServerDraftTests {
    /// A draft that could be saved as it is.
    private func complete() -> ServerDraft {
        var draft = ServerDraft(server: nil)
        draft.settings.name = "Libera"
        draft.settings.host = "irc.libera.chat"
        return draft
    }

    @Test func `A new server starts out encrypted, its port empty for the usual TLS one`() {
        let draft = ServerDraft(server: nil)
        #expect(draft.settings.useTLS)
        #expect(draft.port == "")
        #expect(draft.usualPort == 6697)
    }

    @Test func `An empty port is the usual one for the encryption setting`() {
        var draft = complete()
        draft.settings.useTLS = false
        #expect(draft.port == "")   // stays empty
        #expect(draft.completeSettings?.port == 6667)
        draft.port = " "
        #expect(draft.completeSettings?.port == 6667)
        #expect(draft.completeSettings != nil)
        draft.port = "7000"
        #expect(draft.completeSettings?.port == 7000)
    }

    @Test func `Editing starts from the server's settings, port and all`() {
        let server = IRCServer(settings: .init(name: "n", host: "h", port: 6667, password: "pw", useTLS: false, useSASL: true, nickname: "me"))
        let draft = ServerDraft(server: server)
        #expect(!draft.settings.useTLS)
        #expect(draft.port == "6667")   // not swapped for having TLS off
        #expect(draft.settings.password == "pw")
        #expect(draft.settings.useSASL)
        #expect(draft.settings.nickname == "me")
    }

    @Test func `Turning TLS off and on moves between the usual ports, but leaves others alone`() {
        var draft = ServerDraft(server: nil)
        draft.port = "6697"
        draft.settings.useTLS = false
        #expect(draft.port == "6667")
        draft.settings.useTLS = true
        #expect(draft.port == "6697")
        draft.port = "7000"
        draft.settings.useTLS = false
        #expect(draft.port == "7000")
    }

    @Test func `Needs a name, a host and a real port`() {
        #expect(complete().completeSettings != nil)
        var draft = complete()
        draft.settings.name = "  "
        #expect(draft.completeSettings == nil)
        draft = complete()
        draft.settings.host = ""
        #expect(draft.completeSettings == nil)
        for port in ["0", "65536", "port"] {
            draft = complete()
            draft.port = port
            #expect(draft.completeSettings == nil, "port \(port)")
        }
    }

    @Test func `A nickname is optional, but has to be one`() {
        var draft = complete()
        draft.settings.nickname = "all melody"   // no spaces in a nickname
        #expect(draft.completeSettings == nil)
        draft.settings.nickname = "AllMelody"
        #expect(draft.completeSettings != nil)
    }

    @Test func `SASL needs both a nickname and a password`() {
        var draft = complete()
        draft.settings.useSASL = true
        #expect(draft.completeSettings == nil)
        draft.settings.nickname = "me"
        #expect(draft.completeSettings == nil)
        draft.settings.password = "secret"
        #expect(draft.completeSettings != nil)
    }
}
