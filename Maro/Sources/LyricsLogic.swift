import Foundation

/**
 * The lyrics rules, with no UIKit or SwiftUI so they are tested on the Mac:
 * which version of a song some lyrics are for, reading LRC, moving lines and
 * what the user writes. The desktop engine's lyrics.rs, rule for rule.
 */

struct LyricLine: Equatable {
    let t: Double
    let text: String
}

/** One song's lyrics, as the desktop engine shapes them. */
struct SongLyrics: Equatable {
    var trackId = ""
    var lines: [LyricLine] = []
    var synced = false
    var source = ""
    var loading = false
    /** Chosen, written or timed by the user: no lookup ever replaces it. */
    var own = false
    /** The lookup's edition that found it (`v`); 0 from before versions were told apart. */
    var edition = 0
    /** Whose lyrics these are, for the list of versions. */
    var title = ""
    var artist = ""
    var album = ""
    var duration: Double = 0
    /** Seconds the lines were moved in all; the unmoved ones stay in `base`. */
    var shift: Double = 0
    var base: [LyricLine]? = nil

    /** The line being sung at [position] seconds: the last that has started. */
    func indexAt(_ position: Double) -> Int {
        guard synced, !lines.isEmpty else { return -1 }
        var lo = 0, hi = lines.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].t <= position {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return found
    }
}

/** What of a song decides which lyrics are its own. */
struct LyricSong: Equatable {
    var title = ""
    var artist = ""
    var album = ""
    var duration: Double = 0
}

/** Why written lyrics cannot be saved, in words for the editor. */
struct LyricsTextError: Error, Equatable {
    let message: String
}

enum LyricsLogic {
    /** How far a length may be off and still be this song. */
    static let slack: Double = 15
    /** The lookup's edition: what an earlier one saved for a song with versions is looked up again. */
    static let edition = 2

    private static let noise = try! NSRegularExpression(pattern: #"\s*[\(\[（][^)\]）]*(feat|ft\.|with|remaster|live|version|edit|mix|from)[^)\]）]*[\)\]）]"#, options: [.caseInsensitive])
    private static let tail = try! NSRegularExpression(pattern: #"\s+-\s+(\d{4}\s+)?(remaster|live|single|radio|version|edit)"#, options: [.caseInsensitive])
    private static let stamp = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:[.:]\d+)?)\]"#)

    /** Words in a title's brackets that do not make it another version. */
    private static let sameSongWords: Set<String> = [
        "feat", "ft", "featuring", "with", "from", "version", "edit", "mix", "remaster", "remastered", "single",
        "radio", "album", "explicit", "clean", "the", "a", "an", "and", "of", "official", "audio", "video",
    ]

    private static func whole(_ s: String) -> NSRange { NSRange(location: 0, length: (s as NSString).length) }

    private static func split(_ s: String, _ pattern: String) -> [String] {
        s.replacingOccurrences(of: pattern, with: "\n", options: [.regularExpression, .caseInsensitive])
            .components(separatedBy: "\n")
    }

    // -- names ---------------------------------------------------------------

    static func cleanTitle(_ title: String) -> String {
        var x = noise.stringByReplacingMatches(in: title, range: whole(title), withTemplate: "")
        if let m = tail.firstMatch(in: x, range: whole(x)) { x = (x as NSString).substring(to: m.range.location) }
        x = x.trimmingCharacters(in: .whitespacesAndNewlines)
        return x.isEmpty ? title.trimmingCharacters(in: .whitespacesAndNewlines) : x
    }

    static func firstArtist(_ artist: String) -> String {
        (split(artist, #",|&| feat\.? | ft\.? | x "#).first ?? "").trimmingCharacters(in: .whitespaces)
    }

    static func norm(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for c in s.lowercased().unicodeScalars {
            let p = c.properties
            let keep = p.isAlphabetic || p.numericType != nil || p.isWhitespace || c == "_"
            out.append(keep ? c : " ")
        }
        return String(out).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /** Similarity 0...1; containment counts as equal. */
    static func similar(_ a: String, _ b: String) -> Double {
        let left = norm(a), right = norm(b)
        if left.isEmpty || right.isEmpty { return 0 }
        if left == right || left.contains(right) || right.contains(left) { return 1 }
        let x = Array(left), y = Array(right)
        var prev = [Int](repeating: 0, count: y.count + 1)
        var common = 0
        for i in 1...x.count {
            var cur = [Int](repeating: 0, count: y.count + 1)
            for j in 1...y.count {
                cur[j] = x[i - 1] == y[j - 1] ? prev[j - 1] + 1 : max(cur[j - 1], prev[j])
                common = max(common, cur[j])
            }
            prev = cur
        }
        return 2 * Double(common) / Double(x.count + y.count)
    }

    static func artistMatch(_ want: String, _ got: String) -> Double {
        func parts(_ s: String) -> [String] {
            let found = split(s, #",|&|feat\.?|ft\.?"#).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            return found.isEmpty ? [s] : found
        }
        var best = 0.0
        for a in parts(want) {
            for b in parts(got) { best = max(best, similar(a, b)) }
        }
        return best
    }

    /** A found upload is of this song at all, whichever version. */
    static func sameName(_ got: SongLyrics, _ song: LyricSong) -> Bool {
        artistMatch(song.artist, got.artist) >= 0.8 && similar(cleanTitle(song.title), cleanTitle(got.title)) >= 0.8
    }

    // -- versions ------------------------------------------------------------

    /** What a title says past the song's name: its guest, "live", the remixer. */
    static func versionWords(_ title: String) -> [String] {
        let ns = title as NSString
        var said = noise.matches(in: title, range: whole(title)).map { ns.substring(with: $0.range) }.joined(separator: " ")
        let rest = noise.stringByReplacingMatches(in: title, range: whole(title), withTemplate: "")
        if let m = tail.firstMatch(in: rest, range: whole(rest)) {
            said += " " + (rest as NSString).substring(from: m.range.location)
        }
        return norm(said).split(separator: " ").map { String($0) }.filter { word in
            !sameSongWords.contains(word) && !word.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
        }
    }

    /**
     * How far a found title is from the version playing: 0 the same one, 1 ours
     * names a guest or version it does not, 2 it names one ours does not, 3 both.
     */
    static func versionGap(_ song: LyricSong, title: String, artist: String) -> Int {
        func unsaid(_ words: [String], _ by: String) -> Bool {
            let said = Set(norm(by).split(separator: " ").map { String($0) })
            return words.contains { !said.contains($0) }
        }
        let missing = unsaid(versionWords(song.title), title + " " + artist)
        let extra = unsaid(versionWords(title), song.title + " " + song.artist)
        return (missing ? 1 : 0) + (extra ? 2 : 0)
    }

    /** Timed lines that go on after the song has ended: another version's lyrics. */
    static func runsPast(_ got: SongLyrics, _ song: LyricSong) -> Bool {
        guard song.duration > 0,
              let last = got.lines.last(where: { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
        return last.t > song.duration + 2
    }

    private static func durationGap(_ got: SongLyrics, _ song: LyricSong) -> Double {
        song.duration > 0 && got.duration > 0 ? abs(got.duration - song.duration) : 0
    }

    static func rightVersion(_ got: SongLyrics, _ song: LyricSong) -> Bool {
        durationGap(got, song) <= slack && versionGap(song, title: got.title, artist: got.artist) < 3 && !runsPast(got, song)
    }

    /**
     * The best one first: not past the end, timed, the same version, then the
     * nearest length (2 s apart is the same length, as LRCLib counts it). Equal
     * ones keep their order.
     */
    static func bestFirst(_ all: [SongLyrics], _ song: LyricSong) -> [SongLyrics] {
        let ranked: [(rank: [Int], got: SongLyrics)] = all.enumerated().map { pair in
            let got = pair.element
            let rank: [Int] = [
                runsPast(got, song) ? 1 : 0,
                got.synced ? 0 : 1,
                versionGap(song, title: got.title, artist: got.artist),
                Int(durationGap(got, song) / 2),
                pair.offset,
            ]
            return (rank, got)
        }
        return ranked.sorted { $0.rank.lexicographicallyPrecedes($1.rank) }.map { $0.got }
    }

    /** The list to choose from: likeliest first, the same words at the same times once, at most 30. */
    static func versions(_ all: [SongLyrics], _ song: LyricSong) -> [SongLyrics] {
        var seen = Set<String>()
        let once = bestFirst(all, song).filter { got in
            let same = got.lines.filter { !$0.text.isEmpty }.map { "\($0.t.rounded())" + norm($0.text) }
            return seen.insert(same.joined(separator: "|")).inserted
        }
        return Array(once.prefix(30))
    }

    /** A copy saved before versions were told apart, for a song where that matters. */
    static func doubtful(_ got: SongLyrics, _ song: LyricSong) -> Bool {
        !got.own && got.edition < edition && (!versionWords(song.title).isEmpty || runsPast(got, song))
    }

    static func inUse(_ got: SongLyrics, _ now: SongLyrics) -> Bool {
        func words(_ l: SongLyrics) -> [String] { l.lines.map { $0.text }.filter { !$0.isEmpty } }
        return got.source == now.source && got.synced == now.synced && words(got) == words(now)
    }

    // -- where they are kept -------------------------------------------------

    /** A song playing as another service's copy goes by the song that was picked. */
    static func key(id: String, sourceId: String) -> String { sourceId.isEmpty ? id : sourceId }

    /** The ids the server keeps lyrics under. */
    static func validKey(_ key: String) -> Bool {
        key.range(of: "^[A-Za-z0-9_-]{6,64}$", options: .regularExpression) != nil
    }

    // -- reading and writing text --------------------------------------------

    private static func hundredths(_ x: Double) -> Double { (x * 100).rounded() / 100 }

    /** An LRC file to lines. */
    static func parseLrc(_ text: String) -> [LyricLine] {
        var out: [LyricLine] = []
        for raw in text.components(separatedBy: .newlines) {
            let ns = raw as NSString
            let stamps = stamp.matches(in: raw, range: whole(raw))
            guard let last = stamps.last else { continue }
            var words = ns.substring(from: last.range.location + last.range.length).trimmingCharacters(in: .whitespaces)
            if words == "♪" { words = "" }
            for m in stamps {
                let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let sec = Double(ns.substring(with: m.range(at: 2)).replacingOccurrences(of: ":", with: ".")) ?? 0
                out.append(LyricLine(t: hundredths(min * 60 + sec), text: words))
            }
        }
        return out.sorted { $0.t < $1.t }
    }

    /** Lines without times; "[Chorus]" and the like are left out. */
    static func plain(_ text: String) -> [LyricLine] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("[") }
            .map { LyricLine(t: -1, text: $0) }
    }

    /** nil when there are no words at all. */
    private static func result(_ source: String, _ lines: [LyricLine], synced: Bool) -> SongLyrics? {
        if lines.allSatisfy({ $0.text.isEmpty }) { return nil }
        var all = lines
        if synced && all[0].t > 0.3 { all.insert(LyricLine(t: 0, text: ""), at: 0) }
        return SongLyrics(lines: all, synced: synced, source: source)
    }

    /** One LRCLib answer, or nil when it holds no words. */
    static func lrclibItem(_ it: [String: Any]) -> SongLyrics? {
        let timed = result("LRCLib", parseLrc(it["syncedLyrics"] as? String ?? ""), synced: true)
        guard var got = timed ?? result("LRCLib", plain(it["plainLyrics"] as? String ?? ""), synced: false) else { return nil }
        got.title = it["trackName"] as? String ?? ""
        got.artist = it["artistName"] as? String ?? ""
        got.album = it["albumName"] as? String ?? ""
        got.duration = (it["duration"] as? NSNumber)?.doubleValue ?? 0
        return got
    }

    /** Lyrics the user wrote or pasted: LRC when lines carry times, else plain. */
    static func fromText(_ text: String) -> Result<SongLyrics, LyricsTextError> {
        func timed(_ line: String) -> Bool { stamp.firstMatch(in: line, range: whole(line))?.range.location == 0 }
        let rows = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            .enumerated()
            .map { (number: $0.offset + 1, text: $0.element.trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.text.isEmpty }
        let got: SongLyrics?
        if rows.contains(where: { timed($0.text) }) {
            // "[ar:...]" and the like are an LRC file's own notes.
            if let bad = rows.first(where: { !timed($0.text) && $0.text.range(of: #"^\[[a-zA-Z#]+:.*\]$"#, options: .regularExpression) == nil }) {
                return .failure(LyricsTextError(message: "Line \(bad.number) has no time. Start every line with one, like [01:08.40], or leave them all out."))
            }
            got = result("You", parseLrc(text), synced: true)
        } else {
            got = result("You", rows.map { LyricLine(t: -1, text: $0.text) }, synced: false)
        }
        guard let written = got else { return .failure(LyricsTextError(message: "Write at least one line of lyrics.")) }
        return .success(written)
    }

    /** The lines as the editor shows them: LRC when they are timed. */
    static func editorText(_ from: SongLyrics) -> String {
        from.lines.enumerated()
            // The empty line at the start is the lookup's own, not the user's.
            .filter { !$0.element.text.isEmpty || (from.synced && $0.offset > 0) }
            .map { (from.synced ? lrcTime($0.element.t) + " " : "") + $0.element.text }
            .joined(separator: "\n")
    }

    private static func lrcTime(_ t: Double) -> String {
        let c = Int((t * 100).rounded())
        return String(format: "[%02ld:%02ld.%02ld]", c / 6000, c / 100 % 60, c % 100)
    }

    /**
     * The lines moved `by` seconds more. The unmoved ones stay in `base`, so
     * moving back is exact even when lines were held at the song's start.
     */
    static func shifted(_ got: SongLyrics, by: Double) -> SongLyrics {
        var out = got
        let base = got.base ?? got.lines
        let total = hundredths(got.shift + by)
        out.lines = base.map { (line: LyricLine) -> LyricLine in
            // The empty line at the very start holds the place before the first words.
            if line.t <= 0 && line.text.isEmpty { return line }
            return LyricLine(t: max(0, hundredths(line.t + total)), text: line.text)
        }
        out.shift = total
        out.base = total == 0 ? nil : base
        return out
    }

    /** "+0.75 s" between Earlier and Later; "Timing" when nothing is moved. */
    static func shiftLabel(_ seconds: Double) -> String {
        if abs(seconds) < 0.005 { return "Timing" }
        return (seconds > 0 ? "+" : "\u{2212}") + String(format: "%.2f s", abs(seconds))
    }

    static func credit(_ got: SongLyrics) -> String {
        if got.source == "You" { return "Your own lyrics" }
        return (got.synced ? "Synced lyrics" : "Lyrics") + " from " + got.source + (got.own ? ", your choice" : "")
    }
}
