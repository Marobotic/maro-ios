import Foundation

/**
 * What the device making the sound measured (the server's README, "Bitrate"):
 * kbps of the second at the playhead, the average so far, and the playhead
 * that second belongs to. Never a label, a tier or a stored copy's number.
 */
struct MeasuredRate: Equatable, Sendable {
    var kbps: Int
    var avg: Int
    /** Seconds into the song; nil from a device that does not say. */
    var at: Double?
}

enum Bitrate {
    /**
     * The rate at `position` of a song measured as `line` (kbps per second, 0
     * where nothing is measured yet). The song's last part-second and a second
     * still arriving show the one before; further off there is no number.
     */
    static func rate(_ line: [Int], at position: Double) -> MeasuredRate? {
        guard position.isFinite, position >= 0, position < 1e7 else { return nil }
        let second = Int(position)
        guard let here = (0...2).map({ second - $0 }).first(where: { line.indices.contains($0) && line[$0] > 0 }) else { return nil }
        let heard = line[0...here].filter { $0 > 0 }
        let avg = Int((Double(heard.reduce(0, +)) / Double(heard.count)).rounded())
        return MeasuredRate(kbps: line[here], avg: avg, at: position)
    }

    /** `audio` as PUT /player and PUT /player/audio take it: the same for every route, null when nothing is measured. */
    static func body(_ rate: MeasuredRate?, videoId: String) -> Any {
        guard let rate else { return NSNull() }
        return ["videoId": videoId, "copy": "", "kbps": rate.kbps, "avg": rate.avg,
                "at": ((rate.at ?? 0) * 10).rounded() / 10, "tier": "", "measured": true] as [String: Any]
    }

    /** Another device's `audio`: a number only when that device measured it. */
    static func published(_ audio: [String: Any]?) -> MeasuredRate? {
        guard let audio, (audio["measured"] as? Bool) == true,
              let kbps = (audio["kbps"] as? NSNumber)?.intValue, kbps > 0 else { return nil }
        let avg = (audio["avg"] as? NSNumber)?.intValue ?? kbps
        return MeasuredRate(kbps: kbps, avg: avg > 0 ? avg : kbps, at: (audio["at"] as? NSNumber)?.doubleValue)
    }

    /** Whether a number said to be for `at` belongs to the second on screen. */
    static func matches(_ at: Double?, playhead: Double) -> Bool {
        guard let at else { return true }
        return abs(at - playhead) <= 3
    }

    /** `line` as long as the song, so a graph of it keeps its width while it fills. */
    static func padded(_ line: [Int], to duration: Double) -> [Int] {
        guard !line.isEmpty, duration.isFinite, duration > 0, duration < 86400 else { return line }
        let want = Int(duration.rounded(.up))
        return line.count >= want ? line : line + Array(repeating: 0, count: want - line.count)
    }
}

/**
 * When the playing device tells the others its bitrate: once a second, and at
 * once on a first number, a seek or a new song (null first). Never closer than
 * 250 ms apart, and a null is said once.
 */
struct RateSender {
    enum Send: Equatable { case nothing, clear, rate(MeasuredRate) }

    private var sentAt = -Double.infinity
    private var last: MeasuredRate?
    private var song = ""

    mutating func next(now: Double, song: String, rate: MeasuredRate?) -> Send {
        guard now - sentAt >= 0.25 else { return .nothing }
        if song != self.song {
            self.song = song
            last = nil
            sentAt = now
            return .clear
        }
        guard let rate else {
            guard last != nil else { return .nothing }
            last = nil
            sentAt = now
            return .clear
        }
        if let was = last {
            let jumped = abs((rate.at ?? 0) - ((was.at ?? 0) + now - sentAt)) > 1.5
            guard jumped || now - sentAt >= 0.95 else { return .nothing }
        }
        last = rate
        sentAt = now
        return .rate(rate)
    }
}
