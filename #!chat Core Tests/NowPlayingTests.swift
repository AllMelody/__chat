import Testing
@testable import __chat

struct NowPlayingTests {
    @Test func `The action names the track, its artist and its album`() {
        #expect(NowPlaying.action(for: .init(title: "Teardrop", artist: "Massive Attack", album: "Mezzanine"))
            == "is listening to Teardrop by Massive Attack from Mezzanine")
    }

    @Test(arguments: [
        (NowPlaying.Track(title: "Teardrop", artist: "Massive Attack", album: nil), "is listening to Teardrop by Massive Attack"),
        (NowPlaying.Track(title: "Teardrop", artist: "Massive Attack", album: ""), "is listening to Teardrop by Massive Attack"),
        (NowPlaying.Track(title: "Teardrop", artist: nil, album: "Mezzanine"), "is listening to Teardrop from Mezzanine"),
        (NowPlaying.Track(title: "Teardrop", artist: "", album: nil), "is listening to Teardrop"),
    ])
    func `What a track lacks is left out`(track: NowPlaying.Track, action: String) {
        #expect(NowPlaying.action(for: track) == action)
    }
}
