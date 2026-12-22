#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Network

/// Every server's connection, and what happens to all of them at once: the computer goes to
/// sleep, the network goes away, the app leaves the screen or quits.
final class IRCConnectionService {
    /// Receives every event from every server, in order, once its connection has done its part.
    var onEvent: (IRCEvent, IRCServer) -> Void = { _, _ in }
    /// Called when a connection has added a line to a log: one we sent, or how it's doing.
    var onLogAppended: (ChatMessage) -> Void = { _ in }

    private var connections: [ServerConnection] = []

    /// The connection of `server`, which may never have been connected yet.
    func connection(to server: IRCServer) -> ServerConnection {
        if let connection = connections.first(where: { $0.server === server }) { return connection }
        let connection = ServerConnection(to: server, service: self)
        connections.append(connection)
        return connection
    }

    /// Disconnects a server that's being deleted.
    func removeConnection(to server: IRCServer) {
        connection(to: server).disconnect()
        connections.removeAll { $0.server === server }
    }

    private var pathMonitorTask: Task<Void, Never>?
    /// Set while the network is down. Nothing retries then; the network's return does.
    private(set) var isOffline = false

    #if os(macOS)
    // Typed-notification tokens deregister themselves when released.
    private var sleepObserver: NotificationCenter.ObservationToken?
    private var wakeObserver: NotificationCenter.ObservationToken?
    #else
    private var lifecycleObservers: [any NSObjectProtocol] = []
    /// The extra time iOS gives the app after it leaves the screen, while that lasts.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Set when the connections closed for the app being in the background; they come back
    /// with it.
    private var closedInBackground = false
    #endif

    /// Tests pass false: how this computer's network is doing, or whether it sleeps, is nothing
    /// to a server on the loopback interface.
    init(followsSystem: Bool = true) {
        guard followsSystem else { return }
        setupNetworkMonitoring()
        #if os(macOS)
        setupSleepWakeMonitoring()
        #else
        setupBackgroundMonitoring()
        #endif
    }

    deinit {
        pathMonitorTask?.cancel()
    }

    #if os(macOS)
    // MARK: - Sleep/Wake Monitoring

    private func setupSleepWakeMonitoring() {
        let center = NSWorkspace.shared.notificationCenter

        sleepObserver = center.addObserver(of: NSWorkspace.shared, for: NSWorkspace.WillSleepMessage.self) { [weak self] _ in
            self?.suspendConnections(reason: "Going to sleep")
        }

        wakeObserver = center.addObserver(of: NSWorkspace.shared, for: NSWorkspace.DidWakeMessage.self) { [weak self] _ in
            self?.resumeConnections()
        }
    }
    #else
    // MARK: - Background Monitoring

    /// iOS suspends an app soon after it leaves the screen, and its connections die with it,
    /// so the app stays connected only while it's in front: a quick trip to another app keeps
    /// the connections, and a longer one closes them until the app comes back.
    private func setupBackgroundMonitoring() {
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleEnteredBackground() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleWillEnterForeground() }
            },
        ]
    }

    /// Asks for time to stay connected in the background, and closes the connections when it
    /// runs out, or at once without any.
    private func handleEnteredBackground() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Stay connected") { [weak self] in
            self?.closeForBackground()
        }
        if backgroundTask == .invalid { closeForBackground() }
    }

    private func closeForBackground() {
        suspendConnections(reason: "In the background")
        closedInBackground = true
        endBackgroundTask()
    }

    private func handleWillEnterForeground() {
        endBackgroundTask()
        if closedInBackground {
            closedInBackground = false
            resumeConnections()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif

    // MARK: - All Connections

    /// Drops every connection, and any retry waiting to happen, until the Mac wakes (the app
    /// returns, on iOS) or the network returns, and `resumeConnections` brings them back.
    private func suspendConnections(reason: String) {
        for connection in connections { connection.suspend(reason: reason) }
    }

    private func resumeConnections() {
        for connection in connections { connection.resume() }
    }

    /// Says goodbye to every server as the app quits, and waits, though not for long, until
    /// the QUITs have been written out: the process is gone as soon as this returns.
    func quitAllBeforeTermination() {
        let written = DispatchGroup()
        for connection in connections {
            written.enter()
            connection.quit { written.leave() }
        }
        _ = written.wait(timeout: .now() + .seconds(1))
    }

    // MARK: - Network Monitoring

    private func setupNetworkMonitoring() {
        // Iterating the monitor starts it; cancelling the task stops it.
        pathMonitorTask = Task { [weak self] in
            for await path in NWPathMonitor() {
                guard let self else { return }
                if path.status == .satisfied {
                    if self.isOffline {
                        self.isOffline = false
                        self.resumeConnections()
                    }
                } else {
                    self.isOffline = true
                    self.suspendConnections(reason: "Network unavailable")
                }
            }
        }
    }
}
