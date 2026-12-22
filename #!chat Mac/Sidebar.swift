import AppKit
import SwiftUI

let sidebarRowHeight: CGFloat = 24
private let iconWidth: CGFloat = 18

/// What the rows have in common: their size, and how they look when selected.
struct SidebarRowBase<Content: View>: View {
    @Environment(\.controlActiveState) private var activeState
    let isSelected: Bool
    var indent: CGFloat = 0
    @ViewBuilder var content: Content
    var body: some View {
        let isKey = (activeState == .key)
        let bgColor: Color = if !isSelected { .clear }
            else if isKey { Color(nsColor: .selectedContentBackgroundColor) }
            else { Color(nsColor: .unemphasizedSelectedContentBackgroundColor) }
        let fgColor: Color = isSelected && isKey ? .white : .primary
        ZStack {
            bgColor
            HStack(spacing: 6) {
                Color.clear.frame(width: indent)
                HStack(spacing: 6) { content.frame(height: sidebarRowHeight) }
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(fgColor)
        }
        .contentShape(Rectangle())
    }
}

struct ServerRow: View {
    @Environment(ChatStore.self) private var store
    let server: IRCServer

    private var isConnecting: Bool {
        server.connectionStatus == .connecting || server.connectionStatus == .reconnecting
    }

    var body: some View {
        let item = SidebarItem(server: server)
        SidebarRowBase(isSelected: store.selectedItemID == item.id) {
            Image(systemName: item.systemImageName)
                .frame(width: iconWidth, alignment: .center)
                .foregroundStyle(server.connectionStatus.color)
            Text(item.name).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
            
            // Status indicator for connecting/reconnecting states
            if isConnecting {
                Image(systemName: "ellipsis")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .symbolEffect(.variableColor.iterative, isActive: true)
            }
        }
        .contextMenu {
            if server.isConnected {
                Button("Disconnect", action: disconnect)
                Button("Join Channel…") {
                    store.pendingJoinServerID = server.id
                    store.isPresentingJoinChannel = true
                }
                Button("Change Nickname…") { store.requestNicknameChange(on: server) }
            } else if isConnecting {
                Button("Cancel Connection", action: disconnect)
            } else {
                Button("Connect") {
                    store.connect(server)
                    store.select(item)
                }
            }
            Divider()
            Button("Edit Server…") {
                store.pendingEditServerID = server.id
                store.isPresentingEditServer = true
            }
            Divider()
            Button("Delete Server…", role: .destructive) { store.requestDeletion(of: server) }
        }
        .onTapGesture { store.select(item) }
    }

    private func disconnect() {
        store.disconnect(server)
        store.select(SidebarItem(server: server))
    }
}

/// Sidebar row for a channel or private conversation: icon with unread badge, name, and a
/// single context-menu action (Part / Close).
struct ConversationRow: View {
    @Environment(ChatStore.self) private var store
    let conversation: IRCConversation
    let server: IRCServer

    var body: some View {
        let item = SidebarItem(server: server, conversation: conversation)
        let opacity = conversation.isOpen ? 1 : 0.5   // a channel we're not in right now
        SidebarRowBase(isSelected: store.selectedItemID == item.id, indent: 14) {
            Image(systemName: item.systemImageName)
                .opacity(opacity)
                .frame(width: iconWidth, alignment: .center)
                .overlay(alignment: .topTrailing) {
                    if conversation.unreadCount > 0 {
                        Circle()
                            // Red when some of it was meant for us (a mention, a private message).
                            .fill(conversation.attentionCount > 0 ? Color.red : Color.accentColor)
                            .frame(width: 6, height: 6)
                            .offset(x: 2, y: -2)
                    }
                }
            Text(item.name).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                .opacity(opacity)
        }
        .contextMenu {
            Button(item.channel != nil ? "Part Channel" : "Close Conversation") { store.closeConversation(item) }
        }
        .onTapGesture { store.select(item) }
    }
}
