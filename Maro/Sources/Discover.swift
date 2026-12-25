import CryptoKit
import Foundation

/**
 * The Discover tab's sources, asked from this phone itself (no desktop):
 * Discover Weekly and the rest of Spotify's home page through the phone's
 * own Spotify player, Discover Mix and the other mixes from YouTube Music's
 * home page with the phone's YouTube Music session, and song radios from
 * both. The same choices as the desktop's discover.rs.
 *
 * Ids: "sp:pl:<playlist>", "yt:pl:<playlist>", "sp:radio:<track>", "yt:radio:<video>".
 */
struct DiscoverItem: Equatable, Hashable {
    var id = ""
    var service = ""        // "spotify" | "ytm"
    var name = ""
    var sub = ""
    var art = ""

    func toJSON() -> JSON { ["id": id, "service": service, "name": name, "sub": sub, "art": art] }
    static func from(_ o: JSON) -> DiscoverItem {
        DiscoverItem(id: o.str("id"), service: o.str("service"), name: o.str("name"), sub: o.str("sub"), art: o.str("art"))
    }
}

struct DiscoverSection: Equatable, Hashable {
    var key = ""
    var title = ""
    var items: [DiscoverItem] = []
}

// -- YouTube Music, signed in with this phone's session -----------------------

actor YouTubeMusic {
    static let shared = YouTubeMusic()
    // Cookies are set by hand from the phone's one store; this session keeps none of its own.
    private let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config)
    }()
    private static let origin = "https://music.youtube.com"

    /**
     * The session's cookie header: this phone's own YouTube Music sign-in,
     * read from its persistent web view store (YtmDevice, round 2 H).
     */
    private func cookie() -> String { YtmJar.shared.header }

    /**
     * Whether an answer says the session is signed out: YouTube's own
     * tracking params carry logged_in "0" when Google dropped the cookies.
     */
    private static func signedOut(_ json: JSON) -> Bool {
        for service in (json.obj("responseContext")?["serviceTrackingParams"] as? [JSON]) ?? [] {
            for p in (service["params"] as? [JSON]) ?? [] where p.str("key") == "logged_in" {
                return p.str("value") == "0"
            }
        }
        return false
    }

    var signedIn: Bool { !cookie().isEmpty }

    /** Where the chosen channel (a brand account) is kept; "" is the account's own. */
    static let channelKey = "ytmChannel"

    private static func cookieValue(_ cookies: String, _ name: String) -> String {
        for part in cookies.split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if kv.count == 2 && kv[0] == name { return String(kv[1]) }
        }
        return ""
    }

    func call(_ endpoint: String, _ body: JSON, signed: Bool) async throws -> JSON {
        try await call(endpoint, body, signed: signed, retried: false)
    }

    private func call(_ endpoint: String, _ original: JSON, signed: Bool, retried: Bool) async throws -> JSON {
        var body = original
        let d = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: Date())
        let version = String(format: "1.%04d%02d%02d.01.00", d.year ?? 2026, d.month ?? 1, d.day ?? 1)
        let cookies = signed ? cookie() : ""
        var user: JSON = [:]
        let channel = UserDefaults.standard.string(forKey: Self.channelKey) ?? ""
        if !cookies.isEmpty && !channel.isEmpty { user["onBehalfOfUser"] = channel }
        body["context"] = ["client": ["clientName": "WEB_REMIX", "clientVersion": version, "hl": "en"], "user": user]
        var req = URLRequest(url: URL(string: "\(Self.origin)/youtubei/v1/\(endpoint)?alt=json&prettyPrint=false")!, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.httpBody = JSONText.data(body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.origin, forHTTPHeaderField: "Origin")
        req.setValue(Self.origin, forHTTPHeaderField: "X-Origin")
        req.setValue(YouTubeDirect.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        if !cookies.isEmpty { Self.sign(&req, cookies) }
        let (data, resp) = try await http.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if !cookies.isEmpty { await keepCookies(resp) }
        let json = code == 200 ? JSONText.parse(data) as? JSON : nil
        // Turned away (401 / 403 / signed out): the store read again (the
        // keeper may have rotated it), and the call tried once more if the
        // cookies changed.
        if !cookies.isEmpty && !retried && (code == 401 || code == 403 || json.map(Self.signedOut) == true) {
            if await YtmDevice.shared.reread() { return try await call(endpoint, original, signed: signed, retried: true) }
        }
        guard let json else {
            throw YouTubeDirect.Refused(reason: "YouTube Music answered \(code)")
        }
        return json
    }

    /** The session's headers on one request. */
    private static func sign(_ req: inout URLRequest, _ cookies: String) {
        let sid = cookieValue(cookies, "__Secure-3PAPISID").ifEmpty(cookieValue(cookies, "SAPISID"))
        let ts = Int(Date().timeIntervalSince1970)
        let hash = Insecure.SHA1.hash(data: Data("\(ts) \(sid) \(origin)".utf8)).map { String(format: "%02x", $0) }.joined()
        req.setValue(cookies, forHTTPHeaderField: "Cookie")
        req.setValue("SAPISIDHASH \(ts)_\(hash)", forHTTPHeaderField: "Authorization")
        req.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
    }

    /**
     * Every cookie an answer sets goes back into the phone's one store, so the
     * session rotates in one place (round 2 H).
     */
    private func keepCookies(_ resp: URLResponse) async {
        guard let answer = resp as? HTTPURLResponse, let url = answer.url else { return }
        var fields: [String: String] = [:]
        for (k, v) in answer.allHeaderFields { if let k = k as? String, let v = v as? String { fields[k] = v } }
        let fresh = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        if !fresh.isEmpty { await YtmDevice.shared.absorb(fresh) }
    }

    /** The channels behind this Google sign-in (the desktop's ytm.channels); empty when they can't be read. */
    func channels() async -> [YtmChannel] {
        let cookies = cookie()
        guard !cookies.isEmpty, let url = URL(string: Self.origin + "/getAccountSwitcherEndpoint") else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(Self.origin, forHTTPHeaderField: "Origin")
        req.setValue(Self.origin, forHTTPHeaderField: "X-Origin")
        req.setValue(YouTubeDirect.ua, forHTTPHeaderField: "User-Agent")
        Self.sign(&req, cookies)
        guard let (data, resp) = try? await http.data(for: req) else { return [] }
        await keepCookies(resp)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return YtmChannel.list(data)
    }

    private static func text(_ v: JSON?) -> String {
        guard let v else { return "" }
        if let s = v["simpleText"] as? String { return s }
        return ((v["runs"] as? [JSON]) ?? []).map { $0.str("text") }.joined()
    }

    private static func lastThumb(_ v: Any?) -> String { ((v as? [JSON])?.last?.str("url")) ?? "" }

    private static func seconds(_ s: String) -> Double {
        let parts = s.split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count >= 2 else { return 0 }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    private static func pageType(_ run: JSON) -> String {
        run.obj("navigationEndpoint")?.obj("browseEndpoint")?.obj("browseEndpointContextSupportedConfigs")?
            .obj("browseEndpointContextMusicConfig")?.str("pageType") ?? ""
    }

    /** A YouTube Music song row. */
    private static func song(_ id: String, _ title: String, _ byline: [JSON], _ length: String, _ art: String) -> Track {
        var artists: [String] = [], album = "", segment = 0
        for run in byline {
            let t = run.str("text")
            if t.trimmingCharacters(in: .whitespaces) == "\u{2022}" { segment += 1; continue }
            if pageType(run) == "MUSIC_PAGE_TYPE_ALBUM" {
                album = t
            } else if segment == 0 && ![",", "&", ""].contains(t.trimmingCharacters(in: .whitespaces)) {
                artists.append(t)
            }
        }
        var track = Track()
        track.source = "ytm"
        track.id = id
        track.videoId = id
        track.title = title
        track.artist = artists.joined(separator: ", ")
        track.album = album
        track.duration = seconds(length)
        track.artUrl = art
        return track
    }

    /** One row of a playlist page. */
    private static func playlistRow(_ item: JSON) -> Track? {
        guard let r = item.obj("musicResponsiveListItemRenderer") else { return nil }
        let cols = (r["flexColumns"] as? [JSON]) ?? []
        func col(_ i: Int) -> [JSON] {
            (cols[safe: i]?.obj("musicResponsiveListItemFlexColumnRenderer")?.obj("text")?["runs"] as? [JSON]) ?? []
        }
        // The id is looked for where the desktop looks, so a Sync keeps the songs it would.
        var id = r.obj("playlistItemData")?.str("videoId") ?? ""
        if id.isEmpty {
            id = r.obj("overlay")?.obj("musicItemThumbnailOverlayRenderer")?.obj("content")?.obj("musicPlayButtonRenderer")?
                .obj("playNavigationEndpoint")?.obj("watchEndpoint")?.str("videoId") ?? ""
        }
        if id.isEmpty { id = col(0).first?.obj("navigationEndpoint")?.obj("watchEndpoint")?.str("videoId") ?? "" }
        if id.isEmpty { return nil }
        var byline = col(1)
        if let third = col(2).first, pageType(third) == "MUSIC_PAGE_TYPE_ALBUM" { byline += [["text": " \u{2022} "], third] }
        let fixed = ((r["fixedColumns"] as? [JSON])?.first?.obj("musicResponsiveListItemFixedColumnRenderer")?.obj("text"))
        let art = lastThumb(r.obj("thumbnail")?.obj("musicThumbnailRenderer")?.obj("thumbnail")?["thumbnails"])
        return song(id, col(0).first?.str("text") ?? "", byline, text(fixed), art)
    }

    /** A playlist's first page (a mix is one page: 50 to 100 songs). */
    func playlist(_ id: String) async throws -> [Track] {
        // Public home shelves also use YouTube's generated RDCLAK mixes.
        // Those are queue lists, not browseable VL playlists.
        if id.hasPrefix("RDCLAK") { return try await mix(id, videoId: "", signed: false).tracks }
        return try await shelfRows(id).compactMap(Self.playlistRow)
    }

    /**
     * Every song of a playlist (up to 5000, as the desktop reads), for Sync.
     * A later page that does not answer fails the whole read, so part of a
     * list is never saved over all of it.
     */
    func wholePlaylist(_ id: String) async throws -> [Track] {
        if id.hasPrefix("RDCLAK") { return try await playlist(id) }
        var rows = try await shelfRows(id)
        var out = rows.compactMap(Self.playlistRow)
        var token = ListPages.youtubeToken(rows)
        while !token.isEmpty && out.count < 5000 {
            let more = try await call("browse", ["continuation": token], signed: true)
            rows = ListPages.youtubeRows(more)
            guard !rows.isEmpty else { throw YouTubeDirect.Refused(reason: "a page of the playlist came back empty") }
            out += rows.compactMap(Self.playlistRow)
            token = ListPages.youtubeToken(rows)
        }
        return out
    }

    /** The first page of a playlist, as its raw rows. */
    private func shelfRows(_ id: String) async throws -> [JSON] {
        let v = try await call("browse", ["browseId": "VL" + id], signed: true)
        let two = v.obj("contents")?.obj("twoColumnBrowseResultsRenderer")?.obj("secondaryContents")?.obj("sectionListRenderer")?["contents"] as? [JSON]
        let one = (v.obj("contents")?.obj("singleColumnBrowseResultsRenderer")?["tabs"] as? [JSON])?.first?.obj("tabRenderer")?.obj("content")?.obj("sectionListRenderer")?["contents"] as? [JSON]
        return (two ?? one)?.first?.obj("musicPlaylistShelfRenderer")?["contents"] as? [JSON] ?? []
    }

    /** A song's radio: about 50 songs that follow it. Works signed out too. */
    func radio(_ videoId: String) async throws -> [Track] {
        let v = try await call("next", ["videoId": videoId, "playlistId": "RDAMVM" + videoId, "isAudioOnly": true], signed: true)
        return Self.queueSongs(Self.queue(v)?["contents"] as? [JSON] ?? [])
    }

    /**
     * A YouTube Mix (an "RD..." list, as in a pasted watch?v=...&list=RD...
     * link) the way YouTube Music plays it: (its title, its songs).
     */
    func mix(_ list: String, videoId: String, signed: Bool = true) async throws -> (title: String, tracks: [Track]) {
        var body: JSON = ["playlistId": list, "isAudioOnly": true]
        if !videoId.isEmpty { body["videoId"] = videoId }
        let panel = Self.queue(try await call("next", body, signed: signed))
        let title = (panel?["title"] as? String) ?? Self.text(panel?.obj("title"))
        return (title, Self.queueSongs(panel?["contents"] as? [JSON] ?? []))
    }

    private static func queue(_ v: JSON) -> JSON? {
        let tabs = v.obj("contents")?.obj("singleColumnMusicWatchNextResultsRenderer")?.obj("tabbedRenderer")?
            .obj("watchNextTabbedResultsRenderer")?["tabs"] as? [JSON]
        return tabs?.first?.obj("tabRenderer")?.obj("content")?.obj("musicQueueRenderer")?.obj("content")?.obj("playlistPanelRenderer")
    }

    private static func queueSongs(_ panel: [JSON]) -> [Track] {
        panel.compactMap { item in
            guard let r = item.obj("playlistPanelVideoRenderer")
                    ?? item.obj("playlistPanelVideoWrapperRenderer")?.obj("primaryRenderer")?.obj("playlistPanelVideoRenderer"),
                  !r.str("videoId").isEmpty else { return nil }
            return Self.song(r.str("videoId"), Self.text(r.obj("title")), (r.obj("longBylineText")?["runs"] as? [JSON]) ?? [],
                             Self.text(r.obj("lengthText")), Self.lastThumb(r.obj("thumbnail")?["thumbnails"]))
        }
    }

    /**
     * From the home page: the mixes made for this account (Discover Mix, My
     * Supermix, New Release Mix...) and the song radios of "Your daily
     * discover". Each {id, name, sub, art}; a radio's id is its video.
     */
    func home(signed: Bool = true) async throws -> (mixes: [JSON], radios: [JSON], guestSections: [JSON]) {
        var v = try await call("browse", ["browseId": "FEmusic_home"], signed: signed)
        var mixes: [JSON] = [], radios: [JSON] = []
        var guestSections: [JSON] = []
        for _ in 0..<6 {
            let list: JSON? = v.obj("continuationContents")?.obj("sectionListContinuation")
                ?? (v.obj("contents")?.obj("singleColumnBrowseResultsRenderer")?["tabs"] as? [JSON])?.first?
                    .obj("tabRenderer")?.obj("content")?.obj("sectionListRenderer")
            for shelf in (list?["contents"] as? [JSON]) ?? [] {
                guard let c = shelf.obj("musicCarouselShelfRenderer") else { continue }
                let shelfTitle = Self.text(c.obj("header")?.obj("musicCarouselShelfBasicHeaderRenderer")?.obj("title"))
                let title = shelfTitle.lowercased()
                var guestItems: [JSON] = []
                var guestSeen = Set<String>()
                for it in (c["contents"] as? [JSON]) ?? [] {
                    guard let r = it.obj("musicTwoRowItemRenderer")
                            ?? it.obj("musicResponsiveListItemRenderer") else { continue }
                    let nav = r.obj("navigationEndpoint")
                    let art = Self.lastThumb(r.obj("thumbnailRenderer")?.obj("musicThumbnailRenderer")?.obj("thumbnail")?["thumbnails"])
                        .ifEmpty(Self.lastThumb(r.obj("thumbnail")?.obj("musicThumbnailRenderer")?.obj("thumbnail")?["thumbnails"]))
                    let columns = (r["flexColumns"] as? [JSON]) ?? []
                    func column(_ index: Int) -> JSON? {
                        columns[safe: index]?.obj("musicResponsiveListItemFlexColumnRenderer")?.obj("text")
                    }
                    let name = Self.text(r.obj("title") ?? column(0))
                    let sub = Self.text(r.obj("subtitle") ?? column(1))
                    func item(_ id: String) -> JSON { ["id": id, "name": name, "sub": sub, "art": art] }
                    let browse = nav?.obj("browseEndpoint")?.str("browseId") ?? ""
                    if browse.hasPrefix("VLRDTMAK") {
                        let id = String(browse.dropFirst(2))
                        if !mixes.contains(where: { $0.str("id") == id }) { mixes.append(item(id)) }
                    } else if title.contains("discover"), let w = nav?.obj("watchEndpoint"), w.str("playlistId").hasPrefix("RDAMVM") {
                        let vid = w.str("videoId")
                        if !vid.isEmpty && !radios.contains(where: { $0.str("id") == vid }) { radios.append(item(vid)) }
                    }

                    if !signed {
                        let itemId: String
                        if browse.hasPrefix("VL") {
                            itemId = "yt:pl:" + String(browse.dropFirst(2))
                        } else {
                            let watch = nav?.obj("watchEndpoint")
                                ?? r.obj("overlay")?.obj("musicItemThumbnailOverlayRenderer")?.obj("content")?
                                    .obj("musicPlayButtonRenderer")?.obj("playNavigationEndpoint")?.obj("watchEndpoint")
                            let videoId = watch?.str("videoId") ?? ""
                            itemId = videoId.isEmpty ? "" : "yt:radio:" + videoId
                        }
                        if !itemId.isEmpty && guestSeen.insert(itemId).inserted {
                            guestItems.append(["id": itemId, "name": name, "sub": sub, "art": art])
                        }
                    }
                }
                if !signed && !guestItems.isEmpty && !shelfTitle.isEmpty {
                    guestSections.append(["title": shelfTitle, "items": guestItems])
                }
            }
            let token = ((list?["continuations"] as? [JSON])?.first?.obj("nextContinuationData")?.str("continuation")) ?? ""
            if token.isEmpty { break }
            v = try await call("browse", ["continuation": token], signed: signed)
        }
        return (mixes, radios, guestSections)
    }
}

// -- Spotify's home page -------------------------------------------------------

enum SpotifyHome {
    // The web player's "home" query id as of October 2026.
    private static let known = "5fb7da7a03ee2776c0670856609cb85a189a3cecc36cc160b91cde79063b9cf1"
    private static let saved = "spotifyHomeHash"

    /** The current id of query `op` ("home", "fetchPlaylist"...), read from the web player's own script. */
    static func fresh(_ op: String = "home") async -> String? {
        var req = URLRequest(url: URL(string: "https://open.spotify.com/")!, timeoutInterval: 15)
        req.setValue(YouTubeDirect.ua, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return nil }
        let page = String(decoding: data, as: UTF8.self)
        guard let at = page.range(of: "/cdn/build/web-player/web-player."),
              let start = page[..<at.lowerBound].lastIndex(of: "\""),
              let end = page[at.upperBound...].range(of: ".js") else { return nil }
        guard let url = URL(string: String(page[page.index(after: start)..<end.upperBound])),
              let (js, _) = try? await URLSession.shared.data(from: url) else { return nil }
        let script = String(decoding: js, as: UTF8.self)
        guard let key = script.range(of: "\"\(op)\",\"query\",\"") else { return nil }
        let hash = String(script[key.upperBound...].prefix(64))
        return hash.count == 64 && hash.allSatisfy(\.isHexDigit) ? hash : nil
    }

    /** The home page's sections, with a fresh query id once if the kept one is refused. */
    @MainActor
    static func sections() async -> [JSON]? {
        let hash = UserDefaults.standard.string(forKey: saved) ?? known
        if let got = await Spotify.shared.home(hash: hash) { return got }
        guard let new = await fresh(), new != hash else { return nil }
        UserDefaults.standard.set(new, forKey: saved)
        return await Spotify.shared.home(hash: new)
    }
}

// -- pasted Spotify playlists and albums ---------------------------------------

/**
 * Anyone's playlist or album by link, through the web player's own queries
 * (fetchPlaylist, getAlbum): the playlist service only answers for the
 * account's own playlists. A private playlist's link carries a share token
 * (`pt=`), claimed first the way the web player does. As Windows does.
 */
enum SpotifyLinks {
    // The web player's query ids as of October 2026.
    private static let known = [
        "fetchPlaylist": "21ea11a6ac75a5f3e01fd365d29c18e0a4a8b7dc09f89bbb5d73910190c6acaf",
        "getAlbum": "0b6ce3511e1b02e4a40fa95440f992acbe85080eb308af9194322d708fc1914f",
    ]

    /** One query, with a fresh id once if the kept one is refused. */
    @MainActor
    private static func query(_ op: String, _ vars: JSON) async -> JSON? {
        let key = "spotifyQuery_" + op
        let hash = UserDefaults.standard.string(forKey: key) ?? known[op] ?? ""
        if let got = await Spotify.shared.ask("query", ["op": op, "vars": vars, "hash": hash], wait: 60) as? JSON { return got }
        guard let new = await SpotifyHome.fresh(op), new != hash else { return nil }
        UserDefaults.standard.set(new, forKey: key)
        return await Spotify.shared.ask("query", ["op": op, "vars": vars, "hash": new], wait: 60) as? JSON
    }

    /** (its name, up to `limit` songs), or nil when Spotify would not say. */
    @MainActor
    static func open(kind: String, id: String, share: String, limit: Int = 500) async -> (name: String, tracks: [Track])? {
        if kind == "playlist" && !share.isEmpty {
            _ = await Spotify.shared.ask("claim", ["id": id, "token": share], wait: 20)
        }
        let uri = "spotify:\(kind):\(id)"
        var name = ""
        var uris: [String] = []
        while true {
            let offset = uris.count
            let items: [String], total: Int
            if kind == "album" {
                guard let a = await query("getAlbum", ["uri": uri, "locale": "", "offset": offset, "limit": 50])?.obj("albumUnion") else { return nil }
                name = a.str("name")
                let t = a.obj("tracksV2")
                items = ((t?["items"] as? [JSON]) ?? []).map { $0.obj("track")?.str("uri") ?? "" }
                total = (t?["totalCount"] as? Int) ?? 0
            } else {
                guard let p = await query("fetchPlaylist", ["uri": uri, "offset": offset, "limit": 100, "enableWatchFeedEntrypoint": false])?.obj("playlistV2"),
                      p.str("__typename") != "NotFound" else { return nil }
                name = p.str("name")
                let c = p.obj("content")
                items = ((c?["items"] as? [JSON]) ?? []).map { $0.obj("itemV2")?.obj("data")?.str("uri") ?? "" }
                total = (c?["totalCount"] as? Int) ?? 0
            }
            uris += items.filter { $0.hasPrefix("spotify:track:") }
            if items.isEmpty || offset + items.count >= total || uris.count >= limit { break }
        }
        if uris.isEmpty { return (name, []) }
        guard let data = await Spotify.shared.ask("tracks", ["uris": Array(uris.prefix(limit))], wait: 60) as? [JSON] else { return nil }
        return (name, data.map(Spotify.track))
    }
}

// -- kept on the phone ---------------------------------------------------------

/** The page's sources (discover.json) and each opened list's songs (discover/<id>.json), with when. */
final class DiscoverStore: @unchecked Sendable {
    static let shared = DiscoverStore()
    private let dir: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = support.appendingPathComponent("device-cache/discover", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func file(_ id: String) -> URL {
        let name = Insecure.SHA1.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(name + ".json")
    }

    func page() -> JSON? { (try? Data(contentsOf: dir.appendingPathComponent("page.json"))).flatMap { JSONText.parse($0) as? JSON } }

    func savePage(_ page: JSON) { try? JSONText.data(page).write(to: dir.appendingPathComponent("page.json"), options: .atomic) }

    func list(_ id: String) -> (tracks: [Track], at: Double)? {
        guard let data = try? Data(contentsOf: file(id)), let o = JSONText.parse(data) as? JSON else { return nil }
        return (Sync.tracks(o.arr("tracks")), o.double("at"))
    }

    func saveList(_ id: String, _ tracks: [Track]) {
        let o: JSON = ["at": Date().timeIntervalSince1970, "tracks": tracks.map { $0.toJSON() }]
        try? JSONText.data(o).write(to: file(id), options: .atomic)
    }

    func clear() {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        files.forEach { try? FileManager.default.removeItem(at: $0) }
    }
}

enum DiscoverPage {
    /** A list's songs from its service. */
    @MainActor
    static func fetch(_ id: String) async -> [Track]? {
        let parts = id.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3 else { return nil }
        switch (parts[0], parts[1]) {
        case ("sp", "pl"):
            Spotify.shared.start()
            return await Spotify.shared.playlist(parts[2])
        case ("sp", "radio"):
            Spotify.shared.start()
            return await Spotify.shared.radio(parts[2])?.tracks
        case ("yt", "pl"): return try? await YouTubeMusic.shared.playlist(parts[2])
        case ("yt", "radio"): return try? await YouTubeMusic.shared.radio(parts[2])
        default: return nil
        }
    }

    /**
     * The tab's three sections from what the home pages offered and the songs
     * played lately: Discover Weekly (and its YouTube Music counterpart),
     * Radio, and everything else made for the account.
     */
    static func build(_ raw: JSON, recent: [Track], spotify: Bool, ytm: Bool) -> [DiscoverSection] {
        let spSections = spotify ? ((raw.obj("spotify")?.arr("sections") as? [JSON]) ?? []) : []
        let spItems: [(String, JSON)] = spSections.flatMap { sec in ((sec.arr("items") as? [JSON]) ?? []).map { (sec.str("title").lowercased(), $0) } }
        let mixes = ytm ? ((raw.obj("ytm")?.arr("mixes") as? [JSON]) ?? []) : []
        let radios = ytm ? ((raw.obj("ytm")?.arr("radios") as? [JSON]) ?? []) : []
        func sp(_ o: JSON) -> DiscoverItem { DiscoverItem(id: "sp:pl:" + o.str("id"), service: "spotify", name: o.str("name"), sub: o.str("description"), art: o.str("art")) }
        func yt(_ o: JSON, _ kind: String) -> DiscoverItem { DiscoverItem(id: "yt:\(kind):" + o.str("id"), service: "ytm", name: o.str("name"), sub: o.str("sub"), art: o.str("art")) }
        var seen = Set<String>()
        func take(_ list: inout [DiscoverItem], _ it: DiscoverItem) { if seen.insert(it.id).inserted { list.append(it) } }

        var weekly: [DiscoverItem] = []
        if let it = spItems.first(where: { $0.1.str("name") == "Discover Weekly" }) { take(&weekly, sp(it.1)) }
        if let it = mixes.first(where: { $0.str("name") == "Discover Mix" }) { take(&weekly, yt(it, "pl")) }
        for it in spItems where it.1.str("name") == "Release Radar" { take(&weekly, sp(it.1)) }
        if let it = mixes.first(where: { $0.str("name") == "New Release Mix" }) { take(&weekly, yt(it, "pl")) }

        var radio: [DiscoverItem] = []
        var artists = Set<String>()
        for t in recent where radio.count < 4 {
            let artist = (t.artist.split(separator: ",").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            if artist.isEmpty || !artists.insert(artist).inserted { continue }
            let id: String
            if t.source == "spotify" && spotify { id = "sp:radio:" + t.id }
            else if t.source == "ytm" { id = "yt:radio:" + t.id }
            else if !t.videoId.isEmpty { id = "yt:radio:" + t.videoId }
            else { continue }
            take(&radio, DiscoverItem(id: id, service: id.hasPrefix("sp") ? "spotify" : "ytm", name: t.title + " Radio", sub: "Songs like " + t.artist, art: t.artUrl))
        }
        let stations = spItems.filter { $0.0.contains("station") || $0.0.contains("radio") || $0.1.str("name").hasSuffix(" Radio") }.map { sp($0.1) }
        let daily = radios.map { o -> DiscoverItem in var x = yt(o, "radio"); x.name = o.str("name") + " Radio"; return x }
        for i in 0..<max(stations.count, daily.count) {
            for l in [stations, daily] where radio.count < 24 { if let x = l[safe: i] { take(&radio, x) } }
        }

        var more: [DiscoverItem] = []
        for it in spItems where it.1.str("name").hasPrefix("Daily Mix") || it.1.str("name") == "daylist" { take(&more, sp(it.1)) }
        for it in mixes { take(&more, yt(it, "pl")) }
        for it in spItems where it.0.contains("mix") && more.count < 40 { take(&more, sp(it.1)) }

        var sections = [
            DiscoverSection(key: "weekly", title: "Discover Weekly", items: weekly),
            DiscoverSection(key: "radio", title: "Radio", items: radio),
            DiscoverSection(key: "more", title: "Made for you", items: more),
        ]
        if !spotify && !ytm {
            let guest = (raw.obj("ytmGuest")?.arr("sections") as? [JSON]) ?? []
            for (index, section) in guest.enumerated() {
                let items = ((section.arr("items") as? [JSON]) ?? []).compactMap { o -> DiscoverItem? in
                    let id = o.str("id")
                    guard id.hasPrefix("yt:pl:") || id.hasPrefix("yt:radio:") else { return nil }
                    return DiscoverItem(id: id, service: "ytm", name: o.str("name"), sub: o.str("sub"), art: o.str("art"))
                }
                if !items.isEmpty {
                    sections.append(DiscoverSection(key: "guest:\(index):\(section.str("title"))", title: section.str("title"), items: items))
                }
            }
        }
        return sections
    }
}
