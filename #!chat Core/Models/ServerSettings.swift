import Foundation

/// What the user sets for a server, in the Add and Edit Server forms.
struct ServerSettings: Equatable {
    var name = ""
    var host = ""
    var port = 6697
    /// Kept in the Keychain, apart from the rest. Empty for none.
    var password = ""
    var useTLS = true
    /// Log in to our account with SASL, using the nickname and `password`, instead of sending
    /// `password` as the server's.
    var useSASL = false
    var autoConnectOnLaunch = false
    /// The nickname to use there. Empty for the app's own choice.
    var nickname = ""
}

extension ServerSettings: Codable {
    /// Everything but the password.
    private enum CodingKeys: CodingKey {
        case name, host, port, useTLS, useSASL, autoConnectOnLaunch, nickname
    }

    init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        name = try saved.decode(String.self, forKey: .name)
        host = try saved.decode(String.self, forKey: .host)
        port = try saved.decode(Int.self, forKey: .port)
        // Earlier versions didn't save all of these.
        useTLS = try saved.decodeIfPresent(Bool.self, forKey: .useTLS) ?? false
        useSASL = try saved.decodeIfPresent(Bool.self, forKey: .useSASL) ?? false
        autoConnectOnLaunch = try saved.decodeIfPresent(Bool.self, forKey: .autoConnectOnLaunch) ?? false
        nickname = try saved.decodeIfPresent(String.self, forKey: .nickname) ?? ""
    }
}
