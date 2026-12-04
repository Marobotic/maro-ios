import Foundation

/**
 * A copy standing in for a song (the server's stored copy of its YouTube
 * match, a YouTube twin or fallback, a copy saved on this phone) must be that
 * song, and a copy of another length is another recording: a 495 s
 * SoundCloud song played the first 8 minutes of a 90-minute drama, a 234 s
 * one a different 200 s song. The server's own rule (match.js lengthsAgree):
 * within max(10 s, 10% of the song). Unknown lengths (0) agree.
 */
enum CopyLength {
    /** How far a copy's length may be from the song's. */
    static func slack(_ want: Double) -> Double { max(10, want * 0.1) }

    /** The copy (`got` seconds) may play as the song (`want` seconds). */
    static func fits(want: Double, got: Double) -> Bool {
        guard want > 0, got > 0, want.isFinite, got.isFinite else { return true }
        return abs(got - want) <= slack(want)
    }

    /**
     * A copy that ended at `at` seconds while the song is `want` long ended
     * early by more than the slack: it was a shorter recording, and playing it
     * again would only end early again.
     */
    static func endedEarly(want: Double, at: Double) -> Bool {
        guard want > 0, at > 0, want.isFinite, at.isFinite else { return false }
        return want - at > slack(want)
    }

    /**
     * A stored copy's length from the server's /audio/<id>/tiers answer: its
     * measured rate is the container's (size over length), so bytes over rate
     * is the length. 0 when no copy carries both.
     */
    static func serverSeconds(_ copies: [String: ServerCopy]) -> Double {
        for tier in ["max", "high", "normal", "low"] + copies.keys.sorted() {
            if let c = copies[tier], c.kbps > 0, c.bytes > 0 {
                return (Double(c.bytes) * 8 / (Double(c.kbps) * 1000) * 10).rounded() / 10
            }
        }
        return 0
    }

    /** One log line for a refused copy. */
    static func refusal(videoId: String, got: Double, want: Double, from: String) -> String {
        "Wrong copy refused: video \(videoId) is \(clock(got)) long (\(from)), the song is \(clock(want)); not playing it as this song"
    }

    private static func clock(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}
