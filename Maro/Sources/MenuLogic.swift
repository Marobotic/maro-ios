import Foundation

/**
 * The song menu's and Song prep's rules with no app around them (Foundation
 * only, so the test target builds them): the four qualities, what a stored
 * copy meets, every quality of one song with why it can't be played or kept,
 * and where an undone queue row goes back.
 */
enum SongQuality {
    struct Row {
        let tier: String
        let label: String
        /** The rate it stands for, for "256 saving 42%". */
        let kbps: Int
        /** A copy within 10 of this already plays at it (the desktop's ceiling). */
        let ceiling: Int
    }

    /** The desktop's QUALITIES: best first. */
    static let all: [Row] = [
        Row(tier: "max", label: "Very high  \u{B7}  up to 256 kbps", kbps: 256, ceiling: 210),
        Row(tier: "high", label: "High  \u{B7}  ~160 kbps", kbps: 160, ceiling: 170),
        Row(tier: "normal", label: "Normal  \u{B7}  ~128 kbps", kbps: 128, ceiling: 130),
        Row(tier: "low", label: "Low  \u{B7}  ~64 kbps", kbps: 64, ceiling: 70),
    ]

    static func name(_ tier: String) -> String {
        switch tier {
        case "max", "spotify": return "Very high"
        case "high": return "High"
        case "normal": return "Normal"
        case "low": return "Low"
        default: return ""
        }
    }

    static func rank(_ tier: String) -> Int { ["low", "normal", "high", "max"].firstIndex(of: tier) ?? -1 }

    static func kbps(_ tier: String) -> Int { all.first { $0.tier == tier }?.kbps ?? 256 }

    /** The best quality a copy measuring `kbps` already plays at (the desktop's good_enough); "" when not known. */
    static func meets(_ kbps: Int) -> String {
        guard kbps > 0 else { return "" }
        return all.first { kbps + 10 >= $0.ceiling }?.tier ?? ""
    }

    /** The Quality screen's head: how the song is stored here. `kbps` nil: not stored; 0: rate not known. */
    static func storedLine(checking: Bool, kbps: Int?) -> String {
        if checking { return "Checking this phone\u{2026}" }
        guard let kbps else { return "Not on this phone yet" }
        let met = name(meets(kbps))
        return "On this phone" + (kbps > 0 ? " at \(kbps) kbps" : "") + (met.isEmpty ? "" : "  \u{B7}  " + met)
    }

    /** "256 saving 42%", "256 waiting to save". */
    static func savingText(_ kbps: Int, queued: Bool, done: Int64, total: Int64) -> String {
        if queued { return "\(kbps) waiting to save" }
        let pct = total > 0 ? min(100, Int(Double(done) / Double(total) * 100)) : 0
        return "\(kbps) saving \(pct)%"
    }

    /**
     * The playing song's bitrate line, the desktop's: "129 kbps · getting 320",
     * or "129 kbps · 256 saving 42%" while a higher copy chosen for it is on its
     * way. `getting` is the rate being switched to, `savingKbps` the chosen
     * copy's and `saving` its text; 0 is none.
     */
    static func bitrateLine(_ kbps: Int, getting: Int, savingKbps: Int, saving: String) -> String {
        if savingKbps > kbps + 8 { return "\(kbps) kbps \u{B7} \(saving)" }
        if getting > kbps { return "\(kbps) kbps \u{B7} getting \(getting)" }
        return "\(kbps) kbps"
    }
}

/** One of the server's stored copies, measured. */
struct ServerCopy: Equatable {
    let kbps: Int
    let bytes: Int64
}

/** One quality of a song in Song prep; `whyPlay` / `whySave` say why not, "" when it can. */
struct PrepOption: Equatable, Identifiable {
    let id: String
    let group: String
    let label: String
    var detail = ""
    var whyPlay = ""
    var whySave = ""
    var have = false
}

/** What Song prep knows about one song; `options` lists every quality this phone can reach. */
struct PrepFacts {
    /** The server's copies by quality; nil when it could not be asked (`serverWhy` says why). */
    var server: [String: ServerCopy]?
    var serverWhy = ""
    /** The copy on this phone: nil when there is none, 0 when its rate is not known. */
    var phoneKbps: Int?
    var phoneByHand = false
    /** The copy on this phone is SoundCloud's, not YouTube's. */
    var phoneIsSoundCloud = false
    var youtubeId = ""
    /** Why YouTube no longer has it, "" while it does. */
    var youtubeGone = ""
    var spotifySignedIn = false
    /** "" when not known: never refused on a guess. */
    var spotifyPlan = ""
    var isSoundCloud = false
    var goPlus = false

    private func have(_ kbps: Int) -> Bool {
        guard let mine = phoneKbps, mine > 0, kbps > 0 else { return false }
        return mine + 8 >= kbps
    }

    var options: [PrepOption] {
        var out: [PrepOption] = []
        // The server's stored copies, measured.
        for q in SongQuality.all {
            guard let c = server?[q.tier] else { continue }
            let mb = String(format: "%.1f", Double(c.bytes) / 1_000_000)
            out.append(PrepOption(id: "server:" + q.tier, group: "server",
                                  label: "Server  \u{B7}  " + SongQuality.name(q.tier),
                                  detail: "\(c.kbps) kbps measured  \u{B7}  \(mb) MB",
                                  have: !phoneIsSoundCloud && have(c.kbps)))
        }
        if out.isEmpty {
            let why = server == nil ? serverWhy : "Not stored on the server yet"
            out.append(PrepOption(id: "server", group: "server", label: "Server", whyPlay: why, whySave: why))
        }
        // The copy on this phone.
        if let kbps = phoneKbps {
            let rate = kbps > 0 ? "\(kbps) kbps" : "rate not known"
            out.append(PrepOption(id: "phone", group: "phone", label: "This phone",
                                  detail: rate + "  \u{B7}  " + (phoneByHand ? "saved by you" : "kept from playing"),
                                  have: true))
        } else {
            let why = "Not on this phone yet"
            out.append(PrepOption(id: "phone", group: "phone", label: "This phone", whyPlay: why, whySave: why))
        }
        // The services. YouTube here is the guest stream: this phone has no Premium one.
        var yt = ""
        if !youtubeGone.isEmpty {
            yt = "YouTube removed it: " + youtubeGone
        } else if youtubeId.isEmpty {
            yt = "No YouTube copy of it known yet"
        }
        out.append(PrepOption(id: "ytm:normal", group: "service", label: "YouTube Music", detail: "~128 kbps",
                              whyPlay: yt, whySave: yt, have: !phoneIsSoundCloud && have(128)))
        var spot = ""
        if !spotifySignedIn {
            spot = "Sign in to Spotify with Premium for 320 kbps"
        } else if spotifyPlan == "Free" {
            spot = "Needs Spotify Premium (Free streams 160 kbps)"
        }
        out.append(PrepOption(id: "spotify", group: "service", label: "Spotify", detail: "320 kbps", whyPlay: spot,
                              whySave: "Spotify's audio can't be kept on a phone; keep the YouTube copy instead"))
        let sc = isSoundCloud ? "" : "Not a SoundCloud song"
        out.append(PrepOption(id: "sc", group: "service", label: goPlus ? "SoundCloud Go+" : "SoundCloud",
                              detail: goPlus ? "160 kbps AAC" : "~96 kbps", whyPlay: sc, whySave: sc,
                              have: phoneIsSoundCloud && phoneKbps != nil))
        return out
    }
}

/**
 * What the song menu knows about one song (Maro: "make the context menu
 * actually SMART"): every entry shows from these, never from a fixed list.
 * SongMenu.swift draws it; the rules live here so the test target checks them.
 */
struct SongMenuFacts {
    var source = ""
    var liked = false
    /** In the queue the user is looking at. */
    var queued = false
    /** The playing row itself. */
    var current = false
    /** Already right after the playing row. */
    var next = false
    var onPhone = false
    var artist = false
    var album = false
    /** The song has a cover key the server can choose again. */
    var art = false
    var fixingArt = false
    var signedIn = true
    /** A YouTube copy is already known (its video id), before any lookup. */
    var youtubeKnown = false
    var spotifySignedIn = false
    /** Service key -> the song's own page there; nil while still looking. A search link is never in here. */
    var links: [String: String]?

    enum Next: Equatable { case hidden, add, move }

    /** Hidden for the playing row and the one already next; a queued song moves up instead of being copied. */
    var playNext: Next { current || next ? .hidden : queued ? .move : .add }
    var addToQueue: Bool { !queued }
    var checking: Bool { links == nil }

    /** A YouTube copy: known, found, not there (false) or still looking (nil). */
    var youtube: Bool? {
        if youtubeKnown || source == "ytm" { return true }
        return links.map { $0["ytm"] != nil }
    }

    /** Spotify's radio for a Spotify song, YouTube Music's from any YouTube copy. */
    var radio: Bool? { source == "spotify" && spotifySignedIn ? true : youtube }

    /**
     * Quality only when there is a real choice: the four qualities come from
     * a YouTube copy; a SoundCloud song has the one it streams.
     */
    var quality: Bool? { source == "sc" ? false : youtube }

    /** The services with a real copy, in the given order; nil while still looking. */
    func found(_ services: [String]) -> [String]? {
        links.map { l in services.filter { l[$0] != nil } }
    }
}

enum QueueUndo {
    /**
     * Put a removed row back at its place. `current` is the playing row: one
     * that comes back at or above it pushes it down; the playing row itself
     * coming back (`wasCurrent`, nothing playing since) is the playing row again.
     */
    static func putBack<T>(_ item: T, at index: Int, into queue: inout [T], current: inout Int, wasCurrent: Bool) {
        let at = min(max(index, 0), queue.count)
        queue.insert(item, at: at)
        if current < 0 {
            if wasCurrent { current = at }
        } else if at <= current {
            current += 1
        }
    }
}

/**
 * Apple Music ("am") and Anghami ("ang") ids and pages, as every Jukebox app
 * reads them (plans/apple-music-anghami.md; the desktop's websvc.rs). Ids are
 * prefixed and `[A-Za-z0-9_-]` only: `am-<catalogId>`, `am-l-<libraryId>` (an
 * upload only its owner has), `ang-<songId>`.
 */
enum WebSvcIds {
    static let keys = ["am", "ang"]

    static func validId(_ key: String, _ id: String) -> Bool {
        guard id.hasPrefix(key + "-") else { return false }
        let rest = id.dropFirst(key.count + 1)
        guard !rest.isEmpty, rest != "undefined", rest.count <= 60 else { return false }
        return rest.unicodeScalars.allSatisfy { c in
            (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 90) || (c.value >= 97 && c.value <= 122) || c == "_" || c == "-"
        }
    }

    /** The song's page on its service; "" for an upload only its owner has, or not one of theirs. */
    static func songUrl(_ id: String) -> String {
        if id.hasPrefix("am-l-") { return "" }
        if validId("am", id) { return "https://music.apple.com/us/song/" + id.dropFirst(3) }
        if validId("ang", id) { return "https://play.anghami.com/song/" + id.dropFirst(4) }
        return ""
    }

    /** The name each service gives its liked list (`__liked__`). */
    static func likedName(_ key: String) -> String { key == "am" ? "Favorite Songs" : "Likes" }

    private static func text(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    private static func number(_ v: Any?) -> Double {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)) { return d }
        return 0
    }

    private static func https(_ u: String) -> String { u.hasPrefix("https://") ? u : "" }

    /**
     * The reader's songs as the agreed Track shape (the snapshot's keys). The
     * page is another company's: only rows of that shape come in, only https
     * pictures, a twin only when it is a YouTube id, and the page's own link
     * is never taken (the song's page is made from its id).
     */
    static func songRows(_ key: String, _ rows: [Any]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for item in rows {
            guard let x = item as? [String: Any] else { continue }
            let id = text(x["id"]), title = text(x["title"])
            guard validId(key, id), !title.isEmpty else { continue }
            let video = text(x["videoId"])
            let seconds = number(x["duration"])
            var row: [String: Any] = [
                "source": key, "id": id, "title": title,
                "artist": text(x["artist"]), "album": text(x["album"]),
                "duration": seconds.isFinite && seconds > 0 ? seconds : 0,
                "art": https(text(x["art"])),
                "videoId": video.count == 11 ? video : "",
            ]
            let isrc = text(x["isrc"])
            if !isrc.isEmpty { row["isrc"] = isrc }
            let url = songUrl(id)
            if !url.isEmpty { row["url"] = url }
            out.append(row)
        }
        return out
    }

    /** The reader's playlists as library rows: the liked list first, under the service's own name for it. */
    static func playlistRows(_ key: String, _ rows: [Any]) -> [[String: Any]] {
        var liked: [[String: Any]] = [], rest: [[String: Any]] = []
        for item in rows {
            guard let p = item as? [String: Any] else { continue }
            let id = text(p["id"])
            if id.isEmpty { continue }
            let isLiked = id == "__liked__"
            let name = isLiked ? likedName(key) : text(p["name"])
            let owner = text(p["owner"])
            var row: [String: Any] = [
                "source": key, "id": id, "name": name.isEmpty ? "Playlist" : name,
                "count": max(0, Int(number(p["count"]))),
                "art": https(text(p["art"])),
                "owner": owner.isEmpty ? "You" : owner, "browsable": true,
            ]
            if isLiked {
                row["liked"] = true
                liked.append(row)
            } else {
                rest.append(row)
            }
        }
        return liked + rest
    }

    /** A reader script, not an error page or half a download. */
    static func isReader(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.utf8.count < 512 << 10 && text.contains("window.__jbsvc") && !t.hasPrefix("<") && t.hasSuffix(";")
    }

    /** The song's own page on `key` from a search there: the first result `same` calls the same recording; "" when none (never a search link). */
    static func pageFromSearch(_ key: String, ids: [String], same: (Int) -> Bool) -> String {
        for (i, id) in ids.enumerated() where validId(key, id) && same(i) {
            return songUrl(id)
        }
        return ""
    }

    /** The service a pasted link belongs to ("am", "ang"), or "". */
    static func linkService(_ text: String) -> String {
        guard let host = URL(string: text.trimmingCharacters(in: .whitespaces))?.host?.lowercased() else { return "" }
        if host == "music.apple.com" || host.hasSuffix(".music.apple.com") { return "am" }
        if host == "play.anghami.com" || host == "anghami.com" || host.hasSuffix(".anghami.com") { return "ang" }
        return ""
    }
}
