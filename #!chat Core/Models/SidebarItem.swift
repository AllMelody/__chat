import Foundation
import SwiftUI

/// A sidebar row: a server, or one of its channels or private conversations.
struct SidebarItem: Identifiable {
    /// The server this row is, or belongs to.
    let server: IRCServer
    /// The channel or private conversation this row is; nil for the server itself.
    var conversation: IRCConversation?

    var id: UUID { conversation?.id ?? server.id }
    var name: String { conversation?.name ?? server.name }
    /// What the log shown while the row is selected belongs to.
    var logOwner: any LogOwner { conversation ?? server }

    var systemImageName: String {
        if isConversation { return channel != nil ? "rectangle.3.group.bubble" : "person.2" }
        return switch server.connectionStatus {
        case .connected: "network"
        case .connecting: "network.badge.shield.half.filled"
        case .reconnecting: "arrow.clockwise.circle"
        case .connectionTimeout, .disconnected: "network.slash"
        }
    }
    /// Whether the row is a channel or private conversation, rather than a server.
    var isConversation: Bool { conversation != nil }
    /// The row's channel, when it is one.
    var channel: IRCChannel? { conversation as? IRCChannel }
}

extension SidebarItem {
    /// Whether `text`, typed here, can go out now. A command always can: some work without a
    /// connection, and the rest say why not. What people are to read waits until someone can
    /// read it (`isReadyToChat`), which ChatStore.send would otherwise refuse, in the log.
    func canSend(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        switch MessageRouter.parse(text) {
        case .text, .me, .nowPlaying: return isReadyToChat
        default: return true
        }
    }

    /// The server is connected and, for a channel, we're in it. A server's own log takes only
    /// commands.
    var isReadyToChat: Bool {
        guard server.isConnected, let conversation else { return false }
        return conversation.isOpen
    }
}

extension IRCServer.ConnectionStatus {
    /// The color of a server's icon in the sidebar while it's in this state.
    var color: Color {
        switch self {
        case .connected: .green
        case .connecting, .reconnecting: .orange
        case .connectionTimeout: .red
        case .disconnected: .secondary
        }
    }
}
