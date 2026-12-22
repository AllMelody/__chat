import Foundation
import Observation

@Observable
final class IRCServer: Identifiable {
    let id: UUID
    var name: String
    var host: String
    var port: Int
    var password: String?
    var useTLS: Bool = false
    /// Log in to our account with SASL, using the nickname and `password`, instead of sending
    /// `password` as the server's.
    var useSASL: Bool = false
    var channels: [IRCChannel] = []
    var privateConversations: [IRCPrivateConversation] = []
    var log: [ChatMessage] = []
    var autoConnectOnLaunch: Bool = false
    // Last known nickname for this server (set on register or nick change)
    var currentNick: String?

    // Per-server preferred nickname (nil/empty = use the app-wide default). Set by the user.
    var nickname: String?

    // Connection status tracking - single source of truth
    var connectionStatus: ConnectionStatus = .disconnected

    /// Convenience derived from connectionStatus.
    var isConnected: Bool {
        connectionStatus == .connected
    }
    /// Read-only mirror of the current reconnection attempt, for log/display only.
    /// The source of truth for attempt counting and policy is ReconnectionPolicy;
    /// IRCConnectionService sets this whenever it schedules a reconnect, and resets it to 0
    /// once a connection proves stable (its first PONG), when the user connects, or on an
    /// explicit disconnect.
    var displayAttempt: Int = 0
    /// Whether the app should bring this connection back by itself after a drop, a wake from
    /// sleep, or a network outage. Set when the user (or auto-connect on launch) connects;
    /// cleared by an explicit disconnect or a rejected registration.
    var shouldAutoReconnect: Bool = false
    /// Which lines a bouncer replays on connecting are in the logs from before. Not shown, so
    /// not observed.
    @ObservationIgnored var replayCutoff = ReplayCutoff()
    
    enum ConnectionStatus {
        case disconnected
        case connecting
        case connected
        case connectionTimeout
        case reconnecting
    }

    init(id: UUID = UUID(), name: String, host: String, port: Int, password: String?, useTLS: Bool = false, useSASL: Bool = false, autoConnectOnLaunch: Bool = false, nickname: String? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.password = password
        self.useTLS = useTLS
        self.useSASL = useSASL
        self.autoConnectOnLaunch = autoConnectOnLaunch
        self.nickname = nickname
    }

    // MARK: - Channel/PM Helpers
    // Names are matched the way the server matches them (IRCName.equal).

    /// Existing channel with this name
    func channel(named name: String) -> IRCChannel? {
        channels.first { IRCName.equal($0.name, name) }
    }

    /// Existing private conversation with this nick
    func privateConversation(with nickname: String) -> IRCPrivateConversation? {
        privateConversations.first { IRCName.equal($0.nickname, nickname) }
    }

    /// Gets existing channel or creates a new one
    func getOrCreateChannel(named name: String) -> IRCChannel {
        if let existing = channel(named: name) { return existing }
        let channel = IRCChannel(name: name)
        channels.append(channel)
        return channel
    }

    /// Gets existing private conversation or creates a new one
    func getOrCreatePrivateConversation(with nickname: String) -> IRCPrivateConversation {
        if let existing = privateConversation(with: nickname) { return existing }
        let pm = IRCPrivateConversation(nickname: nickname)
        privateConversations.append(pm)
        return pm
    }

    /// Follows the rename of whoever a private conversation is with; nil when there's none. If
    /// there's one with the new nick too, as when `alice_` gets `alice` back, that one goes into
    /// this one: both would be sending to the same person.
    func renamePrivateConversation(from oldNick: String, to newNick: String) -> (renamed: IRCPrivateConversation, absorbed: IRCPrivateConversation?)? {
        guard let renamed = privateConversation(with: oldNick) else { return nil }
        let absorbed = privateConversations.first { $0 !== renamed && IRCName.equal($0.nickname, newNick) }
        renamed.nickname = newNick
        if let absorbed {
            renamed.absorb(absorbed)
            privateConversations.removeAll { $0 === absorbed }
        }
        return (renamed, absorbed)
    }

    // MARK: - Persistence

    func toRecord() -> IRCServerRecord {
        let savedChannels = channels.filter(\.isSaved).map(\.name)
        let peers = privateConversations.map(\.nickname)
        return IRCServerRecord(id: id, name: name, host: host, port: port, useTLS: useTLS, autoConnectOnLaunch: autoConnectOnLaunch, nickname: nickname,
                               useSASL: useSASL, channels: savedChannels.isEmpty ? nil : savedChannels,
                               privateConversations: peers.isEmpty ? nil : peers)
    }

    convenience init(from r: IRCServerRecord) {
        // Password is NOT taken from the record (it is only the legacy migration value).
        // ChatStore.loadServers populates `password` from the Keychain after constructing.
        self.init(id: r.id, name: r.name, host: r.host, port: r.port, password: nil, useTLS: r.useTLS ?? false, useSASL: r.useSASL ?? false, autoConnectOnLaunch: r.autoConnectOnLaunch ?? false, nickname: r.nickname)
        // The saved channels show up at once, not yet joined; registering joins them.
        channels = (r.channels ?? []).map { name in
            let channel = IRCChannel(name: name)
            channel.isSaved = true
            return channel
        }
        // So are the private conversations, with what was said in them gone.
        // One each: earlier versions could save two with the same person.
        for nickname in r.privateConversations ?? [] { _ = getOrCreatePrivateConversation(with: nickname) }
    }
}

struct IRCServerRecord: Codable {
    let id: UUID
    let name: String
    let host: String
    let port: Int
    /// Legacy plaintext password. Only ever DECODED from old persisted JSON for a
    /// one-time migration into the Keychain; never encoded going forward.
    let password: String?
    let useTLS: Bool?
    let autoConnectOnLaunch: Bool?
    let nickname: String?
    let useSASL: Bool?
    /// The channels to join again on connecting, by name. Their keys aren't saved.
    let channels: [String]?
    /// The private conversations open, by whom they're with: kept, like the channels, so that
    /// a notification about one still has it to open after the app has quit.
    let privateConversations: [String]?

    init(id: UUID, name: String, host: String, port: Int, password: String? = nil, useTLS: Bool?, autoConnectOnLaunch: Bool?, nickname: String? = nil,
         useSASL: Bool? = nil, channels: [String]? = nil, privateConversations: [String]? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.password = password
        self.useTLS = useTLS
        self.autoConnectOnLaunch = autoConnectOnLaunch
        self.nickname = nickname
        self.useSASL = useSASL
        self.channels = channels
        self.privateConversations = privateConversations
    }

    // Custom encode: deliberately OMIT password so it never returns to plaintext storage.
    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encodeIfPresent(useTLS, forKey: .useTLS)
        try c.encodeIfPresent(autoConnectOnLaunch, forKey: .autoConnectOnLaunch)
        try c.encodeIfPresent(nickname, forKey: .nickname)
        try c.encodeIfPresent(useSASL, forKey: .useSASL)
        try c.encodeIfPresent(channels, forKey: .channels)
        try c.encodeIfPresent(privateConversations, forKey: .privateConversations)
        // password intentionally not encoded
    }

    // Decoding is synthesized: optionals use decodeIfPresent, so `password` is still read
    // from legacy JSON and is nil for new JSON.
}