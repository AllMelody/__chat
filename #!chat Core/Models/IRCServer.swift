import Foundation
import Observation

@Observable
final class IRCServer: Identifiable, LogOwner {
    let id: UUID
    var settings: ServerSettings
    var name: String { settings.name }
    var channels: [IRCChannel] = []
    var privateConversations: [IRCPrivateConversation] = []
    /// The channels and private conversations, in the sidebar's order.
    var conversations: [IRCConversation] { channels + privateConversations }
    var log: [ChatMessage] = []
    // Last known nickname for this server (set on register or nick change)
    var currentNick: String?

    // Connection status tracking - single source of truth
    var connectionStatus: ConnectionStatus = .disconnected

    /// Convenience derived from connectionStatus.
    var isConnected: Bool {
        connectionStatus == .connected
    }
    /// Which attempt at bringing the connection back this is: 0 until it drops, and again once it
    /// proves stable (the first PONG), or when the user connects or disconnects.
    var reconnectAttempt: Int = 0
    /// Whether the app should bring this connection back by itself after a drop, a wake from
    /// sleep, or a network outage. Set when the user (or auto-connect on launch) connects;
    /// cleared by an explicit disconnect or a rejected registration.
    var shouldAutoReconnect: Bool = false
    /// Which lines a bouncer replays on connecting are in the logs from before. Not shown, so
    /// not observed.
    @ObservationIgnored var replayCutoff = ReplayCutoff()
    /// Whether the server's replies answer what the user sent from here.
    @ObservationIgnored var answerWindow = AnswerWindow()
    
    enum ConnectionStatus {
        case disconnected
        case connecting
        case connected
        case connectionTimeout
        case reconnecting
    }

    init(id: UUID = UUID(), settings: ServerSettings) {
        self.id = id
        self.settings = settings
    }

    // MARK: - Conversations
    // Names are matched the way the server matches them (IRCName.equal).

    /// Existing channel with this name
    func channel(named name: String) -> IRCChannel? {
        channels.first { IRCName.equal($0.name, name) }
    }

    /// Existing private conversation with this nick
    func privateConversation(with nickname: String) -> IRCPrivateConversation? {
        privateConversations.first { IRCName.equal($0.name, nickname) }
    }

    /// Existing conversation with this name, of either kind: no nick looks like a channel's
    func conversation(named name: String) -> IRCConversation? {
        conversations.first { IRCName.equal($0.name, name) }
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
        let pm = IRCPrivateConversation(name: nickname)
        privateConversations.append(pm)
        return pm
    }

    /// Gets existing conversation or creates a new one, a channel if that's what the name is
    func getOrCreateConversation(named name: String) -> IRCConversation {
        IRCName.isChannel(name) ? getOrCreateChannel(named: name) : getOrCreatePrivateConversation(with: name)
    }

    /// Takes a conversation off the server, and off the sidebar with that
    func remove(_ conversation: IRCConversation) {
        channels.removeAll { $0 === conversation }
        privateConversations.removeAll { $0 === conversation }
    }

    /// Follows the rename of whoever a private conversation is with; nil when there's none. If
    /// there's one with the new nick too, as when `alice_` gets `alice` back, that one goes into
    /// this one: both would be sending to the same person.
    func renamePrivateConversation(from oldNick: String, to newNick: String) -> (renamed: IRCPrivateConversation, absorbed: IRCPrivateConversation?)? {
        guard let renamed = privateConversation(with: oldNick) else { return nil }
        let absorbed = privateConversations.first { $0 !== renamed && IRCName.equal($0.name, newNick) }
        renamed.name = newNick
        if let absorbed {
            renamed.absorb(absorbed)
            remove(absorbed)
        }
        return (renamed, absorbed)
    }

    // MARK: - Persistence

    func toRecord() -> IRCServerRecord {
        let savedChannels = channels.filter(\.isSaved).map(\.name)
        let peers = privateConversations.map(\.name)
        return IRCServerRecord(id: id, settings: settings, channels: savedChannels.isEmpty ? nil : savedChannels,
                               privateConversations: peers.isEmpty ? nil : peers)
    }

    convenience init(from r: IRCServerRecord) {
        self.init(id: r.id, settings: r.settings)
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

/// A server as it's saved.
struct IRCServerRecord {
    var id: UUID
    var settings: ServerSettings
    /// The channels to join again on connecting, by name. Their keys aren't saved.
    var channels: [String]?
    /// The private conversations open, by whom they're with: kept, like the channels, so that
    /// a notification about one still has it to open after the app has quit.
    var privateConversations: [String]?
}

/// The settings are saved among the rest, rather than under a key of their own.
extension IRCServerRecord: Codable {
    private enum CodingKeys: CodingKey { case id, channels, privateConversations }

    init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        id = try saved.decode(UUID.self, forKey: .id)
        settings = try ServerSettings(from: decoder)
        channels = try saved.decodeIfPresent([String].self, forKey: .channels)
        privateConversations = try saved.decodeIfPresent([String].self, forKey: .privateConversations)
    }

    func encode(to encoder: any Encoder) throws {
        try settings.encode(to: encoder)
        var saved = encoder.container(keyedBy: CodingKeys.self)
        try saved.encode(id, forKey: .id)
        try saved.encodeIfPresent(channels, forKey: .channels)
        try saved.encodeIfPresent(privateConversations, forKey: .privateConversations)
    }
}
