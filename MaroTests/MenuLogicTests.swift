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

    func testBitrateLine() {
        XCTAssertEqual(SongQuality.bitrateLine(129, getting: 0, savingKbps: 0, saving: ""), "129 kbps")
        XCTAssertEqual(SongQuality.bitrateLine(129, getting: 320, savingKbps: 0, saving: ""), "129 kbps \u{B7} getting 320")
        XCTAssertEqual(SongQuality.bitrateLine(129, getting: 320, savingKbps: 256, saving: "256 saving 42%"), "129 kbps \u{B7} 256 saving 42%")
        XCTAssertEqual(SongQuality.bitrateLine(256, getting: 0, savingKbps: 256, saving: "256 saving 42%"), "256 kbps", "nothing higher is coming")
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

/** Apple Music and Anghami ids and pages, as the desktop's websvc.rs reads them. */
final class WebSvcIdsTests: XCTestCase {
    func testIdsAndLinks() {
        XCTAssertTrue(WebSvcIds.validId("am", "am-1440857781"))
        XCTAssertTrue(WebSvcIds.validId("am", "am-l-i_AbC123"))
        XCTAssertTrue(WebSvcIds.validId("ang", "ang-98765"))
        for bad in ["1440857781", "am-", "am-l-i.AbC", "am-undefined", "ang-1:2", "sc-12"] {
            XCTAssertFalse(WebSvcIds.validId("am", bad), bad)
        }
        XCTAssertEqual(WebSvcIds.songUrl("am-1440857781"), "https://music.apple.com/us/song/1440857781")
        XCTAssertEqual(WebSvcIds.songUrl("ang-98765"), "https://play.anghami.com/song/98765")
        XCTAssertEqual(WebSvcIds.songUrl("am-l-i_AbC123"), "", "an upload has no page")
        XCTAssertEqual(WebSvcIds.songUrl("dQw4w9WgXcQ"), "")
    }

    func testPastedLinks() {
        XCTAssertEqual(WebSvcIds.linkService("https://music.apple.com/us/album/x/123?i=456"), "am")
        XCTAssertEqual(WebSvcIds.linkService("https://play.anghami.com/song/98765"), "ang")
        XCTAssertEqual(WebSvcIds.linkService("https://open.spotify.com/track/1"), "")
        XCTAssertEqual(WebSvcIds.linkService("https://music.apple.com.evil.example/us/song/1"), "")
        XCTAssertEqual(WebSvcIds.linkService("anghami"), "")
    }

    func testReadsTheAgreedSongShape() {
        let rows: [Any] = [
            ["source": "am", "id": "am-1440857781", "title": "Cool Kids", "artist": "Echosmith", "album": "Talking Dreams", "duration": 216,
             "art": "https://is1-ssl.mzstatic.com/a/600x600bb.jpg", "isrc": "USWB11300560", "url": "https://elsewhere.example/x", "videoId": ""] as [String: Any],
            ["source": "am", "id": "am-l-i_X1", "title": "My upload", "artist": "Me", "duration": "12.5", "art": "data:image/png;base64,xx"] as [String: Any],
            ["source": "am", "id": "1440857781", "title": "No prefix"] as [String: Any],
            ["source": "am", "id": "am-2", "title": ""] as [String: Any],
            ["source": "am", "id": "am-3", "title": "A twin", "videoId": "dQw4w9WgXcQ"] as [String: Any],
            ["source": "am", "id": "am-4", "title": "Not a twin", "videoId": "short"] as [String: Any],
            NSNull(),
        ]
        let t = WebSvcIds.songRows("am", rows)
        XCTAssertEqual(t.count, 4)
        XCTAssertEqual(t[0]["id"] as? String, "am-1440857781")
        XCTAssertEqual(t[0]["source"] as? String, "am")
        XCTAssertEqual(t[0]["duration"] as? Double, 216)
        XCTAssertEqual(t[0]["isrc"] as? String, "USWB11300560")
        XCTAssertEqual(t[0]["album"] as? String, "Talking Dreams")
        XCTAssertEqual(t[0]["url"] as? String, "https://music.apple.com/us/song/1440857781", "the page's own link is not taken")
        XCTAssertEqual(t[1]["duration"] as? Double, 12.5)
        XCTAssertEqual(t[1]["art"] as? String, "", "only https pictures")
        XCTAssertNil(t[1]["url"], "an upload has no page")
        XCTAssertEqual(t[2]["videoId"] as? String, "dQw4w9WgXcQ")
        XCTAssertEqual(t[3]["videoId"] as? String, "")
        XCTAssertEqual(WebSvcIds.songRows("ang", rows).count, 0, "another service's rows are not ours")
    }

    func testAnghamiSongs() {
        let rows: [Any] = [["source": "ang", "id": "ang-1284237007", "title": "Ya Ana", "artist": "Fairuz", "duration": 223.89,
                            "art": "https://artwork.anghcdn.co/?id=1&size=600", "isrc": ""] as [String: Any]]
        let t = WebSvcIds.songRows("ang", rows)
        XCTAssertEqual(t.count, 1)
        XCTAssertEqual(t[0]["duration"] as? Double ?? 0, 223.89, accuracy: 0.001)
        XCTAssertNil(t[0]["isrc"])
        XCTAssertEqual(t[0]["url"] as? String, "https://play.anghami.com/song/1284237007")
    }

    func testTheLikedListComesFirstUnderItsOwnName() {
        let v: [Any] = [
            ["id": "p.1", "name": "Gym", "count": "12", "art": "", "owner": ""] as [String: Any],
            ["id": "__liked__", "name": "Titres favoris", "count": 40] as [String: Any],
            ["id": ""] as [String: Any],
        ]
        let rows = WebSvcIds.playlistRows("am", v)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0]["id"] as? String, "__liked__")
        XCTAssertEqual(rows[0]["name"] as? String, "Favorite Songs")
        XCTAssertEqual(rows[0]["count"] as? Int, 40)
        XCTAssertEqual(rows[0]["liked"] as? Bool, true)
        XCTAssertEqual(rows[1]["owner"] as? String, "You")
        XCTAssertEqual(rows[1]["count"] as? Int, 12)
        XCTAssertEqual(rows[1]["source"] as? String, "am")
        let ang = WebSvcIds.playlistRows("ang", [["id": "__liked__"] as [String: Any]])
        XCTAssertEqual(ang.first?["name"] as? String, "Likes")
    }

    func testOnlyARealReaderIsKept() {
        XCTAssertTrue(WebSvcIds.isReader("(function () { window.__jbsvc = {}; })();"))
        XCTAssertFalse(WebSvcIds.isReader("<html>window.__jbsvc;</html>"))
        XCTAssertFalse(WebSvcIds.isReader("{\"ok\":false,\"error\":\"not signed in\"}"))
        XCTAssertFalse(WebSvcIds.isReader("(() => { window.__jbsvc = {"), "cut short")
    }

    func testOnlyARealMatchGivesAPage() {
        let ids = ["am-1", "am-2", "ang-3"]
        XCTAssertEqual(WebSvcIds.pageFromSearch("am", ids: ids) { $0 == 1 }, "https://music.apple.com/us/song/2")
        XCTAssertEqual(WebSvcIds.pageFromSearch("am", ids: ids) { _ in false }, "", "never a search link")
        XCTAssertEqual(WebSvcIds.pageFromSearch("am", ids: ids) { $0 == 2 }, "", "not that service's song")
    }
}
