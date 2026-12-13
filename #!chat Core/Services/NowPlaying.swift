#if os(macOS)
import AppKit
import CoreServices
#else
import MediaPlayer
#endif
import Foundation

/// What Apple's Music app is playing, for `/np` (or `/music`). Other players aren't seen.
enum NowPlaying {
    struct Track: Equatable {
        let title: String
        let artist: String?
        let album: String?
    }

    enum Answer: Equatable {
        case playing(Track)
        /// Music isn't running, or isn't playing: paused counts as not playing.
        case nothing
        /// The user said no to the system's permission prompt, now or before.
        case notAllowed
        /// Music answered with an error, given as it came.
        case failed(String)
    }

    /// The action `/np` sends: "* nick is listening to Title by Artist from Album", leaving out
    /// what the track doesn't have.
    static func action(for track: Track) -> String {
        var text = "is listening to \(track.title)"
        if let artist = track.artist, !artist.isEmpty { text += " by \(artist)" }
        if let album = track.album, !album.isEmpty { text += " from \(album)" }
        return text
    }

    /// Where to give the app permission again, after a no.
    static var notAllowedFeedback: String {
        #if os(macOS)
        "#!chat isn't allowed to control Music. Turn it on in System Settings > Privacy & Security > Automation."
        #else
        "#!chat isn't allowed to see what Music is playing. Turn on Media & Apple Music for it in Settings > Apps > #!chat."
        #endif
    }

    #if os(macOS)

    private nonisolated static let musicID = "com.apple.Music"

    /// Asks Music over Apple Events. The sandbox lets them through only for Music's read-only
    /// playback group (`com.apple.security.scripting-targets` in the entitlements), and macOS
    /// asks the user, the first time, whether #!chat may control Music.
    static func current() async -> Answer {
        // Not running means nothing playing; asking would launch it.
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: musicID).isEmpty else { return .nothing }
        switch await permission() {
        case noErr: break
        case OSStatus(procNotFound): return .nothing   // it quit just now
        case OSStatus(errAEEventNotPermitted): return .notAllowed
        case let status: return .failed("error \(status)")
        }
        return askMusic()
    }

    /// Whether #!chat may control Music, after asking the user if they haven't said. Off the
    /// main thread, because the call waits for their answer.
    @concurrent private static func permission() async -> OSStatus {
        let music = NSAppleEventDescriptor(bundleIdentifier: musicID)
        return AEDeterminePermissionToAutomateTarget(music.aeDesc, AEEventClass(kCoreEventClass), AEEventID(kAEGetData), true)
    }

    private static func askMusic() -> Answer {
        let source = """
            with timeout of 5 seconds
                tell application id "\(musicID)"
                    if player state is not playing then return {}
                    tell current track to return {name, artist, album}
                end tell
            end timeout
            """
        var error: NSDictionary?
        let result = NSAppleScript(source: source)!.executeAndReturnError(&error)
        if let error {
            if error[NSAppleScript.errorNumber] as? Int == Int(errAEEventNotPermitted) { return .notAllowed }
            return .failed(error[NSAppleScript.errorMessage] as? String ?? "\(error)")
        }
        guard result.numberOfItems == 3, let title = result.atIndex(1)?.stringValue, !title.isEmpty else { return .nothing }
        return .playing(Track(title: title, artist: result.atIndex(2)?.stringValue, album: result.atIndex(3)?.stringValue))
    }

    #else

    /// Reads the system music player. Seeing it takes the Media & Apple Music permission,
    /// which iOS asks for the first time.
    static func current() async -> Answer {
        switch MPMediaLibrary.authorizationStatus() {
        case .authorized: break
        case .notDetermined:
            guard await MPMediaLibrary.requestAuthorization() == .authorized else { return .notAllowed }
        case .denied, .restricted: return .notAllowed
        @unknown default: return .notAllowed
        }
        let player = MPMusicPlayerController.systemMusicPlayer
        guard player.playbackState == .playing, let item = player.nowPlayingItem,
              let title = item.title, !title.isEmpty else { return .nothing }
        return .playing(Track(title: title, artist: item.artist, album: item.albumTitle))
    }

    #endif
}
