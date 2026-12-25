import XCTest

/** The desktop's version_tests (lyrics.rs), case for case. */
final class LyricsLogicTests: XCTestCase {
    // LRCLib's real answers for JVKE's "her" (2026-12-25), times and words cut short.
    private let solo = "[00:06.30] Look me dead in my eyes\n[01:00.06] I've run for many miles\n[02:38.36] Oo-oo-oo\n[02:51.57] "
    private let zvc = "[00:06.54] look me dead in my eyes\n[01:02.42] Hospital lights (ah)\n[02:11.71] Ooh-ooh-ooh\n[02:17.74] "

    private func song(_ title: String, _ artist: String, _ duration: Double) -> LyricSong {
        LyricSong(title: title, artist: artist, duration: duration)
    }

    private func item(_ title: String, _ artist: String, _ duration: Double, _ lrc: String) throws -> SongLyrics {
        let it: [String: Any] = ["trackName": title, "artistName": artist, "albumName": "her (feat. ZVC)", "duration": duration, "syncedLyrics": lrc]
        return try XCTUnwrap(LyricsLogic.lrclibItem(it))
    }

    private func written(_ text: String) throws -> SongLyrics {
        try LyricsLogic.fromText(text).get()
    }

    private func line(_ t: Double, _ text: String) -> LyricLine { LyricLine(t: t, text: text) }

    func testTheVersionPlayingWins() throws {
        let t = song("her (feat. ZVC)", "JVKE", 145)
        let all = [
            try item("her", "JVKE", 144, solo), try item("her", "JVKE", 145, zvc),
            try item("her (feat. ZVC)", "JVKE", 144, zvc), try item("her (feat. Annika Wells)", "JVKE", 145, zvc),
        ]
        XCTAssertTrue(LyricsLogic.runsPast(all[0], t), "2:38 of words in a 2:25 song")
        let right = LyricsLogic.bestFirst(all.filter { LyricsLogic.rightVersion($0, t) }, t)
        XCTAssertEqual(right.map { $0.title }, ["her (feat. ZVC)", "her"])
        // The guest named beside the artist, or in full-width brackets, is the same version.
        XCTAssertEqual(LyricsLogic.versionGap(t, title: "her", artist: "JVKE, ZVC"), 0)
        XCTAssertEqual(LyricsLogic.versionGap(t, title: "her\u{FF08}feat. ZVC\u{FF09}", artist: "JVKE"), 0)
        // The song without a guest: the guest's version comes last.
        XCTAssertEqual(LyricsLogic.versionGap(song("her", "JVKE", 172), title: "her (feat. ZVC)", artist: "JVKE"), 2)
    }

    func testRemastersAndEditsAreTheSameWords() {
        let t = song("Numb (2003 Remaster)", "Linkin Park", 187)
        XCTAssertEqual(LyricsLogic.versionGap(t, title: "Numb", artist: "Linkin Park"), 0)
        XCTAssertEqual(LyricsLogic.versionGap(t, title: "Numb - Radio Edit", artist: "Linkin Park"), 0)
        XCTAssertEqual(LyricsLogic.versionGap(t, title: "Numb (Live in Texas)", artist: "Linkin Park"), 2)
    }

    func testFirstEditionCopiesAreLookedUpAgain() throws {
        let alone = try item("her", "JVKE", 144, solo)
        let guest = try item("her (feat. ZVC)", "JVKE", 145, zvc)
        XCTAssertTrue(LyricsLogic.doubtful(guest, song("her (feat. ZVC)", "JVKE", 145)), "a versioned title")
        XCTAssertTrue(LyricsLogic.doubtful(alone, song("her", "JVKE", 145)), "runs past the end")
        XCTAssertFalse(LyricsLogic.doubtful(alone, song("her", "JVKE", 172)))
        var now = guest
        now.edition = LyricsLogic.edition
        XCTAssertFalse(LyricsLogic.doubtful(now, song("her (feat. ZVC)", "JVKE", 145)))
        var mine = alone
        mine.own = true
        XCTAssertFalse(LyricsLogic.doubtful(mine, song("her (feat. ZVC)", "JVKE", 145)), "the user's own is never doubted")
    }

    func testACopySharesThePickedSongsLyrics() {
        let picked = "5YVgpNttSFn3TIDFBOgpfp"
        XCTAssertEqual(LyricsLogic.key(id: "Sedx84xX-xg", sourceId: picked), LyricsLogic.key(id: picked, sourceId: ""))
        XCTAssertTrue(LyricsLogic.validKey(picked))
        XCTAssertFalse(LyricsLogic.validKey("a b/c"))
    }

    func testWrittenLyrics() throws {
        let timed = try written("[ar:JVKE]\r\n[00:03.00]Ah\r\n\r\n[01:02.42] Hospital lights")
        XCTAssertTrue(timed.synced)
        XCTAssertEqual(timed.source, "You")
        XCTAssertEqual(timed.lines, [line(0, ""), line(3, "Ah"), line(62.42, "Hospital lights")])
        XCTAssertEqual(LyricsLogic.editorText(timed), "[00:03.00] Ah\n[01:02.42] Hospital lights")
        let words = try written("[Chorus]\nWithout her\n\nI'm a mess")
        XCTAssertFalse(words.synced)
        XCTAssertEqual(words.lines.count, 3)
        guard case .failure(let gap) = LyricsLogic.fromText("[00:03.00]Ah\nno time here") else { return XCTFail("saved") }
        XCTAssertTrue(gap.message.hasPrefix("Line 2 "))
        guard case .failure(let empty) = LyricsLogic.fromText(" \n ") else { return XCTFail("saved") }
        XCTAssertEqual(empty.message, "Write at least one line of lyrics.")
    }

    func testMovingLinesIsExactBothWays() throws {
        let at = try written("[00:03.00]Ah\n[01:02.42]Hospital lights")
        let early = LyricsLogic.shifted(at, by: -5)
        XCTAssertEqual(early.lines, [line(0, ""), line(0, "Ah"), line(57.42, "Hospital lights")])
        let back = LyricsLogic.shifted(early, by: 5)
        XCTAssertEqual(back.lines, at.lines)
        XCTAssertNil(back.base)
        XCTAssertEqual(LyricsLogic.shifted(at, by: 0.5).lines[0].t, 0)
    }

    func testTheListPutsPastTheEndLastAndTheSameWordsOnce() throws {
        let t = song("her (feat. ZVC)", "JVKE", 145)
        let list = LyricsLogic.versions([
            try item("her", "JVKE", 144, solo), try item("her", "JVKE", 145, zvc), try item("her (feat. ZVC)", "JVKE", 144, zvc),
        ], t)
        XCTAssertEqual(list.map { $0.title }, ["her (feat. ZVC)", "her"])
        XCTAssertTrue(LyricsLogic.runsPast(list[1], t))
        XCTAssertTrue(LyricsLogic.inUse(list[0], list[0]))
        XCTAssertFalse(LyricsLogic.inUse(list[0], list[1]))
    }

    func testNamesMatchAsTheDesktopMatchesThem() throws {
        XCTAssertEqual(LyricsLogic.cleanTitle("her (feat. ZVC)"), "her")
        XCTAssertEqual(LyricsLogic.cleanTitle("Numb - Radio Edit"), "Numb")
        XCTAssertEqual(LyricsLogic.firstArtist("JVKE, ZVC & Someone"), "JVKE")
        let ours = try item("her", "JVKE", 145, zvc)
        let other = try item("golden hour", "JVKE", 145, zvc)
        XCTAssertTrue(LyricsLogic.sameName(ours, song("her (feat. ZVC)", "JVKE, ZVC", 145)))
        XCTAssertFalse(LyricsLogic.sameName(other, song("her", "JVKE", 145)))
    }

    func testLabels() {
        XCTAssertEqual(LyricsLogic.shiftLabel(0), "Timing")
        XCTAssertEqual(LyricsLogic.shiftLabel(0.75), "+0.75 s")
        XCTAssertEqual(LyricsLogic.shiftLabel(-0.25), "\u{2212}0.25 s")
        XCTAssertEqual(LyricsLogic.credit(SongLyrics(synced: true, source: "LRCLib", own: true)), "Synced lyrics from LRCLib, your choice")
        XCTAssertEqual(LyricsLogic.credit(SongLyrics(source: "You", own: true)), "Your own lyrics")
    }
}
