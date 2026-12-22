import Foundation
import Observation

/// Something with a log: a server, or one of its conversations.
protocol LogOwner: AnyObject {
    var log: [ChatMessage] { get set }
}

/// Where people talk, on a server: a channel, or a private conversation.
@Observable
class IRCConversation: Identifiable, LogOwner {
    let id = UUID()
    /// The channel's name, or the nick of whoever a private conversation is with: where what's
    /// said here is sent.
    var name: String
    var log: [ChatMessage] = []
    var unreadCount: Int = 0
    /// How many of the unread messages mention us.
    var mentionCount: Int = 0

    init(name: String) { self.name = name }

    /// How many of the unread messages were meant for us.
    var attentionCount: Int { mentionCount }
    /// Whether what's said here now reaches anyone, once the server is connected.
    var isOpen: Bool { true }

    /// Counts a line that has just arrived as unread, unless the user saw it arrive. A line of
    /// our own, said from another client or played back by a bouncer, means we were reading
    /// the conversation when we said it: everything before it is read.
    func countUnread(_ message: ChatMessage, isOnScreen: Bool) {
        if message.isFromMe {
            markRead()
        } else if !isOnScreen {
            unreadCount += 1
            if message.isHighlight { mentionCount += 1 }
        }
    }

    func markRead() {
        unreadCount = 0
        mentionCount = 0
    }
}

@Observable
final class IRCChannel: IRCConversation {
    var topic: String?
    /// Who's in the channel, in the order the member list shows them. The helpers below keep
    /// it sorted as it changes, so showing it never has to sort.
    private(set) var users: [String] = []
    /// Whether we're in the channel. We may not be: disconnected, kicked, or not let in.
    var joined: Bool = false
    /// We were kicked out and haven't rejoined since. Reconnecting doesn't rejoin it either:
    /// going back is the user's call.
    var wasKicked: Bool = false
    /// The key (channel password) we joined with, to rejoin with after a reconnect.
    var key: String?
    /// Saved with its server, to join again the next time the app launches: a channel we've
    /// been in and haven't parted or been kicked from.
    var isSaved: Bool = false
    /// We've been in the channel since the app started, so its log has a join from then. Not
    /// shown, so not observed.
    @ObservationIgnored var hasBeenJoined = false
    /// Being joined again by a reconnect, rather than by the user: the join it brings needn't
    /// be logged again (ChatStore.userJoined).
    @ObservationIgnored var isRejoining = false

    override var isOpen: Bool { joined }

    // MARK: - User Management Helpers
    // Nicks are compared the way the server compares them (IRCName.equal).

    /// Check if a user is present in the channel
    func hasUser(_ nick: String) -> Bool {
        users.contains { IRCName.equal($0, nick) }
    }

    /// Replaces the member list, as a complete NAMES reply does
    func setUsers(_ nicks: [String]) {
        users = nicks.sorted(by: Self.sortsBefore)
    }

    /// Empties the member list: we're no longer in the channel to know
    func removeAllUsers() {
        users.removeAll()
    }

    /// Add a user to the channel if not already present
    func addUserIfNotPresent(_ nick: String) {
        if !hasUser(nick) { insert(nick) }
    }

    /// Remove a user from the channel
    func removeUser(_ nick: String) {
        users.removeAll { IRCName.equal($0, nick) }
    }

    /// Update a user's nickname, keeping the new nick's case as given
    func updateUserNick(from oldNick: String, to newNick: String) {
        guard let index = users.firstIndex(where: { IRCName.equal($0, oldNick) }) else { return }
        users.remove(at: index)
        insert(newNick)
    }

    /// Puts `nick` where it sorts: before the first member that comes after it.
    private func insert(_ nick: String) {
        var low = 0, high = users.count
        while low < high {
            let middle = (low + high) / 2
            if Self.sortsBefore(nick, users[middle]) { high = middle } else { low = middle + 1 }
        }
        users.insert(nick, at: low)
    }

    /// The member list's order, the Finder's: case doesn't matter, and numbers count up.
    private nonisolated static func sortsBefore(_ a: String, _ b: String) -> Bool {
        a.localizedStandardCompare(b) == .orderedAscending
    }
}

/// A conversation with one other person, by private messages.
@Observable
final class IRCPrivateConversation: IRCConversation {
    override var attentionCount: Int { unreadCount }   // all of it was said to us

    /// Takes in what another conversation has, its lines among ours by time. Each log's own lines
    /// keep their order, which isn't strictly by time: some are stamped by a bouncer's clock.
    func absorb(_ other: IRCPrivateConversation) {
        var theirs = other.log[...]
        var merged: [ChatMessage] = []
        for line in log {
            let earlier = theirs.prefix { $0.time <= line.time }
            merged += earlier
            theirs = theirs.dropFirst(earlier.count)
            merged.append(line)
        }
        log = merged + theirs
        unreadCount += other.unreadCount
    }
}
