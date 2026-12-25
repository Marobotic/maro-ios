import Foundation

/**
 * Models for the state the engine synchronises to the droplet (/sync snapshot)
 * and the events it pushes to the phone (/relay/phone).
 *
 * Track dicts carry whatever keys the engine set: source, id, sourceId,
 * videoId, title, artist, album, duration, played_at. Every access opts out
 * rather than requiring the key, like org.json's opt* on Android.
 */
typealias JSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func str(_ key: String, _ fallback: String = "") -> String {
        switch self[key] {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return fallback
        }
    }

    func int(_ key: String, _ fallback: Int = 0) -> Int {
        switch self[key] {
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s) ?? fallback
        default: return fallback
        }
    }

    func int64(_ key: String, _ fallback: Int64 = 0) -> Int64 {
        (self[key] as? NSNumber)?.int64Value ?? fallback
    }

    func double(_ key: String, _ fallback: Double = 0) -> Double {
        switch self[key] {
        case let n as NSNumber:
            let v = n.doubleValue
            return v.isNaN ? fallback : v
        case let s as String: return Double(s) ?? fallback
        default: return fallback
        }
    }

    func bool(_ key: String, _ fallback: Bool = false) -> Bool {
        (self[key] as? NSNumber)?.boolValue ?? fallback
    }

    func obj(_ key: String) -> JSON? { self[key] as? JSON }

    func arr(_ key: String) -> [Any]? { self[key] as? [Any] }
}

enum JSONText {
    static func parse(_ data: Data) -> Any? { try? JSONSerialization.jsonObject(with: data) }

    static func object(_ text: String) -> JSON? { parse(Data(text.utf8)) as? JSON }

    static func data(_ value: Any) -> Data {
        // Sorted keys: the same object always gives the same bytes. Unsorted,
        // the Spotify login read back from the account looked changed and
        // the player restarted on a tap, missing the 4 s it gets.
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    static func string(_ value: Any) -> String { String(decoding: data(value), as: UTF8.self) }
}

/**
 * One song is one object: it knows whether its audio is on this phone, so any
 * row can just read `track.saved`. The view model keeps this set in sync with
 * the files on disk (and the songs that map to them) in one place.
 */
enum OnPhoneSongs {
    private static let lock = NSLock()
    private static var ids: Set<String> = []

    static func sync(_ ids: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        self.ids = ids
    }

    static func has(_ track: Track) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return track.trackIds.contains { ids.contains($0) }
    }
}

struct Track: Equatable, Hashable {
    var source = ""
    var id = ""
    var sourceId = ""
    var videoId = ""
    var title = ""
    var artist = ""
    var album = ""
    var artUrl = ""
    var duration: Double = 0
    var playedAt: Int64 = 0
    var viaYoutube = false
    /** YouTube Music's ids for the artist (UC...) and the release (MPREb...), when the row carried them. */
    var artistId = ""
    var albumId = ""
    /** Who put it in a jam's queue (a guest): their id and name, both empty otherwise. */
    var addedById = ""
    var addedBy = ""
    /** The recording's ISRC when its service gives one (Apple Music does): kept for the server's matching. */
    var isrc = ""

    /** One song reaches the panel under several ids; all of them are this song. */
    var trackIds: [String] {
        var out: [String] = []
        if !id.isEmpty { out.append(id) }
        if !videoId.isEmpty && !out.contains(videoId) { out.append(videoId) }
        if !sourceId.isEmpty && !out.contains(sourceId) { out.append(sourceId) }
        return out
    }

    /** The id a cover is filed under (the engine's art store key). */
    var artKey: String { sourceId.ifEmpty(id) }

    /** Whether this song's audio is on this phone right now. */
    var saved: Bool { OnPhoneSongs.has(self) }

    func sameAs(_ other: Track?) -> Bool {
        guard let other else { return false }
        return id == other.id || other.trackIds.contains(id) || trackIds.contains(other.id)
    }

    func with(videoId: String) -> Track {
        var t = self
        t.videoId = videoId
        return t
    }

    func toJSON() -> JSON {
        var o: JSON = [
            "source": source, "id": id, "sourceId": sourceId, "videoId": videoId,
            "title": title, "artist": artist, "album": album, "art": artUrl,
            "duration": duration, "viaYoutube": viaYoutube,
        ]
        if !artistId.isEmpty { o["artistId"] = artistId }
        if !albumId.isEmpty { o["albumId"] = albumId }
        // Kept when this phone hands the queue back (the host's own player).
        if !addedBy.isEmpty { o["addedBy"] = ["id": addedById, "name": addedBy] }
        if !isrc.isEmpty { o["isrc"] = isrc }
        return o
    }

    /** Each artist of "A, B & C" on its own. */
    var artistNames: [String] {
        artist.components(separatedBy: ", ").flatMap { $0.components(separatedBy: " & ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func from(_ o: JSON?) -> Track {
        guard let o else { return Track() }
        return Track(
            source: o.str("source"),
            id: o.str("id"),
            sourceId: o.str("sourceId"),
            videoId: o.str("videoId"),
            title: o.str("title").ifEmpty(o.str("name")),
            artist: o.str("artist").ifEmpty(o.str("author")),
            album: o.str("album"),
            // "artUrl" is what older device caches wrote.
            artUrl: o.str("art").ifEmpty(o.str("artUrl")),
            duration: o.double("duration"),
            playedAt: o.int64("played_at"),
            viaYoutube: o.bool("viaYoutube"),
            artistId: o.str("artistId"),
            albumId: o.str("albumId"),
            addedById: o.obj("addedBy")?.str("id") ?? "",
            addedBy: o.obj("addedBy")?.str("name") ?? "",
            isrc: o.str("isrc")
        )
    }
}

/** One service's line in Settings > Health. */
struct HealthState: Equatable {
    /** "yes", "no", "checking", "offline" or "off" (not signed in). */
    var state = "off"
    var why = ""
}

/** One row of the Playlists tab's library: a section header or a playlist. */
struct LibraryRow: Equatable, Hashable {
    var isHeader = false
    var source = ""
    var label = ""
    var count = 0
    var name = ""
    var id = ""
    var art = ""
    var available = true
    /**
     * The count is still the service's own: no song list is held for this
     * playlist yet (round 2 A/B). Shown as a quiet "syncing" until it lands.
     */
    var syncing = false
}

/**
 * A sign-in under way, shown on the service's own card in Settings > Accounts
 * and nowhere else: nothing covers the screen for it (Maro). Cards are "maro",
 * "spotify", "ytm", "sc", "am", "ang".
 */
struct SignInFlow: Equatable {
    enum Step: Equatable {
        case connecting   // working: Connecting…, Signing out…, reading the playlists
        case page         // the service's own page is open: finish there
        case code         // a code to enter on the service's page (the cloud engine's YouTube Music)
        case failed       // what went wrong, with Try again
        case done         // Connected, for a few seconds
        case password     // the Jukebox card asks for the password, in place
    }
    var step: Step
    /** What the card says: what is going on, what to do, or what went wrong. */
    var detail = ""
    var code = ""
    /** The service's page, to open again. */
    var url = ""
    /** Started by the cloud engine (the "login" relay): the snapshot says when it is through. */
    var engine = false

    var busy: Bool { step == .connecting || step == .page || step == .code }
}

/** A sign-in the engine started for this phone: open the page, or show the code. */
struct LoginPrompt: Equatable {
    var service: String
    var url = ""
    var code = ""
    var error = ""
}

struct Device: Equatable, Hashable {
    var id: String
    var name = ""
    var kind: String
    var connected: Bool
    var isPlayback: Bool
    /** Plays on its own ("this device only"): not part of the shared player. */
    var solo = false
}

/** Progress of a "Download playlist" job, keyed by its playlist id. */
struct DownloadJob: Equatable {
    /** The list's real songs. */
    var total = 0
    /** Fetched and saved by this job. */
    var done = 0
    var failed = 0
    var running = false
    /** Saved on this phone before it started: skipped. */
    var already = 0
    /** Removed by the service: marked, not asked for. */
    var unavailable = 0
    /** How many it set out to fetch. */
    var wanted = 0

    var finished: Bool { !running && total > 0 && already + unavailable + done + failed >= total }
    var fraction: Double { total > 0 ? Double(already + unavailable + done + failed) / Double(total) : 0 }
    /** "Downloading 3/12 · 70 already saved", then "81 saved · 1 unavailable". */
    var label: String {
        if running && total > 0 {
            let left = wanted > 0 ? "Downloading \(done + failed)/\(wanted)" : "Downloading\u{2026}"
            return left + (already > 0 ? " \u{B7} \(already) already saved" : "")
        }
        if !running && total == 0 && failed > 0 { return "Couldn't load the list" }
        guard finished else { return "Preparing download\u{2026}" }
        var out = "Saved \(already + done)"
        if unavailable > 0 { out += " \u{B7} \(unavailable) unavailable" }
        if failed > 0 { out += " \u{B7} \(failed) failed" }
        return out
    }
}

enum PlaybackMode: String {
    case remoteDesktop = "REMOTE_DESKTOP"
    case standalonePhone = "STANDALONE_PHONE"
}

/** Seconds on a monotonic clock, like SystemClock.elapsedRealtime on Android. */
func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

/**
 * Where the playhead is, anchored to a moment on the monotonic clock, so the
 * seek bar can run on its own between updates. Kept out of [UiState]: it
 * changes constantly and only the seek row and lyrics need it.
 */
struct Progress: Equatable {
    var position: Double = 0
    var duration: Double = 0
    var playing = false
    var anchor: Double = 0

    func at(_ now: Double) -> Double {
        let live = playing ? position + (now - anchor) : position
        return duration > 0 ? min(max(live, 0), duration) : max(live, 0)
    }
}

struct UiState: Equatable {
    var signedIn = false
    /**
     * After the Jukebox sign-in (round 2 F): "checking" (the splash, while
     * the account's services are looked at), "pick" ("How do you want to
     * listen?": no service at all), or "in" (the app).
     */
    var listenGate = "checking"
    /**
     * Where each service comes from (round 2 I): "spotify", "ytm", "soundcloud"
     * -> "This device", "From Maro's PC", "Through Maro's PC - online",
     * "On your account", "Not connected"...
     */
    var accountSources: [String: String] = [:]
    /** Services only an unreachable device has (no account copy): "spotify", "sc". */
    var unreachableServices: [String] = []
    /** No lyrics for the song (lookup done) or nothing playing: the Lyrics tab hides (round 2 L). */
    var noLyrics = true
    var email = ""
    var selectedAccount = "maro"
    var busy = false
    var error: String?
    // Music services this phone holds a session for (ServiceSessions), and
    // whether the account's copies are waiting on the password to open them.
    var services: [String] = []
    /** Apple Music and Anghami signed in on this iPhone (WebSvc): its own, never shared. */
    var webServices: Set<String> = []
    /** Sign-ins under way, by card ("maro" and the services): shown in place on Settings > Accounts. */
    var signInFlows: [String: SignInFlow] = [:]
    var devices: [Device] = []
    var playbackTarget = ""
    // This phone's relay id and the name it shows up under.
    var myDeviceId = ""
    var deviceName = ""
    // "Play music on this device only": out of the shared player.
    var solo = false

    // Player (desktop)
    var track: Track?
    var playing = false
    var queueIndex = -1
    var queue: [Track] = []
    var queueName = ""
    var volume = 100
    var `repeat` = "off"
    var shuffle = false
    var origin = ""
    var loadingKey = ""
    var loadingStage = ""

    // Settings
    var quality = "normal"
    /**
     * The copy that is sounding, on whichever device: its video and which
     * stored copy ("max.m4a"; "" is the original).
     */
    var audioVideoId = ""
    var audioCopy = ""
    /** The bitrate, as the device making the sound measures it; nil shows nothing. */
    var audioRate: MeasuredRate?
    /** The rate this phone is about to switch the playing song to (Spotify's, once it connects); 0 none. */
    var gettingKbps = 0
    /** That device's measured kbps per second of the song, 0 where not measured (yet). */
    var audioTimeline: [Int] = []
    /** What the service or the server says the copy is: a label, for its own stats row only. */
    var audioDeclared = 0
    /**
     * How the sounding copy reaches the device playing it: "file" (saved on
     * this phone), "warm asset", "stream", "engine", "download", or "remote"
     * (another device plays it). For the stats panel.
     */
    var audioRoute = ""
    var downloadQuality = "max"
    var savingOffline = true
    var playbackSource = "auto"
    var gateText = ""

    // Collections
    var recent: [Track] = []
    var songs: [Track] = []
    var likedKeys: Set<String> = []
    var likedIds: Set<String> = []
    var library: [LibraryRow] = []
    /** The liked list's length once it has arrived: Liked Songs' count everywhere. */
    var likedTotal: Int?
    var selectedPlaylist: LibraryRow?
    var playlistTracks: [Track] = []
    var playlistLoading = false
    var playlistLoadingMore = false
    var playlistHasMore = false
    var playlistTotal = 0
    var playlistError = ""

    // Discover: Discover Weekly, radio and mixes; an opened one's songs.
    var discover: [DiscoverSection] = []
    var discoverBusy = false
    var discoverOpen: DiscoverItem?
    var discoverTracks: [Track] = []
    var discoverLoading = false
    var discoverAt: Double = 0

    // Phone storage
    var phoneAvailableBytes: Int64 = 0
    var phoneTotalBytes: Int64 = 0
    var phoneMusicBytes: Int64 = 0
    var phoneMusicCount = 0
    var phoneCacheBytes: Int64 = 0
    /** Songs this phone kept on its own as they played (not saved by you): count and size. */
    var phoneKeptCount = 0
    var phoneKeptBytes: Int64 = 0
    /** "Limit for songs on disk" in GB; 0 is unlimited. */
    var songsLimitGb = 0
    var playlistCacheCount = 0
    var artworkCount = 0
    /** Settings > Health: per service ("maro", "spotify", "ytm", "sc") its state and why. */
    var health: [String: HealthState] = [:]
    var artworkProgress: [String: Int] = [:]

    // Connectivity & offline behaviour
    var online = false
    var localAvailable: Set<String> = []
    var downloads: [String: DownloadJob] = [:]

    // Provider sessions observed on the active desktop
    var spotifyConnected = false
    var spotifyApiConnected = false
    var spotifyAccountName = ""

    // Player (this phone)
    var playbackMode: PlaybackMode = .remoteDesktop
    var localTrack: Track?
    var localPlaying = false
    var localQueue: [Track] = []
    var localQueueIndex = -1
    var localQueueName = "Phone queue"
    var localRepeat = "off"
    var localShuffle = false
    var localPreparing = false
    var localError = ""
    /** What is wrong with the song right now (a stall, a refused stream, another source being tried); "" when nothing is. */
    var localTrouble = ""
    /** YouTube songs taken down for good (removed, private), by video id: the reason YouTube gave. */
    var gone: [String: String] = [:]

    // Search
    var searchText = ""
    var searchSource = ""
    var searchResults: [Track] = []
    /** A pasted playlist, album or Mix: its name, and the results play as one list. Empty for a search. */
    var searchLink = ""
    var searching = false

    // View
    var view = Sync.viewQueue
    /** Artist and album pages opened over the tabs, newest last: Back pops one. */
    var pages: [DetailPage] = []
    var settingsOpen = false
    /** Friends and jams, a full page like Settings. */
    var friendsOpen = false
    /** The "?" stats panel. Opened and closed by its button only. */
    var statsOpen = false

    // Status footer
    var statusMsg = ""
    var statusKind = "info"
    /** The Console entry a failure toast opens, 0 for none. */
    var statusEntry = 0
    /** An entry the Console should open on (set by a toast's Details), 0 for none. */
    var consoleFocus = 0

    // A Spotify / YouTube Music sign-in waiting on the user.
    var loginPrompt: LoginPrompt?

    var isCurrent: Bool { track != nil }

    var playlists: [LibraryRow] { library.filter { !$0.isHeader } }

    /** The library's own row for a playlist (a kept copy of a row may be stale). */
    private func liveRow(_ row: LibraryRow) -> LibraryRow? {
        library.first { !$0.isHeader && $0.source == row.source && $0.id == row.id }
    }

    /** Whether the opened playlist is this row, with every one of its songs here. */
    private func openInFull(_ row: LibraryRow) -> Bool {
        guard let open = selectedPlaylist, open.source == row.source, open.id == row.id else { return false }
        return !playlistTracks.isEmpty && !playlistHasMore && !playlistLoading
    }

    /**
     * The one count rule (round 2 A): a playlist's count is the number of
     * songs held for it. Every count on screen goes through here - Library
     * rows, the playlist header, Settings, sorting by size - so they cannot
     * drift apart. The view model keeps each library row's count at its held
     * list's length (Liked: the liked list); an opened list that is all here
     * wins over the row.
     */
    func countFor(_ row: LibraryRow) -> Int {
        if row.source == "liked", let n = likedTotal { return n }
        if openInFull(row) { return playlistTracks.count }
        return liveRow(row)?.count ?? row.count
    }

    /** Whether a row's count is still the service's, its songs not held yet. */
    func isSyncing(_ row: LibraryRow) -> Bool {
        if openInFull(row) { return false }
        return liveRow(row)?.syncing ?? row.syncing
    }

    /** Liked Songs' count, by the same rule. */
    var likedCount: Int {
        countFor(library.first { !$0.isHeader && $0.source == "liked" } ?? LibraryRow(source: "liked"))
    }

    func isLiked(_ t: Track?) -> Bool {
        guard let t, !t.id.isEmpty else { return false }
        if !t.source.isEmpty && likedKeys.contains(t.source + ":" + t.id) { return true }
        return t.trackIds.contains { likedIds.contains($0) }
    }

    /** Why a YouTube Music song can't be played any more, or "" (desktop goneReason). */
    func goneReason(_ t: Track) -> String {
        if t.source == "ytm" { return gone[t.id] ?? "" }
        // A song of another service a playlist download found removed.
        return t.id.isEmpty ? "" : gone["\(t.source):\(t.id)"] ?? ""
    }

    /** Online everything is playable; offline only the songs actually on this phone are. */
    func canPlay(_ t: Track?) -> Bool {
        guard let t, !t.id.isEmpty else { return false }
        if online { return true }
        return t.trackIds.contains { localAvailable.contains($0) }
    }

    /**
     * A queue song the repeat mode will not play, drawn dark (the desktop's
     * .qrow.dk): off skips the songs before the playing one, all skips none,
     * one skips every song but the playing one. Call it on displayState(),
     * whose repeat is this phone's own while it plays.
     */
    func queueSkips(_ index: Int) -> Bool {
        switch self.repeat {
        case "one": return index != queueIndex
        case "all": return false
        default: return index < queueIndex
        }
    }

    func downloadOf(_ row: LibraryRow) -> DownloadJob? { downloads["v3:" + row.source + ":" + row.id] }

    /** The device whose speakers the music comes out of. */
    var playingDeviceId: String {
        if playbackMode == .standalonePhone { return myDeviceId }
        if !playbackTarget.isEmpty && devices.contains(where: { $0.id == playbackTarget && $0.connected }) { return playbackTarget }
        return devices.first { $0.kind == "desktop" && $0.connected }?.id ?? ""
    }

    /**
     * The service the sound is really from: "youtube", "spotify", or "".
     *
     * Not the row's own source. Every copy a phone or the Windows app plays is
     * the droplet's, and the droplet's only audio is YouTube's - so a Spotify
     * song is YouTube's copy of it, and drawing it green said otherwise. Only
     * a desktop playing through Spotify itself reports "spotify".
     */
    var playingService: String {
        if origin == "spotify" || audioRoute == "spotify" { return "spotify" }
        if origin == "sc" || (audioRoute == "soundcloud" && audioVideoId.isEmpty) { return "soundcloud" }
        if !audioVideoId.isEmpty { return "youtube" }
        if ["ytm", "ytm-guest", "offline", "phone", "server", "droplet"].contains(origin) { return "youtube" }
        guard let track else { return "" }
        if track.viaYoutube { return "youtube" }
        if track.source == "spotify" { return "spotify" }
        if track.source == "ytm" { return "youtube" }
        return ""
    }

    /// The one row of `list` that is the song playing. A song can be in a list
    /// twice (a Google playlist often has it so); only the copy at the queue's
    /// place is the one playing, and when the list is not what plays, the first.
    func currentRow(_ list: [Track]) -> Int {
        guard let t = track else { return -1 }
        if list.indices.contains(queueIndex), list[queueIndex].sameAs(t) { return queueIndex }
        return list.firstIndex { $0.sameAs(t) } ?? -1
    }

    var playingDeviceName: String {
        let id = playingDeviceId
        if id == myDeviceId { return deviceName }
        return devices.first { $0.id == id }?.name.ifBlank("Desktop") ?? "Desktop"
    }

    /**
     * What the device picker offers: every device connected right now, this
     * phone first. This phone is always there, even before the account has
     * heard its first poll.
     */
    func pickerDevices() -> [Device] {
        let playing = playingDeviceId
        let others = devices
            .filter { $0.connected && !$0.solo && $0.id != myDeviceId }
            .map { d -> Device in
                var d = d
                d.isPlayback = d.id == playing
                return d
            }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        return [Device(id: myDeviceId, name: deviceName, kind: "phone", connected: true, isPlayback: playing == myDeviceId)] + others
    }

    func displayState() -> UiState {
        guard playbackMode == .standalonePhone else { return self }
        var s = self
        s.track = localTrack
        s.playing = localPlaying
        s.queue = localQueue
        s.queueIndex = localQueueIndex
        s.queueName = localQueueName
        s.repeat = localRepeat
        s.shuffle = localShuffle
        s.origin = "phone"
        // Loading shows just a spinner and "Loading…"; a real problem shows its reason instead.
        s.loadingKey = localPreparing || !localTrouble.isEmpty ? (localTrack?.id ?? "") : ""
        s.loadingStage = localTrouble
        s.gateText = localError
        return s
    }
}

enum Sync {
    static let viewQueue = "queue"
    static let viewLyrics = "lyrics"
    static let viewPlaylists = "playlists"
    static let viewDiscover = "discover"
    static let viewSongs = "songs"
    static let viewRecent = "recent"
    static let viewSearch = "search"
    static let viewTransfers = "transfers"

    static func tracks(_ arr: [Any]?) -> [Track] {
        guard let arr else { return [] }
        return arr.map { Track.from($0 as? JSON) }.filter { !$0.title.isEmpty || !$0.id.isEmpty }
    }

    static func likedKeys(_ arr: [Any]?) -> Set<String> {
        guard let arr else { return [] }
        var out = Set<String>()
        for case let t as JSON in arr {
            let src = t.str("source"), id = t.str("id")
            if !src.isEmpty && !id.isEmpty { out.insert("\(src):\(id)") }
        }
        return out
    }

    /**
     * The library's folding sections after Liked Songs, in the desktop's
     * order (LIB_SECTIONS): the account's own playlists are "Jukebox".
     */
    static let librarySections: [(key: String, label: String)] = [
        ("local", "Jukebox"), ("spotify", "Spotify"), ("ytm", "YouTube Music"),
        ("sc", "SoundCloud"), ("am", "Apple Music"), ("ang", "Anghami"),
    ]

    /**
     * Flatten the library dict {"liked":[...],"local":[...],"spotify":[...],
     * "ytm":[...], "sc":[...], "am":[...], "ang":[...]} into header rows +
     * playlist rows: Liked, then librarySections.
     */
    static func library(_ dict: JSON?) -> [LibraryRow] {
        guard let dict else { return [] }
        var out: [LibraryRow] = []
        // One row per playlist (round 2 A): an older writer listed YouTube's
        // "Liked Music" twice and sent its counts as strings ("9").
        var seen = Set<String>()
        func group(_ key: String, _ label: String) {
            guard let entries = dict.arr(key), !entries.isEmpty else { return }
            var rows: [LibraryRow] = []
            for case let e as JSON in entries {
                let row = LibraryRow(
                    source: e.str("source", key),
                    label: e.str("name", e.str("label")),
                    count: max(0, e.int("count", Int(e.double("count")))),
                    name: e.str("name"),
                    id: e.str("id"),
                    art: e.str("art", e.str("cover")),
                    available: e.bool("available", true)
                )
                var keys = [row.source + ":" + row.id.ifEmpty(row.name.lowercased())]
                if row.source == "ytm" && (row.id == "LM" || row.name.lowercased() == "liked music") { keys.append("ytm:liked-music") }
                if keys.contains(where: { seen.contains($0) }) { continue }
                for k in keys { seen.insert(k) }
                rows.append(row)
            }
            guard !rows.isEmpty else { return }
            out.append(LibraryRow(isHeader: true, source: key, label: label, count: rows.count))
            out += rows
        }
        group("liked", "Liked")
        for section in librarySections { group(section.key, section.label) }
        return out
    }

    /**
     * The service playlists saved on the account, tracks and all
     * ({"source:id": {"tracks": [...]}} in the snapshot). Kept as raw JSON:
     * thousands of tracks are only parsed for the one playlist opened.
     */
    static func savedPlaylists(_ dict: JSON?) -> [String: JSON] {
        guard let dict else { return [:] }
        var out: [String: JSON] = [:]
        for (key, value) in dict {
            if let entry = value as? JSON, entry.arr("tracks") != nil { out[key] = entry }
        }
        return out
    }
}

/** Parse helpers for the /relay/phone events. */
enum Relay {
    static func trackFromNowPlaying(_ p: JSON?) -> Track {
        guard let p else { return Track() }
        return Track(
            source: p.str("source"),
            id: p.str("id"),
            sourceId: p.str("sourceId"),
            videoId: p.str("videoId"),
            title: p.str("title"),
            artist: p.str("artist"),
            album: p.str("album"),
            duration: p.double("duration")
        )
    }
}
