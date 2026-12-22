import Foundation

/// What the Add and Edit Server forms edit, and the checks they make before saving it.
struct ServerDraft {
    /// Turning encryption on or off moves the port between the usual TLS and plain ones.
    var settings: ServerSettings {
        didSet {
            guard settings.useTLS != oldValue.useTLS else { return }
            if settings.useTLS && port == "6667" { port = "6697" }
            if !settings.useTLS && port == "6697" { port = "6667" }
        }
    }
    /// The port as typed. Empty means the usual one, which the field shows as its prompt.
    var port: String

    /// `server`'s settings, or a new server's: encrypted, with the port left empty for the
    /// usual one, so a different one can be typed straight in.
    init(server: IRCServer?) {
        settings = server?.settings ?? ServerSettings()
        port = server.map { String($0.settings.port) } ?? ""
    }

    /// The port an empty field stands for.
    var usualPort: Int { settings.useTLS ? 6697 : 6667 }

    /// The settings to save, or nil while something's missing or wrong.
    var completeSettings: ServerSettings? {
        var complete = settings
        complete.name = settings.name.trimmingCharacters(in: .whitespaces)
        complete.host = settings.host.trimmingCharacters(in: .whitespaces)
        complete.nickname = settings.nickname.trimmingCharacters(in: .whitespaces)
        let typedPort = port.trimmingCharacters(in: .whitespaces)
        guard let port = typedPort.isEmpty ? usualPort : Int(typedPort), (1...65535).contains(port) else { return nil }
        complete.port = port

        guard !complete.name.isEmpty, !complete.host.isEmpty else { return nil }
        guard complete.nickname.isEmpty || IRCName.isValidNickname(complete.nickname) else { return nil }
        // SASL logs the nickname in to its account with the password, so it needs both.
        if complete.useSASL, complete.nickname.isEmpty || complete.password.isEmpty { return nil }
        return complete
    }

    /// Saves the changes to `server`, or, without one, adds a new server.
    func save(editing server: IRCServer?, in store: ChatStore) {
        guard let completeSettings else { return }
        if let server {
            store.updateServer(server, to: completeSettings)
        } else {
            store.addServer(completeSettings)
        }
    }
}
