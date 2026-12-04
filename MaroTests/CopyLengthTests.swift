import XCTest

/** A stand-in copy of another length is another recording (CopyLength). */
final class CopyLengthTests: XCTestCase {
    func testTheTwoReportedCopiesAreRefused() {
        // A 495 s SoundCloud song linked to a 90-minute drama.
        XCTAssertFalse(CopyLength.fits(want: 495, got: 5400))
        // A 234 s song linked to a different 200 s song.
        XCTAssertFalse(CopyLength.fits(want: 234, got: 200))
    }

    func testWithinTenSecondsOrTenPercentFits() {
        XCTAssertTrue(CopyLength.fits(want: 60, got: 70), "10 s on a short song")
        XCTAssertFalse(CopyLength.fits(want: 60, got: 71))
        XCTAssertTrue(CopyLength.fits(want: 60, got: 50))
        XCTAssertFalse(CopyLength.fits(want: 60, got: 49))
        XCTAssertTrue(CopyLength.fits(want: 600, got: 660), "10 % on a long one")
        XCTAssertFalse(CopyLength.fits(want: 600, got: 661))
        XCTAssertTrue(CopyLength.fits(want: 600, got: 540))
        XCTAssertFalse(CopyLength.fits(want: 600, got: 539))
        XCTAssertTrue(CopyLength.fits(want: 234, got: 234.4))
    }

    func testUnknownLengthKeepsTodaysBehaviour() {
        XCTAssertTrue(CopyLength.fits(want: 0, got: 5400))
        XCTAssertTrue(CopyLength.fits(want: 495, got: 0))
        XCTAssertTrue(CopyLength.fits(want: 495, got: .nan))
        XCTAssertFalse(CopyLength.endedEarly(want: 0, at: 30))
        XCTAssertFalse(CopyLength.endedEarly(want: 234, at: 0))
    }

    func testAnEarlyEndIsTheWrongCopy() {
        XCTAssertTrue(CopyLength.endedEarly(want: 234, at: 200))
        XCTAssertFalse(CopyLength.endedEarly(want: 234, at: 225), "the end of the song's own copy")
        XCTAssertFalse(CopyLength.endedEarly(want: 234, at: 234))
    }

    func testTheServersLengthIsBytesOverItsMeasuredRate() {
        // 495 s at 129 kbps, and a 90-minute copy at 256 kbps.
        XCTAssertEqual(CopyLength.serverSeconds(["normal": ServerCopy(kbps: 129, bytes: 7_981_875)]), 495, accuracy: 0.1)
        XCTAssertEqual(CopyLength.serverSeconds(["max": ServerCopy(kbps: 256, bytes: 172_800_000),
                                                  "normal": ServerCopy(kbps: 0, bytes: 1)]), 5400, accuracy: 0.1)
        XCTAssertEqual(CopyLength.serverSeconds([:]), 0)
        XCTAssertEqual(CopyLength.serverSeconds(["normal": ServerCopy(kbps: 0, bytes: 3_000_000)]), 0, "no rate: unknown")
    }

    func testTheRefusalLine() {
        XCTAssertEqual(CopyLength.refusal(videoId: "abc", got: 5400, want: 495, from: "the server's stored copy"),
                       "Wrong copy refused: video abc is 1:30:00 long (the server's stored copy), the song is 8:15; not playing it as this song")
    }
}
