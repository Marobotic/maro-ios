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

    /**
     * What a remote goes on showing when `got` arrives. Playing, a number of
     * another second (a seek not heard of yet) leaves the one shown for 5 s;
     * paused, only the paused playhead's own number shows.
     */
    static func remote(shown: MeasuredRate?, got: MeasuredRate?, playhead: Double, playing: Bool, silentFor: Double) -> MeasuredRate? {
        guard let got else { return nil }
        if matches(got.at, playhead: playhead) { return got }
        return playing && silentFor <= 5 ? shown : nil
    }

    /** Whether a remote's number is too old to show. A paused one stays: nothing new is said while paused. */
    static func expired(playing: Bool, silentFor: Double) -> Bool { playing && silentFor > 20 }

    /** `line` as long as the song, so a graph of it keeps its width while it fills. */
    static func padded(_ line: [Int], to duration: Double) -> [Int] {
        guard !line.isEmpty, duration.isFinite, duration > 0, duration < 86400 else { return line }
        let want = Int(duration.rounded(.up))
        return line.count >= want ? line : line + Array(repeating: 0, count: want - line.count)
    }
}

/**
 * The last number of the song playing, kept while there is no newer one: over
 * a pause (it is the paused playhead's then), and over the moment a seek or a
 * fresh stream takes to be measured. A new song starts without one.
 */
struct RateHold {
    private var song = ""
    private var rate: MeasuredRate?
    private var measuredAt = 0.0

    /** `song` is "" when there is none. */
    mutating func next(now: Double, song: String, measured: MeasuredRate?, position: Double, playing: Bool) -> MeasuredRate? {
        if song != self.song || song.isEmpty {
            self.song = song
            rate = nil
        }
        if song.isEmpty { return nil }
        if let measured {
            rate = measured
            measuredAt = now
        } else if !playing {
            rate?.at = position
            measuredAt = now
        } else if now - measuredAt > 20 {
            rate = nil                          // nothing can measure what plays now
        }
        return rate
    }
}

/**
 * When the playing device tells the others its bitrate: once a second, and at
 * once on a first number, a seek, a pause or a new song (null first). Paused,
 * the number is said once for the paused playhead. Never closer than 250 ms
 * apart, and a null is said once.
 */
struct RateSender {
    enum Send: Equatable { case nothing, clear, rate(MeasuredRate) }

    private var sentAt = -Double.infinity
    private var last: MeasuredRate?
    private var song = ""
    private var wasPlaying = true

    mutating func next(now: Double, song: String, rate: MeasuredRate?, playing: Bool = true) -> Send {
        guard now - sentAt >= 0.25 else { return .nothing }
        if song != self.song {
            self.song = song
            // Null between two songs' numbers; a number with none before it just goes.
            if rate == nil || last != nil {
                last = nil
                sentAt = now
                return .clear
            }
        }
        guard let rate else {
            guard last != nil else { return .nothing }
            last = nil
            sentAt = now
            return .clear
        }
        if let was = last, !playing {
            let moved = abs((rate.at ?? 0) - (was.at ?? 0)) > 0.05
            guard wasPlaying || moved || rate.kbps != was.kbps || rate.avg != was.avg else { return .nothing }
        } else if let was = last, wasPlaying {
            if rate == was { return .nothing }      // held: nothing newer is measured
            let jumped = abs((rate.at ?? 0) - ((was.at ?? 0) + now - sentAt)) > 1.5
            guard jumped || now - sentAt >= 0.95 else { return .nothing }
        }
        last = rate
        sentAt = now
        wasPlaying = playing
        return .rate(rate)
    }
}
