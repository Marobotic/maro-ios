import Foundation

extension Track {
    var lyricSong: LyricSong { LyricSong(title: title, artist: artist, album: album, duration: duration) }
    /** The id its lyrics are kept under on the server. */
    var lyricsKey: String { LyricsLogic.key(id: id, sourceId: sourceId) }
}

/** Lyrics as the server and the desktop engine send them (the rules are in LyricsLogic.swift). */
extension SongLyrics {
    static func from(_ trackId: String, _ o: JSON?) -> SongLyrics? {
        guard let arr = o?.arr("lines"), let o else { return nil }
        let raw = lineList(arr)
        let lines = o.bool("synced") ? raw : withoutPageText(raw)
        var out = SongLyrics(trackId: trackId, lines: lines, synced: o.bool("synced") && !lines.isEmpty, source: o.str("source"))
        out.own = o.bool("own")
        out.edition = o.int("v")
        out.title = o.str("title")
        out.artist = o.str("artist")
        out.album = o.str("album")
        out.duration = o.double("duration")
        out.shift = o.double("shift")
        out.base = o.arr("base").map { lineList($0) }
        return out
    }

    private static func lineList(_ arr: [Any]) -> [LyricLine] {
        arr.compactMap { $0 as? JSON }.map { LyricLine(t: $0.double("t", -1), text: $0.str("text")) }
    }

    /** As the server keeps them. */
    var json: JSON {
        func list(_ all: [LyricLine]) -> [JSON] { all.map { ["t": $0.t, "text": $0.text] as JSON } }
        var o: JSON = ["synced": synced, "source": source, "lines": list(lines), "own": own]
        if !title.isEmpty { o["title"] = title }
        if !artist.isEmpty { o["artist"] = artist }
        if !album.isEmpty { o["album"] = album }
        if duration > 0 { o["duration"] = duration }
        if let base {
            o["base"] = list(base)
            o["shift"] = shift
        }
        return o
    }

    private static func matches(_ pattern: String, _ text: String, caseless: Bool = false) -> Bool {
        guard let re = try? NSRegularExpression(pattern: pattern, options: caseless ? [.caseInsensitive] : []) else { return false }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static let alsoLike = "You might also like"

    /**
     * Plain lyrics scraped from a Genius page carry the page's own text:
     * "19 Contributors", "Translations" and the languages, "<Title> Lyrics"
     * (and a "... Read More" blurb) glued before the first line, "You might
     * also like" between lines and "<N>Embed" after the last. Only those go;
     * a header is only taken off when it starts with the contributors count.
     * (Android's Lyrics.kt withoutPageText, line for line.)
     */
    static func withoutPageText(_ lines: [LyricLine]) -> [LyricLine] {
        if lines.isEmpty { return lines }
        var out = lines
        if matches(#"^\d+\s*Contributors?"#, out[0].text.trimmingCharacters(in: .whitespaces), caseless: true) {
            // The header block: the contributors line, any Translations /
            // "<Title> Lyrics" / "Read More" lines right after it.
            var i = 0
            var first = true
            while i < out.count && i < 4 {
                let t = out[i].text.trimmingCharacters(in: .whitespaces)
                let header = first || matches(#"^Translations?(?=\p{Lu}|\s|$)"#, t) || t.hasSuffix(" Lyrics") || t.hasSuffix("Read More")
                if !header { break }
                first = false
                // Real words glued after "... Lyrics" stay as the first line.
                var rest = ""
                if let at = t.range(of: "Lyrics", options: .backwards) {
                    rest = String(t[at.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
                if !rest.isEmpty && !rest.hasSuffix("Read More") {
                    out[i] = LyricLine(t: out[i].t, text: rest)
                    i += 1
                    break
                }
                out.remove(at: i)
            }
        }
        // "You might also like" on its own line, or glued in front of the next one.
        var cleaned: [LyricLine] = out.compactMap { l in
            let t = l.text.trimmingCharacters(in: .whitespaces)
            if t == alsoLike { return nil }
            if t.hasPrefix(alsoLike) && t.count > alsoLike.count && t[t.index(t.startIndex, offsetBy: alsoLike.count)].isUppercase {
                return LyricLine(t: l.t, text: String(t.dropFirst(alsoLike.count)))
            }
            return l
        }
        // "42Embed" after the last line, alone or glued to it.
        if let lastLine = cleaned.last {
            let last = lastLine.text.trimmingCharacters(in: .whitespaces)
            if matches(#"\d*\s*Embed$"#, last) && (last == "Embed" || matches(#"\dEmbed$"#, last)) {
                let rest = last.replacingOccurrences(of: #"\d*\s*Embed$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                if rest.isEmpty {
                    cleaned.removeLast()
                } else {
                    cleaned[cleaned.count - 1] = LyricLine(t: lastLine.t, text: rest)
                }
            }
        }
        return cleaned
    }
}
