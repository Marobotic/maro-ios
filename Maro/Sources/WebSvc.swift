import Foundation
import WebKit

/**
 * Apple Music ("am") and Anghami ("ang") on this phone, as on the desktop
 * (jukebox-windows websvc.rs; the contract is Jukebox/plans/apple-music-anghami.md).
 *
 * Signed in per device, like YouTube Music (YtmDevice): the service's own web
 * player in a persistent web view store of its own, where the session stays.
 * Nothing is copied out of it: every read runs inside the signed-in page
 * through the shared reader script (`window.__jbsvc`, served at
 * /cache/websvc/<am|ang>.js, the last good copy kept on the phone, a bundled
 * one as the fallback) and hands back plain JSON. Their songs play as their
 * YouTube twin; their own (DRM) audio is never used.
 *
 * One hidden web view per service stays on the web player for the app's life,
 * and `callAsyncJavaScript` awaits each reader call's promise.
 */
@MainActor
final class WebSvc: NSObject, WKNavigationDelegate {
    static let am = WebSvc(key: "am", name: "Apple Music", home: "https://music.apple.com/us/browse", host: "music.apple.com",
                           cookie: ("media-user-token", "music.apple.com"), liked: "Favorite Songs",
                           storeId: UUID(uuidString: "3B1E5C2A-7D40-4E8B-9A61-0C5F2D7A1E01")!)
    static let ang = WebSvc(key: "ang", name: "Anghami", home: "https://play.anghami.com/", host: "play.anghami.com",
                            cookie: nil, liked: "Likes",
                            storeId: UUID(uuidString: "3B1E5C2A-7D40-4E8B-9A61-0C5F2D7A1E02")!)
    static let all: [WebSvc] = [am, ang]

    static func get(_ key: String) -> WebSvc? { all.first { $0.key == key } }

    static func isService(_ key: String) -> Bool { key == "am" || key == "ang" }

    /**
     * Both web players are desktop pages (MusicKit's full player is not on
     * the phone site), so both views say they are Safari on a Mac.
     */
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    let key: String
    let name: String
    let home: URL
    let host: String
    /** The cookie that marks a sign-in (its name and domain; its value is never read). Anghami's is not known yet. */
    let cookie: (name: String, domain: String)?
    /** What the service calls its liked list (`__liked__`). */
    let liked: String
    /** The persistent store the sign-in page and the reader share. */
    let store: WKWebsiteDataStore

    private var reader: WKWebView?
    private var loading: [CheckedContinuation<Void, Never>] = []
    private var code = ""
    private var codeAt: Date = .distantPast

    private init(key: String, name: String, home: String, host: String, cookie: (String, String)?, liked: String, storeId: UUID) {
        self.key = key
        self.name = name
        self.home = URL(string: home)!
        self.host = host
        self.cookie = cookie.map { (name: $0.0, domain: $0.1) }
        self.liked = liked
        store = WKWebsiteDataStore(forIdentifier: storeId)
        super.init()
    }

    // -- who is signed in: a note on this phone, never the session itself ----

    private var prefix: String { "websvc." + key + "." }

    var signedIn: Bool { UserDefaults.standard.bool(forKey: prefix + "signed") }
    /** The service stopped accepting this phone's sign-in: Settings says so. */
    var lost: Bool { UserDefaults.standard.bool(forKey: prefix + "lost") }
    private var who: String { UserDefaults.standard.string(forKey: prefix + "name") ?? "" }
    private var planRaw: String { UserDefaults.standard.string(forKey: prefix + "plan") ?? "" }

    /** The account line in Settings. */
    var identity: String { !signedIn ? "" : who.isEmpty ? "Signed in on this iPhone" : who }

    /** "Apple Music" / "none" say nothing a tag should repeat. */
    var plan: String {
        switch planRaw {
        case "none": return "No subscription"
        case name: return "Subscribed"
        default: return planRaw
        }
    }

    private func keep(signed: Bool, lost: Bool, name: String = "", plan: String = "") {
        let d = UserDefaults.standard
        d.set(signed, forKey: prefix + "signed")
        d.set(lost, forKey: prefix + "lost")
        d.set(name, forKey: prefix + "name")
        d.set(plan, forKey: prefix + "plan")
    }

    /** The sign-in page finished: remember it, then read who it is. */
    func signedInNow() async {
        keep(signed: true, lost: false)
        _ = try? await check()
    }

    /** Signed out on this phone: the note, the reader page and every bit of the store. */
    func signOut() async {
        keep(signed: false, lost: false)
        reader?.stopLoading()
        reader?.navigationDelegate = nil
        reader = nil
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    /** The service said this phone is signed out. */
    func markLost() { keep(signed: false, lost: true) }

    /** Whether the store holds the cookie that marks a sign-in; nil when this service has none known. */
    func cookieSays() async -> Bool? {
        guard let cookie else { return nil }
        let all = await store.httpCookieStore.allCookies()
        return all.contains { c in
            c.name == cookie.name && !c.value.isEmpty && c.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == cookie.domain
                && (c.expiresDate.map { $0 > Date() } ?? true)
        }
    }

    /**
     * Is the sign-in still good? false only when the service says so: a page
     * still loading, or a dropped line, throws and never signs anyone out.
     */
    func check() async throws -> Bool {
        var me: JSON = [:]
        // MusicKit loads a moment after the page, and me() says "no" until then.
        for attempt in 0..<5 {
            me = (try await call("me", [], seconds: 40) as? JSON) ?? [:]
            if me.bool("signedIn") { break }
            if attempt < 4 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
        }
        if me.bool("signedIn") {
            keep(signed: true, lost: false, name: me.str("name"), plan: me.str("plan"))
            return true
        }
        // The cookie still there: the page was slow, not signed out.
        if await cookieSays() == true { throw Failure(why: "its web player has not loaded the sign-in yet") }
        return false
    }

    // -- the reader script ----------------------------------------------------

    struct Failure: Error { let why: String }

    /** A reader script, not an error page or half a download. */
    static func isReader(_ text: String) -> Bool { WebSvcIds.isReader(text) }

    private var codeFile: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("websvc", isDirectory: true)
        return dir.appendingPathComponent(key + ".js")
    }

    /** The server's reader (asked every 6 hours), else the last good copy here, else the bundled one. */
    private func readerCode() async -> String {
        if !code.isEmpty && Date().timeIntervalSince(codeAt) < 6 * 3600 { return code }
        var fresh = ""
        if let url = URL(string: MaroClient.base + "/websvc/" + key + ".js") {
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let text = String(data: data, encoding: .utf8), Self.isReader(text) {
                fresh = text
            }
        }
        if !fresh.isEmpty {
            try? FileManager.default.createDirectory(at: codeFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(fresh.utf8).write(to: codeFile, options: .atomic)
            code = fresh
            codeAt = Date()
            return code
        }
        // Asked again in ten minutes.
        let kept = (try? String(contentsOf: codeFile, encoding: .utf8)).flatMap { Self.isReader($0) ? $0 : nil }
        let bundled = Bundle.main.url(forResource: key, withExtension: "js")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }.flatMap { Self.isReader($0) ? $0 : nil }
        code = kept ?? bundled ?? ""
        codeAt = Date().addingTimeInterval(-6 * 3600 + 600)
        return code
    }

    /** A number for one reader text, so a page open for weeks takes a new one. */
    private static func version(_ code: String) -> Int {
        var h: UInt32 = 5381
        for b in code.utf8 { h = (h &* 33) ^ UInt32(b) }
        return Int(h)
    }

    // -- the hidden page ------------------------------------------------------

    /** The reader page, made once, on the web player; waits until it has loaded. */
    private func page() async -> WKWebView {
        if let reader, reader.url?.host == host, !reader.isLoading { return reader }
        let view: WKWebView
        if let reader {
            view = reader
        } else {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = store
            view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
            view.customUserAgent = Self.userAgent
            view.navigationDelegate = self
            reader = view
        }
        if view.url?.host != host && !view.isLoading { view.load(URLRequest(url: home)) }
        if view.isLoading || view.url?.host != host {
            await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
                loading.append(k)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    self?.loaded()
                }
            }
        }
        return view
    }

    private func loaded() {
        let waiting = loading
        loading = []
        for k in waiting { k.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === reader else { return }
        loaded()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === reader else { return }
        loaded()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === reader else { return }
        loaded()
    }

    // -- calls into the page ----------------------------------------------------

    /** One reader call in the hidden page: its answer as JSON (JSON, [Any], or nil). */
    func call(_ method: String, _ args: [Any], seconds: Double) async throws -> Any? {
        let view = await page()
        do {
            return try await run(in: view, method, args, seconds: seconds)
        } catch let f as Failure where f.why == "elsewhere" {
            // The page moved on under it: once more, on the web player.
            view.load(URLRequest(url: home))
            _ = await page()
            return try await run(in: view, method, args, seconds: seconds)
        }
    }

    /**
     * One reader call in `view` (the hidden page, or the sign-in page asking
     * me()). The reader goes in first when the page has none or an older one;
     * the answer comes back as a JSON string, so nothing but plain data
     * crosses. Tokens never leave the page: the reader returns none.
     */
    func run(in view: WKWebView, _ method: String, _ args: [Any], seconds: Double) async throws -> Any? {
        let code = await readerCode()
        if code.isEmpty { throw Failure(why: "its reader could not be loaded") }
        let body = """
        if (location.hostname !== host) throw new Error("elsewhere");
        if (!window.__jbsvc || window.__jbver !== ver) {
        \(code)
        window.__jbver = ver;
        }
        const value = await window.__jbsvc[method](...args);
        return JSON.stringify(value === undefined ? null : value);
        """
        let arguments: [String: Any] = ["host": host, "ver": Self.version(code), "method": method, "args": args]
        let text: String = try await withCheckedThrowingContinuation { (k: CheckedContinuation<String, Error>) in
            let once = Once()
            view.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                switch result {
                case .success(let value): once.finish(k, .success((value as? String) ?? "null"))
                case .failure(let error): once.finish(k, .failure(Failure(why: Self.scrub(Self.message(error)))))
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                once.finish(k, .failure(Failure(why: "it took too long")))
            }
        }
        if text == "null" { return nil }
        return JSONText.parse(Data(text.utf8))
    }

    /** The page's own error text, from WebKit's wrapping of it. */
    private static func message(_ error: Error) -> String {
        let ns = error as NSError
        if let m = ns.userInfo["WKJavaScriptExceptionMessage"] as? String { return m.replacingOccurrences(of: "Error: ", with: "") }
        return ns.localizedDescription
    }

    /** A page's error, safe to log: short, with anything that could be a token cut. */
    static func scrub(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let re = try? NSRegularExpression(pattern: "[A-Za-z0-9_\\-+/=.%]{24,}") else { return String(line.prefix(160)) }
        let ns = line as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let piece = ns.substring(with: m.range)
            // An address's path is kept: it names the call that failed.
            out += piece.hasPrefix("/v1/") && !piece.contains("..") ? String(piece.prefix(60)) : "\u{2026}"
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return String(out.prefix(160))
    }

    /** The first answer wins: the page's, or the time limit's. */
    private final class Once {
        private let lock = NSLock()
        private var done = false
        func finish(_ k: CheckedContinuation<String, Error>, _ result: Result<String, Error>) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { k.resume(with: result) }
        }
    }

    // -- what the app asks for ----------------------------------------------------

    /** The service's playlists as library rows (the snapshot's shape), the liked list first. */
    func playlists() async throws -> [JSON] {
        let v = try await call("playlists", [], seconds: 45)
        return Self.playlistRows(key: key, liked: liked, (v as? [Any]) ?? [])
    }

    func tracks(_ playlistId: String) async throws -> [Track] {
        guard signedIn else { throw Failure(why: "\(name) is not signed in on this iPhone") }
        let v = try await call("tracks", [playlistId], seconds: 180)
        return Self.readTracks(key: key, (v as? [Any]) ?? [])
    }

    func search(_ q: String, limit: Int = 20) async throws -> [Track] {
        let v = try await call("search", [q, limit], seconds: 12)
        return Self.readTracks(key: key, (v as? [Any]) ?? [])
    }

    /** A pasted link: its kind, its name, its songs. */
    func resolve(_ url: String) async throws -> (kind: String, name: String, tracks: [Track]) {
        guard signedIn else { throw Failure(why: "Sign in to \(name) (Settings > Accounts) to open its links") }
        let v = (try await call("resolve", [url], seconds: 60) as? JSON) ?? [:]
        return (v.str("kind"), v.str("name"), Self.readTracks(key: key, v.arr("tracks") ?? []))
    }

    // -- reading what the page answers -------------------------------------------------
    //
    // The rules are in WebSvcIds (MenuLogic.swift, Foundation only), where the tests reach them.

    /** The reader's songs, as Tracks. */
    static func readTracks(key: String, _ rows: [Any]) -> [Track] {
        WebSvcIds.songRows(key, rows).map { Track.from($0) }
    }

    /** The reader's playlists as library rows: the liked list first, under the service's own name for it. */
    static func playlistRows(key: String, liked: String, _ rows: [Any]) -> [JSON] {
        WebSvcIds.playlistRows(key, rows)
    }
}
