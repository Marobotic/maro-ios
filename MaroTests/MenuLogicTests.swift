import XCTest

/** The song menu's Quality, Song prep's rows, and Undo in the queue. */
final class MenuLogicTests: XCTestCase {
    func testWhatAStoredCopyMeets() {
        XCTAssertEqual(SongQuality.meets(258), "max")
        XCTAssertEqual(SongQuality.meets(200), "max")
        XCTAssertEqual(SongQuality.meets(160), "high")
        XCTAssertEqual(SongQuality.meets(129), "normal", "a 129 copy is never shown as Very high")
        XCTAssertEqual(SongQuality.meets(64), "low")
        XCTAssertEqual(SongQuality.meets(0), "")
    }

    func testStoredLine() {
        XCTAssertEqual(SongQuality.storedLine(checking: true, kbps: nil), "Checking this phone\u{2026}")
        XCTAssertEqual(SongQuality.storedLine(checking: false, kbps: nil), "Not on this phone yet")
        XCTAssertEqual(SongQuality.storedLine(checking: false, kbps: 256), "On this phone at 256 kbps  \u{B7}  Very high")
        XCTAssertEqual(SongQuality.storedLine(checking: false, kbps: 0), "On this phone")
    }

    func testSavingText() {
        XCTAssertEqual(SongQuality.savingText(256, queued: false, done: 42, total: 100), "256 saving 42%")
        XCTAssertEqual(SongQuality.savingText(256, queued: true, done: 0, total: 0), "256 waiting to save")
    }

    func testPrepRows() {
        var f = PrepFacts()
        f.server = ["normal": ServerCopy(kbps: 129, bytes: 2_918_946)]
        f.phoneKbps = 129
        f.youtubeId = "6fVlX2AbW_U"
        let rows = f.options
        XCTAssertEqual(rows.map(\.id), ["server:normal", "phone", "ytm:normal", "spotify", "sc"])
        XCTAssertEqual(rows[0].detail, "129 kbps measured  \u{B7}  2.9 MB")
        XCTAssertTrue(rows[0].have)
        XCTAssertEqual(rows[3].whyPlay, "Sign in to Spotify with Premium for 320 kbps")
        XCTAssertFalse(rows[3].whySave.isEmpty, "Spotify's audio is never kept")
        XCTAssertEqual(rows[4].whyPlay, "Not a SoundCloud song")
        f.server = ["max": ServerCopy(kbps: 258, bytes: 1), "normal": ServerCopy(kbps: 129, bytes: 1)]
        XCTAssertEqual(f.options.prefix(2).map(\.id), ["server:max", "server:normal"])
        XCTAssertFalse(f.options[0].have, "a 129 copy is not the 258 one")
        f.phoneIsSoundCloud = true
        XCTAssertFalse(f.options[1].have, "SoundCloud's copy is not YouTube's")
    }

    func testPrepRowsWithoutTheServer() {
        var f = PrepFacts()
        f.serverWhy = "The server did not answer"
        XCTAssertEqual(f.options[0].whyPlay, "The server did not answer")
        f.server = [:]
        XCTAssertEqual(f.options[0].whySave, "Not stored on the server yet")
    }

    func testARemovedRowGoesBackWhereItWas() {
        // Above the playing row: the playing song stays the playing song.
        var q = ["b", "c"]
        var cur = 1
        QueueUndo.putBack("a", at: 0, into: &q, current: &cur, wasCurrent: false)
        XCTAssertEqual(q, ["a", "b", "c"])
        XCTAssertEqual(q[cur], "c")
        // Below it: nothing moves.
        q = ["a", "b"]
        cur = 0
        QueueUndo.putBack("c", at: 2, into: &q, current: &cur, wasCurrent: false)
        XCTAssertEqual(q[cur], "a")
        // The playing row itself.
        q = ["a", "c"]
        cur = -1
        QueueUndo.putBack("b", at: 1, into: &q, current: &cur, wasCurrent: true)
        XCTAssertEqual(q[cur], "b")
        // The queue got shorter meanwhile.
        q = []
        cur = -1
        QueueUndo.putBack("z", at: 5, into: &q, current: &cur, wasCurrent: false)
        XCTAssertEqual(q, ["z"])
        XCTAssertEqual(cur, -1)
    }
}

/** The song menu's entries follow the song, never a fixed list. */
final class SongMenuFactsTests: XCTestCase {
    func testPlayNextAndAddToQueue() {
        var f = SongMenuFacts()
        XCTAssertEqual(f.playNext, .add)
        XCTAssertTrue(f.addToQueue)
        f.queued = true
        XCTAssertEqual(f.playNext, .move, "a queued song moves up instead of being copied")
        XCTAssertFalse(f.addToQueue)
        f.next = true
        XCTAssertEqual(f.playNext, .hidden, "already next")
        f.next = false
        f.current = true
        XCTAssertEqual(f.playNext, .hidden, "the playing row")
    }

    func testServicesOnlyWhereTheSongIs() {
        var f = SongMenuFacts(source: "spotify")
        XCTAssertNil(f.found(["ytm", "spotify", "sc"]), "still looking")
        XCTAssertTrue(f.checking)
        f.links = ["spotify": "https://open.spotify.com/track/1", "ytm": "https://music.youtube.com/watch?v=x"]
        XCTAssertEqual(f.found(["ytm", "youtube", "spotify", "sc"]), ["ytm", "spotify"], "no SoundCloud copy: no SoundCloud entry")
        XCTAssertFalse(f.checking)
    }

    func testQualityAndRadioNeedARealCopy() {
        var f = SongMenuFacts(source: "spotify")
        XCTAssertNil(f.quality, "unknown until the lookup ends")
        f.links = [:]
        XCTAssertEqual(f.quality, false, "no YouTube copy: one quality, no choice")
        XCTAssertEqual(f.radio, false)
        f.spotifySignedIn = true
        XCTAssertEqual(f.radio, true, "Spotify's own radio")
        f = SongMenuFacts(source: "sc", youtubeKnown: true)
        XCTAssertEqual(f.quality, false, "SoundCloud streams one quality")
        f = SongMenuFacts(source: "ytm")
        XCTAssertEqual(f.quality, true)
        XCTAssertEqual(f.radio, true)
    }
}
