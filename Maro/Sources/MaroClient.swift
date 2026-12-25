import Foundation

/** The droplet's view of which songs it can stream: track id -> video id, and the cached videos. */
struct TrackMap {
    let map: [String: String]
    let cached: Set<String>
}

/**
 * Thin HTTP client for the maro droplet, mirrored from the Android app's
 * MaroClient and the desktop plugin's maro_account.py.
 *
 * One URLSession for everything keeps the TLS connection alive between
 * requests: on 4G a fresh handshake costs about half a second.
 */
final class MaroClient: @unchecked Sendable {
    static let base = "https://marobotic.dev/cache"
    static let defaultTimeout: TimeInterval = 8
    static let pollTimeout: TimeInterval = 36

    static func audioURL(_ videoId: String) -> URL {
        URL(string: base + "/audio/" + escape(videoId))!
    }

    /** One exact stored copy ("max.m4a"); the bytes behind it never change. */
    static func audioURL(_ videoId: String, copy: String) -> URL {
        URL(string: base + "/audio/" + escape(videoId) + "?f=" + escape(copy))!
    }

    static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? s
    }

    private let defaults = UserDefaults.standard
    private let lock = NSLock()
    private var _session: String?
    private var _email: String?

    /**
     * Called once when the droplet turns this phone's session away (a
     * password reset signs every device out). Without it the phone kept
     * polling with a dead session, every answer a 401, and showed only
     * itself in the device picker. Set once at start-up.
     */
    var onSessionRejected: (@Sendable () -> Void)?

    let http: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = MaroClient.pollTimeout
        config.httpMaximumConnectionsPerHost = 6
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    var session: String? {
        lock.lock(); defer { lock.unlock() }
        return _session
    }

    var email: String? {
        lock.lock(); defer { lock.unlock() }
        return _email
    }

    /// Make a song the alarm sound in Hourglass, which signs in with this
    /// same account. The server cuts the loudest 30 s from its cached copy.
    /// Returns nil on success, else the reason.
    func hourglassAlarm(songId: String, title: String, artist: String) async -> String? {
        guard let s = session else { return "Sign in first" }
        var req = URLRequest(url: URL(string: MaroClient.base.replacingOccurrences(of: "/cache", with: "") + "/hourglass/api/ringtones/song")!, timeoutInterval: 90)
        req.httpMethod = "POST"
        req.setValue("Bearer \(s)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["song_id": songId, "name": title, "artist": artist])
        guard let got = try? await http.data(for: req) else {
            ConsoleLog.shared.log("MaroClient", "POST /hourglass/api/ringtones/song failed: no connection")
            return "No connection"
        }
        let data = got.0
        let code = (got.1 as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) { return nil }
        ConsoleLog.shared.log("MaroClient", "POST /hourglass/api/ringtones/song HTTP \(code)")
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String ?? "Hourglass answered \(code)"
    }

    init() {
        _session = defaults.string(forKey: "session")
        _email = defaults.string(forKey: "email")
    }

    private func setAuth(_ session: String?, _ email: String?) {
        lock.lock()
        _session = session
        _email = email
        lock.unlock()
        if let session, let email {
            defaults.set(session, forKey: "session")
            defaults.set(email, forKey: "email")
        } else {
            defaults.removeObject(forKey: "session")
            defaults.removeObject(forKey: "email")
        }
    }

    func request(_ url: String, method: String = "GET", timeout: TimeInterval = defaultTimeout) -> URLRequest {
        var req = URLRequest(url: URL(string: url)!, timeoutInterval: timeout)
        req.httpMethod = method
        if url.hasPrefix(Self.base), let s = session { req.setValue("Bearer \(s)", forHTTPHeaderField: "Authorization") }
        return req
    }

    private func call(_ method: String, _ path: String, body: JSON? = nil, timeout: TimeInterval = defaultTimeout) async throws -> JSON {
        var req = request(Self.base + path, method: method, timeout: timeout)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = JSONText.data(body)
        }
        do {
            let (data, resp) = try await http.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if !(200..<300).contains(status) {
                ConsoleLog.shared.log("MaroClient", "\(method) \(path) HTTP \(status)")
            }
            if !path.hasPrefix("/auth/") { checkRejected(req, resp) }
            if data.isEmpty { return [:] }
            return JSONText.parse(data) as? JSON ?? [:]
        } catch {
            ConsoleLog.shared.log("MaroClient", "\(method) \(path) failed: \(error.localizedDescription)")
            throw error
        }
    }

    /**
     * A 401 to the session this request carried: the account signed this
     * phone out. Only the session still in use counts, so a late answer to a
     * request from before a fresh sign-in does not sign that one out again.
     */
    private func checkRejected(_ req: URLRequest, _ resp: URLResponse) {
        guard (resp as? HTTPURLResponse)?.statusCode == 401,
              let sent = req.value(forHTTPHeaderField: "Authorization") else { return }
        lock.lock()
        let current = _session.map { "Bearer \($0)" } == sent
        lock.unlock()
        guard current else { return }
        clearSession()
        onSessionRejected?()
    }

    /** Drop the session but keep the email, to fill in the sign-in screen. */
    private func clearSession() {
        lock.lock()
        _session = nil
        lock.unlock()
        defaults.removeObject(forKey: "session")
    }

    /** Body bytes, or nil when the server answers non-2xx. */
    private func raw(_ req: URLRequest) async -> Data? {
        let path = req.url?.path ?? "request"
        do {
            let result = try await http.data(for: req)
            checkRejected(req, result.1)
            guard let code = (result.1 as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else {
                let code = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
                ConsoleLog.shared.log("MaroClient", "\(req.httpMethod ?? "GET") \(path) HTTP \(code)")
                return nil
            }
            return result.0
        } catch {
            ConsoleLog.shared.log("MaroClient", "\(req.httpMethod ?? "GET") \(path) failed: \(error.localizedDescription)")
            return nil
        }
    }

    /**
     * The engine uploads a track's cover to /covers/<art key> when it resolves
     * it, so the phone asks for the art by the same key the desktop would.
     */
    /** A cover by the droplet's key; `px` > 0 asks for it at about that size (WebP), not whole. */
    func cover(_ key: String, px: Int = 0) async -> Data? {
        var req = request(Self.base + "/covers/" + Self.escape(key) + (px > 0 ? "?px=\(px)" : ""))
        req.setValue("image/*", forHTTPHeaderField: "Accept")
        return await raw(req)
    }

    func coverURL(_ url: String) async -> Data? {
        guard URL(string: url) != nil else { return nil }
        var req = request(url)
        req.setValue("image/*", forHTTPHeaderField: "Accept")
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        return await raw(req)
    }

    /**
     * A song's one cover, as the droplet chose it: the bytes, the master it is
     * filed under (shared by every id of the song) and its version. An old
     * per-id copy comes back with no master. Waits up to ~20 s while the
     * droplet finds a cover it has never had; nil for "not yet" or "none".
     */
    func songCover(_ key: String, query: String) async -> (bytes: Data, master: String, version: Int64)? {
        var req = request(Self.base + "/covers/" + Self.escape(key) + (query.isEmpty ? "" : "?" + query), timeout: 30)
        req.setValue("image/*", forHTTPHeaderField: "Accept")
        let result: (Data, URLResponse)
        do {
            result = try await http.data(for: req)
        } catch {
            ConsoleLog.shared.log("MaroClient", "GET \(req.url?.path ?? "covers") failed: \(error.localizedDescription)")
            return nil
        }
        let (data, resp) = result
        checkRejected(req, resp)
        guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode), !data.isEmpty else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            ConsoleLog.shared.log("MaroClient", "GET \(req.url?.path ?? "covers") HTTP \(code)")
            return nil
        }
        let master = h.value(forHTTPHeaderField: "X-Cover-Master") ?? ""
        let version = Int64(h.value(forHTTPHeaderField: "X-Cover-Version") ?? "") ?? 0
        return (data, master, version)
    }

    /** The master a song's cover is filed under now, without its bytes; "" when it has none yet. */
    func songCoverMaster(_ key: String) async -> String {
        let req = request(Self.base + "/covers/" + Self.escape(key), method: "HEAD")
        guard let (_, resp) = try? await http.data(for: req) else {
            ConsoleLog.shared.log("MaroClient", "HEAD \(req.url?.path ?? "covers") failed")
            return ""
        }
        guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
            ConsoleLog.shared.log("MaroClient", "HEAD \(req.url?.path ?? "covers") HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
            return ""
        }
        return h.value(forHTTPHeaderField: "X-Cover-Master") ?? ""
    }

    /** Fix artwork: the droplet chooses this song's cover again. */
    func refreshCover(_ key: String, hints: JSON) async -> Bool {
        guard let resp = try? await call("POST", "/covers/" + Self.escape(key) + "/refresh", body: hints, timeout: 90) else { return false }
        return resp.bool("ok")
    }

    /** {now, ids, all}: the songs whose cover changed since `since`. */
    func coversChanged(since: Int64) async -> JSON? {
        try? await call("GET", "/covers-changed?since=\(since)")
    }

    /** Lyrics the desktop engine already looked up for this song, or nil. */
    func lyrics(_ key: String) async -> JSON? {
        var req = request(Self.base + "/lyrics/" + Self.escape(key))
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let data = await raw(req) else { return nil }
        return JSONText.parse(data) as? JSON
    }

    /**
     * The user's own lyrics for a song, kept for their account only (`own`):
     * never the copy every listener shares. Whether the server has them now.
     */
    func putOwnLyrics(_ key: String, _ lyrics: SongLyrics) async -> Bool {
        var body = lyrics.json
        body["own"] = true
        body["at"] = Int(Date().timeIntervalSince1970)
        var req = request(Self.base + "/lyrics/" + Self.escape(key), method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = JSONText.data(body)
        return await raw(req) != nil
    }

    /** Drop the user's own: back to automatic. */
    func deleteOwnLyrics(_ key: String) async -> Bool {
        await raw(request(Self.base + "/lyrics/" + Self.escape(key), method: "DELETE")) != nil
    }

    /**
     * LRCLib straight from the phone: the fallback for when the desktop is not
     * there to ask. The engine's own lookup: the full title first, then every
     * upload of the song, keeping the version that is playing.
     */
    func lrclib(_ track: Track) async -> SongLyrics? {
        let song = track.lyricSong
        if let exact = await lrclibGet(song, title: song.title.trimmingCharacters(in: .whitespaces)),
           exact.synced, LyricsLogic.rightVersion(exact, song),
           LyricsLogic.versionGap(song, title: exact.title, artist: exact.artist) == 0 {
            return exact
        }
        let all = await lrclibAll(song) ?? []
        return LyricsLogic.bestFirst(all.filter { LyricsLogic.rightVersion($0, song) }, song).first
    }

    /**
     * The lyrics to choose from: what a search the user typed finds, or with
     * nothing typed every upload of the song. nil when LRCLib could not be asked.
     */
    func lyricsVersions(_ track: Track, query: String) async -> [SongLyrics]? {
        let song = track.lyricSong
        let found: [SongLyrics]?
        if query.isEmpty {
            found = await lrclibAll(song)
        } else {
            found = await lrclibSearch("q=" + Self.escape(query))
        }
        return found.map { LyricsLogic.versions($0, song) }
    }

    private func lrclibJSON(_ path: String) async -> Any? {
        var req = request("https://lrclib.net/api/" + path)
        req.setValue("maro.music (https://marobotic.dev)", forHTTPHeaderField: "User-Agent")
        guard let data = await raw(req) else { return nil }
        return JSONText.parse(data)
    }

    private func lrclibGet(_ song: LyricSong, title: String) async -> SongLyrics? {
        let path = "get?artist_name=\(Self.escape(LyricsLogic.firstArtist(song.artist)))&track_name=\(Self.escape(title))"
            + "&album_name=\(Self.escape(song.album))&duration=\(Int(song.duration))"
        guard let it = await lrclibJSON(path) as? JSON else { return nil }
        return LyricsLogic.lrclibItem(it)
    }

    private func lrclibSearch(_ query: String) async -> [SongLyrics]? {
        guard let arr = await lrclibJSON("search?" + query) as? [Any] else { return nil }
        return arr.compactMap { $0 as? JSON }.compactMap { LyricsLogic.lrclibItem($0) }
    }

    /**
     * Every LRCLib upload of the song. The title is asked for whole and without
     * its brackets: "her (feat. ZVC)" is another song than "her", with other
     * words. nil when nothing could be asked.
     */
    private func lrclibAll(_ song: LyricSong) async -> [SongLyrics]? {
        let full = song.title.trimmingCharacters(in: .whitespaces)
        let short = LyricsLogic.cleanTitle(song.title)
        let artist = "&artist_name=" + Self.escape(LyricsLogic.firstArtist(song.artist))
        async let exact = lrclibGet(song, title: short)
        async let whole = lrclibSearch("track_name=" + Self.escape(full) + artist)
        async let brief = lrclibShort(full == short ? nil : "track_name=" + Self.escape(short) + artist)
        let got = await exact
        let first = await whole
        let second = await brief
        let all = [got].compactMap { $0 } + (first ?? []) + (second ?? [])
        if all.isEmpty && first == nil && second == nil { return nil }
        return all.filter { LyricsLogic.sameName($0, song) }
    }

    /** The second search, only when the title has something to leave out. */
    private func lrclibShort(_ query: String?) async -> [SongLyrics]? {
        guard let query else { return nil }
        return await lrclibSearch(query)
    }

    /** Which tracks the droplet can already stream, or nil when unreachable. */
    /**
     * Which stored copy each song plays as at `tier`: the best at or below it,
     * else the original. Nil when the droplet cannot be reached.
     */
    func variants(_ ids: [String], tier: String) async -> [String: AudioCache.Variant]? {
        guard !ids.isEmpty else { return [:] }
        let path = "/variants?ids=" + Self.escape(ids.prefix(150).joined(separator: ","))
            + "&q=" + Self.escape(tier)
        guard let resp = try? await call("GET", path, timeout: 8) else { return nil }
        var out: [String: AudioCache.Variant] = [:]
        for (id, value) in resp.obj("variants") ?? [:] {
            guard let v = value as? JSON else { continue }
            out[id] = AudioCache.Variant(name: v.str("variant"), kbps: v.int("kbps"),
                                         inTier: v.bool("inTier"), tier: tier, at: 0)
        }
        return out
    }

    /** What the droplet stores of a song, per quality, measured; nil when it could not be asked. */
    func audioTiers(_ videoId: String) async -> [String: ServerCopy]? {
        guard let resp = try? await call("GET", "/audio/" + Self.escape(videoId) + "/tiers", timeout: 8),
              let tiers = resp.obj("tiers") else { return nil }
        var out: [String: ServerCopy] = [:]
        for (tier, value) in tiers {
            if let row = value as? JSON { out[tier] = ServerCopy(kbps: row.int("kbps"), bytes: row.int64("bytes")) }
        }
        return out
    }

    func trackMap() async -> TrackMap? {
        guard let resp = try? await call("GET", "/map", timeout: 15), let map = resp.obj("map") else { return nil }
        var out: [String: String] = [:]
        for (k, _) in map { out[k] = map.str(k) }
        let cached = (resp.arr("cached") ?? []).compactMap { $0 as? String }
        return TrackMap(map: out, cached: Set(cached))
    }

    /**
     * Forgot password: the account server mails a reset link to a page on
     * marobotic.dev (the same answer for any email). nil on success, else the reason.
     */
    func forgotPassword(_ user: String) async -> String? {
        do {
            let resp = try await call("POST", "/auth/forgot", body: ["email": user, "app": "music"], timeout: 20)
            let err = resp.str("error")
            return err.isEmpty ? nil : err
        } catch {
            return "Can't reach the account server. Check your connection."
        }
    }

    func register(_ user: String, _ pass: String) async -> Bool { await authenticate("/auth/register", user, pass) }

    func login(_ user: String, _ pass: String) async -> Bool { await authenticate("/auth/login", user, pass) }

    private func authenticate(_ path: String, _ user: String, _ pass: String) async -> Bool {
        guard let resp = try? await call("POST", path, body: ["email": user, "password": pass]) else { return false }
        let s = resp.str("session")
        if s.isEmpty { return false }
        setAuth(s, user)
        return true
    }

    /**
     * The last snapshot this account pushed: {"kind","at","snapshot"}.
     * Returns nil when the engine has not pushed one yet.
     */
    func sync() async -> JSON? {
        // Without the saved song lists (they have a store of their own, /playlists).
        guard let resp = try? await call("GET", "/sync?lists=0"), !resp.str("kind").isEmpty else { return nil }
        return resp
    }

    func logout() async {
        _ = try? await call("POST", "/auth/logout")
        setAuth(nil, nil)
    }

    func account() async -> JSON? { try? await call("GET", "/account") }

    /** A heart, saved on the droplet, which tells every other device at once. */
    func like(_ track: JSON, liked: Bool) async -> Bool {
        guard let resp = try? await call("POST", "/liked", body: ["track": track, "liked": liked], timeout: 15) else { return false }
        return resp.bool("ok")
    }

    /**
     * The account's Liked list (newest first, [{track, at}]) once it is newer
     * than `after`: a long-poll the droplet answers the moment any device
     * hearts or un-hearts a song. .same when nothing changed; nil offline.
     */
    enum LikedPoll { case list(rev: Int, items: [Any]), same, failed }
    func likedPoll(after: Int, wait: Int) async -> LikedPoll {
        guard let resp = try? await call("GET", "/liked?after=\(after)&wait=\(wait)", timeout: TimeInterval(wait + 30)),
              resp.bool("ok") else { return .failed }
        if resp.bool("same") { return .same }
        return .list(rev: resp.int("rev", 0), items: resp.arr("items") ?? [])
    }

    /**
     * One music service's sealed session on the account, and when it was
     * stored. An empty blob when the account holds none; nil when the droplet
     * could not be asked - the two must not be confused, or a dropped
     * connection would sign the phone out of the service.
     */
    func serviceBlob(_ name: String) async -> (blob: String, at: String)? {
        var req = request(Self.base + "/service/" + Self.escape(name), timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await http.data(for: req) else { return nil }
        checkRejected(req, resp)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let body = JSONText.parse(data) as? JSON ?? [:]
        if code == 404 || body.str("error") == "no stored credential" { return ("", "") }
        guard (200..<300).contains(code) else { return nil }
        return (body.str("blob"), body.str("at"))
    }

    /** Store a sealed session on the account; the time it was stored, or nil. */
    func putServiceBlob(_ name: String, _ blob: String) async -> String? {
        guard let resp = try? await call("PUT", "/service/" + Self.escape(name), body: ["blob": blob, "v": 1], timeout: 20),
              (resp["ok"] as? Bool) == true else { return nil }
        return resp.str("at")
    }

    func deleteServiceBlob(_ name: String) async -> Bool {
        ((try? await call("DELETE", "/service/" + Self.escape(name), timeout: 15))?["ok"] as? Bool) == true
    }

    // -- song lists stored on the account (round 2 B) --

    /**
     * One status-checked call: (HTTP status, body). nil when the droplet
     * could not be asked at all (offline), so "none" and "unreachable" are
     * never confused.
     */
    private func answer(_ method: String, _ path: String, body: JSON? = nil, timeout: TimeInterval = 20) async -> (code: Int, body: JSON)? {
        var req = request(Self.base + path, method: method, timeout: timeout)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = JSONText.data(body)
        }
        do {
            let (data, resp) = try await http.data(for: req)
            checkRejected(req, resp)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            // Never the body: the YouTube Music session's answers carry cookies.
            if !(200..<300).contains(code) && code != 404 {
                ConsoleLog.shared.log("MaroClient", "\(method) \(path.split(separator: "?").first ?? "") HTTP \(code)")
            }
            return (code, JSONText.parse(data) as? JSON ?? [:])
        } catch {
            ConsoleLog.shared.log("MaroClient", "\(method) \(path.split(separator: "?").first ?? "") failed: \(error.localizedDescription)")
            return nil
        }
    }

    // -- listening together (plans/listen-together-api.md) --

    /**
     * One /friends, /social, /jam or /invites call: the answer with ok true,
     * or {ok: false, error, status} with the server's own words (written for
     * people, shown as they are).
     */
    func social(_ method: String, _ path: String, body: JSON? = nil) async -> JSON {
        guard session != nil else { return ["ok": false, "error": "Sign in to your Jukebox account first", "signin": true] }
        guard let got = await answer(method, path, body: body, timeout: 15) else {
            return ["ok": false, "error": "Could not reach the music server"]
        }
        var out = got.body
        if got.code >= 400 || out["ok"] as? Bool == false {
            out["error"] = out.str("error").ifEmpty("The music server answered \(got.code)")
            out["ok"] = false
            out["status"] = got.code
            return out
        }
        out["ok"] = true
        return out
    }

    /**
     * A new profile picture (plans/profiles.md): the image itself as the body
     * of PUT /profile/picture, with the square to keep as fractions
     * (`crop=x,y,size`). The answer as social() shapes it: {ok, profile} or
     * {ok: false, error, status}.
     */
    func putProfilePicture(_ image: Data, contentType: String, crop: (x: Double, y: Double, size: Double)) async -> JSON {
        guard session != nil else { return ["ok": false, "error": "Sign in to your Jukebox account first", "signin": true] }
        let f = { (v: Double) in String(format: "%.5f", min(max(v, 0), 1)) }
        var req = request(Self.base + "/profile/picture?crop=" + f(crop.x) + "," + f(crop.y) + "," + f(max(crop.size, 0.02)),
                          method: "PUT", timeout: 90)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        do {
            let (data, resp) = try await http.upload(for: req, from: image)
            checkRejected(req, resp)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            var out = JSONText.parse(data) as? JSON ?? [:]
            if !(200..<300).contains(code) || out["ok"] as? Bool == false {
                ConsoleLog.shared.log("MaroClient", "PUT /profile/picture HTTP \(code)")
                out["error"] = out.str("error").ifEmpty("The music server answered \(code)")
                out["ok"] = false
                out["status"] = code
                return out
            }
            out["ok"] = true
            return out
        } catch {
            ConsoleLog.shared.log("MaroClient", "PUT /profile/picture failed: \(error.localizedDescription)")
            return ["ok": false, "error": "Could not reach the music server"]
        }
    }

    /** A playlist's stored song list ({tracks, savedAt, snapshotId}) by "source:id", or nil. */
    func savedPlaylist(_ key: String) async -> JSON? {
        guard let got = await answer("GET", "/playlists/" + Self.escape(key)), (200..<300).contains(got.code) else { return nil }
        let entry = got.body.obj("playlist") ?? got.body
        return entry.arr("tracks") == nil ? nil : entry
    }

    /**
     * Store a song list read on this phone, for every device. "newer" when
     * the account already holds a newer copy (read that one), "ok", or nil.
     */
    func putSavedPlaylist(_ key: String, _ entry: JSON) async -> String? {
        guard let got = await answer("PUT", "/playlists/" + Self.escape(key), body: entry, timeout: 60),
              (200..<300).contains(got.code) else { return nil }
        return got.body.str("kept") == "newer" ? "newer" : "ok"
    }

    /** The account's stored lists, without their songs: [{key, count, savedAt, snapshotId}], or nil. */
    func savedPlaylistIndex() async -> [JSON]? {
        guard let got = await answer("GET", "/playlists", timeout: 15), (200..<300).contains(got.code) else { return nil }
        return (got.body.arr("playlists") ?? []).compactMap { $0 as? JSON }
    }

    // -- devices and messages between them (round 2 I) --

    /** PUT /devices/self: this device, its public key, what it holds, its local route. */
    func registerDevice(_ body: JSON) async -> Bool {
        guard let got = await answer("PUT", "/devices/self", body: body, timeout: 15) else { return false }
        return (200..<300).contains(got.code)
    }

    /** GET /devices: {devices:[...], player:{device, playing}, network}, or nil when the server can't say. */
    func devicesDoc() async -> JSON? {
        guard let got = await answer("GET", "/devices", timeout: 15), (200..<300).contains(got.code) else { return nil }
        return got.body
    }

    /** An I.6 envelope straight to one device's relay queue (the server reads only type and from). */
    func relayTo(_ deviceId: String, envelope: JSON) async -> Bool {
        guard let got = await answer("POST", "/relay/to/" + Self.escape(deviceId), body: envelope, timeout: 15) else { return false }
        return (200..<300).contains(got.code) && (got.body["ok"] as? Bool) != false
    }

    // -- finding songs (round 2 J) --

    /** GET /cache/find/<kind>?... ("artist" or "album"); nil when the server can't say. */
    func find(_ kind: String, _ query: [String: String]) async -> JSON? {
        let q = query.sorted { $0.key < $1.key }.map { "\($0.key)=\(Self.escape($0.value))" }.joined(separator: "&")
        guard let got = await answer("GET", "/find/\(kind)?\(q)", timeout: 35), (200..<300).contains(got.code),
              got.body["ok"] as? Bool != false else { return nil }
        return got.body
    }

    // -- account preferences (round 2 D.3) --

    /** {ok, prefs: {preferredSource, ...}, rev, at}, or nil when the droplet could not say. */
    func prefs() async -> JSON? {
        guard let got = await answer("GET", "/prefs", timeout: 15), (200..<300).contains(got.code), got.body.obj("prefs") != nil else { return nil }
        return got.body
    }

    /** Merge a change the user made into the account's preferences; the new doc, or nil. */
    func putPrefs(_ change: JSON, device: String) async -> JSON? {
        guard let got = await answer("PUT", "/prefs", body: ["prefs": change, "device": device], timeout: 15),
              (200..<300).contains(got.code) else { return nil }
        return got.body
    }

    func setPlayback(_ device: String) async -> Bool {
        guard let resp = try? await call("POST", "/account/playback", body: ["device": device]) else { return false }
        return resp.str("playback") == device
    }

    // -- the shared player: one queue, one song, one playhead per account --

    /** The account's shared player, or nil when the droplet is unreachable. */
    func getPlayer() async -> JSON? {
        let resp = try? await call("GET", "/player", timeout: 15)
        // The account preferences' revision rides along (round 2 D.3), for a
        // device that missed the relay's "prefs" message.
        if let rev = resp?["prefsRev"] as? NSNumber { notePrefsRev(rev.intValue) }
        return resp?.obj("player")
    }

    private var _prefsRev = -1

    private func notePrefsRev(_ rev: Int) {
        lock.lock(); _prefsRev = rev; lock.unlock()
    }

    /** The prefs revision the last GET /player named; -1 before any. */
    var prefsRev: Int {
        lock.lock(); defer { lock.unlock() }
        return _prefsRev
    }

    /**
     * Report what this phone plays. The answer carries `player` (and ok false)
     * when the sound has moved to another device in the meantime.
     */
    func putPlayer(_ body: JSON) async -> JSON? {
        let result = try? await call("PUT", "/player", body: body, timeout: 15)
        if result == nil || result?.bool("ok") == false {
            ConsoleLog.shared.log("SharedPlayer", "PUT /player failed")
        }
        return result
    }

    /**
     * The bitrate measured here, once a second while this phone plays (`audio`
     * is Bitrate.body). The answer's status: 409 when another device holds the
     * sound, 0 when there was none. Not logged: it would be a line a second.
     */
    func putPlayerAudio(_ audio: Any, device: String) async -> Int {
        var req = request(Self.base + "/player/audio", method: "PUT", timeout: 5)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = JSONText.data(["device": device, "audio": audio] as JSON)
        guard let (_, resp) = try? await http.data(for: req) else { return 0 }
        checkRejected(req, resp)
        return (resp as? HTTPURLResponse)?.statusCode ?? 0
    }

    /** Move the sound to `device`; the new shared player, or nil. */
    func playerDevice(_ device: String) async -> JSON? {
        (try? await call("POST", "/player/device", body: ["device": device], timeout: 15))?.obj("player")
    }

    /** A press for whichever device plays; `from` takes over if that one is gone. */
    func playerCommand(_ action: String, _ payload: JSON, from: String) async -> Bool {
        guard let resp = try? await call("POST", "/player/command", body: ["action": action, "payload": payload, "from": from]) else {
            ConsoleLog.shared.log("SharedPlayer", "command \(action) failed")
            return false
        }
        let ok = resp.bool("ok")
        if !ok { ConsoleLog.shared.log("SharedPlayer", "command \(action) was refused") }
        return ok
    }

    /**
     * The songs on screen: the droplet fetches the ones it does not hold yet.
     * The body is {songs: [{source, id, videoId, title, artist, duration}]},
     * the shape the desktop, the phones and the web app all send.
     */
    func wantAudio(_ songs: [JSON]) async {
        guard !songs.isEmpty else { return }
        _ = try? await call("POST", "/audio/want", body: ["songs": Array(songs.prefix(30))], timeout: 8)
    }

    /** A song started playing here: the droplet keeps a played song for good. */
    func markPlayed(_ videoId: String) async {
        _ = try? await call("POST", "/played/" + Self.escape(videoId))
    }

    func postAction(_ action: String, _ payload: JSON = [:]) async -> Bool {
        guard let resp = try? await call("POST", "/relay/desktop", body: ["action": action, "payload": payload]) else { return false }
        return resp.bool("ok")
    }

    /**
     * Long-poll the phone queue so now-playing snapshots arrive as the desktop
     * engine emits them. Runs until the task is cancelled or [stop] says so.
     */
    func phonePump(deviceId: String, deviceName: @escaping @Sendable () async -> String, solo: @escaping @Sendable () async -> Bool, stop: @escaping @Sendable () async -> Bool, onEvent: @escaping @Sendable (JSON) async -> Void) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [self] in
            // Carry on after the last message this phone handled, even across a
            // restart: from 0 the backlog replays, and a play command someone
            // sent a few seconds before the restart would start music on launch.
            let seqKey = "relaySeq:\(deviceId)"
            var after = Int64(defaults.integer(forKey: seqKey))
            let q = Self.escape(deviceId)
            while !Task.isCancelled {
                if await stop() { return }
                // Read per poll: a rename reaches the account on the next one.
                let n = Self.escape(await deviceName())
                let alone = await solo() ? 1 : 0
                do {
                    var req = request("\(Self.base)/relay/phone?device=\(q)&name=\(n)&solo=\(alone)&after=\(after)&wait=25", timeout: Self.pollTimeout)
                    req.setValue("application/json", forHTTPHeaderField: "Accept")
                    let (data, resp) = try await http.data(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    checkRejected(req, resp)
                    if code == 401 { return }
                    if (200..<300).contains(code), let body = JSONText.parse(data) as? JSON {
                        for case let msg as JSON in body.arr("messages") ?? [] { await onEvent(msg) }
                        let seq = body.int64("seq", after)
                        if seq != after {
                            after = seq
                            defaults.set(Int(seq), forKey: seqKey)
                        }
                    } else {
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                    }
                } catch {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }
}
