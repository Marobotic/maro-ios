import AVFoundation
import Foundation
import os
import SwiftUI
import UIKit

private let log = RLogger(category: "MaroPlay")

/** Consecutive can't-play songs before the queue stops instead of skipping forever. */
private let skipStreakMax = 6

/** Songs asked for at once while downloading a playlist (bounds the engine's busy threads). */
private let downloadBatch = 4

/** After a clear, adopt an empty account queue for this long instead of holding the old one. */
private let queueClearWindow: Double = 10 * 60

private let audioExtensions: Set<String> = ["m4a", "mp3", "ogg", "webm", "aac", "flac", "opus"]

/** Why the phone asked the engine to put a song on the droplet. */
private enum Purpose {
    case play(tag: Int)
    case warm
    case save
    /** One track of a "Download playlist" job: map it, upload it, copy it to the phone. */
    case download(key: String)
}

private struct Pending {
    let track: Track
    let purpose: Purpose
}

/** One downloaded track finished: [ready] uploads exist on the droplet, [track] is what to save. */
private struct Downloaded {
    let ready: Bool
    let track: Track
    /** The engine's reason when it could not (a removed video says so). */
    var error = ""
}

func sleep(seconds: Double) async {
    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
}

@MainActor
final class MaroViewModel: ObservableObject, PhonePlayerEvents {
    let client = MaroClient()
    let deviceCache = DeviceCache()
    private let prefs = UserDefaults.standard

    /** "Play music on this device only": out of the shared player (see there). */
    private var solo = UserDefaults.standard.bool(forKey: "playSolo")

    @Published var state = UiState() {
        didSet { stateChanged(from: oldValue) }
    }

    /** Lyrics for the song on screen (this phone's, or the desktop's when it is the remote). */
    @Published private(set) var lyrics = SongLyrics() {
        // Round 2 L: no lyrics once the lookup is done (or nothing playing) hides the Lyrics tab.
        didSet {
            let none = !lyrics.loading && lyrics.lines.isEmpty
            if state.noLyrics != none { state.noLyrics = none }
        }
    }

    /** The playhead, apart from [state]: only the seek row and lyrics read it. */
    @Published private(set) var progress = Progress()

    /** Bumped to open the full-screen view (the launch route's "jam"). */
    @Published private(set) var jamRequest = 0

    private var lyricsMem: [String: SongLyrics] = [:]
    private var lyricsOrder: [String] = []
    private var lyricsTask: Task<Void, Never>?

    /** The song whose "Change lyrics" page is open; it stays on it when the next one starts. */
    @Published var lyricsPage: Track?
    /** Earlier / Later presses not saved yet, in seconds: shown at once, saved as one move. */
    @Published private(set) var pendingShift: Double = 0
    private var shiftTrack: Track?
    private var shiftTask: Task<Void, Never>?

    private var phoneId = ""
    private var pump: Task<Void, Never>?
    private var pumpStop = false
    private var syncTask: Task<Void, Never>?
    private var lastSyncAt = ""
    // Service playlists saved on the account ("source:id" -> entry with its
    // tracks): opened straight from here, with no desktop to ask.
    private var savedPlaylists: [String: JSON] = [:]
    /**
     * Every liked song, from the account's snapshot (the list the hearts come
     * from). The Liked playlist is drawn from this: asked page by page, it
     * came from the cloud engine's own copy, which had fallen behind, and
     * stopped at its first 50.
     */
    private var likedTracks: [Track] = []
    /**
     * The change the toast on screen reports, while it can still be undone.
     * `commit` runs once the toast has gone: a playlist edit is only sent
     * then, and a removed download's files only deleted then, so Undo has
     * nothing to ask of anyone and cannot fail.
     */
    struct ToastUndo {
        let id: Int
        let commit: () -> Void
        let undo: () -> Void
    }
    @Published private(set) var toastUndo: ToastUndo?
    private var toastUndoId = 0
    /** Playlists deleted here: not drawn again from a snapshot older than the deletion. */
    private var deletedPlaylists: Set<String> = []
    /** Playlist edits go out one after another: a row's index counts on the edit before it. */
    private var playlistEdits: Task<Void, Never>?
    /**
     * Until when (uptime) songs skip Spotify: it just failed to start one
     * (a connection dying on the way from Wi-Fi to 4G, or Spotify refusing
     * keys). Meanwhile they play from YouTube at once instead of each one
     * waiting for Spotify to fail again.
     */
    private var spotifyRestUntil: Double = 0
    private static let spotifyRest: Double = 180
    /** A stand-in copy may differ from the song by this much (or 4 %), no more: else it is another recording. */
    private static let copySlack: Double = 8
    /**
     * Stored copies' real lengths by video id (the server's bytes over its
     * measured rate; kept across starts, a video's length never changes), and
     * saved files' by "file:<path>" (this run only).
     */
    private lazy var copySeconds: [String: Double] = (prefs.dictionary(forKey: "copySeconds") as? [String: Double]) ?? [:]
    /** How many wrong copies this song (its tag) refused: two other ways, then it is skipped. */
    private var copyRefusedTag = 0
    private var copyRefusals = 0

    // Which YouTube video plays each track, and what the droplet and phone hold.
    private var trackMap: [String: String] = [:]
    var serverCached: Set<String> = []
    private var serverMapLoaded = false
    var localFiles: [String: URL] = [:]
    /** Every song played here, kept in the caches folder (the system may reclaim it). */
    var keptFiles: [String: URL] = [:]
    private var trackMapSave: Task<Void, Never>?

    private var pending: [String: Pending] = [:]
    private var warmAsked: [String: Double] = [:]
    private var phonePlayer: PhonePlayer?
    private var nowPlaying: NowPlaying?
    var playTag = 0
    private var retriedTag = 0
    private var tapAt: Double = 0
    var playRoute = ""
    /** Why the next song starts: a tap, the last one ending, a skip. For the playback log. */
    private var playReason = "tap"
    /** The YouTube id the sounding copy is of ("" for SoundCloud and Spotify streams). */
    private var playVideoId = ""
    /** Mid-song recoveries of the current play, and where the next start resumes (-1: not a resume). */
    private var resumeTag = 0
    private var resumeTries = 0
    private var resumingAt: Double = -1
    /**
     * Until when (uptime) YouTube is not asked for streams on this phone: it
     * refused one (HTTP 403 past the first seconds), so songs go to the
     * server's copy instead of starting and dying at 0:12. A new network
     * clears it.
     */
    private var youtubeRefusedUntil: Double = 0
    /** The song that last really started, for "stopped for another song". */
    private var lastPlaying: Track?
    private var loggedTag = 0
    private var saveTask: Task<Void, Never>?
    private var playWhenLoaded: String?
    private var failStreak = 0
    /** The last play that really started (onStarted), for the start watchdog. */
    private var startedTag = 0
    /** A Spotify song using its verified YouTube stand-in while the player connects. */
    private var spotifyStandIn: (track: Track, tag: Int)? {
        didSet {
            // shortcut: if Spotify never connects this stays until the next song.
            let kbps = spotifyStandIn == nil ? 0 : 320
            if state.gettingKbps != kbps { state.gettingKbps = kbps }
        }
    }
    private var spotifyHandoffAllowedTag = 0
    private var spotifyHandoffAttemptedTag = 0
    private var spotifyHandoffActiveTag = 0
    private var spotifyHandoffTrack: Track?
    private var spotifyHandoffWasPlaying = false
    private let network = NetworkWatch()

    // When the user last cleared the queue, so an empty account snapshot can
    // be adopted instead of the merge guard holding onto the old songs.
    private var queueClearedAt: Double = -.infinity

    // Whether the phone has played anything yet. The playback queue on disk
    // is only written once it is: until then, an empty file would shadow the
    // account queue when the phone switches to standalone.
    private var localDirty = false
    private var localQueueOnDisk = false
    private var localQueueSave: Task<Void, Never>?

    // One track finished uploading per element, consumed by the playlist download.
    private var downloadInbox: [Downloaded] = []

    /** Where the queue window last sent to the desktop starts; its indices are relative to it. */
    private var reportedOffset = 0
    private var pendingSeek: Double = 0

    private var artFetched: Set<String> = []

    /** Friends and jams (Together.swift); this view model plays a jam's music as a guest. */
    private(set) lazy var together: Together = {
        let t = Together(client: client)
        t.vm = self
        return t
    }()

    /** Your own profile and anyone's profile page (Profiles.swift), drawn over the app. */
    private(set) lazy var profiles: Profiles = {
        let p = Profiles(client: client)
        p.vm = self
        p.together = together
        return p
    }()

    private var phone: PhonePlayer {
        if let phonePlayer { return phonePlayer }
        let p = PhonePlayer(events: self)
        p.nowTrack = { [weak self] in self?.state.localTrack }
        p.volume = Float(state.volume) / 100
        phonePlayer = p
        nowPlaying = NowPlaying(.init(
            play: { [weak self] in self?.phonePlayer?.play() },
            pause: { [weak self] in self?.phonePlayer?.pause() },
            toggle: { [weak self] in self?.playPause() },
            next: { [weak self] in self?.next() },
            previous: { [weak self] in self?.previous() },
            seek: { [weak self] in self?.seek($0) }
        ))
        return p
    }

    private var isPhone: Bool { state.playbackMode == .standalonePhone }

    init() {
        state.gone = UserDefaults.standard.dictionary(forKey: "goneSongs") as? [String: String] ?? [:]
        AudioCache.session = { [client] in client.session }
        // Every log line goes to the server as it happens (RemoteLog).
        RemoteLog.shared.session = { [client] in client.session }
        let logDevice = deviceId()
        RemoteLog.shared.device = { logDevice }
        ConsoleLog.shared.info("App", "Started (Omp.phoneName) · iOS (UIDevice.current.systemVersion)")
        client.onSessionRejected = { [weak self] in Task { @MainActor in self?.sessionRejected() } }
        AudioCache.client = client
        AudioCache.tier = { [weak self] in self?.state.quality ?? "max" }
        ArtLoader.shared.client = client
        PageStore.client = client
        // Sign in once, every device works (round 2 I): this phone's link to the others.
        DeviceLink.shared.client = client
        DeviceLink.shared.host = self
        DeviceLink.shared.deviceId = deviceId()
        DeviceLink.shared.deviceName = Omp.phoneName
        // This phone's own YouTube Music session: restored, read, kept fresh (round 2 H).
        Task { await YtmDevice.shared.start() }
        // Apple Music and Anghami signed in on this phone: read soon after
        // start, then every 4 hours, as the desktop's websvc::start.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 40_000_000_000)
            while !Task.isCancelled {
                guard let self else { return }
                for svc in WebSvc.all where svc.signedIn { await self.syncWeb(svc) }
                try? await Task.sleep(nanoseconds: 4 * 3600 * 1_000_000_000)
            }
        }
        // Covers changed on the account (Fix artwork on another device, a
        // song's first proper cover): checked now and every two minutes.
        Task.detached(priority: .utility) {
            while !Task.isCancelled {
                await ArtLoader.shared.syncChanges()
                try? await Task.sleep(nanoseconds: 120_000_000_000)
            }
        }
        Omp.customPhoneName = prefs.string(forKey: "deviceName") ?? ""
        var s = UiState()
        s.myDeviceId = deviceId()
        s.deviceName = Omp.phoneName
        s.signedIn = client.session != nil
        s.email = client.email ?? ""
        s.selectedAccount = prefs.string(forKey: "selectedAccount") ?? "maro"
        s.playbackMode = solo || prefs.string(forKey: "playbackMode") == PlaybackMode.standalonePhone.rawValue ? .standalonePhone : .remoteDesktop
        s.solo = solo
        s.savingOffline = prefs.object(forKey: "savingOffline") as? Bool ?? true
        s.songsLimitGb = prefs.integer(forKey: "songsLimitGb")
        s.webServices = Set(WebSvc.all.filter(\.signedIn).map(\.key))
        // The account's preferred source as last read (the account's copy wins once it answers).
        s.playbackSource = prefs.string(forKey: "preferredSource") ?? "auto"
        // Into the app at once when this phone already went in once; else the
        // splash until the account's services are known (round 2 F).
        s.listenGate = prefs.bool(forKey: "listenIn") ? "in" : "checking"
        state = s
        applyLaunchRoute()
        Task {
            await loadDeviceState()
            await restoreSnapshot()
            publishLocalAvailable()
            if state.signedIn {
                ensurePhonePump()
                Task { await refreshServices(); await decideListenGate() }
                gateDeadline()
                await pullAccount()
                await pullSync()
                await syncPlayer()
                await together.signedIn()
                await refreshTrackMap()
                await sleep(seconds: 1.5)
                await pullAccount()
            }
        }
        ensureRateTicker()
        startConnectivityWatch()
        network.onChange = { [weak self] old, new in self?.networkChanged(old, new) }
        network.start()
        Spotify.shared.onReady = { [weak self] in self?.spotifyStandInBecameReady() }
        Spotify.shared.onReconnected = { [weak self] ok in
            guard let self else { return }
            log.info("spotify reconnected: \(ok)")
            // A fresh connection is worth trying on the next song, rather
            // than three minutes of YouTube.
            if ok { self.spotifyRestUntil = 0 }
            if ok && self.isPhone && self.phonePlayer?.onSpotify == true { self.phonePlayer?.reloadSpotify() }
        }
        // Sessions signed in to (or out of) on another client arrive here
        // without a restart.
        Task { [weak self] in
            while true {
                await sleep(seconds: 300)
                guard let self else { return }
                if self.state.signedIn { await self.refreshServices() }
            }
        }
        Task { [weak self] in
            while true {
                await sleep(seconds: 5)
                guard let self else { return }
                if self.isPhone && self.state.localPlaying { self.savePlayheadNow() }
            }
        }
    }

    /** What SwiftUI's didSet sees: the Android view model's state collectors, in one place. */
    private func stateChanged(from old: UiState) {
        let shownOld = old.displayState().track, shown = state.displayState().track
        if shownOld?.id != shown?.id { loadLyrics(shown) }
        if old.localQueue != state.localQueue || old.localQueueName != state.localQueueName {
            persistLocalQueueSoon(state.localQueue, name: state.localQueueName)
        }
        if isPhone && (old.localTrack != state.localTrack || old.localPlaying != state.localPlaying) {
            updateNowPlaying()
        }
        // Covers are not read ahead for whole lists (every song of a playlist,
        // every kept playlist of the library): a list's rows read theirs as
        // they come on screen, with the rows around them (VisibleRows).
        // The library's kept song lists counted, so each row shows what we hold.
        if old.library != state.library { loadKeptCounts(state.library) }
        // A service signed in from "How do you want to listen?": into the app.
        if (state.listenGate == "pick" || (state.listenGate == "checking" && !state.unreachableServices.isEmpty)) && !state.services.isEmpty { setGate("in") }
        // Round 2 L: never left on a hidden tab - an empty queue or no lyrics lands on Library.
        if (state.view == Sync.viewQueue && state.displayState().queue.isEmpty) || (state.view == Sync.viewLyrics && state.noLyrics) {
            state.view = Sync.viewPlaylists
        }
    }

    private func updateNowPlaying() {
        guard let nowPlaying else { return }
        nowPlaying.update(track: state.localTrack, position: progress.at(uptime()), duration: progress.duration, playing: state.localPlaying)
    }

    // -- device state -------------------------------------------------------

    private func deviceId() -> String {
        if phoneId.isEmpty {
            if let saved = prefs.string(forKey: "phoneId") {
                phoneId = saved
            } else {
                phoneId = "phone-" + UUID().uuidString.lowercased().prefix(8)
                prefs.set(phoneId, forKey: "phoneId")
            }
        }
        return phoneId
    }

    private func ensurePhonePump() {
        if pump != nil { return }
        pumpStop = false
        startStateReports()
        ensureLikedSync()
        pump = client.phonePump(
            deviceId: deviceId(),
            deviceName: { await MainActor.run { Omp.phoneName } },
            solo: { [weak self] in await self?.solo ?? false },
            stop: { [weak self] in await self?.pumpShouldStop() ?? true },
            onEvent: { [weak self] msg in await self?.onRelayMessage(msg) }
        )
    }

    private func pumpShouldStop() -> Bool { pumpStop || !state.signedIn }

    // -- liked songs ----------------------------------------------------------
    //
    // The droplet holds the account's Liked list. A heart here goes there at
    // once (and shows here at once); a heart on any other device arrives
    // through this long-poll the moment it is made. Newest on top.

    private var likedSync: Task<Void, Never>?

    private func ensureLikedSync() {
        if likedSync != nil { return }
        likedSync = Task { [weak self] in
            var rev = -1
            while !Task.isCancelled {
                guard let self, self.state.signedIn, !self.pumpStop else { break }
                switch await self.client.likedPoll(after: rev, wait: rev < 0 ? 0 : 25) {
                case .list(let r, let items):
                    rev = r
                    self.applyLiked(items.compactMap { ($0 as? JSON)?.obj("track") })
                case .same: break
                case .failed: await sleep(seconds: 5)
                }
            }
            self?.likedSync = nil
        }
    }

    private func applyLiked(_ arr: [Any]) {
        let tracks = Sync.tracks(arr).map(giveVideoId)
        likedKnown = true
        if tracks.map(\.id) == likedTracks.map(\.id) { return }
        var s = state
        s.likedKeys = Sync.likedKeys(arr)
        likedTracks = tracks
        s.likedIds = Set(tracks.flatMap(\.trackIds))
        if s.selectedPlaylist?.source == "liked" {
            s.playlistTracks = likedTracks
            s.playlistTotal = likedTracks.count
        }
        applyCounts(&s)
        state = s
    }

    /** Whether the liked list itself has arrived (from the snapshot or the long-poll). */
    private var likedKnown = false

    /**
     * Songs held per playlist ("source:id" -> how many), for lists not on the
     * account: the phone's own complete copies (device cache, or fetched from
     * Spotify here). The account's saved lists are counted in `savedCounts`.
     */
    private var keptCounts: [String: Int] = [:]
    /** Each saved list's songs, counted once as it arrives (the same rows heldTracks gives). */
    private var savedCounts: [String: Int] = [:]

    /** How many songs we hold for a row, or nil when no list is held yet. */
    private func heldCount(_ row: LibraryRow) -> Int? {
        if row.source == "liked" { return likedKnown ? likedTracks.count : nil }
        let key = "\(row.source):\(row.id)"
        // The account's stored copy (its latest), then one held here.
        if let n = accountIndex[key]?.count, n > 0 { return n }
        if let n = savedCounts[key], n > 0 { return n }
        return keptCounts[key]
    }

    /**
     * The one count rule (round 2 A): every library row's count is the
     * number of songs we hold for it - Liked is the liked list (the library
     * snapshot's own count lagged: 62 there, 82 in the list), a service
     * playlist is its stored song list. Only with no list held yet does the
     * service's count show, marked as syncing. UiState.countFor reads these.
     */
    private func applyCounts(_ s: inout UiState) {
        func fixed(_ row: LibraryRow) -> LibraryRow {
            guard !row.isHeader else { return row }
            var r = row
            if let n = heldCount(row) {
                r.count = n
                r.syncing = false
            } else {
                r.syncing = row.source == "spotify"
            }
            return r
        }
        let liked: Int? = likedKnown ? likedTracks.count : nil
        if s.likedTotal != liked { s.likedTotal = liked }
        let rows = s.library.map(fixed)
        if rows != s.library { s.library = rows }
        if let open = s.selectedPlaylist {
            let f = fixed(open)
            if f != open { s.selectedPlaylist = f }
        }
    }

    /** applyCounts on the live state. */
    private func recount() {
        var s = state
        applyCounts(&s)
        if s != state { state = s }
    }

    /**
     * Saved lists from the account, merged over the ones held here: the newer
     * copy of each wins (one this phone just read from Spotify can be newer
     * than the account's).
     */
    private func mergeSaved(_ incoming: [String: JSON]) {
        for (key, entry) in incoming {
            if let mine = savedPlaylists[key] {
                let a = Self.savedAt(mine), b = Self.savedAt(entry)
                // Ours is newer, or it is the same copy again: nothing to do.
                if a > b { continue }
                if a == b && savedCounts[key] != nil && mine.arr("tracks")?.count == entry.arr("tracks")?.count { continue }
            }
            savedPlaylists[key] = entry
            savedCounts[key] = Sync.tracks(entry.arr("tracks")).count
        }
    }

    /** A saved list's "savedAt" in seconds, whichever way its writer put it (s, ms or ISO). */
    static func savedAt(_ entry: JSON) -> Double {
        var v = entry.double("savedAt")
        if v == 0, let d = ISO8601DateFormatter.flexible(entry.str("savedAt")) { v = d.timeIntervalSince1970 }
        return v > 100_000_000_000 ? v / 1000 : v
    }

    /** The rows whose kept copies were last counted, so they are read once per change. */
    private var keptCountKeys: Set<String> = []

    /** The phone's own complete copies of the library's playlists, counted (off the main thread). */
    private func loadKeptCounts(_ rows: [LibraryRow]) {
        let wanted = rows.filter { !$0.isHeader && !$0.id.isEmpty && $0.source != "liked" }
        let keys = Set(wanted.map { "\($0.source):\($0.id)" })
        if keys == keptCountKeys { return }
        keptCountKeys = keys
        let items = wanted.map { ("\($0.source):\($0.id)", playlistKey($0)) }
        let cache = deviceCache
        Task {
            let found = await Task.detached(priority: .utility) { () -> [String: Int] in
                var out: [String: Int] = [:]
                for (key, file) in items {
                    if let kept = cache.playlist(file), !kept.hasMore, !kept.tracks.isEmpty { out[key] = kept.tracks.count }
                }
                return out
            }.value
            keptCounts.merge(found) { _, new in new }
            recount()
        }
    }

    /**
     * The songs held for a playlist right now: Liked is the liked list, a
     * service playlist its saved list, an opened one that is all here its
     * songs. nil when none is held.
     */
    private func heldTracks(_ row: LibraryRow) -> [Track]? {
        if row.source == "liked" { return likedKnown ? likedTracks : nil }
        if let entry = savedPlaylists["\(row.source):\(row.id)"] {
            let tracks = Sync.tracks(entry.arr("tracks")).map(giveVideoId)
            if !tracks.isEmpty { return tracks }
        }
        let s = state
        if let open = s.selectedPlaylist, open.source == row.source, open.id == row.id,
           !s.playlistTracks.isEmpty, !s.playlistHasMore, !s.playlistLoading {
            return s.playlistTracks
        }
        return nil
    }

    func musicDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Maro", isDirectory: true)
    }

    private func keptDirectory() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Kept", isDirectory: true)
    }

    private func indexKeptFiles() -> [String: URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: keptDirectory(), includingPropertiesForKeys: nil)) ?? []
        var out: [String: URL] = [:]
        for f in files where audioExtensions.contains(f.pathExtension) && ArtLoader.size(of: f) > 0 {
            out[f.deletingPathExtension().lastPathComponent] = f
        }
        return out
    }

    private func indexLocalFiles() -> [String: URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: musicDirectory(), includingPropertiesForKeys: nil)) ?? []
        var out: [String: URL] = [:]
        for f in files where audioExtensions.contains(f.pathExtension) && ArtLoader.size(of: f) > 0 {
            out[f.deletingPathExtension().lastPathComponent] = f
        }
        return out
    }

    func videoIdOf(_ t: Track) -> String {
        let vid = !t.videoId.isEmpty ? t.videoId : t.source == "ytm" ? t.id : (trackMap[t.id] ?? "")
        // A copy that turned out to be a different recording is never used for this song again.
        return !vid.isEmpty && t.source != "ytm" && rejectedCopies.contains("\(t.id)|\(vid)") ? "" : vid
    }

    /**
     * "trackId|videoId" pairs whose copy was measured and found to be another
     * recording (round 2 M.4): the server matched them by search alone. Kept
     * across restarts, so the server's table (fetched again every start) cannot
     * bring them back.
     */
    private lazy var rejectedCopies: Set<String> = Set(prefs.stringArray(forKey: "rejectedCopies") ?? [])

    private func rejectCopy(_ t: Track, _ videoId: String) {
        if t.id.isEmpty || videoId.isEmpty { return }
        rejectedCopies.insert("\(t.id)|\(videoId)")
        if trackMap[t.id] == videoId { trackMap.removeValue(forKey: t.id) }
        prefs.set(Array(rejectedCopies), forKey: "rejectedCopies")
    }

    private func isRejected(_ t: Track, _ videoId: String) -> Bool {
        !videoId.isEmpty && rejectedCopies.contains("\(t.id)|\(videoId)")
    }

    /**
     * `videoId` plays as a stand-in for `t`, not as its own stream: the copy of
     * another service's song, or a YouTube song's twin. A YouTube song playing
     * its own video is the song whatever its length.
     */
    private func isStandIn(_ t: Track, _ videoId: String) -> Bool {
        !videoId.isEmpty && !(t.source == "ytm" && videoId == t.id)
    }

    /** The server's stored copy's real length (0: unknown), asked once per video. */
    private func serverCopySeconds(_ videoId: String) async -> Double {
        if let known = copySeconds[videoId] { return known }
        guard let tiers = await client.audioTiers(videoId) else { return 0 }
        let s = CopyLength.serverSeconds(tiers)
        if s > 0 {
            copySeconds[videoId] = s
            let kept = copySeconds.filter { !$0.key.hasPrefix("file:") }
            if kept.count <= 4000 { prefs.set(kept, forKey: "copySeconds") }
        }
        return s
    }

    /** A saved file's own length, read precisely from the file (0: unknown). */
    private func fileSeconds(_ file: URL) async -> Double {
        let key = "file:" + file.path
        if let known = copySeconds[key] { return known }
        let asset = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let d = try? await asset.load(.duration).seconds, d.isFinite, d > 0 else { return 0 }
        copySeconds[key] = d
        return d
    }

    /** `work`'s answer, or `fallback` when it takes longer than `seconds`. */
    private func within<T: Sendable>(_ seconds: Double, _ fallback: T, _ work: @escaping @Sendable @MainActor () async -> T) async -> T {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? fallback
        }
    }

    /**
     * A copy of another length is not this song: one log line, the copy is
     * remembered as wrong for it, and the song plays from its own source -
     * SoundCloud's stream for a SoundCloud song, Spotify for a Spotify song
     * when its player is up, else the usual way without that video (a
     * YouTube Music match of the same length, or the server's). Never the
     * same copy again, and after two refusals the song is skipped.
     */
    private func refuseCopy(_ t: Track, _ videoId: String, got: Double, from: String, tag: Int) {
        guard tag == playTag else { return }
        phone.stop()
        rejectCopy(t, videoId)
        playVideoId = ""
        startedTag = 0
        resumingAt = -1
        if copyRefusedTag != tag {
            copyRefusedTag = tag
            copyRefusals = 0
        }
        copyRefusals += 1
        let line = CopyLength.refusal(videoId: videoId, got: got, want: t.duration, from: from)
        let details = "\(t.source):\(t.id) \u{B7} video \(videoId) \u{B7} route \(routeLabel()) \u{B7} remembered as wrong for this song"
        if copyRefusals > 2 {
            failVisibly("Not playing \(t.title): no copy of its length", line + "; no other copy of the song's length - skipped", t, routeSource(), details: details)
            return skipCurrent()
        }
        if t.source == "sc" && playRoute != "soundcloud" {
            pWarn(line + "; playing it from SoundCloud instead", t, routeSource(), details: details)
            playRoute = "soundcloud"
            return playSoundCloud(t, tag: tag, fallback: nil)
        }
        if t.source == "spotify" && playRoute != "spotify" && Spotify.shared.hasLogin && spotifyCanStart() {
            pWarn(line + "; playing it from Spotify instead", t, routeSource(), details: details)
            return playSpotifyHere(t, tag: tag)
        }
        pWarn(line + "; finding the song's own copy without that video", t, routeSource(), details: details)
        playYouTubeInstead(t.with(videoId: ""), tag: tag)
    }

    private func loadDeviceState() async {
        let cache = deviceCache
        let (map, songs) = await Task.detached { (cache.trackMap(), cache.downloadedSongs()) }.value
        trackMap.merge(map) { _, new in new }
        localFiles = indexLocalFiles()
        keptFiles = indexKeptFiles()
        state.songs = songs.filter(isDownloaded)
    }

    private func refreshTrackMap() async {
        guard let fresh = await client.trackMap() else { return }
        trackMap.merge(fresh.map) { _, new in new }
        serverCached = fresh.cached
        serverMapLoaded = true
        saveTrackMapSoon()
    }

    private func learn(_ trackId: String, _ videoId: String) {
        if trackId.isEmpty || videoId.isEmpty || trackId == videoId { return }
        if trackMap.updateValue(videoId, forKey: trackId) != videoId { saveTrackMapSoon() }
    }

    private func saveTrackMapSoon() {
        if trackMapSave != nil { return }
        trackMapSave = Task {
            await sleep(seconds: 2)
            let map = trackMap, cache = deviceCache
            await Task.detached { cache.saveTrackMap(map) }.value
            trackMapSave = nil
        }
    }

    func refreshPhoneStorage() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        let music = (try? FileManager.default.contentsOfDirectory(at: musicDirectory(), includingPropertiesForKeys: nil)) ?? []
        state.phoneAvailableBytes = values?.volumeAvailableCapacityForImportantUsage ?? 0
        state.phoneTotalBytes = Int64(values?.volumeTotalCapacity ?? 0)
        state.phoneMusicBytes = music.reduce(0) { $0 + ArtLoader.size(of: $1) }
        state.phoneMusicCount = music.count
        state.phoneCacheBytes = ArtLoader.shared.diskBytes()
        let kept = ((try? FileManager.default.contentsOfDirectory(at: keptDirectory(), includingPropertiesForKeys: nil)) ?? [])
            .filter { audioExtensions.contains($0.pathExtension) }
        state.phoneKeptBytes = kept.reduce(0) { $0 + ArtLoader.size(of: $1) }
        state.phoneKeptCount = kept.count
        state.playlistCacheCount = deviceCache.playlistCount()
    }

    func setSongsLimit(_ gb: Int) {
        state.songsLimitGb = gb
        prefs.set(gb, forKey: "songsLimitGb")
        trimKeptSongs()
        showStatus(gb == 0 ? "Songs on disk: unlimited" : "Songs on disk: up to \(gb) GB", "ok")
    }

    /**
     * Over the limit for songs on disk, the songs this phone kept as they
     * played go, the ones played longest ago first. Songs you saved stay.
     */
    private func trimKeptSongs() {
        let gb = state.songsLimitGb
        guard gb > 0 else { return }
        let limit = Int64(gb) * 1_073_741_824
        let keptDir = keptDirectory(), musicDir = musicDirectory()
        Task {
            let removed = await Task.detached(priority: .utility) { () -> [String] in
                let fm = FileManager.default
                let saved = ((try? fm.contentsOfDirectory(at: musicDir, includingPropertiesForKeys: nil)) ?? [])
                    .reduce(Int64(0)) { $0 + ArtLoader.size(of: $1) }
                let kept = ((try? fm.contentsOfDirectory(at: keptDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                    .map { f -> (URL, Int64, Date) in
                        (f, ArtLoader.size(of: f), (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                    }
                    .sorted { $0.2 < $1.2 }
                var total = saved + kept.reduce(Int64(0)) { $0 + $1.1 }
                var gone: [String] = []
                for entry in kept where total > limit {
                    try? fm.removeItem(at: entry.0)
                    total -= entry.1
                    gone.append(entry.0.deletingPathExtension().lastPathComponent)
                }
                return gone
            }.value
            for id in removed { keptFiles.removeValue(forKey: id) }
            if !removed.isEmpty { refreshPhoneStorage() }
        }
    }

    /**
     * Which song ids on this phone play without the network: the files saved
     * in the music directory plus whatever maps to them. Kept on the state so
     * rows can grey out songs that will not play.
     */
    func publishLocalAvailable() {
        var available = Set(localFiles.keys)
        for t in state.songs {
            let v = videoIdOf(t)
            if !v.isEmpty { available.insert(v) }
            // SoundCloud's own copy is filed under its own name.
            if t.source == "sc" && localFiles[Self.scKey(t.id)] != nil { available.insert(t.id) }
        }
        // One song, several ids: search results come back keyed by the source
        // id while the file is keyed by its video id, so register every id
        // that pipes back into a file we already hold.
        for (sourceId, vid) in trackMap where available.contains(vid) { available.insert(sourceId) }
        OnPhoneSongs.sync(available)
        if state.localAvailable != available { state.localAvailable = available }
        // The desktop's saved-set is the phone's business to tell, whichever
        // device is playing, so it is pushed here on connect and every change.
        if state.signedIn {
            let body: JSON = ["device": deviceId(), "name": Omp.phoneName, "saved": available.sorted()]
            Task { _ = await client.postAction("phone.state", body) }
        }
    }

    private func persistLocalQueueSoon(_ tracks: [Track], name: String) {
        // Following a jam: the queue on screen is the host's, this phone's own waits aside.
        if !localDirty || jamFollow { return }
        localQueueSave?.cancel()
        localQueueSave = Task {
            await sleep(seconds: 1)
            if Task.isCancelled { return }
            let cache = deviceCache
            await Task.detached { cache.saveLocalQueue(name: name, tracks) }.value
            localQueueOnDisk = true
        }
    }

    /**
     * Offline start-up: show the last account snapshot and playback queue from
     * disk before the first /sync has a chance to (or fails to) arrive, so a
     * restart never looks like everything was cleared.
     */
    private func restoreSnapshot() async {
        let cache = deviceCache
        let (raw, local, head) = await Task.detached { (cache.snapshot(), cache.localQueue(), cache.playhead()) }.value
        if let raw, let data = JSONText.parse(raw) as? JSON, let snap = data.obj("snapshot") {
            let at = data.str("at")
            if !at.isEmpty { lastSyncAt = at }
            state = parseSnapshot(snap, base: state)
        }
        // The phone's own queue. A saved one (even empty) wins; otherwise the
        // account queue becomes it, so the phone is never stranded at zero.
        if let local {
            localQueueOnDisk = true
            state.localQueue = local.tracks
            if local.tracks.isEmpty { state.localQueueIndex = -1 }
            state.localQueueName = local.name
            // Back where it was, paused: the song and the second it was at.
            if let head, local.tracks[safe: head.index]?.id == head.id {
                let track = local.tracks[head.index]
                state.localQueueIndex = head.index
                state.localTrack = track
                state.localPlaying = false
                if isPhone { progress = Progress(position: head.position, duration: track.duration, playing: false, anchor: uptime()) }
            }
        } else if !state.queue.isEmpty {
            state.localQueue = state.queue
        }
    }

    // A relay or pull succeeded, so the droplet is reachable.
    private func markOnline(_ up: Bool) {
        if state.online != up { state.online = up }
    }

    /**
     * On/off, and who else is around. Probe the droplet every so often; the
     * answer is the account's device list, so the picker shows a phone that
     * came online after this one without a restart.
     */
    private func startConnectivityWatch() {
        Task { [weak self] in
            while true {
                await sleep(seconds: 10)
                guard let self else { return }
                let account = await self.client.account()
                self.markOnline(account != nil)
                if let account { self.applyAccount(account) }
            }
        }
    }

    // -- state pull ---------------------------------------------------------

    private func pullAccount() async {
        if let account = await client.account() { applyAccount(account) }
    }

    private func applyAccount(_ response: JSON) {
        guard let a = response.obj("account") else { return }
        let devices = (a.arr("devices") ?? []).compactMap { $0 as? JSON }.map {
            Device(id: $0.str("device"), name: $0.str("name"), kind: $0.str("kind"), connected: $0.bool("connected"), isPlayback: $0.bool("playback"), solo: $0.bool("solo"))
        }
        state.devices = devices
        state.playbackTarget = a.str("playback")
    }

    // -- the shared player ---------------------------------------------------
    //
    // One queue, one song and one playhead per account, held by the droplet,
    // like Spotify Connect. Exactly one device makes the sound; every other
    // one shows the same state and its presses go to that device. Picking a
    // device only moves the sound: the new one carries on with the same queue
    // at the same second. "Play music on this device only" (solo) leaves this
    // phone out of it: its own queue, its own playback, hidden from the lists.

    private var playerDoc: JSON?
    private var playerQueue: [Track] = []
    private var playerQueueRev = -1
    private var playerActive = false
    private var lastPublishedKey: [AnyHashable] = []
    private var lastPublishedQueue: [Track]?
    private var lastPublishedPos: Double = 0
    private var lastPublishedAt: Double = 0
    private var lastPublishedPlaying = false
    private var publishedOnce = false
    /// The server's queueRev for the queue this phone last sent. A reply with
    /// another rev means the server holds some other device's queue, so this
    /// phone's queue goes again: a jam's guests follow it by index.
    private var ownQueueRev = -1

    /** Another live device holds the shared player (`PlayerOwner`); a gone owner holds nothing. */
    private var otherDeviceHoldsPlayer: Bool {
        guard !solo, let doc = playerDoc else { return false }
        let live = Set(state.devices.filter(\.connected).map(\.id))
        return PlayerOwner.otherHolds(owner: doc.str("device"), me: deviceId(), queueCount: playerQueue.count, connected: live)
    }

    /** What the shared player is doing right now. */
    private func syncPlayer() async {
        if solo { return }
        if let doc = await client.getPlayer() { await applyPlayer(doc) }
        // The account's preferences moved on while this phone wasn't listening.
        if client.prefsRev > prefsRev { await pullPrefs(force: true) }
    }

    private func applyPlayer(_ incoming: JSON) async {
        // Following a jam, this account's own player is set aside (read again on leaving).
        if solo || jamFollow { return }
        var doc = incoming
        if doc["queue"] == nil && doc.int("queueRev") != playerQueueRev, let full = await client.getPlayer() {
            doc = full                          // a queue change we did not get the list for
        }
        if let prev = playerDoc, doc.int("rev") < prev.int("rev") { return }
        // A device that took the player since the last list (a phone that just
        // opened) is looked up now: if live it is the remote, so this phone stops.
        let claimer = doc.str("device")
        if !claimer.isEmpty && claimer != deviceId() && !state.devices.contains(where: { $0.id == claimer }) {
            await pullAccount()
        }
        if doc["queue"] != nil {
            playerQueue = Sync.tracks(doc.arr("queue")).map(giveVideoId)
            playerQueueRev = doc.int("queueRev")
        }
        playerDoc = doc
        let device = doc.str("device")
        let active = device == deviceId()
        // A gone owner's state is not shown and never pauses this phone.
        if !active && !otherDeviceHoldsPlayer {
            if !isPhone { setSounding("", copy: "", declared: 0, route: "remote") }     // its number goes with it
            return
        }
        let wasActive = playerActive
        playerActive = active
        let queue = playerQueue
        let index = doc.int("index", -1)
        let playing = doc.bool("playing")
        let lag = max(0, doc.double("serverNow") - doc.double("positionAt")) / 1000
        let position = doc.double("position") + (playing ? lag : 0)
        let track = queue[safe: index]
        let name = doc.str("name")
        // The shared state: what every device shows while another one plays.
        var s = state
        s.queue = queue
        s.queueIndex = index
        s.queueName = name
        s.track = track
        s.playing = playing
        s.repeat = doc.str("repeat", "off")
        s.shuffle = doc.bool("shuffle")
        s.volume = doc.int("volume", s.volume)
        s.playbackTarget = device
        s.origin = ""
        state = s
        if active {
            if !wasActive { takeOver(queue, index, name, doc, position, playing) }
        } else {
            // Another device makes the sound: this phone is its remote.
            if isPhone { setPlaybackMode(.remoteDesktop) }
            phonePlayer?.pause()
            progress = Progress(position: position, duration: track?.duration ?? 0, playing: playing, anchor: uptime())
            let song = "\(device)|\(index)|\(track?.id ?? "")"
            if wasActive || song != remoteSong || state.audioRoute != "remote" {
                remoteSong = song
                setSounding("", copy: "", declared: 0, route: "remote")
            }
            showRemoteAudio(doc.obj("audio"))
        }
    }

    /** The song (and device) the remote bitrate on screen is of. */
    private var remoteSong = ""
    private var remoteRateAt: Double = 0

    /**
     * The playing device's bitrate, as it measured it: from the shared player,
     * and once a second from "player.audio". Only a measured number is shown;
     * without one nothing is, never the last song's or a stored copy's.
     */
    private func showRemoteAudio(_ audio: JSON?) {
        var s = state
        s.audioVideoId = audio?.str("videoId") ?? ""
        guard let rate = Bitrate.published(audio) else {
            s.audioDeclared = audio?.int("kbps") ?? 0       // an older app's label, or nothing
            s.audioRate = nil
            if s != state { state = s }
            return
        }
        s.audioDeclared = 0
        let now = uptime(), playhead = progress.at(now)
        s.audioRate = Bitrate.remote(shown: s.audioRate, got: rate, playhead: playhead, playing: progress.playing, silentFor: now - remoteRateAt)
        if Bitrate.matches(rate.at, playhead: playhead) {
            remoteRateAt = now
            if let at = rate.at, at >= 0, at < 86400 {
                let second = Int(at)
                var line = Bitrate.padded(s.audioTimeline.isEmpty ? [0] : s.audioTimeline, to: progress.duration)
                if line.count <= second { line += Array(repeating: 0, count: second - line.count + 1) }
                line[second] = rate.kbps
                s.audioTimeline = line
            }
        }
        if s != state { state = s }
    }

    // -- this phone's own bitrate -------------------------------------------

    private var rateTask: Task<Void, Never>?
    private var rateSender = RateSender()
    private var rateHold = RateHold()
    /** The number on screen, with the exact playhead it is of. */
    private var rateNow: MeasuredRate?
    private var rateSending = false
    /** The server said another device holds the sound (409): quiet until this phone holds it again. */
    private var rateRefused = false
    private var rateRestUntil: Double = 0
    /** The saved file playing, as RateMeter counted it. */
    private var fileRate: (file: URL, tag: Int, line: [Int], triedAt: Double)?

    private func ensureRateTicker() {
        if rateTask != nil { return }
        rateTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await sleep(seconds: 0.25)
                guard let self else { return }
                self.rateTick()
            }
        }
    }

    /** The measured bitrate at the playhead, onto the screen and to the other devices. */
    private func rateTick() {
        guard isPhone else {
            rateSender = RateSender()
            // Nothing heard of the playing device's bitrate for a while (an
            // older app says it every 15 s): it is not this second's any more.
            // Paused nothing is said, so the wait starts when it plays on.
            let now = uptime()
            if !progress.playing { remoteRateAt = now }
            if state.audioRate != nil && Bitrate.expired(playing: progress.playing, silentFor: now - remoteRateAt) { state.audioRate = nil }
            return
        }
        var line: [Int] = []
        var rate: MeasuredRate?
        // Until this song's own sound is loaded, the player still has the last one's.
        let loaded = phonePlayer.map { $0.songTag == playTag && $0.songTag > 0 } ?? false
        if loaded, let player = phonePlayer {
            switch player.measured {
            case .line(let l): line = l
            case .file(let f): line = fileLine(f)
            case .none: break
            }
            rate = Bitrate.rate(line, at: player.currentPosition)
        }
        // Over a pause the last number stays, as on every other device.
        let now = uptime()
        rate = rateHold.next(now: now, song: state.localTrack == nil ? "" : "\(playTag)", measured: rate,
                             position: loaded ? phonePlayer?.currentPosition ?? 0 : progress.at(now), playing: state.localPlaying)
        rateNow = rate
        // The route can change mid-song (a stream carried on from the saved copy).
        if loaded && state.audioRoute != playRoute {
            state.audioRoute = playRoute
            state.audioDeclared = 0
        }
        line = Bitrate.padded(line, to: progress.duration)
        if state.audioTimeline != line { state.audioTimeline = line }
        // On screen it changes with the second, not four times in it.
        if state.audioRate?.kbps != rate?.kbps || state.audioRate?.avg != rate?.avg { state.audioRate = rate }
        sendRate(rate)
    }

    private func fileLine(_ file: URL) -> [Int] {
        if let r = fileRate, r.file == file, r.tag == playTag, !r.line.isEmpty || uptime() - r.triedAt < 5 { return r.line }
        let tag = playTag
        fileRate = (file, tag, [], uptime())
        Task { @MainActor in
            guard let line = await RateMeter.shared.measure(file: file), tag == playTag, fileRate?.file == file else { return }
            fileRate = (file, tag, line, uptime())
            rateTick()
        }
        return []
    }

    /** PUT /player/audio, as RateSender times it, while this phone holds the shared player. */
    private func sendRate(_ rate: MeasuredRate?) {
        guard !solo, !jamFollow, state.signedIn, playerActive, playerDoc?.str("device") == deviceId(), !otherDeviceHoldsPlayer else {
            rateSender = RateSender()
            return
        }
        let now = uptime()
        guard !rateRefused, !rateSending, now >= rateRestUntil else { return }
        let audio: Any
        switch rateSender.next(now: now, song: "\(playTag)", rate: rate, playing: state.localPlaying) {
        case .nothing: return
        case .clear: audio = NSNull()
        case .rate(let r): audio = Bitrate.body(r, videoId: state.audioVideoId)
        }
        rateSending = true
        let client = client, me = deviceId()
        Task { @MainActor in
            let status = await client.putPlayerAudio(audio, device: me)
            rateSending = false
            if status == 409 {
                rateRefused = true
                rateSender = RateSender()
                ConsoleLog.shared.info("SharedPlayer", "Bitrate not sent: another device holds the sound")
            } else if status != 200 {
                // Offline, or the server is busy: said again from the start in a moment.
                rateRestUntil = uptime() + 5
                rateSender = RateSender()
            }
        }
    }

    private var measuredAudio: Any { Bitrate.body(rateNow, videoId: state.audioVideoId) }

    /** The sound moved here: carry on with the shared queue, at its second. */
    private func takeOver(_ queue: [Track], _ index: Int, _ name: String, _ doc: JSON, _ position: Double, _ playing: Bool) {
        if !isPhone { setPlaybackMode(.standalonePhone) }
        localDirty = true
        publishedOnce = false
        log.info("the music moved here: \(queue.count) tracks at \(Int(position)) s")
        state.localRepeat = doc.str("repeat", "off")
        state.localShuffle = doc.bool("shuffle")
        if queue.isEmpty { return }
        let start = min(max(index, 0), queue.count - 1)
        if playing {
            pendingSeek = position
            playLocalQueue(queue, start, name: name)
        } else {
            // Paused where the other device left it; play starts it here.
            phonePlayer?.stop()
            var s = state
            s.localQueue = queue
            s.localQueueIndex = start
            s.localQueueName = name
            s.localTrack = queue[start]
            s.localPlaying = false
            s.localPreparing = false
            state = s
            progress = Progress(position: position, duration: queue[start].duration, playing: false, anchor: uptime())
        }
    }

    /**
     * Report what this phone plays to the shared player: on any change, on a
     * jump of the playhead, and every 15 s while playing.
     */
    private func publishPlayer(force: Bool = false) async {
        // Following a jam, nothing goes to this account's own player: its
        // other devices never see the host's music as this account's.
        guard !solo, !jamFollow, state.signedIn, isPhone else { return }
        let owner = playerDoc?.str("device") ?? ""
        if otherDeviceHoldsPlayer { return }
        let s = state
        if owner != deviceId() && !s.localPlaying && !force { return }
        let now = uptime()
        let pos = progress.at(now)
        let key: [AnyHashable] = [s.localQueueIndex, s.localPlaying, s.localShuffle, s.localRepeat, s.volume, s.localQueueName,
                                  s.audioVideoId, s.audioCopy]
        let queueChanged = !publishedOnce || lastPublishedQueue != s.localQueue || ownQueueRev < 0
        let expected = lastPublishedPos + (lastPublishedPlaying ? now - lastPublishedAt : 0)
        let due = force || !publishedOnce || key != lastPublishedKey || queueChanged
            || abs(pos - expected) > 3 || (s.localPlaying && now - lastPublishedAt > 15)
        if !due { return }
        publishedOnce = true
        lastPublishedKey = key
        lastPublishedQueue = s.localQueue
        lastPublishedPos = pos
        lastPublishedAt = now
        lastPublishedPlaying = s.localPlaying
        var body: JSON = [
            "device": deviceId(), "index": s.localQueueIndex, "name": s.localQueueName,
            "playing": s.localPlaying, "shuffle": s.localShuffle, "repeat": s.localRepeat,
            "volume": s.volume, "position": pos,
        ]
        // What this phone measures of the sound, the same for every route;
        // null until it has, so no device keeps the last song's number.
        rateTick()
        body["audio"] = measuredAudio
        if queueChanged { body["queue"] = s.localQueue.map { $0.toJSON() } }
        playerActive = true
        guard let out = await client.putPlayer(body) else {
            ConsoleLog.shared.log("SharedPlayer", "PUT /player returned no response")
            publishedOnce = false               // try again next pass
            return
        }
        if !out.bool("ok") {
            // Nothing of it was kept: the queue still has to go.
            lastPublishedQueue = nil
            ownQueueRev = -1
        }
        if !out.bool("ok"), let moved = out.obj("player") {
            ConsoleLog.shared.log("SharedPlayer", "PUT /player rejected: playback moved to another device")
            await applyPlayer(moved)            // the sound moved elsewhere meanwhile
        } else if out.bool("ok") {
            playerQueueRev = out.int("queueRev", playerQueueRev)
            // The server says outright when the queue it holds isn't this phone's.
            let needQueue = out.bool("needQueue")
            if queueChanged && !needQueue {
                ownQueueRev = out.int("queueRev", -1)
            } else if needQueue || out.int("queueRev", ownQueueRev) != ownQueueRev {
                // Another device changed the server's queue since: this
                // phone's index points into the wrong list. Send ours again.
                ConsoleLog.shared.log("SharedPlayer", "server holds another queue (needQueue \(needQueue), rev \(out.int("queueRev")) not \(ownQueueRev)): sending this phone's again")
                ownQueueRev = -1
                // Refused even with the queue in it: the next pass carries it again, no loop.
                if !queueChanged { Task { await publishPlayer(force: true) } }
            }
            var doc = playerDoc ?? [:]
            doc["device"] = deviceId()
            doc["rev"] = out.int("rev")
            playerDoc = doc
            rateRefused = false
        }
    }

    /** Play music on this phone only, or join the shared player again. */
    func setSolo(_ enabled: Bool) {
        solo = enabled
        prefs.set(enabled, forKey: "playSolo")
        state.solo = enabled
        if enabled {
            playerDoc = nil
            playerActive = false
            setPlaybackMode(.standalonePhone)
            showStatus("Playing on this phone only", "ok")
        } else {
            publishedOnce = false
            Task { await syncPlayer() }
            showStatus("Back on the shared player", "ok")
        }
    }

    /**
     * A press while another device makes the sound: the droplet hands it to
     * that device, or to this phone when that one has gone away.
     */
    private func remote(_ action: String, _ payload: JSON = [:], done: String = "") {
        let client = client, me = deviceId()
        Task {
            if !(await client.playerCommand(action, payload, from: me)) {
                showStatus("Could not reach the playing device", "error")
            } else if !done.isEmpty {
                showStatus(done, "ok")
            }
        }
    }

    /** Play `tracks` from `index`, here or on whichever device plays. */
    private func playList(_ tracks: [Track], _ index: Int, name: String?) {
        if tracks.isEmpty { return }
        if jamFollow { return jamAddList(tracks, index) }
        // Another live device plays: it gets the list (a phone included).
        if isPhone && !otherDeviceHoldsPlayer { return playLocalQueue(tracks, index, name: name) }
        let start = min(max(index, 0), tracks.count - 1)
        showRemote(tracks[start], start)
        state.queue = tracks
        if let name { state.queueName = name }
        remote("playtracks", ["tracks": tracks.map { $0.toJSON() }, "index": start, "name": name ?? ""])
    }

    private func pullSync(force: Bool = false) async {
        guard let data = await client.sync() else { return }
        markOnline(true)
        // The stored song lists' index (counts, and which held copies are behind).
        await refreshAccountIndex(force: force)
        let at = data.str("at")
        if !force && !at.isEmpty && at == lastSyncAt { return }
        lastSyncAt = at
        guard let snap = data.obj("snapshot") else { return }
        let incoming = parseSnapshot(snap, base: state)
        let current = state
        let adopted = !incoming.queue.isEmpty || current.queue.isEmpty || uptime() - queueClearedAt < queueClearWindow
        if adopted {
            state = incoming
        } else {
            var merged = incoming
            merged.queue = current.queue
            merged.queueIndex = current.queueIndex
            state = merged
        }
        // A standalone phone with no playback yet mirrors the account queue, so
        // the shared queue is never invisible. Once it plays something, its own
        // queue is its own, and the engine mirrors it back the other way.
        if isPhone && !localDirty && !localQueueOnDisk && state.localQueue.isEmpty && !state.queue.isEmpty {
            state.localQueue = state.queue
            state.localQueueIndex = state.queueIndex
        }
        // Keep the on-disk copy in sync with whatever the app actually shows,
        // so a restart offline lands on the same queue as the screen.
        var persisted = data
        if !adopted, var snap2 = persisted.obj("snapshot") {
            snap2["queue"] = current.queue.map { $0.toJSON() }
            snap2["queueIndex"] = current.queueIndex
            persisted["snapshot"] = snap2
        }
        let bytes = JSONText.data(persisted), cache = deviceCache
        Task.detached { cache.saveSnapshot(bytes) }
        if state.playbackMode == .remoteDesktop && progress.anchor == 0 {
            progress = Progress(position: snap.double("position"), duration: state.track?.duration ?? 0, playing: state.playing, anchor: uptime())
        }
        // Spotify lists the account holds no recent copy of, read here.
        syncSpotifyLists()
    }

    /** One song reaches the panel as a Spotify id; the saved copy lives under
     *  the resolved video id. Stick that on the track so the row knows it is
     *  on this phone (and playback does not resolve it twice). */
    private func giveVideoId(_ t: Track) -> Track {
        if !t.videoId.isEmpty { return t }
        let v = videoIdOf(t)
        return v.isEmpty ? t : t.with(videoId: v)
    }

    private func parseSnapshot(_ snap: JSON, base: UiState) -> UiState {
        let cur = Track.from(snap.obj("current"))
        let likedArr = snap.arr("liked")
        let providers = snap.obj("providers")
        let spotify = providers?.obj("spotify")
        let recent = Sync.tracks(snap.arr("recent"))
        var s = base
        // On the shared player, the queue and song come from it, not from the
        // desktop's snapshot.
        let shared = playerDoc != nil && !solo && (otherDeviceHoldsPlayer || playerActive)
        if !shared {
            s.queue = Sync.tracks(snap.arr("queue")).map(giveVideoId)
            s.queueIndex = snap.int("queueIndex", base.queueIndex)
            s.queueName = snap.str("queueName", base.queueName)
        }
        if base.playbackMode == .remoteDesktop { s.volume = snap.int("volume", base.volume) }
        if !shared && (!cur.title.isEmpty || !cur.id.isEmpty) { s.track = cur }
        if !recent.isEmpty { s.recent = recent }
        s.likedKeys = Sync.likedKeys(likedArr)
        likedTracks = Sync.tracks(likedArr).map(giveVideoId)
        if likedArr != nil { likedKnown = true }
        s.likedIds = Set(likedTracks.flatMap(\.trackIds))
        if s.selectedPlaylist?.source == "liked" {
            s.playlistTracks = likedTracks
            s.playlistTotal = likedTracks.count
        }
        // The saved song lists first: the rows' counts are their lengths.
        mergeSaved(Sync.savedPlaylists(snap.obj("savedPlaylists")))
        accountPlaylists = snap.obj("playlists")
        s.library = libraryRows()
        applyCounts(&s)
        // What the desktop streams and downloads at: its setting, shared.
        if let quality = snap.obj("quality") {
            s.quality = quality.str("stream", s.quality).ifEmpty(s.quality)
            s.downloadQuality = quality.str("download", s.downloadQuality).ifEmpty(s.downloadQuality)
        }
        if let spotify {
            s.spotifyConnected = spotify.bool("connected")
            s.spotifyApiConnected = spotify.bool("apiConnected")
            s.spotifyAccountName = spotify.str("accountName")
        }
        // A sign-in the cloud engine ran that has just gone through: Connected, on its card.
        if let flow = s.signInFlows["spotify"], flow.engine, flow.step != .done, s.spotifyConnected {
            s.signInFlows["spotify"] = SignInFlow(step: .done, detail: "Connected")
            clearFlowSoon("spotify")
        }
        return s
    }

    // -- the library, with Apple Music and Anghami read on this phone ----------

    /** The snapshot's library dict as the desktop wrote it ({"liked": [...], "spotify": [...], ...}). */
    private var accountPlaylists: JSON?
    /** Apple Music's and Anghami's playlists as this phone read them itself (signed in here). */
    private var webRows: [String: [JSON]] = [:]

    /**
     * The library's rows: the account's, with Apple Music and Anghami from
     * this phone's own read when it is signed in to them, else as the
     * desktop listed them. Each is its own folding section (Sync.librarySections).
     */
    private func libraryRows() -> [LibraryRow] {
        guard var dict = accountPlaylists ?? (webRows.isEmpty ? nil : [:]) else { return [] }
        for (key, rows) in webRows where !rows.isEmpty { dict[key] = rows }
        return Sync.library(dict).filter { $0.isHeader || $0.source != "local" || !deletedPlaylists.contains($0.id) }
    }

    private func publishLibrary() {
        var s = state
        s.library = libraryRows()
        applyCounts(&s)
        state = s
    }

    /**
     * Apple Music or Anghami, signed in on this phone: is the sign-in still
     * good, then its playlists into the library, and every list whose songs
     * changed held here and saved to the account (PUT /playlists/<source>:<id>),
     * so every device and the web player open them without this phone. As the
     * desktop's websvc::sync: at sign-in, soon after start, every 4 hours.
     */
    func syncWeb(_ svc: WebSvc) async {
        let good: Bool
        do {
            good = try await svc.check()
        } catch {
            let why = (error as? WebSvc.Failure)?.why ?? error.localizedDescription
            ConsoleLog.shared.log(svc.name, "the sign-in could not be checked (\(why))")
            return
        }
        if !good {
            svc.markLost()
            webServicesChanged()
            setFlow(svc.key, SignInFlow(step: .failed, detail: "\(svc.name) signed this phone out"))
            showStatus("\(svc.name) needs you to sign in again", "error")
            return
        }
        let rows: [JSON]
        do {
            rows = try await svc.playlists()
        } catch {
            let why = (error as? WebSvc.Failure)?.why ?? error.localizedDescription
            ConsoleLog.shared.log(svc.name, "could not read the playlists: \(why)")
            return
        }
        webRows[svc.key] = rows
        publishLibrary()
        var changed = 0
        for p in rows {
            let row = LibraryRow(source: svc.key, label: p.str("name"), count: p.int("count"), name: p.str("name"),
                                 id: p.str("id"), art: p.str("art"))
            if row.id.isEmpty { continue }
            let tracks: [Track]
            do {
                tracks = try await svc.tracks(row.id)
            } catch {
                let why = (error as? WebSvc.Failure)?.why ?? error.localizedDescription
                ConsoleLog.shared.log(svc.name, "playlist \(row.name) could not be read: \(why)")
                continue
            }
            let key = "\(svc.key):\(row.id)"
            let held = (savedPlaylists[key]?.arr("tracks") ?? []).map { ($0 as? JSON)?.str("id") ?? "" }
            if !tracks.isEmpty && tracks.map(\.id) != held {
                holdList(row, tracks.map(giveVideoId), savedAt: Date().timeIntervalSince1970, offer: true)
                changed += 1
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        if changed > 0 { ConsoleLog.shared.log(svc.name, "\(changed) playlists changed and were saved to the account") }
    }

    /**
     * An Apple Music or Anghami list (its liked list too), read in this
     * phone's signed-in web player and held like a Spotify one. nil when this
     * phone is not signed in there, or the page did not answer.
     */
    @discardableResult
    private func fetchWebList(_ row: LibraryRow) async -> [Track]? {
        guard let svc = WebSvc.get(row.source), svc.signedIn, !row.id.isEmpty else { return nil }
        let key = "\(row.source):\(row.id)"
        guard listFetching.insert(key).inserted else { return nil }
        defer { listFetching.remove(key) }
        let read: [Track]
        do {
            read = try await svc.tracks(row.id)
        } catch {
            let why = (error as? WebSvc.Failure)?.why ?? error.localizedDescription
            ConsoleLog.shared.log(svc.name, "playlist \(row.name) could not be read: \(why)")
            return nil
        }
        if read.isEmpty { return nil }
        let tracks = read.map(giveVideoId)
        holdList(row, tracks, savedAt: Date().timeIntervalSince1970, offer: true)
        return tracks
    }

    /** Apple Music or Anghami signed in or out here: the cards, chips, device entry and library follow. */
    private func webServicesChanged() {
        state.webServices = Set(WebSvc.all.filter(\.signedIn).map(\.key))
        for svc in WebSvc.all where !svc.signedIn { webRows[svc.key] = nil }
        publishLibrary()
        state.services = currentServices()
        Task { await DeviceLink.shared.register() }
    }

    /** Relay events arrive in bursts; one /sync after the burst is enough. */
    private func scheduleSync() {
        if syncTask != nil { return }
        syncTask = Task {
            await sleep(seconds: 0.8)
            await pullSync()
            syncTask = nil
        }
    }

    // -- relay events -------------------------------------------------------

    private func onRelayMessage(_ msg: JSON) {
        let p = msg.obj("payload") ?? [:]
        switch msg.str("type") {
        case "player":
            let doc = p
            Task { await applyPlayer(doc) }
            return
        case "player.audio":
            // The playing device's bitrate, each second: only from the device that holds the sound.
            guard !isPhone, !solo, !jamFollow, otherDeviceHoldsPlayer, p.str("device") == playerDoc?.str("device") else { return }
            showRemoteAudio(p.obj("audio"))
            return
        case "nowPlaying":
            // The shared player says what plays; this is the old way.
            if playerDoc != nil && !solo && (otherDeviceHoldsPlayer || playerActive) { return }
            let t = Relay.trackFromNowPlaying(p)
            if !t.id.isEmpty || !t.title.isEmpty { state.track = t }
            state.playing = p.bool("playing", state.playing)
            if state.playbackMode == .remoteDesktop {
                progress = Progress(
                    position: p.double("position"),
                    duration: t.duration > 0 ? t.duration : state.track?.duration ?? 0,
                    playing: state.playing,
                    anchor: uptime()
                )
            }
        case "cloud.audio":
            onCloudAudio(p)
            return
        case "jam", "social":
            // Listen together: a jam's state, or a friend's news.
            let type = msg.str("type")
            Task { await together.onRelay(type, p) }
            return
        case "lyrics":
            // The desktop engine's answer to "lyrics.get".
            let id = p.str("trackId")
            // Only for the song on screen, which it is judged against: an older
            // engine's copy of another version is left for the phone's lookup.
            if let song = state.displayState().track, song.id == id,
               let found = SongLyrics.from(id, p.obj("lyrics")), !LyricsLogic.doubtful(found, song.lyricSong) {
                lyricsFound(found, id, song.lyricsKey)
            }
            return
        case "control":
            // The pump starts from the droplet's whole backlog, so a command
            // from a while ago must not replay on launch.
            let sent = ISO8601DateFormatter.flexible(msg.str("sentAt"))
            if let sent, Date().timeIntervalSince(sent) < 30 { onControl(p) }
            return
        case "login":
            let prompt = LoginPrompt(service: p.str("service"), url: p.str("url"), code: p.str("code"), error: p.str("error"))
            // Spotify's page does the whole sign-in; YouTube Music needs its
            // code shown first.
            // Either way how it goes shows on the service's card in Settings >
            // Accounts, never over the screen.
            if prompt.error.isEmpty && prompt.code.isEmpty && !prompt.url.isEmpty { openUrl(prompt.url) }
            let flow: SignInFlow
            if !prompt.error.isEmpty {
                flow = SignInFlow(step: .failed, detail: prompt.error, url: prompt.url, engine: true)
            } else if !prompt.code.isEmpty {
                flow = SignInFlow(step: .code, detail: "Open Google's page, sign in with the Google account you use for YouTube Music, and enter this code",
                                  code: prompt.code, url: prompt.url, engine: true)
            } else {
                flow = SignInFlow(step: .page, detail: "Finish signing in in the page that opened", url: prompt.url, engine: true)
            }
            setFlow(prompt.service, flow)
            return
        case "session.request", "session.offer", "devices.changed":
            // Between this account's devices (round 2 I).
            DeviceLink.shared.handle(msg)
            return
        case "prefs":
            // Another device changed the account's preferences.
            applyPrefs(p)
            return
        case "playlist.tracks":
            onPlaylistPage(p)
        case "search":
            break       // searches are answered on this phone itself now
        default:
            break
        }
        scheduleSync()
    }

    private func onPlaylistPage(_ p: JSON) {
        guard let selected = state.selectedPlaylist, selected.source == p.str("source"), selected.id == p.str("id") else { return }
        let offset = p.int("offset")
        let page = Sync.tracks(p.arr("tracks"))
        let before = state.playlistTracks
        var seen = Set<String>()
        let merged = (Array(before.prefix(offset)) + page + Array(before.dropFirst(offset + page.count)))
            .filter { seen.insert($0.id.ifEmpty($0.title)).inserted }
        let total = p.int("total"), hasMore = p.bool("hasMore")
        state.playlistTracks = merged
        state.playlistLoading = false
        state.playlistLoadingMore = false
        state.playlistHasMore = hasMore
        state.playlistTotal = total
        state.playlistError = p.bool("restricted") ? p.str("hint") : p.str("error")
        let key = playlistKey(selected), cache = deviceCache
        Task.detached { cache.savePlaylist(key, merged, total: total, hasMore: hasMore) }
        // Every page here: the row counts the list it now holds.
        if !hasMore && !merged.isEmpty {
            keptCounts["\(selected.source):\(selected.id)"] = merged.count
            recount()
        }
        if playWhenLoaded == selected.id && !merged.isEmpty {
            playWhenLoaded = nil
            playList(merged, 0, name: selected.name)
        }
    }

    private func onCloudAudio(_ p: JSON) {
        let ready = p.str("state") == "ready"
        let videoId = p.str("videoId")
        let job = pending.removeValue(forKey: p.str("requestId"))
        if ready && !videoId.isEmpty {
            serverCached.insert(videoId)
            learn(p.str("trackId").ifEmpty(job?.track.id ?? ""), videoId)
        }
        guard let job else { return }
        let error = p.str("error").ifBlank("Cloud audio is unavailable")
        switch job.purpose {
        case .play(let tag):
            if tag != playTag || startedTag == tag { return }
            if ready && isRejected(job.track, videoId) {
                // The server found the very copy refused as another recording.
                failVisibly("Not playing \(job.track.title): no copy of its length",
                            "The server's copy is video \(videoId), already refused as another recording of this song; skipped",
                            job.track, "jukebox", details: "\(job.track.source):\(job.track.id) \u{B7} video \(videoId)")
                skipCurrent()
            } else if ready {
                playRoute = "engine"
                pInfo("The server has a copy now", job.track, "jukebox", details: "video \(videoId)")
                // A song moved here mid-way (YouTube refused it) carries on from its second.
                playStreamAtTier(videoId, tag: tag, duration: job.track.duration, at: max(resumingAt, 0))
            } else {
                // No match on either provider, or the upload failed: skip
                // this song rather than leave the player paused on it.
                log.warning("cloud.audio failed for \(job.track.title, privacy: .public): \(error, privacy: .public)")
                failVisibly("Couldn't play \(job.track.title) - skipped it", "The server could not get a copy: \(error); skipped", job.track, "jukebox")
                skipCurrent()
            }
        case .warm:
            if ready { AudioCache.precache(videoId) }
        case .save:
            if ready { saveLocal(job.track, videoId, announce: true) } else { showStatus(error, "error") }
        case .download:
            // Hand the finished upload to the downloader, which counts it and
            // copies it to the phone in its own time.
            downloadInbox.append(Downloaded(ready: ready, track: job.track.with(videoId: videoId.ifEmpty(job.track.videoId)), error: p.str("error")))
        }
    }

    // -- phone playback -----------------------------------------------------

    /** Play [queue] from [index] on the phone. The UI updates first; audio follows. */
    private func playLocalQueue(_ queue: [Track], _ index: Int, name: String?) {
        if queue.isEmpty { return }
        localDirty = true
        persistLocalQueueSoon(queue, name: name ?? state.localQueueName)
        var start = min(max(index, 0), queue.count - 1)
        if !state.online && !canPlayOffline(queue[start]) {
            // Offline and this song is not on the phone: skip to the nearest
            // saved song instead of failing the queue on it.
            var skipped = 0
            while skipped < queue.count && !canPlayOffline(queue[start]) {
                start = (start + 1) % queue.count
                skipped += 1
            }
            if skipped >= queue.count {
                state.localPreparing = false
                state.localPlaying = false
                state.localError = "Offline and no saved songs on this phone"
                phonePlayer?.stop()
                return
            }
        }
        let track = queue[start]
        var s = state
        s.localQueue = queue
        s.localQueueIndex = start
        if let name { s.localQueueName = name }
        s.localTrack = track
        s.localPlaying = false
        s.localPreparing = true
        s.localError = ""
        s.localTrouble = ""
        state = s
        startTrack(track)
        warm((1...3).compactMap { queue[safe: start + $0] })
    }

    private func canPlayOffline(_ track: Track) -> Bool {
        let v = videoIdOf(track)
        return !v.isEmpty && localFiles[v] != nil || track.source == "sc" && hotFile(Self.scKey(track.id)) != nil
    }

    private func startTrack(_ track: Track) {
        playTag += 1
        let tag = playTag
        spotifyStandIn = nil
        spotifyHandoffActiveTag = 0
        spotifyHandoffTrack = nil
        spotifyHandoffWasPlaying = false
        tapAt = uptime()
        watchStart(tag, track)
        saveTask?.cancel()
        progress = Progress(position: 0, duration: track.duration, playing: false, anchor: tapAt)
        rateTick()                          // the last song's number goes at once
        // "Play on SoundCloud" for this one song, or "Prefer SoundCloud" in
        // Settings. Picked by hand, a full upload by someone else will do and
        // a saved copy is skipped (as on the desktop); the standing setting
        // only takes the artist's own upload.
        // Then this song's own pick in Song prep, before Settings.
        let picked = oneOffPrefer[track.id] == nil ? SongPrep.shared.pick(track).play : ""
        let oneOff = oneOffPrefer.removeValue(forKey: track.id) ?? (picked == "spotify" ? "spotify" : nil)
        let prefer = oneOff ?? state.playbackSource
        spotifyHandoffAllowedTag = oneOff == nil && prefer == "spotify" && state.playbackSource == "spotify" ? tag : 0
        // The saved choice stays as it is; this phone just can't follow it now.
        if oneOff == nil && prefer == "spotify" && track.source == "spotify" && !Spotify.shared.hasLogin && !preferNoteShown {
            preferNoteShown = true
            showStatus("Spotify isn't signed in on this device - playing from YouTube Music", "info")
        }
        log.info("tap \(track.title, privacy: .public) (\(track.source, privacy: .public)) prefer=\(prefer, privacy: .public) spotifyLogin=\(Spotify.shared.hasLogin) spotifyReady=\(Spotify.shared.ready)")
        let reason = playReason
        playReason = "tap"
        if let prev = lastPlaying, reason == "tap", prev != track {
            // The song that was on when another one was picked.
            pInfo("Stopped at \(at(phonePlayer?.currentPosition ?? 0)) for another song", prev, routeSource())
        }
        lastPlaying = nil
        playVideoId = ""
        resumeTag = 0
        resumeTries = 0
        resumingAt = -1
        let preferLabel = Omp.sourceOptions.first { $0.0 == prefer }?.1 ?? prefer
        pInfo("Play requested (\(reason)) \u{B7} \(ConsoleLog.sourceLabel(ConsoleLog.serviceOf(track))) song"
                + (oneOff != nil ? " \u{B7} picked: play on \(Omp.sourceLabel(oneOff!))" : " \u{B7} preferred: \(preferLabel)"),
              track,
              details: "duration \(Omp.fmtTime(track.duration)) \u{B7} Spotify player "
                + (Spotify.shared.ready ? "ready" : Spotify.shared.hasLogin ? "not connected yet" : "signed out")
                + " \u{B7} " + (state.online ? "online" : "offline"))
        if playPicked(track, oneOff == "jukebox" ? "server" : picked, tag: tag) { return }
        if prefer == "spotify" && track.source == "spotify" && Spotify.shared.hasLogin {
            let connecting = !Spotify.shared.ready && uptime() >= spotifyRestUntil
            if !spotifyCanStart() {
                pWarn("Source: not Spotify \u{2014} its player is \(uptime() < spotifyRestUntil ? "resting after a failure" : "still connecting"); the YouTube copy instead", track, "spotify")
                if connecting && spotifyHandoffAllowedTag == tag { spotifyStandIn = (track, tag) }
                return playYouTubeInstead(track, tag: tag)
            }
            pInfo("Source: Spotify \u{2014} Spotify preferred and its player is ready", track, "spotify")
            return playSpotifyHere(track, tag: tag)
        }
        if oneOff == "spotify" && track.source != "spotify" && Spotify.shared.hasLogin {
            playRoute = "spotify"
            Task { @MainActor in
                let found = await Spotify.shared.search("\(track.title) \(track.artist)")
                guard tag == playTag else { return }
                if let alt = found.first(where: { Match.sameSong($0, track) }) {
                    pInfo("Source: Spotify \u{2014} matched \u{201C}\(alt.title)\u{201D} by \(alt.artist) (\(Omp.fmtTime(alt.duration)))", track, "spotify",
                          details: "spotify:track:\(alt.id)")
                    playSpotifyHere(alt, tag: tag, display: track)
                } else {
                    pWarn("Spotify has no same-length match among \(found.count) results; the usual way", track, "spotify")
                    showStatus("Spotify doesn't have this song - playing it the usual way", "info")
                    startUsual(track, tag: tag)
                }
            }
            return
        }
        if prefer == "sc" && track.source != "sc" {
            playRoute = "soundcloud"
            Task { @MainActor in
                let alt = await SoundCloud.shared.equivalent(of: track, loose: oneOff != nil)
                guard tag == playTag else { return }
                if let alt {
                    pInfo("Source: SoundCloud \u{2014} matched \u{201C}\(alt.title)\u{201D} by \(alt.artist) (\(Omp.fmtTime(alt.duration)))", track, "sc",
                          details: "sc:\(alt.id)")
                    playSoundCloud(alt, tag: tag, fallback: track)
                } else {
                    pInfo("SoundCloud has no full-length copy by this artist; the usual way", track, "sc")
                    if oneOff != nil { showStatus("SoundCloud has no full-length copy of this song - playing it the usual way", "info") }
                    startUsual(track, tag: tag)
                }
            }
            return
        }
        startUsual(track, tag: tag)
    }

    func startUsual(_ track: Track, tag: Int) {
        let videoId = videoIdOf(track)
        let saved = (localFiles[videoId] ?? keptFiles[videoId]).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        if !saved, track.source == "ytm", let why = state.gone[videoId] {
            pWarn("Skipped: the video is gone from YouTube (\(why))", track, "ytm", details: "video \(videoId)")
            state.localError = "Skipped \(track.title): \(why)"
            return skipCurrent()
        }
        if track.source == "sc", let file = hotFile(Self.scKey(track.id)) {
            // The whole song is on the phone already (made hot ahead of time).
            playRoute = "file"
            playVideoId = ""
            let kbps = Self.fileKbps(file, track.duration)
            pInfo("Source: phone copy \u{2014} the SoundCloud song, loaded ahead", track, "sc", details: "file \(file.lastPathComponent)")
            setSounding("", copy: "sc:" + track.id, declared: kbps)
            phone.playFile(file, tag: tag, duration: track.duration)
        } else if track.source != "sc", let better = betterThanSaved(videoId, track) {
            // Saved at a lower rate than the quality chosen: the server's copy
            // at the tier plays, and replaces the saved one behind it.
            playRoute = "stream"
            pInfo("Source: server copy \u{2014} the copy on this phone is \(better.saved) kbps, below your quality; \(better.variant.kbps) kbps plays and replaces it",
                  track, "jukebox", details: "video \(videoId) \u{B7} copy \(better.variant.name)")
            upgradeSaved(videoId, copy: better.variant.name)
            playStreamAtTier(videoId, tag: tag, duration: track.duration)
        } else if track.source == "sc" && (state.online || !saved) {
            // A SoundCloud song plays its own SoundCloud stream (round 2 M.4):
            // a YouTube copy found by searching its title is another recording
            // as often as not. Offline, a copy saved here may stand in (its
            // length is checked when it starts).
            playRoute = "soundcloud"
            pInfo("Source: SoundCloud \u{2014} a SoundCloud song plays its own stream", track, "sc", details: "sc:\(track.id)")
            playSoundCloud(track, tag: tag, fallback: nil)
        } else if let file = localFiles[videoId] ?? keptFiles[videoId], FileManager.default.fileExists(atPath: file.path) {
            playRoute = "file"
            checkedFile(file, videoId, track, tag: tag) { [weak self] in self?.playSaved(file, videoId, track, tag: tag) }
        } else if track.source == "spotify" && Spotify.shared.hasLogin {
            let connecting = !Spotify.shared.ready && uptime() >= spotifyRestUntil
            if spotifyCanStart() {
                pInfo("Source: Spotify \u{2014} a Spotify song, player ready", track, "spotify")
                playSpotifyHere(track, tag: tag)
            } else {
                pWarn("Source: not Spotify \u{2014} its player is \(uptime() < spotifyRestUntil ? "resting after a failure" : "still connecting"); the YouTube copy instead", track, "spotify")
                if connecting, spotifyHandoffAllowedTag == tag, state.playbackSource == "spotify" {
                    spotifyStandIn = (track, tag)
                }
                playYouTubeInstead(track, tag: tag)
            }
        } else if !videoId.isEmpty && (serverCached.contains(videoId) || !serverMapLoaded) {
            playRoute = AudioCache.isWarm(videoId) ? "warm asset" : "stream"
            pInfo("Source: server copy \u{2014} " + (serverCached.contains(videoId) ? "the server has it" : "server list not loaded yet; trying it")
                    + (playRoute == "warm asset" ? ", start already on the phone" : ""), track, "jukebox", details: "video \(videoId)")
            playStreamAtTier(videoId, tag: tag, duration: track.duration)
        } else if !videoId.isEmpty {
            pInfo("Source: YouTube direct \u{2014} not on the server", track, "ytm", details: "video \(videoId)")
            playYouTubeDirect(videoId, track: track, tag: tag)
        } else {
            pInfo("Source: YouTube Music search \u{2014} no YouTube copy known yet", track, "ytm")
            playYouTubeInstead(track, tag: tag, searchOnly: true)
        }
    }

    /** The copy of `videoId` saved on this phone, as `track`. */
    private func playSaved(_ file: URL, _ videoId: String, _ track: Track, tag: Int) {
        guard tag == playTag else { return }
        playRoute = "file"
        playVideoId = videoId
        // Played now: the last a limit on songs on disk lets go.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        // Its size over its length: which stored copy it is, not the rate shown.
        let bytes = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.doubleValue ?? 0
        let kbps = track.duration > 1 ? Int(bytes * 8 / track.duration / 1000) : 0
        pInfo("Source: phone copy \u{2014} saved on this phone", track, "jukebox",
              details: "file \(file.lastPathComponent) \u{B7} \(Omp.fmtBytes(Int64(bytes))) \u{B7} video \(videoId)")
        // Saved from one of the droplet's copies: the one of the same rate.
        var copy = ""
        if let v = AudioCache.variant(videoId), abs(v.kbps - kbps) < 20, v.name.contains(".") { copy = v.name }
        setSounding(videoId, copy: copy, declared: kbps)
        phone.playFile(file, tag: tag, duration: track.duration)
    }

    /**
     * A saved copy standing in for `track` plays (`play`) only when it is the
     * song's length; else it is refused and the song goes its own way. The
     * server's measure of that video is trusted both ways; without it (offline)
     * the file's own length, read here, only when it is too short: AVFoundation
     * may read a fragmented file as longer than it is, never shorter. Each
     * takes a moment at most; unknown plays as before.
     */
    private func checkedFile(_ file: URL, _ videoId: String, _ track: Track, tag: Int, play: @escaping () -> Void) {
        guard isStandIn(track, videoId) && track.duration > 0 else { return play() }
        let want = track.duration
        func decide(server: Double, file local: Double) {
            guard tag == playTag else { return }
            if server > 0 {
                if CopyLength.fits(want: want, got: server) { return play() }
                return refuseCopy(track, videoId, got: server, from: "the server's measure of the copy saved here", tag: tag)
            }
            if CopyLength.endedEarly(want: want, at: local) {
                return refuseCopy(track, videoId, got: local, from: "the copy saved on this phone", tag: tag)
            }
            play()
        }
        if let known = copySeconds[videoId] { return decide(server: known, file: 0) }
        let online = state.online
        Task { @MainActor in
            var server = 0.0, local = 0.0
            if online { server = await within(1.5, 0.0) { [weak self] in await self?.serverCopySeconds(videoId) ?? 0 } }
            if server == 0 { local = await within(1.5, 0.0) { [weak self] in await self?.fileSeconds(file) ?? 0 } }
            decide(server: server, file: local)
        }
    }

    /**
     * A SoundCloud song from SoundCloud itself, this phone's own request. A
     * stand-in that will not stream goes the row's own song's usual way; the
     * song itself goes to YouTube Music only for the same recording.
     */
    private func playSoundCloud(_ track: Track, tag: Int, fallback: Track?, at start: Double = 0) {
        Task { @MainActor in
            do {
                let stream: SoundCloud.Stream
                if let a = scAhead.removeValue(forKey: track.id), a.until > Date().timeIntervalSince1970 {
                    stream = a.stream
                } else {
                    stream = try await SoundCloud.shared.resolve(track.id)
                }
                guard tag == playTag else { return }
                let asset = await AudioCache.soundCloudAsset(stream)
                guard tag == playTag else { return }
                let copy = "sc:" + track.id
                playVideoId = ""
                pInfo("Stream: SoundCloud \(stream.hls ? "HLS" : "progressive") \(stream.codec.uppercased()) ~\(stream.kbps) kbps"
                        + (start > 0 ? " from \(at(start))" : ""),
                      fallback ?? track, "sc", details: "sc:\(track.id) \u{B7} host \(stream.url.host ?? "")")
                setSounding("", copy: copy, declared: stream.kbps)
                // SoundCloud's own statement of the length beats whatever the
                // queue row carried; the player never invents one.
                let length = stream.duration > 0 ? stream.duration : track.duration
                phone.playAsset(asset, tag: tag, duration: length, at: start)
            } catch {
                guard tag == playTag else { return }
                log.info("soundcloud \(track.id) not playable here: \(String(describing: error))")
                let why = (error as? SoundCloud.Unplayable)?.reason ?? error.localizedDescription
                pWarn("SoundCloud refused its stream: \(why)", fallback ?? track, "sc", details: "sc:\(track.id) \u{B7} \(String(describing: type(of: error)))")
                // A stand-in that will not play: the row's own song, the usual way.
                if let fallback { return startUsual(fallback, tag: tag) }
                // Its own song elsewhere, only when it is the same recording:
                // YouTube Music's match by title, artist and length (Match.sameSong);
                // the server's copy is checked by its length when it starts.
                phone.stop()
                pInfo("Looking for the same recording on YouTube Music (title, artist and length must agree)", track, "ytm")
                playYouTubeInstead(track, tag: tag, searchOnly: true)
            }
        }
    }

    /**
     * A YouTube song the droplet has no copy of: straight from YouTube, the
     * guest stream. Nothing is asked of any other device.
     */
    func playYouTubeDirect(_ videoId: String, track: Track, tag: Int, at start: Double = 0, play: Bool = true) {
        if uptime() < youtubeRefusedUntil {
            pInfo("Source: the server's copy \u{2014} YouTube refused this phone's last stream (HTTP 403), so it is not asked again for a while",
                  track, "jukebox", details: "video \(videoId)")
            return playFromServer(track, videoId, tag: tag, at: start)
        }
        playRoute = "youtube"
        Task { @MainActor in
            do {
                let stream = try await YouTubeDirect.shared.audio(videoId)
                guard tag == playTag else { return }
                // A stand-in's video must be the song's length (YouTube states it).
                if isStandIn(track, videoId) && !CopyLength.fits(want: track.duration, got: stream.duration) {
                    return refuseCopy(track, videoId, got: stream.duration, from: "YouTube's own length", tag: tag)
                }
                let copy = "yt:" + videoId
                playVideoId = videoId
                let expires = Date(timeIntervalSince1970: stream.expires).formatted(date: .omitted, time: .shortened)
                pInfo("Stream: YouTube direct \u{B7} itag \(stream.itag) \u{B7} \(stream.kbps) kbps AAC" + (start > 0 ? " from \(at(start))" : ""),
                      track, "ytm", details: "video \(videoId) \u{B7} address expires \(expires) \u{B7} tied to this network")
                setSounding(videoId, copy: copy, declared: stream.kbps)
                phone.playYouTube(stream.url, videoId: videoId, tag: tag, duration: track.duration, at: start, play: play)
            } catch let gone as YouTubeDirect.Gone {
                markGone(videoId, gone.reason)
                guard tag == playTag else { return }
                phone.stop()
                failVisibly("Skipped \(track.title): \(gone.reason)", "YouTube: the video is gone (\(gone.reason)); skipped", track, "ytm", details: "video \(videoId)")
                state.localError = "Skipped \(track.title): \(gone.reason)"
                skipCurrent()
            } catch {
                guard tag == playTag else { return }
                log.info("youtube \(videoId) direct refused: \(String(describing: error))")
                pWarn("YouTube refused this phone a stream: \(String(describing: error)); asking the server for its copy", track, "ytm", details: "video \(videoId)")
                playRoute = "engine"
                phone.stop()
                requestCloud(track.with(videoId: videoId), .play(tag: tag))
            }
        }
    }

    /**
     * The server's copy of `videoId` from `start`: streamed when the server
     * has it, else the server fetches it first (it reaches YouTube with the
     * tokens this phone lacks) and it plays from there once ready.
     */
    private func playFromServer(_ track: Track, _ videoId: String, tag: Int, at start: Double) {
        if serverCached.contains(videoId) {
            playRoute = "stream"
            playStreamAtTier(videoId, tag: tag, duration: track.duration, at: start)
        } else {
            playRoute = "engine"
            phone.stop()
            requestCloud(track.with(videoId: videoId), .play(tag: tag))
        }
    }

    /**
     * Spotify connected while a Spotify song plays its YouTube stand-in (it
     * was still connecting at the tap): the song moves to Spotify at the same
     * second, playing or paused as it was, once per song.
     */
    private func spotifyStandInBecameReady() {
        guard Spotify.shared.ready,
              let standIn = spotifyStandIn,
              standIn.tag == playTag,
              startedTag == standIn.tag,
              spotifyHandoffAttemptedTag != standIn.tag,
              spotifyHandoffAllowedTag == standIn.tag,
              state.playbackSource == "spotify",
              state.localTrack?.id == standIn.track.id,
              state.localTrack?.source == "spotify",
              ["youtube", "stream", "warm asset"].contains(playRoute),
              let player = phonePlayer,
              !player.onSpotify else { return }

        let position = player.currentPosition
        guard standIn.track.duration - position > 10 else {
            spotifyStandIn = nil
            return
        }
        spotifyHandoffAttemptedTag = standIn.tag
        spotifyHandoffActiveTag = standIn.tag
        spotifyHandoffTrack = standIn.track
        spotifyStandIn = nil
        let wasPlaying = player.isPlaying
        spotifyHandoffWasPlaying = wasPlaying
        pInfo("Switched to Spotify (320 kbps) at \(at(position)): its player connected after the song started", standIn.track, "spotify")
        playSpotifyHere(standIn.track, tag: standIn.tag, at: position, shouldPlay: wasPlaying)

        Task { @MainActor [weak self] in
            await sleep(seconds: 4)
            guard let self, self.spotifyHandoffActiveTag == standIn.tag else { return }
            if self.phonePlayer?.spotifyLoaded == true {
                self.spotifyHandoffActiveTag = 0
                self.spotifyHandoffTrack = nil
                self.spotifyHandoffWasPlaying = false
            } else {
                self.failSpotifyHandoff(tag: standIn.tag)
            }
        }
    }

    private func failSpotifyHandoff(tag: Int) {
        guard spotifyHandoffActiveTag == tag,
              tag == playTag,
              let track = spotifyHandoffTrack,
              let player = phonePlayer else { return }
        let position = player.currentPosition
        let wasPlaying = spotifyHandoffWasPlaying
        spotifyHandoffActiveTag = 0
        spotifyHandoffTrack = nil
        spotifyHandoffWasPlaying = false
        spotifyRestUntil = uptime() + Self.spotifyRest
        Spotify.shared.reconnect()
        pWarn("Spotify did not start after connecting; returning to the YouTube copy at \(at(position))", track, "spotify")
        playYouTubeInstead(track, tag: tag, at: position, play: wasPlaying)
    }

    /**
     * Whether a tap should go to Spotify: only when its player is connected
     * and not resting after a failure. A Spotify that is still connecting (or
     * cannot) used to cost every tap 4 s of silence before YouTube took over;
     * now the YouTube copy plays at once and Spotify is woken behind it.
     */
    private func spotifyCanStart() -> Bool {
        if uptime() < spotifyRestUntil { return false }
        if Spotify.shared.ready { return true }
        Spotify.shared.start()
        return false
    }

    /**
     * A song Spotify did not start (or is resting from): its YouTube copy,
     * straight from YouTube on this phone - the droplet's map first, else a
     * YouTube Music search here. The engine only when neither finds it.
     * `searchOnly`: the map's match is not trusted (a SoundCloud song, or one
     * whose copy was refused); only YouTube Music's same-recording match.
     */
    private func playYouTubeInstead(_ track: Track, tag: Int, searchOnly: Bool = false, at start: Double = 0, play: Bool = true) {
        playRoute = "youtube"
        Task { @MainActor in
            var vid = searchOnly ? "" : videoIdOf(track)
            let searched = vid.isEmpty
            if vid.isEmpty {
                let found = await YouTubeDirect.shared.search("\(track.title) \(track.artist.split(separator: ",").first.map(String.init) ?? "")")
                // Never a video already refused as another recording of this song.
                vid = found.first(where: { Match.sameSong($0, track) && !isRejected(track, $0.id) })?.id ?? ""
            }
            guard tag == playTag else { return }
            if vid.isEmpty {
                pWarn("YouTube Music has no same recording (title, artist and length within 4 s); asking the server for a copy", track, "ytm")
                playRoute = "engine"
                requestCloud(track, .play(tag: tag))
                return
            }
            if searched { pInfo("Matched on YouTube Music: video \(vid)", track, "ytm") }
            learn(track.id, vid)
            if serverCached.contains(vid) {
                // The droplet's copy: Premium, and usually loaded ahead.
                playRoute = AudioCache.isWarm(vid) ? "warm asset" : "stream"
                pInfo("Source: server copy of the YouTube match", track, "jukebox", details: "video \(vid)")
                playStreamAtTier(vid, tag: tag, duration: track.duration, at: start, play: play)
                return
            }
            pInfo("Source: YouTube direct \u{2014} the server has no copy", track, "ytm", details: "video \(vid)")
            playYouTubeDirect(vid, track: track, tag: tag, at: start, play: play)
        }
    }

    /**
     * A Spotify song on this phone's own Spotify player (Spotify.swift), at
     * 320 kbps. `display` is the row on screen when it is a stand-in for a
     * song from another service.
     */
    private func playSpotifyHere(_ track: Track, tag: Int, display: Track? = nil, at start: Double = 0, shouldPlay: Bool = true) {
        playRoute = "spotify"
        playVideoId = ""
        Spotify.shared.start()
        pInfo("Stream: Spotify (librespot) \u{B7} up to 320 kbps" + (start > 0 ? " from \(at(start))" : ""), display ?? track, "spotify",
              details: "spotify:track:\(track.id)")
        setSounding("", copy: "", declared: 0)
        phone.onSpotifyNominal = { [weak self] nominal in
            guard let self, tag == self.playTag, self.state.audioDeclared != nominal else { return }
            self.state.audioDeclared = nominal
        }
        phone.playSpotify("spotify:track:" + track.id, tag: tag,
                          duration: track.duration > 0 ? track.duration : (display?.duration ?? 0), at: Int(start * 1000), play: shouldPlay)
        // The queue's next Spotify song waits loaded on a standby player.
        let q = state.localQueue, i = state.localQueueIndex
        if let next = q[safe: i + 1], next.source == "spotify", !next.id.isEmpty {
            phone.stageSpotify("spotify:track:" + next.id)
        }
    }

    /**
     * No song may load forever. A route that has not started the song in
     * time is given up on: Spotify gets a new connection and one more try,
     * then the song goes the way a song Spotify will not play goes (your
     * server finds it on YouTube); a stream that hangs goes the failed-stream
     * way. Whatever took over gets 40 seconds, then the song is skipped.
     */
    private func watchStart(_ tag: Int, _ track: Track) {
        Task { @MainActor [weak self] in
            // Spotify starts a song in about a second: past 4 s it is not
            // going to (it waited 22 s here, then went the slow way).
            await sleep(seconds: 4)
            guard let self, tag == self.playTag, self.startedTag != tag, self.isPhone else { return }
            if self.playRoute == "spotify" {
                log.warning("spotify did not start \(track.title, privacy: .public) in 4 s; YouTube instead, new connection behind it")
                self.onFailed(tag: tag, notOnServer: true, message: "Spotify did not start the song in 4 s")
            }
            await sleep(seconds: 6)
            guard tag == self.playTag, self.startedTag != tag else { return }
            if self.playRoute != "engine" && self.playRoute != "spotify" {
                // (The server fetching a song it has never had takes a while: that one is only waited for.)
                await sleep(seconds: 5)
                guard tag == self.playTag, self.startedTag != tag else { return }
                self.onFailed(tag: tag, notOnServer: false, message: "The \(self.routeLabel()) stream did not start in 15 s")
            }
            await sleep(seconds: 40)
            guard tag == self.playTag, self.startedTag != tag else { return }
            log.warning("gave up on \(track.title, privacy: .public): nothing started it")
            self.failVisibly("Couldn't start \(track.title) - skipped it", "Nothing started the song in a minute (last try: \(self.routeLabel())); skipped", track)
            self.skipCurrent()
        }
    }

    /**
     * Wi-Fi to 4G, or back. Connections and addresses from the old network
     * are dead: YouTube's stream addresses (tied to the old address), songs
     * half-loaded ahead, and the Spotify player's connection - which gets a
     * new one, and the song it was on is loaded again where it was. Going
     * from 4G onto Wi-Fi leaves the 4G connection working, so a Spotify song
     * playing then is left alone.
     */
    private func networkChanged(_ old: String, _ new: String) {
        log.info("network \(old, privacy: .public) -> \(new, privacy: .public)")
        ConsoleLog.shared.info("Network", "Network changed: \(old) \u{2192} \(new)" + (isPhone && state.localPlaying ? " while playing (\(routeLabel()))" : ""),
                               isPhone ? state.localTrack : nil,
                               details: "YouTube addresses from the old network are dropped (they answer 403 elsewhere); Spotify reconnects")
        Task { await YouTubeDirect.shared.forgetStreams() }
        AudioCache.clear()
        youtubeRefusedUntil = 0             // another network: YouTube gets another chance
        let playingSpotify = isPhone && state.localPlaying && phonePlayer?.onSpotify == true
        if old == "cellular" && new == "wifi" && playingSpotify { return }
        Spotify.shared.reconnect()
    }

    // -- where a song plays from -----------------------------------------

    /** "Play on..." for one press: the service picked for that song. */
    private var oneOffPrefer: [String: String] = [:]

    /**
     * Play this song from the service picked. Here, SoundCloud plays from
     * SoundCloud and YouTube from YouTube; Spotify's own player comes to the
     * phone in a later update, so it is YouTube's copy until then. On the
     * desktop, the desktop does exactly what its own menu does.
     */
    func playOn(_ t: Track, _ service: String) {
        if !isPhone {
            remote("playtrack", ["track": t.toJSON(), "prefer": service])
            return
        }
        if service == "spotify" && !Spotify.shared.hasLogin {
            showStatus("Sign in to Spotify on the desktop first - playing YouTube Music's copy", "info")
        }
        oneOffPrefer[t.id] = service
        playTrack(t)
    }

    /**
     * Fix artwork: the droplet chooses the song's cover again from the best
     * source there is, and every device - this one first - gets the new one.
     * Straight to the droplet: no desktop needs to be on.
     */
    func fixArtwork(_ t: Track) {
        let key = t.artKey
        if key.isEmpty || state.artworkProgress[key] != nil { return }
        state.artworkProgress[key] = 5
        showStatus("Fixing the artwork for \(t.title)…", "info")
        Task {
            let ok = await ArtLoader.shared.refresh(t)
            state.artworkProgress[key] = nil
            showStatus(ok ? "Artwork fixed" : "No better artwork was found", ok ? "ok" : "error")
        }
    }

    /**
     * Stream the copy at the tier chosen in Settings - or the best below it,
     * which is what the droplet answers when it has nothing at the tier yet.
     * A song seen on screen has been asked already; one that has not waits at
     * most a moment for the answer, then plays the original.
     */
    func playStreamAtTier(_ videoId: String, tag: Int, duration: Double, at start: Double = 0, play: Bool = true) {
        func go() {
            guard tag == playTag else { return }
            let v = AudioCache.variant(videoId)
            let copy = (v?.name.contains(".") ?? false) ? v!.name : ""
            playVideoId = videoId
            pInfo("Stream: server copy" + (v.map { " \u{B7} \($0.kbps) kbps" + ($0.inTier ? "" : " (below the \(AudioCache.rung()) tier)") } ?? "")
                    + (playRoute == "warm asset" ? " \u{B7} start from the phone's cache" : "")
                    + (start > 0 ? " from \(at(start))" : ""),
                  state.localTrack, "jukebox", details: "video \(videoId) \u{B7} copy \(copy.isEmpty ? "original" : copy)")
            setSounding(videoId, copy: copy, declared: v?.kbps ?? 0)
            phone.playStream(videoId, tag: tag, duration: duration, at: start, play: play)
        }
        // A stand-in's stored copy must be the song's length (the server's
        // bytes over its measured rate): else it is another recording.
        let song = state.localTrack
        let checked = song.map { isStandIn($0, videoId) && $0.duration > 0 } ?? false
        func wrong(_ got: Double) -> Bool {
            guard checked, let t = song, !CopyLength.fits(want: t.duration, got: got) else { return false }
            refuseCopy(t, videoId, got: got, from: "the server's stored copy", tag: tag)
            return true
        }
        if checked, let known = copySeconds[videoId], wrong(known) { return }
        if checked && copySeconds[videoId] == nil {
            Task { @MainActor in
                let needVariant = AudioCache.variant(videoId) == nil
                let ask = Task { @MainActor in if needVariant { await AudioCache.lookup([videoId]) } }
                // At most a moment for the length; unknown plays as before
                // (the player's own length is checked once it starts).
                let got = await within(2, 0.0) { [weak self] in await self?.serverCopySeconds(videoId) ?? 0 }
                await within(0.5, ()) { await ask.value }
                guard tag == playTag else { return }
                if wrong(got) { return }
                go()
                if got == 0 {
                    // Answered late: still refused if it is another length.
                    let late = await serverCopySeconds(videoId)
                    if tag == playTag && playVideoId == videoId { _ = wrong(late) }
                }
            }
            return
        }
        if AudioCache.variant(videoId) != nil { return go() }
        // At the top tier the copy asked for is the best one stored, and that
        // is what the song's plain address plays: it starts now. Which copy
        // that is (the name and rate the stats show) is asked alongside and
        // filled in when it answers. Before, every song not on the phone
        // waited for that answer first: up to 1.5 s with nothing asked for
        // (seen in the phone's log, 2026-12-22: 1.2-1.5 s of each cold start).
        if AudioCache.rung() == "max" {
            go()
            Task { @MainActor in
                await AudioCache.lookup([videoId])
                guard tag == playTag, playVideoId == videoId, let v = AudioCache.variant(videoId) else { return }
                var s = state
                s.audioCopy = v.name.contains(".") ? v.name : ""
                s.audioDeclared = v.kbps
                if s != state { state = s }
            }
            return
        }
        Task { @MainActor in
            let ask = Task { @MainActor in await AudioCache.lookup([videoId]) }
            let timeout = Task { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            // Whichever finishes first: the answer, or a second and a half.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await ask.value }
                group.addTask { await timeout.value }
                await group.next()
                group.cancelAll()
            }
            timeout.cancel()
            go()
        }
    }

    /**
     * Say which copy starts sounding, here or (route "remote") on another
     * device. `declared` is what its service or the server calls its rate: a
     * label for the stats panel's own row. The bitrate itself is measured
     * (rateTick, showRemoteAudio) and starts from nothing.
     */
    private func setSounding(_ videoId: String, copy: String, declared: Int, route: String? = nil) {
        var s = state
        s.audioRoute = route ?? playRoute
        s.audioVideoId = videoId
        s.audioCopy = copy
        s.audioDeclared = declared
        s.audioRate = nil
        s.audioTimeline = []
        if s != state { state = s }
    }

    // -- the playback log (round 2 M.1) ---------------------------------------

    func pInfo(_ msg: String, _ t: Track? = nil, _ source: String? = nil, details: String = "") {
        ConsoleLog.shared.info("Playback", msg, t ?? state.localTrack, source: source, details: details)
    }

    func pWarn(_ msg: String, _ t: Track? = nil, _ source: String? = nil, details: String = "") {
        ConsoleLog.shared.warn("Playback", msg, t ?? state.localTrack, source: source, details: details)
    }

    /** A failure the user is told about: an Error in the log, and the toast opens that entry. */
    private func failVisibly(_ toast: String, _ msg: String, _ t: Track? = nil, _ source: String? = nil, details: String = "") {
        let id = ConsoleLog.shared.error("Playback", msg, t ?? state.localTrack, source: source, details: details)
        showStatus(toast, "error", entry: id)
    }

    /** The service a route's audio comes from, for the log's source filter. */
    private func routeSource(_ route: String? = nil) -> String {
        switch route ?? playRoute {
        case "spotify": return "spotify"
        case "youtube": return "ytm"
        case "soundcloud": return "sc"
        default: return "jukebox"
        }
    }

    private func routeLabel(_ route: String? = nil) -> String {
        let r = route ?? playRoute
        switch r {
        case "file": return "phone copy"
        case "stream", "warm asset", "download": return "server copy"
        case "engine": return "server copy (fetched for this play)"
        case "youtube": return "YouTube direct"
        case "soundcloud": return "SoundCloud"
        case "spotify": return "Spotify (librespot)"
        default: return r.isEmpty ? "unknown" : r
        }
    }

    private func at(_ s: Double) -> String { Omp.fmtTime(s) }

    private func requestCloud(_ track: Track, _ purpose: Purpose) {
        let requestId = UUID().uuidString.lowercased()
        pending[requestId] = Pending(track: track, purpose: purpose)
        if case .play = purpose {
            pInfo("Asking the server to fetch a copy", track, "jukebox",
                  details: track.videoId.isEmpty ? "the server searches by title and artist" : "video \(track.videoId)")
        }
        send("cloud.prepare", ["requestId": requestId, "track": track.toJSON()])
    }

    /**
     * Get the start of these songs onto the phone before anyone taps them.
     * Songs the droplet has are loaded straight away; the rest are handed to
     * the engine to upload, and loaded when it says they are ready.
     */
    private func warm(_ tracks: [Track], ahead: Bool = true) {
        let now = uptime()
        var ask: [JSON] = []
        var onDroplet: [Track] = []
        for t in tracks where !t.id.isEmpty {
            // A SoundCloud song plays its own stream: no YouTube copy to fetch or warm for it.
            if t.source == "sc" { continue }
            let videoId = videoIdOf(t)
            if !videoId.isEmpty && localFiles[videoId] != nil {
                // Saved below the quality chosen: the server makes the tier's copy.
                if serverCached.contains(videoId) && savedBelowTier(videoId, t) { onDroplet.append(t.with(videoId: videoId)) }
                continue
            }
            if !videoId.isEmpty && serverCached.contains(videoId) {
                onDroplet.append(t.with(videoId: videoId))
                continue
            }
            // Asked once: the engine works through every ask and the droplet
            // keeps what it stores, so asking again only repeats the work.
            if warmAsked[t.id] != nil { continue }
            warmAsked[t.id] = now
            let requestId = UUID().uuidString.lowercased()
            let track = videoId.isEmpty ? t : t.with(videoId: videoId)
            pending[requestId] = Pending(track: track, purpose: .warm)
            ask.append(["requestId": requestId, "track": track.toJSON()])
        }
        if !ask.isEmpty { send("cloud.prepare", ["priority": "warm", "tracks": ask]) }
        if !onDroplet.isEmpty { warmAtTier(onDroplet, ahead: ahead) }
        warmDirect(Array(tracks.filter { t in
            let v = videoIdOf(t)
            return !t.id.isEmpty && t.source != "sc" && !(!v.isEmpty && (localFiles[v] != nil || serverCached.contains(v)))
        }.prefix(Self.directAhead)))
    }

    private static let directAhead = 12
    private var directAsked: [String: Double] = [:]
    private var noYouTubeMatch: Set<String> = []
    private var directRunning = 0
    private var directWaiting: [Track] = []

    /**
     * Songs on screen (or next in the queue) the droplet has no copy of: what
     * a tap would do - find it on YouTube Music, ask YouTube for its address,
     * start loading it - done before the tap, two at a time, so the tap
     * plays at once. On mobile data only the finding and the address.
     */
    private func warmDirect(_ tracks: [Track]) {
        let now = uptime()
        for t in tracks {
            // Again after half an hour: YouTube's addresses last a few hours.
            if let last = directAsked[t.id], now - last < 1800 { continue }
            directAsked[t.id] = now
            directWaiting.append(t)
        }
        while directRunning < 2, !directWaiting.isEmpty {
            let t = directWaiting.removeFirst()
            directRunning += 1
            Task { @MainActor in
                await readyFromYouTube(t)
                directRunning -= 1
                warmDirect([])
            }
        }
    }

    private func readyFromYouTube(_ t: Track) async {
        var vid = videoIdOf(t)
        if vid.isEmpty {
            if noYouTubeMatch.contains(t.id) { return }
            let found = await YouTubeDirect.shared.search("\(t.title) \(t.artist.split(separator: ",").first.map(String.init) ?? "")")
            vid = found.first(where: { Match.sameSong($0, t) })?.id ?? ""
            if vid.isEmpty {
                noYouTubeMatch.insert(t.id)
                return
            }
            learn(t.id, vid)
        }
        if serverCached.contains(vid) || localFiles[vid] != nil || state.gone[vid] != nil { return }
        do {
            let stream = try await YouTubeDirect.shared.audio(vid)
            AudioCache.prefetchYouTubeHead(stream.url)
        } catch let gone as YouTubeDirect.Gone {
            markGone(vid, gone.reason)
        } catch {}
    }

    /**
     * Songs the droplet already holds: find which copy each plays as at the
     * chosen tier, have the droplet fetch the tier for any below it, and warm
     * whichever copy plays now. Seen songs only - the rows on screen and the
     * next few in the queue.
     */
    /** `ahead`: the next songs in the queue, whose audio starts loading too (rows on screen: only the tier). */
    private func warmAtTier(_ tracks: [Track], ahead: Bool) {
        Task { @MainActor in
            await AudioCache.lookup(tracks.map { $0.videoId })
            let rung = AudioCache.rung()
            var below: [JSON] = []
            for t in tracks where AudioCache.variant(t.videoId)?.inTier == false {
                let mark = t.id + ":" + rung
                if warmAsked[mark] != nil { continue }
                warmAsked[mark] = uptime()
                below.append(["requestId": UUID().uuidString.lowercased(), "track": t.toJSON()])
            }
            if !below.isEmpty { send("cloud.prepare", ["priority": "warm", "quality": rung, "tracks": below]) }
            if ahead, let next = tracks.first { AudioCache.precache(next.videoId) }
            // The start of each song on screen (and next): a tap then plays from memory.
            AudioCache.prefetchHeads(tracks.prefix(12).map { $0.videoId })
        }
    }

    private var wantAt: Double = 0
    private var wantSent: [String: Double] = [:]

    /**
     * The rows on screen go to the droplet (POST /cache/audio/want, 30 at most,
     * not more often than every 1.5 s) so it holds their audio before a tap.
     * A song asked in the last ten minutes is not asked again.
     */
    private func wantVisible(_ tracks: [Track]) {
        let now = uptime()
        guard now - wantAt >= 1.5 else { return }
        // The songs, not just their YouTube ids: the droplet needs the source,
        // the id and the title to fetch one it has never had.
        var songs: [JSON] = []
        var asked: [String] = []
        for t in tracks where t.source != "sc" {
            let v = videoIdOf(t)
            if v.isEmpty || localFiles[v] != nil || keptFiles[v] != nil || serverCached.contains(v) { continue }
            if let last = wantSent[v], now - last < 600 { continue }
            songs.append(["source": t.source, "id": t.id, "videoId": v,
                          "title": t.title, "artist": t.artist, "duration": t.duration])
            asked.append(v)
            if songs.count == 30 { break }
        }
        guard !songs.isEmpty else { return }
        wantAt = now
        for v in asked { wantSent[v] = now }
        let client = client
        Task { await client.wantAudio(songs) }
    }

    /** The rows on screen settled: get them ready to play at a tap. */
    func prefetchVisible(_ tracks: [Track]) {
        // Whatever is on screen gets ready on the droplet, whichever device
        // plays: a tap from here, or on the one playing, should start at once.
        guard state.signedIn else { return }
        wantVisible(tracks)
        warm(Array(tracks.prefix(40)), ahead: false)
    }

    func onStarted(tag: Int) {
        if tag != playTag { return }
        releaseGap()
        let track0 = state.localTrack
        // A copy standing in for the song (a server or phone copy of a YouTube
        // match, or a match found by search) must be the same recording
        // (round 2 M.4). AVPlayer only estimates a fragmented file's length,
        // and too long rather than too short, so a copy is refused here when
        // it is clearly shorter than the song.
        let media = phone.mediaDuration
        let ownVideo = track0.map { $0.source == "ytm" && (playVideoId.isEmpty || playVideoId == $0.id) } ?? true
        if let t = track0, !playVideoId.isEmpty, !ownVideo, media > 0, t.duration > 1 {
            let want = t.duration, got = media
            // (Stricter than CopyLength's 10 s / 10 % in this direction: a copy
            // clearly shorter by the player's own reading is another recording.)
            if want - got > max(Self.copySlack, want * 0.04) {
                // Its own source next (SoundCloud's stream, Spotify), else the
                // usual way without this video; never this copy again.
                return refuseCopy(t, playVideoId, got: got, from: "the player's reading of \(routeLabel())", tag: tag)
            }
        }
        startedTag = tag
        lastPlaying = track0
        // A jam song: at the host's second now, not when it was asked for.
        if jamFollow, state.localQueueIndex == jamIndex, let t = jamTarget, t.playing {
            pendingSeek = JamClock.advanced(t.pos, at: t.at, playing: true, now: uptime())
            jamLastSeek = uptime()
        }
        if pendingSeek > 1 {
            phone.seek(to: pendingSeek)
            pendingSeek = 0
        }
        log.info("ready \(Int((uptime() - self.tapAt) * 1000)) ms after tap via \(self.playRoute, privacy: .public)")
        if resumingAt >= 0 {
            ConsoleLog.shared.info("Playback", "Resumed at \(at(resumingAt)) on a fresh \(routeLabel()) stream", track0, source: routeSource())
            resumingAt = -1
        } else {
            ConsoleLog.shared.info("Playback", "Started after \(Int((uptime() - tapAt) * 1000)) ms via \(routeLabel())", track0, source: routeSource(),
                                   details: media > 0 ? "media length \(Omp.fmtTime(media))" : "")
        }
        failStreak = 0
        // Played, so the droplet keeps it for good: the copy that really
        // sounded (none for a SoundCloud or Spotify stream).
        let played = playVideoId, client = client
        if !played.isEmpty { Task { await client.markPlayed(played) } }
        state.localPreparing = false
        state.localError = ""
        state.localTrouble = ""
        guard let track = state.localTrack else { return }
        // Only the copy that played is kept: a SoundCloud stream has none, and
        // the map's match for its song may be another recording.
        let videoId = playVideoId
        if !videoId.isEmpty && localFiles[videoId] == nil {
            // Keep a copy: in the music folder when saving offline, else in the
            // caches folder - the whole song on the phone, so a stall can carry
            // on from it and a replay is local.
            let offline = state.savingOffline
            saveTask = Task {
                await sleep(seconds: 2)
                guard !Task.isCancelled && tag == playTag else { return }
                if offline { saveLocal(track, videoId, announce: false) } else { await keepNow(videoId) }
            }
        }
        spotifyStandInBecameReady()
        // Every song hot: the next ones (and this one) as whole files on the
        // phone, and the next one staged behind this one.
        let q = state.localQueue, i = state.localQueueIndex
        let next = upcomingIndex().flatMap { q[safe: $0] }
        makeHot([next, track, q[safe: i + 2]].compactMap { $0 })
        stageNext()
    }

    func onProgress(position: Double, duration: Double, playing: Bool) {
        progress = Progress(position: position, duration: duration > 0 ? duration : state.localTrack?.duration ?? 0, playing: playing, anchor: uptime())
        if playing && loggedTag != playTag {
            loggedTag = playTag
            log.info("playing \(Int((uptime() - self.tapAt) * 1000)) ms after tap via \(self.playRoute, privacy: .public)")
        }
        if state.localPlaying != playing {
            state.localPlaying = playing
            if !playing { savePlayheadNow() }
        }
        updateNowPlaying()
        rateTick()                          // a seek shows and sends its second at once
        if playing && preloadedTag != playTag && progress.duration > 1 && progress.duration - position <= 25 {
            preloadedTag = playTag
            preloadNext()
        }
        // The next song stays staged behind this one, also after the queue changed.
        if playing && progress.duration > 1 && progress.duration - position <= 60 {
            if upcomingIndex() == nil && state.localRepeat != "one" && !jamFollow && extendTriedTag != playTag {
                extendTriedTag = playTag
                continueAfterQueue(state.localTrack, thenPlay: false)
            }
            stageNext()
        }
    }

    private var lastPlayhead = ""

    /** Remember the song and second, so killing the app only pauses it. */
    private func savePlayheadNow() {
        guard !jamFollow, let track = state.localTrack, localDirty || localQueueOnDisk else { return }
        let index = state.localQueueIndex, position = progress.at(uptime())
        let key = "\(index)|\(track.id)|\(Int(position))"
        if key == lastPlayhead { return }
        lastPlayhead = key
        let cache = deviceCache, id = track.id
        Task.detached { cache.savePlayhead(index: index, trackId: id, position: position) }
    }

    func onEnded() { advance(auto: true) }

    func onTrouble(tag: Int, _ text: String) {
        guard tag == playTag, state.localTrouble != text else { return }
        state.localTrouble = text
    }

    func onNotice(_ text: String) { showStatus(text, "info") }

    /**
     * A stand-in copy ran out well before the song's length: it is another,
     * shorter recording. Playing it again would only end early again (a 234 s
     * song looped a different 200 s one), so it is refused and the song plays
     * from its own source. A song's own stream ending early ends as usual.
     */
    func onEndedEarly(tag: Int, at: Double) -> Bool {
        guard tag == playTag, let t = state.localTrack, t.duration > 0,
              !playVideoId.isEmpty, isStandIn(t, playVideoId) else { return false }
        refuseCopy(t, playVideoId, got: at, from: "it ran out at \(Omp.fmtTime(at))", tag: tag)
        return true
    }

    /**
     * A song that cannot play must not hold the queue hostage: after one
     * engine-assisted retry the player moves on to the next track. Consecutive
     * misses are capped so a queue of broken songs ends quietly.
     */
    /** YouTube took this song down: greyed out in the lists with the reason, never asked again. */
    private func markGone(_ videoId: String, _ reason: String) {
        guard !videoId.isEmpty, state.gone[videoId] != reason else { return }
        log.info("gone \(videoId, privacy: .public): \(reason, privacy: .public)")
        state.gone[videoId] = reason
        UserDefaults.standard.set(state.gone, forKey: "goneSongs")
    }

    func skipCurrent() {
        failStreak += 1
        state.localPreparing = false
        state.localTrouble = ""
        if failStreak >= skipStreakMax && state.localQueue.count > 1 {
            // Never stop on our own: the network is probably gone for a while.
            // Silence holds the app awake; the next song is tried after a pause
            // that grows (5, 15, 30, 60 s), until something plays or the
            // listener stops it.
            let round = failStreak / skipStreakMax
            let wait = [5.0, 15, 30, 60][min(round - 1, 3)]
            log.warning("\(self.failStreak) songs in a row could not play; trying the next in \(Int(wait)) s")
            failVisibly("Couldn't play the last few songs - trying the next in \(Int(wait)) s",
                        "\(failStreak) songs in a row could not play; not stopping - the next is tried in \(Int(wait)) s", state.localTrack)
            AudioKeepAlive.shared.hold("retry")
            let tag = playTag
            Task { @MainActor [weak self] in
                await sleep(seconds: wait)
                guard let self, tag == self.playTag, AudioKeepAlive.shared.holding else { return }
                self.advance(auto: true, skipped: true)
            }
            return
        }
        advance(auto: true, skipped: true)
    }

    func onFailed(tag: Int, notOnServer: Bool, message: String, details: String = "") {
        if tag != playTag { return }
        if spotifyHandoffActiveTag == tag, phonePlayer?.spotifyLoaded != true {
            return failSpotifyHandoff(tag: tag)
        }
        let track = state.localTrack
        // YouTube answered 401/403 for this phone's stream: its address will not work again.
        let refused = playRoute == "youtube" && message.hasPrefix("HTTP 4")
        if let track, startedTag == tag || resumingAt >= 0 {
            // It was playing: never leave it silent. The same second, on a fresh stream.
            let pos = startedTag == tag ? (phonePlayer?.currentPosition ?? 0) : resumingAt
            return recoverMidSong(track, tag: tag, position: pos, what: "\(routeLabel()) failed: \(message)", details: details, refused: refused)
        }
        let last = track == nil || retriedTag == tag
        ConsoleLog.shared.add(last ? .error : .warning, "Playback", routeSource(),
                              "\(routeLabel()) failed before it started: \(message)" + (last ? "" : "; trying another way"), track, details: details)
        if !last { state.localTrouble = "Couldn't start from the \(routeLabel()): \(message). Trying another way" }
        if let track, refused, retriedTag != tag {
            retriedTag = tag
            youtubeRefusedUntil = uptime() + Self.youtubeRest
            let videoId = playVideoId.isEmpty ? videoIdOf(track) : playVideoId
            if !videoId.isEmpty {
                state.localTrouble = "YouTube refused the stream (\(message.prefix(8))). Getting your server's copy"
                return playFromServer(track, videoId, tag: tag, at: 0)
            }
        }
        if let track, playRoute == "soundcloud", retriedTag != tag, track.source == "sc" {
            retriedTag = tag
            pInfo("Looking for the same recording on YouTube Music (title, artist and length must agree)", track, "ytm")
            return playYouTubeInstead(track, tag: tag, searchOnly: true)
        }
        if let track, playRoute == "spotify", retriedTag != tag {
            // Spotify would not start it: YouTube from this phone now, and
            // Spotify left alone a while (a new connection made behind it).
            retriedTag = tag
            log.info("spotify failed (\(message, privacy: .public)); YouTube on the phone")
            spotifyRestUntil = uptime() + Self.spotifyRest
            Spotify.shared.reconnect()
            return playYouTubeInstead(track, tag: tag)
        }
        if let track, retriedTag != tag {
            retriedTag = tag
            let videoId = videoIdOf(track)
            // The droplet does not hold it (or its copy fails): straight from
            // YouTube at once, before downloading or waiting for the engine.
            if !videoId.isEmpty && track.source != "sc" && localFiles[videoId] == nil && keptFiles[videoId] == nil
                && state.gone[videoId] == nil && (notOnServer || playRoute == "stream" || playRoute == "warm asset") {
                serverCached.remove(videoId)
                log.info("droplet copy failed (\(message, privacy: .public)), YouTube directly")
                return playYouTubeDirect(videoId, track: track, tag: tag)
            }
            if !notOnServer && !videoId.isEmpty && localFiles[videoId] == nil {
                // The droplet has it but streaming it failed: fetch the whole
                // file once and play that, before bothering the engine.
                playRoute = "download"
                log.info("stream failed (\(message, privacy: .public)), downloading instead")
                Task {
                    let saved = await saveLocalNow(track, videoId,
                                                   transfer: Transfers.shared.open(track.title.ifBlank(videoId), sub: track.artist, queued: false, auto: true))
                    guard tag == playTag, startedTag != tag else { return }
                    if saved, let file = localFiles[videoId] {
                        checkedFile(file, videoId, track, tag: tag) { [weak self] in
                            guard let self, tag == self.playTag else { return }
                            self.playVideoId = videoId
                            self.phone.playFile(file, tag: tag, duration: track.duration)
                        }
                    } else {
                        playRoute = "engine"
                        requestCloud(track.with(videoId: videoId), .play(tag: tag))
                    }
                }
                return
            }
            // Not on the droplet (or a broken copy): have the engine put it there.
            if notOnServer { serverCached.remove(videoId) }
            log.info("stream failed (\(message, privacy: .public)), asking the engine")
            playRoute = "engine"
            requestCloud(videoId.isEmpty ? track : track.with(videoId: videoId), .play(tag: tag))
            return
        }
        // The engine could not put it on the droplet either: move on.
        log.warning("gave up on \(track?.title ?? "", privacy: .public): \(message, privacy: .public)")
        failVisibly("Couldn't play \(track?.title ?? "") - skipped it", "Gave up after every way failed (last: \(routeLabel()): \(message)); skipped", track, routeSource(), details: details)
        skipCurrent()
    }

    func onStalled(tag: Int, position: Double, stuck: Double, why: String) {
        if tag != playTag { return }
        guard let track = state.localTrack else { return }
        let refused = why.hasPrefix("refused: ")
        let what = stuck > 0 ? "Stalled \(Int(stuck)) s (\(why))" : refused ? "Stream " + why : why
        recoverMidSong(track, tag: tag, position: position, what: what,
                       details: "route \(routeLabel()) \u{B7} at \(at(position))" + (playVideoId.isEmpty ? "" : " \u{B7} video \(playVideoId)"),
                       refused: refused && playRoute == "youtube")
    }

    /** How long YouTube is left alone after it refused this phone a stream. */
    private static let youtubeRest: Double = 30 * 60

    /**
     * A song that had been playing broke (round 2 M.2): an error from the
     * player (an expired or network-bound address answering 403, a dropped
     * connection), or a stall. It goes on from the same second on a fresh
     * stream of the same copy, then on the next source; each step is a
     * Warning in the log. After three tries it fails visibly and moves on.
     */
    private func recoverMidSong(_ track: Track, tag: Int, position: Double, what: String, details: String, refused: Bool = false) {
        if resumeTag != tag {
            resumeTag = tag
            resumeTries = 0
        }
        resumeTries += 1
        let pos = max(0, position)
        if resumeTries > 3 {
            failVisibly("\(track.title) kept breaking - skipped it", "\(what) \u{2014} gave up after 3 fresh streams; skipped", track, routeSource(), details: details)
            return skipCurrent()
        }
        resumingAt = pos
        startedTag = 0
        let vid = playVideoId
        // Made hot meanwhile: the whole song is on the phone, so it carries on from there.
        let hotKey = track.source == "sc" && vid.isEmpty ? Self.scKey(track.id) : (vid.isEmpty ? videoIdOf(track) : vid)
        if playRoute != "file", !hotKey.isEmpty, let file = hotFile(hotKey) {
            ConsoleLog.shared.warn("Playback", "\(what) at \(at(pos)); carrying on from the copy already on the phone", track, source: routeSource(), details: details)
            if refused { youtubeRefusedUntil = uptime() + Self.youtubeRest }
            state.localTrouble = "\(what). Carrying on from the copy on this phone"
            playRoute = "file"
            phone.playFile(file, tag: tag, duration: track.duration, at: pos)
            return
        }
        let step: String
        switch playRoute {
        case "spotify": step = resumeTries == 1 ? "spotify" : "youtube-any"
        case "soundcloud": step = resumeTries <= 2 ? "soundcloud" : "stop"
        // Refused (HTTP 403): a fresh YouTube address is refused the same way, so the server's copy.
        case "youtube": step = refused || uptime() < youtubeRefusedUntil ? "server-any"
            : resumeTries == 1 || !serverCached.contains(vid) ? "youtube" : "server"
        case "file": step = "server"
        default: step = resumeTries == 1 ? "server" : "youtube"
        }
        let next: String
        switch step {
        case "spotify": next = "a new Spotify connection"
        case "soundcloud": next = "a fresh SoundCloud stream"
        case "youtube", "youtube-any": next = "a fresh YouTube address"
        case "server", "server-any": next = "the server's copy"
        default: next = "nothing left"
        }
        if refused { youtubeRefusedUntil = uptime() + Self.youtubeRest }
        state.localTrouble = step == "stop" ? "" : "\(what). Trying \(next)"
        ConsoleLog.shared.warn("Playback", "\(what) at \(at(pos)); resuming from there on \(next) (try \(resumeTries) of 3)", track, source: routeSource(), details: details)
        let tries = resumeTries
        Task { @MainActor [weak self] in
            // A fresh stream that does not start either is the next try, not silence.
            await sleep(seconds: 20)
            guard let self, tag == self.playTag, self.startedTag != tag, self.resumeTag == tag,
                  self.resumeTries == tries, self.resumingAt >= 0 else { return }
            self.recoverMidSong(track, tag: tag, position: self.resumingAt, what: "The fresh \(self.routeLabel()) stream did not start in 20 s", details: "")
        }
        switch step {
        case "spotify":
            Spotify.shared.reconnect()
            playSpotifyHere(track, tag: tag, at: pos)
        case "soundcloud":
            playRoute = "soundcloud"
            playSoundCloud(track, tag: tag, fallback: nil, at: pos)
        case "youtube":
            if vid.isEmpty {
                playYouTubeInstead(track, tag: tag, at: max(pos, 1))
            } else {
                Task { @MainActor in
                    await YouTubeDirect.shared.forget(vid)
                    guard tag == playTag else { return }
                    playYouTubeDirect(vid, track: track, tag: tag, at: max(pos, 1))
                }
            }
        case "youtube-any":
            playYouTubeInstead(track, tag: tag, at: max(pos, 1))
        case "server-any":
            let id = vid.isEmpty ? videoIdOf(track) : vid
            if id.isEmpty {
                playYouTubeInstead(track, tag: tag, at: max(pos, 1))
            } else {
                playFromServer(track, id, tag: tag, at: pos)
            }
        case "server":
            let id = vid.isEmpty ? videoIdOf(track) : vid
            if id.isEmpty {
                playYouTubeInstead(track, tag: tag, at: max(pos, 1))
            } else {
                playRoute = "stream"
                playStreamAtTier(id, tag: tag, duration: track.duration, at: pos)
            }
        default:
            failVisibly("\(track.title) stopped - skipped it", "\(what) \u{2014} no other source for this song; skipped", track, routeSource(), details: details)
            skipCurrent()
        }
    }

    // -- every song hot ----------------------------------------------------

    /** The key a SoundCloud song's whole file is kept under. */
    static func scKey(_ id: String) -> String { "sc-" + id }

    /** A whole copy of `key` (a video id or scKey) on the phone, if there is one. */
    func hotFile(_ key: String) -> URL? {
        guard !key.isEmpty, let f = localFiles[key] ?? keptFiles[key], FileManager.default.fileExists(atPath: f.path) else { return nil }
        return f
    }

    /** What a file measures: its size over the song's length. */
    static func fileKbps(_ file: URL, _ duration: Double) -> Int {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.doubleValue ?? 0
        return duration > 1 ? Int(bytes * 8 / duration / 1000) : 0
    }

    /** The saved copy of `videoId` measures clearly below the quality chosen. */
    private func savedBelowTier(_ videoId: String, _ t: Track) -> Bool {
        guard let f = hotFile(videoId) else { return false }
        let kbps = Self.fileKbps(f, t.duration)
        // The floor of the tier chosen (the droplet's own windows: max 200+, normal/high 100+).
        let floor = ["low": 0, "normal": 100, "high": 100][AudioCache.rung()] ?? 200
        return kbps > 0 && kbps + 8 < floor
    }

    /** The server's copy at the tier, when the one saved here is clearly worse and it is reachable. */
    private func betterThanSaved(_ videoId: String, _ t: Track) -> (saved: Int, variant: AudioCache.Variant)? {
        guard state.online, !videoId.isEmpty, serverCached.contains(videoId), !keepsItsCopy(videoId, t), let f = hotFile(videoId),
              let v = AudioCache.variant(videoId), v.inTier, v.name.contains(".") else { return nil }
        let kbps = Self.fileKbps(f, t.duration)
        return kbps > 0 && v.kbps >= kbps + 24 ? (kbps, v) : nil
    }

    private var upgrading: Set<String> = []

    /** Replace the copy saved here with the server's `copy` (the tier's), in place. */
    private func upgradeSaved(_ videoId: String, copy: String) {
        guard !upgrading.contains(videoId), let old = hotFile(videoId) else { return }
        upgrading.insert(videoId)
        let dir = old.deletingLastPathComponent(), client = client
        let isLocal = localFiles[videoId] != nil
        Task { @MainActor in
            defer { upgrading.remove(videoId) }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("upgrade-" + UUID().uuidString, isDirectory: true)
            guard let got = try? await Task.detached(operation: { try await AudioSaver.saveTo(videoId, dir: tmp, client: client, copy: copy) }).value else {
                ConsoleLog.shared.warn("Quality", "Could not fetch the \(copy) copy of \(videoId) to replace the saved one")
                return
            }
            let target = dir.appendingPathComponent(videoId + "." + got.pathExtension)
            if old != target { try? FileManager.default.removeItem(at: old) }
            try? FileManager.default.removeItem(at: target)
            do { try FileManager.default.moveItem(at: got, to: target) } catch { return }
            try? FileManager.default.removeItem(at: tmp)
            if isLocal { localFiles[videoId] = target } else { keptFiles[videoId] = target }
            ConsoleLog.shared.info("Quality", "Saved copy replaced with the \(copy) copy (\(Omp.fmtBytes(Int64(ArtLoader.size(of: target)))))",
                                   details: "video \(videoId)")
        }
    }

    private var hotQueue: [Track] = []
    private var hotRunning = false
    private var hotFailed: [String: Double] = [:]

    /**
     * Whole songs onto the phone ahead of time (the caches folder, trimmed by
     * the songs-on-disk limit): a song that is already a file starts at once,
     * moves to the next with no gap, and never stalls. One at a time, so the
     * song playing keeps most of the connection.
     */
    private func makeHot(_ tracks: [Track]) {
        guard isPhone, state.online else { return }
        for t in tracks where !hotQueue.contains(where: { $0.id == t.id && $0.source == t.source }) {
            hotQueue.append(t)
        }
        if hotQueue.count > 6 { hotQueue.removeFirst(hotQueue.count - 6) }
        pumpHot()
    }

    private func pumpHot() {
        guard !hotRunning, !hotQueue.isEmpty else { return }
        hotRunning = true
        let t = hotQueue.removeFirst()
        Task { @MainActor in
            await hotOne(t)
            hotRunning = false
            pumpHot()
        }
    }

    private func hotOne(_ t: Track) async {
        let now = uptime()
        if t.source == "spotify" && Spotify.shared.hasLogin && state.playbackSource == "spotify" { return }
        let dir = keptDirectory()
        if t.source == "sc" {
            let key = Self.scKey(t.id)
            if hotFile(key) != nil || (hotFailed[key].map { now - $0 < 600 } ?? false) { return }
            do {
                let stream: SoundCloud.Stream
                if let a = scAhead[t.id], a.until > Date().timeIntervalSince1970 { stream = a.stream } else { stream = try await SoundCloud.shared.resolve(t.id) }
                let target = dir.appendingPathComponent(key + ".m4a")
                try await Task.detached { try await SoundCloud.download(stream, to: target) }.value
                keptFiles[key] = target
                hotReady(t)
            } catch {
                hotFailed[key] = now
                log.info("hot sc \(t.id): \(String(describing: error))")
            }
            return
        }
        let vid = videoIdOf(t)
        if vid.isEmpty || hotFile(vid) != nil || state.gone[vid] != nil || (hotFailed[vid].map { now - $0 < 600 } ?? false) { return }
        if serverCached.contains(vid) {
            await AudioCache.lookup([vid])
            let copy = AudioCache.variant(vid).map { $0.name.contains(".") ? $0.name : "" } ?? ""
            let client = client
            if let file = try? await Task.detached(operation: { try await AudioSaver.saveTo(vid, dir: dir, client: client, copy: copy) }).value {
                keptFiles[vid] = file
                trimKeptSongs()
                hotReady(t)
            } else {
                hotFailed[vid] = now
            }
            return
        }
        do {
            let stream = try await YouTubeDirect.shared.audio(vid)
            let target = dir.appendingPathComponent(vid + ".m4a")
            try await Task.detached { try await AudioSaver.fetchRanged(stream.url, headers: ["User-Agent": YouTubeDirect.ua], to: target) }.value
            keptFiles[vid] = target
            trimKeptSongs()
            hotReady(t)
        } catch {
            hotFailed[vid] = now
            log.info("hot youtube \(vid): \(String(describing: error))")
        }
    }

    /** A song became a whole file: if it is the one staged next as a stream, stage the file instead. */
    private func hotReady(_ t: Track) {
        if let plan = stagePlan, plan.track.id == t.id, plan.route != "file" {
            stagePlan = nil
            phonePlayer?.unstage()
            stageNext()
        }
    }

    /**
     * A song's copy or its Song prep pick changed: what is staged of it is the
     * old one, so it is staged again - a better copy just saved is what plays.
     */
    func restage(_ t: Track) {
        guard let plan = stagePlan, plan.track.sameAs(t) else { return }
        stagePlan = nil
        stageTried[plan.key] = nil
        phonePlayer?.unstage()
        stageNext()
    }

    // -- the next song, staged behind this one --------------------------------

    private struct StagePlan {
        let index: Int
        let track: Track
        let route: String
        let videoId: String
        let copy: String
        let declared: Int
        let how: String
        let source: String
        var key: String { "\(index)|\(track.source):\(track.id)" }
    }

    private var stagePlan: StagePlan?
    private var staging = false
    private var stageTried: [String: Double] = [:]

    /**
     * Load the next song behind the playing one (PhonePlayer.stage): AVQueuePlayer
     * starts it the instant this one ends - no gap, no network, nothing for iOS
     * to suspend the app over. Only songs whose way is already clear here (a
     * file, the server's copy, YouTube's or SoundCloud's own stream); anything
     * else (Spotify, a match to search for) goes the usual way at the end.
     */
    private func stageNext() {
        guard isPhone, !jamFollow, !staging, let player = phonePlayer, player.hasMedia, !player.onSpotify,
              startedTag == playTag else { return }
        guard let i = upcomingIndex(), let t = state.localQueue[safe: i] else {
            if stagePlan != nil { stagePlan = nil; player.unstage() }
            return
        }
        let key = "\(i)|\(t.source):\(t.id)"
        if player.stagedKey == key && stagePlan?.key == key { return }
        if let last = stageTried[key], uptime() - last < 20 { return }
        stageTried[key] = uptime()
        if stageTried.count > 200 { stageTried.removeAll() }
        staging = true
        let tag = playTag
        Task { @MainActor in
            defer { staging = false }
            guard let got = await stageable(t, index: i) else { return }
            let (asset, plan) = got
            guard tag == playTag, upcomingIndex() == i, state.localQueue[safe: i]?.id == t.id,
                  let player = phonePlayer, !player.onSpotify else { return }
            stagePlan = plan
            player.stage(asset, key: plan.key, duration: t.duration)
            log.info("staged next \(t.title) via \(plan.route)")
        }
    }

    private func stageable(_ t: Track, index: Int) async -> (AVURLAsset, StagePlan)? {
        if oneOffPrefer[t.id] != nil { return nil }
        // Picked in Song prep: started the picked way at the end (a file here can wait behind).
        if !["", "phone", "sc"].contains(SongPrep.shared.pick(t).play) { return nil }
        let prefer = state.playbackSource
        if t.source == "spotify" && Spotify.shared.hasLogin { return nil }      // Spotify's own player stages it
        if prefer == "sc" && t.source != "sc" { return nil }                    // a match to search for first
        func plan(_ route: String, _ vid: String, _ copy: String, _ declared: Int, _ how: String, _ source: String) -> StagePlan {
            StagePlan(index: index, track: t, route: route, videoId: vid, copy: copy, declared: declared, how: how, source: source)
        }
        if t.source == "sc" {
            if let f = hotFile(Self.scKey(t.id)) {
                return (AVURLAsset(url: f), plan("file", "", "sc:" + t.id, Self.fileKbps(f, t.duration), "phone copy (loaded ahead)", "sc"))
            }
            guard state.online else { return nil }
            let stream: SoundCloud.Stream
            if let a = scAhead[t.id], a.until > Date().timeIntervalSince1970 { stream = a.stream }
            else if let s = try? await SoundCloud.shared.resolve(t.id) { stream = s; scAhead[t.id] = (s, Date().timeIntervalSince1970 + 300) }
            else { return nil }
            return (await AudioCache.soundCloudAsset(stream), plan("soundcloud", "", "sc:" + t.id, stream.kbps,
                                                      "SoundCloud \(stream.hls ? "HLS" : "progressive") ~\(stream.kbps) kbps", "sc"))
        }
        let vid = videoIdOf(t)
        if vid.isEmpty || state.gone[vid] != nil { return nil }
        if let f = hotFile(vid), betterThanSaved(vid, t) == nil {
            var copy = ""
            let kbps = Self.fileKbps(f, t.duration)
            if let v = AudioCache.variant(vid), abs(v.kbps - kbps) < 20, v.name.contains(".") { copy = v.name }
            return (AVURLAsset(url: f), plan("file", vid, copy, kbps, "phone copy", "jukebox"))
        }
        guard state.online else { return nil }
        if serverCached.contains(vid) {
            await AudioCache.lookup([vid])
            let v = AudioCache.variant(vid)
            let copy = (v?.name.contains(".") ?? false) ? v!.name : ""
            return (AudioCache.asset(vid), plan("stream", vid, copy, v?.kbps ?? 0,
                                                "server copy" + (v.map { " \u{B7} \($0.kbps) kbps" } ?? ""), "jukebox"))
        }
        // YouTube refused this phone lately: not staged; it goes to the server when it comes up.
        if uptime() < youtubeRefusedUntil { return nil }
        guard let stream = try? await YouTubeDirect.shared.audio(vid) else { return nil }
        return (AudioCache.youtubeAsset(vid, url: stream.url),
                plan("youtube", vid, "yt:" + vid, stream.kbps,
                     "YouTube direct \u{B7} \(stream.kbps) kbps", "ytm"))
    }

    /** PhonePlayer moved to the staged song by itself: it is the queue's song now. */
    func onStagedStarted(key: String) -> Int {
        guard let plan = stagePlan, plan.key == key, !jamFollow,
              state.localQueue[safe: plan.index]?.id == plan.track.id else { return 0 }
        stagePlan = nil
        releaseGap()
        let s = state
        pInfo("Ended at \(at(progress.at(uptime())))", s.localTrack)
        plannedNext = nil
        localDirty = true
        persistLocalQueueSoon(s.localQueue, name: s.localQueueName)
        var ns = state
        ns.localQueueIndex = plan.index
        ns.localTrack = plan.track
        ns.localPreparing = true
        ns.localError = ""
        state = ns
        playTag += 1
        let tag = playTag
        spotifyStandIn = nil
        spotifyHandoffActiveTag = 0
        spotifyHandoffTrack = nil
        spotifyHandoffWasPlaying = false
        tapAt = uptime()
        watchStart(tag, plan.track)
        saveTask?.cancel()
        progress = Progress(position: 0, duration: plan.track.duration, playing: true, anchor: tapAt)
        playReason = "tap"
        lastPlaying = nil
        resumeTag = 0
        resumeTries = 0
        resumingAt = -1
        playRoute = plan.route
        playVideoId = plan.videoId
        pInfo("Play requested (auto-next) \u{B7} no gap: it was loaded behind the last song \u{B7} \(plan.how)", plan.track, plan.source)
        setSounding(plan.videoId, copy: plan.copy, declared: plan.declared)
        warm((1...3).compactMap { s.localQueue[safe: plan.index + $0] })
        return tag
    }

    // -- the next song, ahead of time ---------------------------------------

    private var preloadedTag = 0
    private var plannedNext: (index: Int, id: String)?
    /** SoundCloud streams read ahead, with the time they stop being trusted (they go stale: see SoundCloud.resolve). */
    private var scAhead: [String: (stream: SoundCloud.Stream, until: Double)] = [:]

    /** The shuffle pick, made once so what is loaded ahead is what plays. */
    private func shufflePick(_ queue: [Track], current: Int) -> Int {
        if let p = plannedNext, p.index != current, queue[safe: p.index]?.id == p.id { return p.index }
        return queue.indices.filter { $0 != current }.randomElement() ?? 0
    }

    /** Where auto-advance goes next, or nil (repeat one, end of the queue). */
    private func upcomingIndex() -> Int? {
        let s = state, queue = s.localQueue
        if queue.isEmpty || s.localRepeat == "one" { return nil }
        // In a jam the following song is next; the host decides the rest.
        if jamFollow { return queue.indices.contains(s.localQueueIndex + 1) ? s.localQueueIndex + 1 : nil }
        if s.localShuffle && queue.count > 1 {
            let i = shufflePick(queue, current: s.localQueueIndex)
            plannedNext = (i, queue[i].id)
            return i
        }
        let i = s.localQueueIndex + 1
        if queue.indices.contains(i) { return i }
        return s.localRepeat == "all" ? 0 : nil
    }

    /**
     * With ~25 s left, the next song's address is found (SoundCloud, YouTube)
     * or its audio opened (the droplet), so the advance needs no network round
     * trip while the screen is locked. The background task below stays as the
     * fallback for whatever was not ready.
     */
    private func preloadNext() {
        guard isPhone, let i = upcomingIndex(), let t = state.localQueue[safe: i] else { return }
        let vid = videoIdOf(t)
        if !vid.isEmpty && (localFiles[vid] != nil || keptFiles[vid] != nil) { return }
        if t.source == "spotify" && Spotify.shared.hasLogin { return }
        if t.source == "sc" {
            Task { @MainActor [weak self] in
                guard let stream = try? await SoundCloud.shared.resolve(t.id) else { return }
                self?.scAhead[t.id] = (stream, Date().timeIntervalSince1970 + 300)
            }
        } else if !vid.isEmpty && serverCached.contains(vid) {
            Task { @MainActor in
                await AudioCache.lookup([vid])
                AudioCache.precache(vid)
            }
        } else if !vid.isEmpty && uptime() >= youtubeRefusedUntil {
            Task { @MainActor in
                if let stream = try? await YouTubeDirect.shared.audio(vid) { AudioCache.precacheYouTube(vid, url: stream.url) }
            }
        }
    }

    /**
     * The gap between one song ending and the next one sounding is silent, and
     * with the screen locked iOS suspends an app that is not playing: the next
     * song's address (a network round trip) then never came back. A background
     * task keeps the app running until the next song starts.
     */
    private var gapTask: UIBackgroundTaskIdentifier = .invalid

    private func holdForNextSong() {
        AudioKeepAlive.shared.hold("gap")
        if gapTask != .invalid { return }
        let id = UIApplication.shared.beginBackgroundTask(withName: "next-song") { [weak self] in self?.releaseGap() }
        gapTask = id
        Task { @MainActor [weak self] in
            await sleep(seconds: 25)
            guard let self, self.gapTask == id else { return }
            // The task ends; the silence (AudioKeepAlive) stays until a song sounds.
            UIApplication.shared.endBackgroundTask(id)
            self.gapTask = .invalid
        }
    }

    private func releaseGap() {
        AudioKeepAlive.shared.release("gap")
        AudioKeepAlive.shared.release("retry")
        guard gapTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(gapTask)
        gapTask = .invalid
    }

    private func advance(auto: Bool, skipped: Bool = false) {
        if auto { holdForNextSong() }
        let s = state
        let queue = s.localQueue
        if queue.isEmpty { return }
        // In a jam the host decides what comes next; this phone only moves on
        // to the following song (the host's push confirms it, or corrects it).
        if jamFollow {
            if queue.indices.contains(s.localQueueIndex + 1) {
                playReason = "the jam"
                playLocalQueue(queue, s.localQueueIndex + 1, name: nil)
            } else {
                state.localPlaying = false
            }
            return
        }
        let cur = s.localTrack
        let pos = phonePlayer?.currentPosition ?? 0
        if auto && !skipped && s.localRepeat == "one" {
            pInfo("Ended; repeating it (repeat one)", cur)
            releaseGap()
            if phonePlayer?.onSpotify == true && phonePlayer?.hasMedia == true {
                phone.seek(to: 0)
                phone.play()
            } else {
                // Loaded afresh, never a seek back: a file that runs out before
                // its stated length (2:39 of a 2:40 song) is let go by the queue
                // player right after this, and the seek played nothing for 12 s
                // on every repeat, saved songs too. A file or a stream's head
                // still in memory starts again at once.
                playReason = "repeat one"
                playLocalQueue(queue, s.localQueueIndex, name: nil)
            }
            return
        }
        if skipped {
            pWarn("Skipped (it could not play)", cur)
            playReason = "skipped the last one"
        } else if auto {
            pInfo("Ended at \(at(pos))", cur)
            playReason = "auto-next"
        } else {
            pInfo("Skipped by you at \(at(pos))", cur)
            playReason = "next"
        }
        let next: Int
        if s.localShuffle && queue.count > 1 {
            next = shufflePick(queue, current: s.localQueueIndex)
            plannedNext = nil
        } else {
            next = s.localQueueIndex + 1
        }
        if queue.indices.contains(next) {
            playLocalQueue(queue, next, name: nil)
        } else if s.localRepeat == "all" {
            playLocalQueue(queue, 0, name: nil)
        } else if auto {
            // The end of the queue: the music goes on with radio from the last
            // song, as it would on Spotify - it stops only when the listener stops it.
            continueAfterQueue(cur, thenPlay: true)
        }
    }

    private var extendingQueue = false
    private var extendTriedTag = 0

    /**
     * Radio from the last song added after the queue, so the music never runs
     * out. Called ahead (a minute before the end, so the next song is staged
     * and starts with no gap) and, as a fallback, when the queue has ended.
     */
    private func continueAfterQueue(_ last: Track?, thenPlay: Bool) {
        guard isPhone, !jamFollow, !extendingQueue, let last else {
            if thenPlay && !extendingQueue { state.localPlaying = false }
            return
        }
        extendingQueue = true
        if thenPlay { AudioKeepAlive.shared.hold("gap") }
        Task { @MainActor in
            defer { extendingQueue = false }
            let tracks = await radioTracks(last).tracks
            let queue = state.localQueue
            let fresh = tracks.filter { t in !queue.contains { $0.sameAs(t) } }
            guard !fresh.isEmpty else {
                pWarn("The queue ended and no radio was found for \(last.title)", last)
                if thenPlay {
                    // Nothing new to add: around the queue again rather than silence.
                    if !queue.isEmpty { playReason = "auto-next"; playLocalQueue(queue, 0, name: nil) } else { state.localPlaying = false; AudioKeepAlive.shared.release("gap") }
                }
                return
            }
            let start = state.localQueue.count
            state.localQueue = state.localQueue + fresh
            localDirty = true
            persistLocalQueueSoon(state.localQueue, name: state.localQueueName)
            pInfo("Queue ending: added \(fresh.count) songs of radio from \(last.title) so the music goes on", last)
            if thenPlay {
                playReason = "auto-next"
                playLocalQueue(state.localQueue, start, name: nil)
            } else {
                warm(Array(fresh.prefix(3)))
                stageNext()
            }
        }
    }

    /** A song's radio: Spotify's for a Spotify song (signed in here), YouTube Music's otherwise. */
    private func radioTracks(_ t: Track) async -> (id: String, tracks: [Track]) {
        if t.source == "spotify" && Spotify.shared.hasLogin {
            Spotify.shared.start()
            if let r = await Spotify.shared.radio(t.id), !r.tracks.isEmpty { return ("sp:radio:" + t.id, r.tracks) }
        }
        var vid = videoIdOf(t).ifEmpty(t.videoId)
        if vid.isEmpty && t.source == "ytm" { vid = t.id }
        if vid.isEmpty {
            let found = await YouTubeDirect.shared.search("\(t.title) \(t.artist)")
            vid = (found.first(where: { Match.sameSong($0, t) }) ?? found.first)?.id ?? ""
        }
        if !vid.isEmpty, let r = try? await YouTubeMusic.shared.radio(vid), !r.isEmpty { return ("yt:radio:" + vid, r) }
        return ("", [])
    }

    private func saveLocal(_ track: Track, _ videoId: String, announce: Bool) {
        Task {
            // Kept as it played (not asked for): an automatic row on the Transfers list.
            let row = announce || localFiles[videoId] != nil || videoId.isEmpty ? nil
                : Transfers.shared.open(track.title.ifBlank(videoId), sub: track.artist, queued: false, auto: true)
            let ok = await saveLocalNow(track, videoId, transfer: row)
            if announce {
                showStatus(ok ? "Saved \(track.title) on this phone" : "Could not save \(track.title)", ok ? "ok" : "error")
            }
        }
    }

    /** Keep the droplet's copy of a played song in the caches folder. */
    private func keepNow(_ videoId: String) async {
        if videoId.isEmpty || keptFiles[videoId] != nil || localFiles[videoId] != nil || !serverCached.contains(videoId) { return }
        let dir = keptDirectory(), client = client
        // On the Transfers list too, as the app's own: it leaves once done.
        let song = state.localTrack.flatMap { videoIdOf($0) == videoId ? $0 : nil }
        let transfer = Transfers.shared.open(song?.title ?? videoId, sub: song?.artist ?? "", queued: false, auto: true)
        // The copy at the quality chosen, not the original (which may be ~130 kbps).
        await AudioCache.lookup([videoId])
        let copy = AudioCache.variant(videoId).map { $0.name.contains(".") ? $0.name : "" } ?? ""
        guard let file = try? await Task.detached(operation: { try await AudioSaver.saveTo(videoId, dir: dir, client: client, transfer: transfer, copy: copy) }).value else { return }
        keptFiles[videoId] = file
        trimKeptSongs()
    }

    /** Copy the droplet's copy of [videoId] to the music folder. Returns once done. */
    private func saveLocalNow(_ track: Track, _ videoId: String, transfer: Int? = nil) async -> Bool {
        if videoId.isEmpty {
            if let transfer { Transfers.shared.fail(transfer, "no copy of it found") }
            return false
        }
        if localFiles[videoId] != nil {
            if let transfer { Transfers.shared.drop(transfer) }
            return true
        }
        let dir = musicDirectory(), client = client
        let row = transfer ?? Transfers.shared.open(track.title.ifBlank(videoId), sub: track.artist, queued: false)
        // Saved at the quality chosen: the tier's copy, not the original (which may be ~130 kbps).
        await AudioCache.lookup([videoId])
        let variant = AudioCache.variant(videoId)
        let copy = variant.map { $0.name.contains(".") ? $0.name : "" } ?? ""
        if let v = variant, !v.inTier {
            // Said out loud, never silently lower: the server is asked for the
            // tier's copy, which replaces this one on the next play (betterThanSaved).
            ConsoleLog.shared.warn("Quality", "Saving \(track.title) at \(v.kbps) kbps: the server has nothing at your quality yet; it is asked for and replaces this one when ready", track)
            showStatus("Saved at \(v.kbps) kbps for now - the better copy replaces it when ready", "info")
            send("cloud.prepare", ["priority": "warm", "quality": AudioCache.rung(),
                                   "tracks": [["requestId": UUID().uuidString.lowercased(), "track": track.with(videoId: videoId).toJSON()]]])
        }
        guard let file = try? await Task.detached(operation: { try await AudioSaver.saveTo(videoId, dir: dir, client: client, transfer: row, copy: copy) }).value else {
            return false
        }
        localFiles[videoId] = file
        if let kept = keptFiles.removeValue(forKey: videoId) { try? FileManager.default.removeItem(at: kept) }
        let songs = state.songs.filter { videoIdOf($0) != videoId } + [track.with(videoId: videoId)]
        state.songs = songs
        let cache = deviceCache
        await Task.detached { cache.saveDownloadedSongs(songs) }.value
        publishLocalAvailable()
        return true
    }

    func setPlaybackMode(_ mode: PlaybackMode) {
        if state.playbackMode == mode { return }
        ConsoleLog.shared.info("Devices", mode == .remoteDesktop ? "Hand-off: sound moves to the desktop; this phone pauses and controls it" : "Hand-off: sound plays on this phone", state.localTrack)
        if mode == .remoteDesktop { phonePlayer?.pause() }
        if mode == .standalonePhone {
            _ = phone
            if state.localQueue.isEmpty {
                localDirty = true
                state.localQueue = state.queue
                state.localQueueName = "Phone queue"
            }
        }
        prefs.set(mode.rawValue, forKey: "playbackMode")
        state.playbackMode = mode
        progress = Progress()
    }

    // -- listening together: following a jam's host ---------------------------
    //
    // A jam is the host's own shared player. As a guest this phone follows it:
    // the host's queue becomes the queue here while the jam lasts (this
    // phone's own queue is put aside under "jamSaved" and comes back on
    // leaving), the song at the host's index plays from the shared cache at
    // the host's second, and every press (play, skip, seek, add to queue) goes
    // to the host's player as a jam command. Nothing is published to this
    // account's own player meanwhile. The desktop's app/src/social.rs.

    private static let jamSavedKey = "jamSaved"
    private var jamFollow = false
    /** The jam queue's revision held here (-1: none yet). */
    private(set) var jamQueueRev = -1
    /** The host's index and playhead: (second, uptime it was at that second, playing). */
    private var jamIndex = -1
    private var jamTarget: (pos: Double, at: Double, playing: Bool)?
    private var jamLastSeek: Double = 0
    /** A press shown here before the host's answer: (playing, until). */
    private var jamOptimistic: (playing: Bool, until: Double)?
    private var jamTicker: Task<Void, Never>?
    /** The jam this phone hosts, once its full queue has gone for it. */
    private var jamHostedId = ""

    /** This phone follows a host as a guest. */
    var followingJam: Bool { jamFollow }
    /** "Play music on this device only" is on. */
    var playsSolo: Bool { solo }

    /** A jam view from Together: follow the host as a guest, or play on as the host. */
    func jamView(_ view: JSON, guest: Bool) async {
        if guest {
            jamHostedId = ""
            if !jamFollow { await enterFollow() }
            followHost(view.obj("player") ?? [:])
        } else {
            if jamFollow {
                // Started a jam of our own while following another: our queue comes back.
                leaveFollow()
            }
            // Hosting a jam new to this phone (started here, or made by a
            // friend's Join): guests follow by index, so the whole queue goes.
            let id = view.str("id")
            if !id.isEmpty && id != jamHostedId {
                jamHostedId = id
                ownQueueRev = -1
                await publishPlayer(force: true)
            }
        }
    }

    /** The jam is over for this phone: its own queue back, if it was put aside. */
    func jamEnded() {
        jamHostedId = ""
        if jamFollow || prefs.data(forKey: Self.jamSavedKey) != nil { leaveFollow() }
    }

    /** Put this phone's own queue aside and stop its music; this account's player hears it paused, once. */
    private func enterFollow() async {
        let s = state
        // A put-aside queue still there (the app was killed mid-jam) is the real one.
        if prefs.data(forKey: Self.jamSavedKey) == nil {
            let saved: JSON = [
                "queue": s.localQueue.map { $0.toJSON() }, "index": s.localQueueIndex, "name": s.localQueueName,
                "current": s.localTrack.map { $0.toJSON() as Any } ?? NSNull(), "position": progress.at(uptime()),
                "shuffle": s.localShuffle, "repeat": s.localRepeat, "mode": s.playbackMode.rawValue,
            ]
            prefs.set(JSONText.data(saved), forKey: Self.jamSavedKey)
        }
        if isPhone && s.localPlaying {
            phonePlayer?.pause()
            state.localPlaying = false
            await publishPlayer(force: true)
        }
        phonePlayer?.stop()
        playTag += 1
        jamFollow = true
        jamQueueRev = -1
        jamIndex = -1
        jamTarget = nil
        jamOptimistic = nil
        if !isPhone { setPlaybackMode(.standalonePhone) }
        state.localTrack = nil
        state.localQueueIndex = -1
        state.localPreparing = false
        ConsoleLog.shared.info("Together", "Listening together: this phone follows the host")
        jamTicker?.cancel()
        jamTicker = Task { [weak self] in
            while !Task.isCancelled {
                await sleep(seconds: 1)
                guard let self, self.jamFollow else { return }
                self.jamTick()
            }
        }
    }

    /** Back to this phone's own queue, paused where it was. */
    private func leaveFollow() {
        jamFollow = false
        jamTicker?.cancel()
        jamTicker = nil
        jamTarget = nil
        jamOptimistic = nil
        jamQueueRev = -1
        jamIndex = -1
        phonePlayer?.stop()
        // A jam song still starting is dropped (its start sees a newer tag).
        playTag += 1
        let saved = prefs.data(forKey: Self.jamSavedKey).flatMap { JSONText.parse($0) as? JSON }
        prefs.removeObject(forKey: Self.jamSavedKey)
        var s = state
        s.localQueue = Sync.tracks(saved?.arr("queue")).map(giveVideoId)
        s.localQueueName = saved?.str("name", "Phone queue") ?? "Phone queue"
        let index = saved?.int("index", -1) ?? -1
        s.localQueueIndex = s.localQueue.indices.contains(index) ? index : -1
        let current = Track.from(saved?.obj("current"))
        s.localTrack = current.id.isEmpty ? s.localQueue[safe: s.localQueueIndex] : current
        s.localShuffle = saved?.bool("shuffle") ?? false
        s.localRepeat = saved?.str("repeat", "off") ?? "off"
        s.localPlaying = false
        s.localPreparing = false
        s.localError = ""
        state = s
        if saved?.str("mode") == PlaybackMode.remoteDesktop.rawValue {
            setPlaybackMode(.remoteDesktop)
        } else {
            progress = Progress(position: saved?.double("position") ?? 0, duration: s.localTrack?.duration ?? 0, playing: false, anchor: uptime())
        }
        ConsoleLog.shared.info("Together", "Left the jam: this phone's own queue is back")
        publishedOnce = false
        Task { await syncPlayer() }
    }

    /** Play what the host plays, at the host's second. */
    private func followHost(_ p: JSON) {
        guard jamFollow, !p.isEmpty else { return }
        let playing = p.bool("playing")
        let target = JamClock.playhead(position: p.double("position"), positionAt: p.double("positionAt"),
                                       serverNow: p.double("serverNow"), playing: playing)
        let index = p.int("index", -1)
        jamIndex = index
        jamTarget = (target, uptime(), playing)
        var s = state
        if let q = p.arr("queue") {
            jamQueueRev = p.int("queueRev", -1)
            let tracks = Sync.tracks(q).map(giveVideoId)
            if tracks != s.localQueue { s.localQueue = tracks }
        }
        s.localQueueName = p.str("name")
        s.localRepeat = p.str("repeat", "off")
        s.localShuffle = p.bool("shuffle")
        if s != state { state = s }
        if let o = jamOptimistic, uptime() > o.until { jamOptimistic = nil }
        let queue = s.localQueue
        let local = JamLocal(index: s.localQueueIndex,
                             key: s.localTrack.map { JamFollow.key(source: $0.source, id: $0.id) },
                             playing: s.localPlaying, loading: s.localPreparing, position: progress.at(uptime()),
                             duration: progress.duration > 0 ? progress.duration : s.localTrack?.duration ?? 0)
        let step = JamFollow.decide(keys: queue.map { JamFollow.key(source: $0.source, id: $0.id) },
                                    durations: queue.map(\.duration), index: index, target: target, playing: playing,
                                    optimistic: jamOptimistic?.playing, local: local)
        switch step {
        case .nothing:
            break
        case .stop:
            phonePlayer?.stop()
            playTag += 1
            var t = state
            t.localTrack = nil
            t.localPlaying = false
            t.localPreparing = false
            state = t
            progress = Progress()
        case .start(let i):
            pendingSeek = target
            jamLastSeek = uptime()
            playReason = "the jam"
            playLocalQueue(queue, i, name: nil)
        case .cold(let i):
            // Paused at the host: the song is set here at its second, silent,
            // and starts from there when the host plays.
            phonePlayer?.stop()
            playTag += 1
            var t = state
            t.localQueueIndex = i
            t.localTrack = queue[i]
            t.localPlaying = false
            t.localPreparing = false
            state = t
            progress = Progress(position: target, duration: queue[i].duration, playing: false, anchor: uptime())
        case .pause:
            phonePlayer?.pause()
            jamSeek(target)
        case .resume:
            jamResume(target)
        case .seek:
            jamSeek(target)
        }
    }

    private func jamSeek(_ seconds: Double) {
        jamLastSeek = uptime()
        let to = max(0, seconds)
        if let p = phonePlayer, p.hasMedia { p.seek(to: to) }
        progress = Progress(position: to, duration: progress.duration, playing: progress.playing, anchor: uptime())
    }

    private func jamResume(_ seconds: Double) {
        guard let track = state.localTrack else { return }
        jamLastSeek = uptime()
        if let p = phonePlayer, p.hasMedia {
            p.seek(to: max(0, seconds))
            p.play()
        } else {
            // Set cold (or after a restart): the song starts here, at the host's second.
            pendingSeek = seconds
            state.localPreparing = true
            startTrack(track)
        }
    }

    /**
     * Once a second while following (and only then): the local playhead is kept
     * within JamClock.drift of the host's, counted on from the last push with the
     * local clock.
     */
    private func jamTick() {
        if let o = jamOptimistic, uptime() < o.until { return }
        guard let t = jamTarget else { return }
        let s = state
        if !t.playing {
            // Paused at the host while a song was still starting here: it started anyway.
            if s.localPlaying { phonePlayer?.pause() }
            return
        }
        if uptime() - jamLastSeek < 4 { return }
        guard s.localQueueIndex == jamIndex, s.localTrack != nil, !s.localPreparing else { return }
        let want = JamClock.advanced(t.pos, at: t.at, playing: true, now: uptime())
        let duration = progress.duration > 0 ? progress.duration : s.localTrack?.duration ?? 0
        if duration > 0 && want > duration - 1 { return }
        if !s.localPlaying {
            // Stopped here while the host plays on (a stall, a refused pause): back on it.
            if phonePlayer?.hasMedia == true { jamResume(want) }
            return
        }
        let local = progress.at(uptime())
        if JamClock.needsSeek(local: local, host: want) {
            log.info("jam: \(local - want, format: .fixed(precision: 1)) s from the host, catching up")
            jamSeek(want)
        }
    }

    /** A guest's play, pause, skip or seek: to the host's player, shown here once it is taken. */
    private func jamPress(_ action: String, _ payload: JSON = [:]) {
        guard together.allows(action) else { return jamRefuse("The host lets guests add songs only") }
        Task {
            guard await together.command(action, payload) else { return }
            switch action {
            case "toggle":
                let playing = !state.localPlaying
                jamOptimistic = (playing, uptime() + 3)
                if let t = jamTarget {
                    jamTarget = (JamClock.advanced(t.pos, at: t.at, playing: t.playing, now: uptime()), uptime(), playing)
                }
                if playing {
                    jamResume(jamTarget?.pos ?? progress.at(uptime()))
                } else {
                    phonePlayer?.pause()
                }
            case "seek":
                let to = payload.double("position")
                if let t = jamTarget { jamTarget = (to, uptime(), t.playing) }
                jamSeek(to)
            default:
                break
            }
        }
    }

    private func jamAdd(_ action: String, _ payload: JSON, _ done: String) {
        Task { if await together.command(action, payload) { showStatus(done, "ok") } }
    }

    /** "Play" on a list in a jam: its songs from there join the jam's queue (at most 200). */
    private func jamAddList(_ tracks: [Track], _ index: Int) {
        let start = min(max(index, 0), max(tracks.count - 1, 0))
        let pick = Array(tracks.dropFirst(start).prefix(200))
        if pick.isEmpty { return }
        let n = pick.count
        jamAdd("queue.add", ["tracks": pick.map { $0.toJSON() }], "Added \(n) \(n == 1 ? "song" : "songs") to the jam")
    }

    /** "Play now" in a jam: next in the jam's queue, and skipped to when the host allows it. */
    private func jamPlayNow(_ t: Track) {
        Task {
            guard await together.command("queue.addNext", ["track": t.toJSON()]) else { return }
            if together.allows("next") {
                await sleep(seconds: 0.4)
                _ = await together.command("next")
            } else {
                showStatus("Playing next in the jam: \(t.title)", "ok")
            }
        }
    }

    private func jamRefuse(_ why: String) { showStatus(why, "info") }

    // -- the Friends page ---------------------------------------------------

    func openFriends() {
        if state.friendsOpen { return }
        state.settingsOpen = false
        state.friendsOpen = true
        together.pageShown(true)
    }

    func closeFriends() {
        state.friendsOpen = false
        together.pageShown(false)
    }

    /** A jam link opened from outside the app (jukebox://jam/<code>, the share link). */
    func openLink(_ url: URL) { together.openLink(url.absoluteString) }

    // -- auth ---------------------------------------------------------------

    func login(_ user: String, _ pass: String) {
        authenticate(password: pass) { [client] in await client.login(user.trimmingCharacters(in: .whitespaces), pass) }
    }

    /**
     * The services' sessions from the account. They open with a key only the
     * Jukebox password gives, taken at sign-in. A phone without it (signed in
     * before this existed, or the password changed elsewhere) is signed out
     * of Jukebox: signing in again brings every service with it.
     */
    func refreshServices() async {
        let sessions = ServiceSessions.shared
        guard sessions.hasKey else {
            return signInAgain("Sign in once more to bring your music services to this phone.")
        }
        _ = await sessions.refresh(client)
        if !sessions.hasKey {
            // The account's sessions no longer open: the password changed.
            return signInAgain("Your Jukebox password changed. Sign in again.")
        }
        // This phone's own YouTube Music session read before the services are counted.
        await YtmDevice.shared.start()
        state.services = currentServices()
        Spotify.shared.start()
        syncSpotifyLists()
        await pullPrefs()
    }

    /**
     * The services this phone can use: the account's sealed sessions
     * (Spotify, SoundCloud), and YouTube Music when this phone is signed in
     * to it itself (YtmDevice; that session never leaves the phone).
     */
    private func currentServices() -> [String] {
        var out = ServiceSessions.shared.available
        // YouTube Music is available only with this iPhone's own session.
        if YtmDevice.shared.signedIn { out.append(ServiceSessions.ytm) }
        return out
    }

    /** Forgot password: nil when the link is on its way, else the reason. */
    func forgotPassword(_ user: String) async -> String? {
        await client.forgotPassword(user.trimmingCharacters(in: .whitespaces))
    }

    func register(_ user: String, _ pass: String) {
        authenticate(created: true, password: pass) { [client] in await client.register(user.trimmingCharacters(in: .whitespaces), pass) }
    }

    private func authenticate(created: Bool = false, password: String, _ call: @escaping () async -> Bool) {
        Task {
            state.busy = true
            state.error = nil
            if await call() {
                // The splash until the account's services are known (round 2 F).
                state.listenGate = "checking"
                state.signedIn = true
                state.email = client.email ?? ""
                state.busy = false
                _ = await ServiceSessions.shared.unlock(password: password, email: state.email)
                Task { await refreshServices(); await decideListenGate() }
                gateDeadline()
                ensurePhonePump()
                await pullAccount()
                await pullSync()
                await syncPlayer()
                await together.signedIn()
                await refreshTrackMap()
                showStatus(
                    created ? "Account created. Now pick how you want to listen." : "Signed in as \(client.email ?? "")",
                    created ? "info" : "ok"
                )
            } else {
                state.busy = false
                state.error = created ? "Could not create the account." : "Sign in failed. Check the email and password."
            }
        }
    }

    /** Signed out on this phone only, back at sign-in with the email filled in. */
    private func signInAgain(_ why: String) {
        let email = state.email
        Task {
            await client.logout()
            ServiceSessions.shared.forgetAll()
            Spotify.shared.start()
            resetToSignIn(email: email, error: why)
        }
    }

    func logout() {
        Task {
            await client.logout()
            ServiceSessions.shared.forgetAll()
            // Signed out of Jukebox here: the next account must not inherit this
            // phone's YouTube Music sign-in.
            await YtmDevice.shared.signOut()
            Spotify.shared.start()      // no login left: stops it
            resetToSignIn()
        }
    }

    /**
     * The droplet turned the saved session away (a password reset signs
     * every device out): back to the sign-in screen, the email filled in,
     * instead of carrying on alone with every request refused.
     */
    private func sessionRejected() {
        guard state.signedIn else { return }
        log.info("session rejected by the droplet; signing in again")
        resetToSignIn(email: state.email, error: "You were signed out of this account, maybe after a password change. Sign in again.")
    }

    private func resetToSignIn(email: String = "", error: String? = nil) {
        if jamFollow { leaveFollow() }
        together.reset()
        phonePlayer?.stop()
        pending.removeAll()
        pumpStop = true
        pump?.cancel()
        pump = nil
        likedSync?.cancel()
        likedSync = nil
        // The next account must not see this one's own lyrics.
        lyricsTask?.cancel()
        lyricsMem = [:]
        lyricsOrder = []
        lyricsPage = nil
        var fresh = UiState()
        fresh.myDeviceId = state.myDeviceId
        fresh.deviceName = state.deviceName
        fresh.email = email
        fresh.error = error
        state = fresh
        progress = Progress()
        // The next account decides afresh whether to ask how to listen.
        prefs.removeObject(forKey: "listenIn")
    }

    // -- first run (round 2 F) ------------------------------------------------
    //
    // Jukebox sign-in first; then straight into the app when the account has
    // any music service (a session on the account, or YouTube Music kept by
    // Jukebox online), or chose to listen as a guest; only with none at all
    // "How do you want to listen?". Decided once the account has been asked,
    // behind the splash, so the question never flashes up and away. Offline:
    // straight in.

    /** The account's preference key for "Continue as guest" (shared by every app). */
    static let listenChoiceKey = "listenChoice"

    private func setGate(_ gate: String) {
        if state.listenGate != gate { state.listenGate = gate }
        if gate == "in" { prefs.set(true, forKey: "listenIn") }
    }

    private func decideListenGate() async {
        guard state.signedIn else { return }
        // "Checking your accounts" (round 2 I): the other devices asked first -
        // behind that screen on a first run, quietly on every later start.
        await checkAccounts()
        guard state.listenGate == "checking" else { return }
        if !state.services.isEmpty || !state.webServices.isEmpty { return setGate("in") }
        // A service only an unreachable device has: the screen stays, offering
        // "I can't reach my other devices".
        if !state.unreachableServices.isEmpty { return }
        guard let doc = await client.prefs() else { return setGate("in") }     // offline: straight in
        applyPrefs(doc)
        guard state.listenGate == "checking" else { return }
        let guest = doc.obj("prefs")?.str(Self.listenChoiceKey) == "guest"
        setGate(guest || !state.services.isEmpty ? "in" : "pick")
    }

    /** Never more than a few seconds of splash: whatever is known by then decides. */
    private func gateDeadline() {
        Task {
            await sleep(seconds: 12)
            // Not while "I can't reach my other devices" is offered: that waits for a tap.
            if state.signedIn && state.listenGate == "checking" && state.unreachableServices.isEmpty { setGate("in") }
        }
    }

    /** "Continue as guest": remembered on the account, so no window or device asks again. */
    func continueAsGuest() {
        setGate("in")
        let device = deviceId()
        Task { _ = await client.putPrefs([Self.listenChoiceKey: "guest"], device: device) }
    }

    /**
     * "I can't reach my other devices" (round 2 I): sign in to the missing
     * service here instead of getting it from the device that has it.
     */
    func cantReachDevices() {
        guard let first = state.unreachableServices.first else { return setGate(state.services.isEmpty ? "pick" : "in") }
        connectService(first)
    }

    /** Past "Checking your accounts" with what is there. */
    func skipAccountCheck() {
        setGate(state.services.isEmpty ? "pick" : "in")
    }

    /**
     * Sign this phone out of Jukebox. Only this phone: every other device
     * stays signed in, and the account keeps its music services for them.
     */
    func signOutMaro() {
        showStatus("Signed out of Jukebox on this phone.", "ok")
        logout()
    }

    // -- commands -----------------------------------------------------------

    func send(_ action: String, _ payload: JSON = [:]) {
        Task {
            if !(await client.postAction(action, payload)) { showStatus("Command not delivered to the desktop.", "error") }
        }
    }

    /** The sign-in page open on this phone, if any (a full-screen cover: the service's own page). */
    @Published var signIn: ServiceSignIn?

    /**
     * YouTube Music, Apple Music and Anghami connect and sign out only on
     * this iPhone. Spotify and SoundCloud share their sign-in through the
     * account. `key` is "spotify", "ytm", "sc", "am" or "ang". Nothing covers
     * the screen: the service's own page opens, and its card says how it goes.
     */
    func connectService(_ key: String) {
        if let svc = WebSvc.get(key) {
            if svc.signedIn {
                setFlow(key, SignInFlow(step: .connecting, detail: "Signing out\u{2026}"))
                Task {
                    await svc.signOut()
                    ConsoleLog.shared.log("ServiceSignIn", "\(svc.name) signed out on this phone")
                    webServicesChanged()
                    setFlow(key, nil)
                    showStatus("Signed out of \(svc.name) on this phone. Its saved playlists stay on your account.", "ok")
                }
                return
            }
            startSignIn(key)
            return
        }
        let slot = key == "spotify" ? ServiceSessions.librespot : key == "ytm" ? ServiceSessions.ytm : ServiceSessions.soundcloud
        let label = key == "spotify" ? "Spotify" : key == "ytm" ? "YouTube Music" : "SoundCloud"
        if state.services.contains(slot) {
            setFlow(key, SignInFlow(step: .connecting, detail: "Signing out\u{2026}"))
            if slot == ServiceSessions.ytm {
                Task {
                    await YtmDevice.shared.signOut()
                    ConsoleLog.shared.log("ServiceSignIn", "YouTube Music signed out on this phone")
                    ytmSessionChanged()
                    setFlow(key, nil)
                    showStatus("Signed out of YouTube Music on this phone", "ok")
                }
                return
            }
            Task {
                await ServiceSessions.shared.signOut(slot, client: client)
                ConsoleLog.shared.log("ServiceSignIn", "\(label) signed out")
                if slot == ServiceSessions.librespot { Spotify.shared.start() }   // no login: stops it
                state.services = currentServices()
                setFlow(key, nil)
                showStatus("Signed out of \(label) on every device", "ok")
            }
            return
        }
        startSignIn(key)
    }

    /** Sign in on this phone; only Spotify and SoundCloud publish to the account. */
    private func startSignIn(_ key: String) {
        let web = WebSvc.get(key)
        let slot = key == "spotify" ? ServiceSessions.librespot : key == "ytm" ? ServiceSessions.ytm : ServiceSessions.soundcloud
        let label = web?.name ?? (key == "spotify" ? "Spotify" : key == "ytm" ? "YouTube Music" : "SoundCloud")
        // YouTube Music's, Apple Music's and Anghami's sessions stay on this phone, so they need no account key.
        guard key == "ytm" || web != nil || ServiceSessions.shared.hasKey else {
            ConsoleLog.shared.log("ServiceSignIn", "\(label) connect blocked: Jukebox sign-in required")
            setFlow(key, SignInFlow(step: .failed, detail: "Sign in to Jukebox again first (Sign in again on the Jukebox card above)"))
            return
        }
        setFlow(key, SignInFlow(step: .page, detail: "Finish signing in in the page that opened"))
        signIn = ServiceSignIn(service: key) { [weak self] outcome in
            guard let self else { return }
            self.signIn = nil
            switch outcome {
            case .session(let payload):
                ConsoleLog.shared.log("ServiceSignIn", "\(label) sign-in completed; publishing session")
                self.setFlow(key, SignInFlow(step: .connecting, detail: "Signed in - saving it to your account\u{2026}"))
                Task { await self.saveSession(slot, payload, label: label) }
            case .device:
                if let web {
                    ConsoleLog.shared.log("ServiceSignIn", "\(web.name) signed in on this phone")
                    self.setFlow(key, SignInFlow(step: .connecting, detail: "Signed in - reading your playlists\u{2026}"))
                    Task { await self.webSignedInHere(web) }
                } else {
                    ConsoleLog.shared.log("ServiceSignIn", "YouTube Music signed in on this phone")
                    Task { await self.ytmSignedInHere() }
                }
            case .spotifyToken(let token):
                ConsoleLog.shared.log("ServiceSignIn", "Spotify authorization received; starting player sign-in")
                self.setFlow(key, SignInFlow(step: .connecting, detail: "Signing in to Spotify\u{2026}"))
                Spotify.shared.onLoggedIn = { [weak self] creds in
                    Task { await self?.saveSession(ServiceSessions.librespot, ["credentials": creds], label: "Spotify") }
                }
                Spotify.shared.signIn(token: token)
            case .failed(let why):
                ConsoleLog.shared.log("ServiceSignIn", "\(label) sign-in failed: \(why)")
                self.setFlow(key, SignInFlow(step: .failed, detail: why))
            case .cancelled:
                ConsoleLog.shared.log("ServiceSignIn", "\(label) sign-in cancelled")
                self.setFlow(key, nil)
            }
        }
    }

    private func saveSession(_ slot: String, _ payload: JSON, label: String) async {
        let card = slot == ServiceSessions.librespot ? "spotify" : "sc"
        if let why = await ServiceSessions.shared.publish(slot, payload, client: client) {
            ConsoleLog.shared.log("ServiceSignIn", "\(label) session publish failed: \(why)")
            setFlow(card, SignInFlow(step: .failed, detail: why))
            return
        }
        ConsoleLog.shared.log("ServiceSignIn", "\(label) signed in")
        state.services = currentServices()
        if slot == ServiceSessions.librespot { Spotify.shared.start() }
        setFlow(card, SignInFlow(step: .done, detail: "Connected"))
        showStatus("Signed in to \(label) - on your account, so every device has it", "ok")
    }

    /** Apple Music or Anghami signed in on this phone: who it is, its playlists into the library. */
    private func webSignedInHere(_ svc: WebSvc) async {
        await svc.signedInNow()
        webServicesChanged()
        setFlow(svc.key, SignInFlow(step: .done, detail: "Connected"))
        showStatus("Signed in to \(svc.name) on this phone", "ok")
        checkHealth(force: true, only: svc.key)
        await syncWeb(svc)
    }

    // -- sign-in progress, on each service's own card ---------------------------

    private var flowClears: [String: Task<Void, Never>] = [:]

    /** `key`'s card shows `flow`; nil clears it. Connected goes by itself after a few seconds. */
    func setFlow(_ key: String, _ flow: SignInFlow?) {
        flowClears[key]?.cancel()
        flowClears[key] = nil
        state.signInFlows[key] = flow
        if flow?.step == .done { clearFlowSoon(key) }
    }

    private func clearFlowSoon(_ key: String) {
        flowClears[key]?.cancel()
        flowClears[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self, self.state.signInFlows[key]?.step == .done else { return }
            self.state.signInFlows[key] = nil
        }
    }

    /** The card's Cancel: the sign-in page closes and the card is as it was. */
    func cancelSignIn(_ key: String) {
        if signIn?.service == key { signIn?.cancel() }
        setFlow(key, nil)
    }

    /** The card's Try again. */
    func retrySignIn(_ key: String) {
        setFlow(key, nil)
        purgeAndSignIn(key)
    }

    /**
     * Signed in to YouTube Music on this phone: only this phone's store changes.
     */
    private func ytmSignedInHere() async {
        await YtmDevice.shared.signedInNow()
        ytmSessionChanged()
        showStatus(YtmDevice.shared.signedIn ? "Signed in to YouTube Music on this phone" : "YouTube Music sign-in didn't stick - try again",
                   YtmDevice.shared.signedIn ? "ok" : "error")
        checkHealth(force: true)
    }

    /** The YouTube channel this phone reads as: the account's own ("") or one of its brand accounts. */
    func setYtmChannel(_ pageId: String) {
        UserDefaults.standard.set(pageId, forKey: YouTubeMusic.channelKey)
        ytmSessionChanged()
        checkHealth(force: true, only: "ytm")
        Task {
            let name = await YouTubeMusic.shared.accountName()
            YtmDevice.shared.setAccount(name)
            showStatus("YouTube Music: " + name.ifEmpty("channel changed"), "ok")
        }
    }

    private func ytmSessionChanged() {
        state.services = currentServices()
        state.accountSources = accountSources()
        state.health["ytm"] = HealthState(state: YtmDevice.shared.signedIn ? "checking" : "off")
        // Account mixes from the previous sign-in must not survive signing out.
        discoverRaw.removeValue(forKey: "ytm")
        discoverYtm = YtmDevice.shared.signedIn
        drawDiscover()
        loadDiscover(force: true)
    }


    func artFetch(_ artKey: String) {
        if artKey.isEmpty {
            showStatus("No artwork key is available for this song", "error")
            return
        }
        if state.artworkProgress[artKey] != nil { return }
        ArtLoader.shared.invalidate(artKey)
        state.artworkProgress[artKey] = 5
        showStatus("Downloading artwork…", "info")
        Task {
            let delivered = await client.postAction("art.fetch", ["ids": [artKey]])
            var found = false
            if delivered {
                for _ in 1...30 {
                    await sleep(seconds: 1)
                    if let data = await client.cover(artKey, px: ArtSize.steps[0]), !data.isEmpty {
                        found = true
                        break
                    }
                }
            }
            state.artworkProgress[artKey] = nil
            ArtLoader.shared.invalidate(artKey)
            showStatus(
                !delivered ? "Artwork request failed to reach the desktop" : found ? "Artwork downloaded" : "Artwork was not found",
                found ? "ok" : "error"
            )
        }
    }

    /**
     * The drop-in for rows that render before the engine resolved their art:
     * fetch and store it quietly, once per session, so playlist covers fill in
     * and stay on disk for good.
     */
    func prefetchArt(_ artKey: String) {
        // A row whose art is a picture URL draws it straight away: nothing to ask the desktop for.
        if artKey.isEmpty || artKey.hasPrefix("http") || ArtLoader.shared.has(artKey) || !artFetched.insert(artKey).inserted { return }
        Task {
            guard await client.postAction("art.fetch", ["ids": [artKey]]) else { return }
            for _ in 1...15 {
                await sleep(seconds: 1)
                // Checked with the smallest copy; the tile reads its own size once it is there.
                if let data = await client.cover(artKey, px: ArtSize.steps[0]), !data.isEmpty {
                    ArtLoader.shared.invalidate(artKey)
                    return
                }
            }
        }
    }

    func openUrl(_ url: String) {
        guard !url.isEmpty, let u = URL(string: url) else { return }
        UIApplication.shared.open(u)
    }

    // -- player -------------------------------------------------------------

    func playPause() {
        if jamFollow { return jamPress("toggle") }
        let s = state
        if isPhone {
            if s.localTrack == nil && !s.localQueue.isEmpty {
                playLocalQueue(s.localQueue, 0, name: nil)
            } else if let track = s.localTrack {
                if !phone.hasMedia {
                    // After a restart the song is shown but not loaded yet:
                    // carry on from where the playhead was left.
                    pendingSeek = progress.position
                    startTrack(track)
                } else if phone.isPlaying {
                    pInfo("Paused by you at \(at(phone.currentPosition))")
                    phone.pause()
                } else {
                    pInfo("Played by you from \(at(phone.currentPosition))")
                    phone.play()
                }
            }
            return
        }
        if !s.isCurrent { return }
        let now = uptime()
        state.playing = !s.playing
        progress = Progress(position: progress.at(now), duration: progress.duration, playing: !s.playing, anchor: now)
        remote("toggle")
    }

    func next() {
        if jamFollow { return jamPress("next") }
        if isPhone { advance(auto: false) } else { remoteJump(1, "next") }
    }

    /**
     * Controlling the desktop: show the next/previous song at once, as the
     * desktop will report it in a moment, instead of sitting on the old one.
     */
    private func remoteJump(_ delta: Int, _ action: String) {
        let target = state.queueIndex + delta
        if let t = state.queue[safe: target] { showRemote(t, target) }
        remote(action)
    }

    private func showRemote(_ track: Track, _ index: Int) {
        state.track = track
        state.queueIndex = index
        state.playing = true
        progress = Progress(position: 0, duration: track.duration, playing: true, anchor: uptime())
    }

    func previous() {
        if jamFollow { return jamPress("previous") }
        if !isPhone { return remoteJump(-1, "previous") }
        if phone.currentPosition > 5 || state.localQueueIndex <= 0 {
            pInfo("Back to the start (you, at \(at(phone.currentPosition)))")
            phone.seek(to: 0)
        } else {
            pInfo("Previous song (you, at \(at(phone.currentPosition)))")
            playReason = "previous"
            playLocalQueue(state.localQueue, state.localQueueIndex - 1, name: nil)
        }
    }

    func restart() {
        if jamFollow { return jamPress("seek", ["position": 0]) }
        if !isPhone { return remote("restart") }
        phone.seek(to: 0)
        phone.play()
    }

    func seek(_ position: Double) {
        if jamFollow { return jamPress("seek", ["position": position]) }
        var p = progress
        p.position = position
        p.anchor = uptime()
        progress = p
        if isPhone { phone.seek(to: position) } else { remote("seek", ["position": position]) }
    }

    func setVolume(_ pct: Int) {
        let v = min(max(pct, 0), 100)
        state.volume = v
        if isPhone { phone.volume = Float(v) / 100 } else { remote("volume", ["value": v, "final": true]) }
    }

    func setRepeat(_ mode: String) {
        if jamFollow { return jamRefuse("In a jam only the host changes the queue") }
        if isPhone {
            state.localRepeat = mode
        } else {
            state.repeat = mode
            remote("repeat", ["mode": mode])
        }
    }

    func toggleShuffle() {
        if jamFollow { return jamRefuse("In a jam only the host changes the queue") }
        if isPhone {
            state.localShuffle.toggle()
        } else {
            state.shuffle.toggle()
            remote("queue.shuffle", ["enabled": state.shuffle])
        }
    }

    func playQueueIndex(_ i: Int) {
        if jamFollow { return jamRefuse("In a jam only the host picks a song from the queue") }
        if isPhone {
            playLocalQueue(state.localQueue, i, name: nil)
        } else {
            if let t = state.queue[safe: i] { showRemote(t, i) }
            remote("play.queue", ["index": i])
        }
    }

    /**
     * Play [t]. On the phone, the list it was tapped in becomes the queue, so
     * next/previous work and the following songs can be fetched ahead.
     */
    func playTrack(_ t: Track, context: [Track]? = nil, name: String? = nil, index: Int? = nil) {
        if t.id.isEmpty { return }
        // The list it was tapped in becomes the queue, wherever it plays.
        let list = context ?? [t]
        if let i = index ?? list.firstIndex(where: { $0.id == t.id }) {
            playList(list, i, name: name)
        } else {
            playList([t], 0, name: name)
        }
    }

    func playPlaylist(_ row: LibraryRow) {
        if row.id.isEmpty { return }
        if state.selectedPlaylist?.id == row.id && !state.playlistTracks.isEmpty {
            playList(state.playlistTracks, 0, name: row.name)
        } else {
            playWhenLoaded = row.id
            openPlaylist(row)
        }
    }

    func playOfflineAt(_ i: Int) {
        guard state.songs.indices.contains(i) else { return }
        playList(state.songs, i, name: "Saved songs")
    }

    /// The song rings as the alarm on every Hourglass device.
    func setAsAlarm(_ t: Track) {
        let id = videoIdOf(t).ifEmpty(t.videoId.ifEmpty(t.id))
        if id.isEmpty { return }
        showStatus("Making \(t.title) your alarm…", "info")
        let client = client
        Task {
            let err = await client.hourglassAlarm(songId: id, title: t.title, artist: t.artist)
            if let err { showStatus(err, "error") } else { showStatus("\(t.title) is now your alarm on every device", "ok") }
        }
    }

    /// Copies the Spotify link for this song: the exact track, or a search for it.
    func shareSpotifyLink(_ t: Track) {
        let id = t.source == "spotify" ? t.id.ifEmpty(t.sourceId) : ""
        copyLink(Omp.spotifyShareUrl(id: id, query: "\(t.title) \(t.artist)"), "Spotify")
    }

    /// Copies the YouTube Music link for this song, the same way.
    func shareYouTubeLink(_ t: Track) {
        let id = videoIdOf(t).ifEmpty(t.source == "ytm" ? t.id : "")
        copyLink(Omp.youtubeShareUrl(videoId: id, query: "\(t.title) \(t.artist)"), "YouTube Music")
    }

    /**
     * Share > Copy a link: the song's link on `service` - spotify, ytm,
     * youtube or sc. The exact page when the song is from that service (or has
     * a known match there), else that service's search for "artist title".
     * SoundCloud: the track's own page for a SoundCloud song or one with a
     * SoundCloud match.
     */
    func copyLink(_ t: Track, on service: String) {
        let name = Omp.sourceLabel(service)
        guard let url = SongLinks.shared.links(t)?[service] else { return showStatus("No \(name) version of this song", "error") }
        copyLink(url, name)
    }

    /** Share > Open in: the same page, opened there. */
    func openIn(_ t: Track, _ service: String) {
        guard let url = SongLinks.shared.links(t)?[service] else {
            return showStatus("No \(Omp.sourceLabel(service)) version of this song", "error")
        }
        openUrl(url)
    }

    /** The menus' lookups of one song's YouTube twin, shared by YouTube Music and YouTube. */
    private var twinAsks: [String: Task<String, Never>] = [:]

    /**
     * The song's YouTube video id: its own, the one already known, else the
     * same recording found on YouTube Music (Match.sameSong; the first hit is
     * not good enough). "" when there is none.
     */
    func youtubeTwin(_ t: Track) async -> String {
        let known = videoIdOf(t).ifEmpty(t.source == "ytm" ? t.id : "")
        if !known.isEmpty || t.title.isBlank { return known }
        let key = t.source + ":" + t.id
        if let ask = twinAsks[key] { return await ask.value }
        let ask = Task { @MainActor () -> String in
            let artist = Omp.plainText(String(t.artist.split(separator: ",").first ?? ""))
            let found = await YouTubeDirect.shared.search([Omp.plainText(t.title), artist].filter { !$0.isEmpty }.joined(separator: " "))
            return found.first(where: { Match.sameSong($0, t) })?.id ?? ""
        }
        twinAsks[key] = ask
        return await ask.value
    }

    /** The song's Spotify track id: its own, else the same recording found on Spotify (signed in here). */
    func spotifyTwin(_ t: Track) async -> String {
        if t.source == "spotify" { return t.id.ifEmpty(t.sourceId) }
        guard Spotify.shared.hasLogin, !t.title.isBlank else { return "" }
        Spotify.shared.start()
        // Its helper is still connecting: a few seconds, not a refusal.
        for _ in 0..<12 where !Spotify.shared.ready { await sleep(seconds: 0.5) }
        let artist = Omp.plainText(String(t.artist.split(separator: ",").first ?? ""))
        let found = await Spotify.shared.search([Omp.plainText(t.title), artist].filter { !$0.isEmpty }.joined(separator: " "))
        return found.first(where: { Match.sameSong($0, t) })?.id ?? ""
    }

    /**
     * The song's own page on Apple Music or Anghami (`key`): its own id
     * there, else the same recording found by searching that service in this
     * phone's signed-in web player (Match.sameSong). "" when there is none or
     * the service is not signed in here: never a search link. The desktop's
     * song.links does the same.
     */
    func webTwin(_ t: Track, _ key: String) async -> String {
        if let own = [t.id, t.sourceId].first(where: { WebSvcIds.validId(key, $0) }) { return WebSvcIds.songUrl(own) }
        guard let svc = WebSvc.get(key), svc.signedIn, !t.title.isBlank else { return "" }
        let artist = Omp.plainText(String(t.artist.split(separator: ",").first ?? ""))
        let q = [Omp.plainText(t.title), artist].filter { !$0.isEmpty }.joined(separator: " ")
        let found = (try? await svc.search(q, limit: 10)) ?? []
        return WebSvcIds.pageFromSearch(key, ids: found.map(\.id)) { i in Match.sameSong(t, found[i]) }
    }

    /** Where the song menu stands on this song: its queue place, what is known of it, its links. */
    func menuFacts(_ t: Track) -> SongMenuFacts {
        let queue = isPhone ? state.localQueue : state.queue
        let index = isPhone ? state.localQueueIndex : state.queueIndex
        let at = t.id.isEmpty || jamFollow ? nil : queue.firstIndex { $0.id == t.id }
        return SongMenuFacts(
            source: t.source,
            liked: state.isLiked(t),
            queued: at != nil,
            current: at != nil && at == index,
            next: at != nil && at == index + 1,
            onPhone: isDownloaded(t),
            artist: !t.artistNames.isEmpty || !t.artistId.isEmpty,
            album: !t.album.isBlank || !t.albumId.isEmpty,
            art: !t.artKey.isEmpty,
            fixingArt: state.artworkProgress[t.artKey] != nil,
            signedIn: state.signedIn,
            youtubeKnown: !videoIdOf(t).isEmpty,
            spotifySignedIn: Spotify.shared.hasLogin,
            links: SongLinks.shared.links(t)
        )
    }

    /** Jukebox's own page for the song: a YouTube song by its id, another by its YouTube twin's. */
    func copyJukeboxLink(_ t: Track) {
        let id = videoIdOf(t).ifEmpty(t.id)
        if id.isEmpty { return }
        copyLink("https://marobotic.dev/jukebox/s/" + MaroClient.escape(id), "Jukebox")
    }

    /** The server stores this song's audio (the menu's Play on > Jukebox). */
    func onServer(_ t: Track) -> Bool {
        let v = videoIdOf(t)
        return !v.isEmpty && serverCached.contains(v)
    }

    /** "Copy link": the song's own page on the service it is from. */
    func copySongLink(_ t: Track) {
        Task { @MainActor in
            // An Apple Music or Anghami song: its own page there (an upload only its owner has goes by its YouTube twin).
            let own = WebSvc.isService(t.source) && !WebSvcIds.songUrl(t.id).isEmpty
            let service = t.source == "spotify" || t.source == "sc" || own ? t.source : "ytm"
            copyLink(await linkOn(t, service), Omp.sourceLabel(service))
        }
    }

    private func linkOn(_ t: Track, _ service: String) async -> String {
        let artist = Omp.plainText(String(t.artist.split(separator: ",").first ?? ""))
        let query = [artist, Omp.plainText(t.title)].filter { !$0.isEmpty }.joined(separator: " ")
        let vid = videoIdOf(t).ifEmpty(t.source == "ytm" ? t.id : "")
        switch service {
        case "spotify": return Omp.spotifyShareUrl(id: t.source == "spotify" ? t.id.ifEmpty(t.sourceId) : "", query: query)
        case "ytm": return Omp.youtubeShareUrl(videoId: vid, query: query)
        case "youtube":
            return vid.isEmpty ? "https://www.youtube.com/results?search_query=" + Omp.queryEncode(query) : "https://www.youtube.com/watch?v=\(vid)"
        case "sc":
            var id = t.source == "sc" ? t.id : ""
            if id.isEmpty { id = await withTimeout(4) { await SoundCloud.shared.equivalent(of: t, loose: false)?.id } ?? "" }
            let page = id.isEmpty ? "" : (await withTimeout(4) { await SoundCloud.shared.pageUrl(id) } ?? "")
            return page.isEmpty ? SoundCloud.searchUrl(query) : page
        case "am", "ang": return await webTwin(t, service)
        default: return ""
        }
    }

    /** The answer, or nil after `seconds`. */
    private func withTimeout<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func copyLink(_ url: String, _ service: String) {
        guard !url.isEmpty else { return }
        UIPasteboard.general.string = url
        showStatus("\(service) link copied", "ok")
    }

    /** Whether this song is in the queue the user is looking at. */
    func isQueued(_ t: Track) -> Bool {
        let queue = isPhone ? state.localQueue : state.queue
        return !t.id.isEmpty && queue.contains { $0.id == t.id }
    }

    /**
     * One song, tapped outside a list - search, Recent. It plays now and joins
     * the queue right after the current song; the queue itself stays. A queue
     * is only replaced by playing another list, or emptied by Clear all.
     */
    func playSingle(_ t: Track) {
        if t.id.isEmpty { return }
        if jamFollow { return jamPlayNow(t) }
        if !isPhone {
            remote("playtrack", ["track": t.toJSON()])
            return
        }
        var queue = state.localQueue
        let index: Int
        if queue.isEmpty {
            queue.append(giveVideoId(t))
            index = 0
        } else if let at = queue.firstIndex(where: { $0.id == t.id }) {
            index = at
        } else {
            index = min(max(state.localQueueIndex + 1, 0), queue.count)
            queue.insert(giveVideoId(t), at: index)
        }
        playLocalQueue(queue, index, name: state.localQueue.isEmpty ? t.title : state.localQueueName)
    }

    func queueNext(_ t: Track) {
        if t.id.isEmpty { return }
        if jamFollow { return jamAdd("queue.addNext", ["track": t.toJSON()], "Playing next in the jam: \(t.title)") }
        if isPhone {
            let t2 = giveVideoId(t)
            var queue = state.localQueue
            var index = state.localQueueIndex
            // Already queued: move it to play next instead of adding a copy.
            if let at = queue.firstIndex(where: { $0.id == t2.id }) {
                if at == index { return }
                let item = queue.remove(at: at)
                if at < index { index -= 1 }
                queue.insert(item, at: min(max(index + 1, 0), queue.count))
            } else {
                queue.insert(t2, at: min(max(index + 1, 0), queue.count))
            }
            state.localQueue = queue
            state.localQueueIndex = index
            warm([t2])
            showStatus("Playing next: \(t.title)", "ok")
            return
        }
        remote("queue.addNext", ["track": t.toJSON()])
        showStatus("Playing next: \(t.title)", "ok")
    }

    func addToQueue(_ t: Track) {
        if t.id.isEmpty { return }
        if jamFollow { return jamAdd("queue.add", ["track": t.toJSON()], "Added to the jam: \(t.title)") }
        if isPhone {
            // Already queued: nothing to add.
            if state.localQueue.contains(where: { $0.id == t.id }) { return }
            state.localQueue.append(giveVideoId(t))
        } else {
            remote("queue.add", ["track": t.toJSON()])
        }
        showStatus("Added to queue: \(t.title)", "ok")
    }

    /** A whole list after the queue (the desktop's "Add to queue" on a playlist): one command, not one per song. */
    func addAllToQueue(_ tracks: [Track]) {
        let list = tracks.filter { !$0.id.isEmpty }
        if list.isEmpty { return }
        if jamFollow { return jamAddList(list, 0) }
        if isPhone {
            var queue = state.localQueue
            for t in list where !queue.contains(where: { $0.id == t.id }) { queue.append(giveVideoId(t)) }
            state.localQueue = queue
        } else {
            remote("queue.add", ["tracks": list.map { $0.toJSON() }])
        }
        showStatus("Added \(list.count) \(list.count == 1 ? "track" : "tracks") to queue", "ok")
    }

    func removeQueueIndex(_ i: Int) {
        if jamFollow { return jamRefuse("In a jam only the host changes the queue") }
        // Another device's queue: no Undo, as on the desktop.
        if !isPhone { return remote("queue.remove", ["index": i], done: state.queue[safe: i].map { "Removed from queue: \($0.title)" } ?? "") }
        guard state.localQueue.indices.contains(i) else { return }
        let wasCurrent = i == state.localQueueIndex
        let gone = state.localQueue[i]
        let head = Progress(position: progress.at(uptime()), duration: progress.duration, playing: false, anchor: uptime())
        if wasCurrent { phonePlayer?.stop() }
        var s = state
        s.localQueue.remove(at: i)
        if s.localQueue.isEmpty || wasCurrent {
            s.localQueueIndex = -1
        } else if i < s.localQueueIndex {
            s.localQueueIndex -= 1
        }
        if wasCurrent {
            s.localTrack = nil
            s.localPlaying = false
        }
        state = s
        showUndo("Removed from queue: \(gone.title)") { [weak self] in
            guard let self else { return }
            var s = self.state
            // The playing row comes back paused where it was, unless something else plays by now.
            let restore = wasCurrent && s.localTrack == nil
            QueueUndo.putBack(gone, at: i, into: &s.localQueue, current: &s.localQueueIndex, wasCurrent: restore)
            if restore { s.localTrack = gone }
            self.state = s
            if restore { self.progress = Progress(position: head.position, duration: head.duration, playing: false, anchor: uptime()) }
            self.showStatus("Back in the queue", "info")
        }
    }

    func moveQueue(_ from: Int, _ to: Int) {
        if from == to { return }
        if jamFollow { return jamRefuse("In a jam only the host changes the queue") }
        if !isPhone { return remote("queue.move", ["from": from, "to": to]) }
        var queue = state.localQueue
        guard queue.indices.contains(from), queue.indices.contains(to) else { return }
        let current = state.localQueueIndex
        queue.insert(queue.remove(at: from), at: to)
        var index = current
        if current == from {
            index = to
        } else if from < current && to >= current {
            index -= 1
        } else if from > current && to <= current {
            index += 1
        }
        state.localQueue = queue
        state.localQueueIndex = index
    }

    func clearQueue() {
        if jamFollow { return jamRefuse("In a jam only the host changes the queue") }
        // The account snapshot may still hold the old songs for a while: mark
        // the clear so the merge guard adopts the empty queue.
        queueClearedAt = uptime()
        let count = state.displayState().queue.count
        let msg = "Queue cleared" + (count > 0 ? " (\(count) \(count == 1 ? "track" : "tracks"))" : "")
        if !isPhone { return remote("queue.clear", done: msg) }
        localDirty = true
        let was = state
        let head = Progress(position: progress.at(uptime()), duration: progress.duration, playing: false, anchor: uptime())
        phonePlayer?.stop()
        var s = state
        s.localQueue = []
        s.localQueueIndex = -1
        s.localTrack = nil
        s.localPlaying = false
        s.localPreparing = false
        state = s
        progress = Progress()
        showUndo(msg) { [weak self] in
            guard let self else { return }
            self.queueClearedAt = -.infinity
            var s = self.state
            // Something queued since the clear stays, after the old queue.
            let added = s.localQueue
            let playing = s.localTrack != nil && s.localQueueIndex >= 0
            s.localQueue = was.localQueue + added
            s.localQueueName = was.localQueueName
            s.localQueueIndex = playing ? was.localQueue.count + s.localQueueIndex : was.localQueueIndex
            if !playing { s.localTrack = was.localTrack }
            self.state = s
            // Play picks the song up where it was.
            if !playing { self.progress = Progress(position: head.position, duration: head.duration, playing: false, anchor: uptime()) }
            self.showStatus("Queue restored", "info")
        }
    }

    func clearHistory() { send("history.clear") }

    /** Save offline: on this phone, whichever device plays. */
    func saveOffline(_ t: Track) {
        if t.id.isEmpty { return }
        // A SoundCloud song is saved as SoundCloud's own copy, the one that plays.
        if t.source == "sc" { return saveSong(t, pick: "sc") }
        let videoId = videoIdOf(t)
        if !videoId.isEmpty && localFiles[videoId] != nil {
            showStatus("\(t.title) is already on this phone", "ok")
        } else if !videoId.isEmpty && serverCached.contains(videoId) {
            showStatus("Saving \(t.title) on this phone…", "info")
            saveLocal(t, videoId, announce: true)
        } else {
            showStatus("Preparing \(t.title) for this phone…", "info")
            requestCloud(videoId.isEmpty ? t : t.with(videoId: videoId), .save)
        }
    }

    func likeTrack(_ t: Track, at index: Int = 0) {
        if t.id.isEmpty { return }
        let liked = state.isLiked(t)
        var s = state
        var unlikedAt = 0
        if liked {
            s.likedKeys = s.likedKeys.filter { !$0.hasSuffix(":" + t.id) }
            s.likedIds.subtract(t.trackIds)
            unlikedAt = likedTracks.firstIndex { $0.sameAs(t) } ?? 0
            likedTracks.removeAll { $0.sameAs(t) }
        } else {
            if !t.source.isEmpty { s.likedKeys.insert(t.source + ":" + t.id) }
            s.likedIds.formUnion(t.trackIds)
            // Newest on top; an Undo puts the song back where it was.
            likedTracks.insert(t, at: min(max(index, 0), likedTracks.count))
        }
        if s.selectedPlaylist?.source == "liked" {
            s.playlistTracks = likedTracks
            s.playlistTotal = likedTracks.count
        }
        likedKnown = true
        applyCounts(&s)
        state = s
        // Saved on the droplet (every other device has it at once); a few
        // tries if the connection drops.
        let json = t.toJSON(), client = client
        Task {
            for _ in 0..<5 {
                if await client.like(json, liked: !liked) { return }
                await sleep(seconds: 3)
            }
            log.warning("a like did not reach the account")
        }
        if !liked { return showStatus("Liked", "ok") }
        showUndo("Removed from Liked: \(t.title.ifBlank("the song"))") { [weak self] in
            guard let self else { return }
            // Back in its place in Liked.
            if !self.state.isLiked(t) { self.likeTrack(t, at: unlikedAt) }
            self.showStatus("Liked again", "info")
        }
    }

    // -- playlists ----------------------------------------------------------

    private func playlistKey(_ row: LibraryRow) -> String { "v3:" + row.source + ":" + row.id }

    func openPlaylist(_ row: LibraryRow) {
        if row.id.isEmpty { return }
        var s = state
        s.selectedPlaylist = row
        s.playlistTracks = []
        s.playlistLoading = true
        s.playlistLoadingMore = false
        s.playlistHasMore = true
        s.playlistTotal = row.count
        s.playlistError = ""
        // Held already - Liked (the liked list, as the account has it) or a
        // list saved on the account or read here: every song shows at once,
        // whether or not a desktop is awake to fetch it from the service.
        // Liked always shows the liked list (empty until it arrives), never a
        // copy kept on the phone by an older build.
        if let tracks = heldTracks(row) ?? (row.source == "liked" ? likedTracks : nil) {
            s.playlistTracks = tracks
            s.playlistLoading = false
            s.playlistHasMore = false
            s.playlistTotal = tracks.count
            state = s
            if playWhenLoaded == row.id {
                playWhenLoaded = nil
                playList(tracks, 0, name: row.name)
            }
            // A newer copy on the account, or a Spotify list older than half
            // an hour, is read again behind it.
            if accountNewer(row) {
                Task { await fetchAccountList(row) }
            } else if listDue(row) {
                Task { await fetchSpotifyList(row) }
            }
            return
        }
        state = s
        Task {
            let key = playlistKey(row), cache = deviceCache
            let cached = await Task.detached { cache.playlist(key) }.value
            if state.selectedPlaylist?.id != row.id { return }
            if let cached, !cached.tracks.isEmpty {
                state.playlistTracks = cached.tracks
                state.playlistLoading = false
                state.playlistHasMore = cached.hasMore
                state.playlistTotal = cached.hasMore ? cached.total : cached.tracks.count
                if playWhenLoaded == row.id {
                    playWhenLoaded = nil
                    playList(cached.tracks, 0, name: row.name)
                }
                // The account's stored copy replaces it when there is one.
                if accountIndex["\(row.source):\(row.id)"] != nil, await fetchAccountList(row) != nil { return }
                if listDue(row) { await fetchSpotifyList(row) }
                return
            }
            // Nothing held: the account's stored copy, then Spotify read on
            // this phone, then the desktop page by page.
            if await fetchAccountList(row) != nil { return }
            if await fetchSpotifyList(row) != nil { return }
            // Apple Music and Anghami: read in this phone's signed-in web player.
            if await fetchWebList(row) != nil { return }
            if let svc = WebSvc.get(row.source) {
                if svc.signedIn {
                    if state.selectedPlaylist?.id == row.id {
                        state.playlistLoading = false
                        state.playlistHasMore = false
                        state.playlistError = "Could not load this \(svc.name) playlist on this phone"
                    }
                    return
                }
                // Not signed in here: a signed-in desktop is asked, and the list says what to do when none answers.
                if state.selectedPlaylist?.id == row.id { loadPlaylistPage(0) }
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if state.selectedPlaylist?.id == row.id && state.playlistTracks.isEmpty && state.playlistError.isEmpty {
                    state.playlistLoading = false
                    state.playlistHasMore = false
                    state.playlistError = "This \(svc.name) playlist isn't saved to your account yet. Sign in to \(svc.name) in Settings > Accounts to load it here."
                }
                return
            }
            if state.selectedPlaylist?.id == row.id { loadPlaylistPage(0) }
        }
    }

    // -- song lists held for every playlist (round 2 B) ----------------------

    /**
     * The account's stored lists without their songs ("source:id" -> count,
     * savedAt, snapshotId), from GET /cache/playlists: the rows' counts, and
     * whether a held copy is behind.
     */
    private var accountIndex: [String: (count: Int, savedAt: Double, snapshotId: String)] = [:]
    private var indexAt: Double = -.infinity

    /** The account's list index, at most once a minute unless forced. */
    private func refreshAccountIndex(force: Bool = false) async {
        if !force && uptime() - indexAt < 60 { return }
        indexAt = uptime()
        guard let rows = await client.savedPlaylistIndex() else { return }
        var index: [String: (count: Int, savedAt: Double, snapshotId: String)] = [:]
        for r in rows {
            let key = r.str("key").ifEmpty("\(r.str("source")):\(r.str("id"))")
            index[key] = (r.int("count"), Self.savedAt(r), r.str("snapshotId"))
        }
        accountIndex = index
        recount()
    }

    /** Whether the account holds a newer copy of a list than the one held here. */
    private func accountNewer(_ row: LibraryRow) -> Bool {
        let key = "\(row.source):\(row.id)"
        guard row.source != "liked", let stored = accountIndex[key] else { return false }
        guard let mine = savedPlaylists[key] else { return true }
        return stored.savedAt > Self.savedAt(mine) + 1
    }

    /** When each list was last read on this phone ("source:id" -> epoch seconds). */
    private var listFetchedAt: [String: Double] = [:]
    /** Lists being read right now, so one is never asked twice at once. */
    private var listFetching: Set<String> = []
    /** A list is read again at most this often (seconds), unless asked to. */
    private static let listRefresh: Double = 1800
    /** The background sweep over the whole library is gentler: a list held for six hours is left alone. */
    private static let sweepAge: Double = 6 * 3600

    /**
     * Whether a Spotify playlist's held list is old enough to read again:
     * neither the account's copy nor this phone's is newer than `maxAge`
     * (half an hour for an opened list).
     */
    private func listDue(_ row: LibraryRow, maxAge: Double? = nil) -> Bool {
        guard row.source == "spotify", Spotify.shared.hasLogin else { return false }
        let key = "spotify:\(row.id)"
        let last = max(listFetchedAt[key] ?? 0, savedPlaylists[key].map(Self.savedAt) ?? 0, accountIndex[key]?.savedAt ?? 0)
        return Date().timeIntervalSince1970 - last > (maxAge ?? Self.listRefresh)
    }

    /**
     * A Spotify playlist's whole song list (every song, not a first page),
     * read with this phone's own Spotify session, then held like a saved
     * one. nil when this phone has no Spotify or Spotify did not answer.
     */
    @discardableResult
    private func fetchSpotifyList(_ row: LibraryRow) async -> [Track]? {
        guard row.source == "spotify", !row.id.isEmpty, Spotify.shared.hasLogin else { return nil }
        let key = "spotify:\(row.id)"
        guard listFetching.insert(key).inserted else { return nil }
        defer { listFetching.remove(key) }
        Spotify.shared.start()
        // Spotify Liked Songs is a row like the others ("__liked__"), read from the collection.
        let read: [Track]?
        if row.id == "__liked__" {
            read = await Spotify.shared.liked()
        } else {
            read = await Spotify.shared.playlist(row.id)
        }
        guard let got = read, !got.isEmpty else {
            log.info("spotify list \(row.id, privacy: .public) did not load on this phone")
            return nil
        }
        let tracks = got.map(giveVideoId)
        holdList(row, tracks, savedAt: Date().timeIntervalSince1970, offer: true)
        return tracks
    }

    /** The account's stored copy of one list, when the snapshot did not carry it. */
    @discardableResult
    private func fetchAccountList(_ row: LibraryRow) async -> [Track]? {
        guard row.source != "liked", row.source != "local", !row.id.isEmpty else { return nil }
        guard let entry = await client.savedPlaylist("\(row.source):\(row.id)") else { return nil }
        let tracks = Sync.tracks(entry.arr("tracks")).map(giveVideoId)
        guard !tracks.isEmpty else { return nil }
        holdList(row, tracks, savedAt: Self.savedAt(entry), offer: false)
        return tracks
    }

    /**
     * A list now held: kept on the phone, counted on its row, shown if it is
     * the open one, and (when read here) stored on the account so every
     * device has it without the desktop.
     */
    private func holdList(_ row: LibraryRow, _ tracks: [Track], savedAt: Double, offer: Bool) {
        let key = "\(row.source):\(row.id)"
        let entry: JSON = ["tracks": tracks.map { $0.toJSON() }, "savedAt": savedAt, "snapshotId": "", "name": row.name]
        if offer { listFetchedAt[key] = savedAt }
        savedPlaylists[key] = entry
        savedCounts[key] = tracks.count
        keptCounts[key] = tracks.count
        let file = playlistKey(row), cache = deviceCache
        Task.detached(priority: .utility) { cache.savePlaylist(file, tracks, total: tracks.count, hasMore: false) }
        var s = state
        if let open = s.selectedPlaylist, open.source == row.source, open.id == row.id, !s.playlistLoadingMore {
            s.playlistTracks = tracks
            s.playlistLoading = false
            s.playlistHasMore = false
            s.playlistTotal = tracks.count
            s.playlistError = ""
        }
        applyCounts(&s)
        state = s
        if playWhenLoaded == row.id {
            playWhenLoaded = nil
            playList(tracks, 0, name: row.name)
        }
        if offer {
            let client = client
            Task {
                let answer = await client.putSavedPlaylist(key, entry)
                if answer == "ok" {
                    accountIndex[key] = (tracks.count, savedAt, "")
                } else if answer == "newer" {
                    // The account had a newer copy than this read: that one wins.
                    await fetchAccountList(row)
                }
            }
        }
    }

    /** Pull to refresh on an open playlist: its songs read again now. */
    func refreshOpenPlaylist() async {
        guard let row = state.selectedPlaylist, row.source != "liked" else { return }
        if row.source == "ytm" || row.source == "sc" {
            // Its own task, so leaving the page does not cut a long read off.
            let synced = await Task { await syncList(row) }.value
            if synced { return }
        }
        if await fetchSpotifyList(row) != nil { return }
        if await fetchWebList(row) != nil { return }
        if await fetchAccountList(row) != nil { return }
        if row.source != "local" {
            state.playlistLoadingMore = false
            state.playlistHasMore = true
            loadPlaylistPage(0)
        }
    }

    /**
     * Sync for a YouTube Music or SoundCloud playlist, the desktop's
     * playlist.sync: read whole with this phone's own sign-in and saved on the
     * account. false when this phone is not signed in there.
     */
    private func syncList(_ row: LibraryRow) async -> Bool {
        let service = Omp.sourceLabel(row.source)
        let signedIn = row.source == "ytm"
            ? YtmDevice.shared.signedIn
            : !(ServiceSessions.shared.session(ServiceSessions.soundcloud)?.str("token") ?? "").isEmpty
        guard signedIn else {
            showStatus("Sign in to \(service) in Settings > Accounts to sync it", "info")
            return false
        }
        let key = "\(row.source):\(row.id)"
        guard listFetching.insert(key).inserted else { return true }
        defer { listFetching.remove(key) }
        showStatus("Syncing \(row.name)\u{2026}", "info")
        do {
            let read: [Track]
            if row.source == "ytm" {
                read = try await YouTubeMusic.shared.wholePlaylist(row.id)
            } else {
                read = try await SoundCloud.shared.playlist(row.id)
            }
            if read.isEmpty {
                showStatus("That playlist came back empty. The saved copy is unchanged.", "error")
            } else {
                holdList(row, read.map(giveVideoId), savedAt: Date().timeIntervalSince1970, offer: true)
                showStatus("Synced \(row.name): \(read.count) \(read.count == 1 ? "song" : "songs")", "ok")
            }
        } catch {
            ConsoleLog.shared.log(service, "playlist \(row.name) could not be synced: \(error)")
            showStatus("Couldn't reach the service. The saved copy is unchanged.", "error")
        }
        return true
    }

    private var listSyncRunning = false

    /**
     * Every Spotify playlist in the library read in full on this phone when
     * its held list is older than half an hour (all of them on a pull to
     * refresh), one at a time, so no row sits at a first page or at 0.
     * Off on a metered connection unless asked.
     */
    func syncSpotifyLists(force: Bool = false) {
        guard state.signedIn, !listSyncRunning, Spotify.shared.hasLogin, force || !NetworkWatch.expensive else { return }
        let now = Date().timeIntervalSince1970
        let due = state.playlists.filter { row in
            guard row.source == "spotify", !row.id.isEmpty else { return false }
            return force ? now - (listFetchedAt["spotify:\(row.id)"] ?? 0) > 60 : listDue(row, maxAge: Self.sweepAge)
        }
        guard !due.isEmpty else { return }
        listSyncRunning = true
        log.info("reading \(due.count) spotify lists on this phone")
        Task {
            for row in due {
                guard state.signedIn else { break }
                await fetchSpotifyList(row)
            }
            listSyncRunning = false
        }
    }

    /** Pull to refresh on the library: the account's snapshot and every Spotify list, now. */
    func refreshLibrary() async {
        await pullSync(force: true)
        syncSpotifyLists(force: true)
    }

    private func loadPlaylistPage(_ offset: Int) {
        guard let row = state.selectedPlaylist, offset >= 0, !state.playlistLoadingMore else { return }
        state.playlistLoading = offset == 0 && state.playlistTracks.isEmpty
        state.playlistLoadingMore = offset > 0
        send("playlist.tracks", [
            "requestId": UUID().uuidString.lowercased(),
            "source": row.source,
            "id": row.id,
            "name": row.name,
            "offset": offset,
            // Spotify's page maximum: fewer round trips through the desktop.
            "limit": 50,
        ])
    }

    func loadMorePlaylist() {
        let s = state
        if !s.playlistHasMore || s.playlistLoading || s.playlistLoadingMore { return }
        loadPlaylistPage(s.playlistTracks.count)
    }

    func closePlaylist() {
        playWhenLoaded = nil
        var s = state
        s.selectedPlaylist = nil
        s.playlistTracks = []
        s.playlistLoading = false
        s.playlistLoadingMore = false
        s.playlistHasMore = false
        s.playlistTotal = 0
        s.playlistError = ""
        state = s
    }

    func playOpenPlaylist() {
        guard let row = state.selectedPlaylist, !state.playlistTracks.isEmpty else { return }
        playList(state.playlistTracks, 0, name: row.name)
    }

    func createPlaylist(_ name: String, from: Track?) {
        var payload: JSON = ["name": name]
        if let from { payload["track"] = from.toJSON() }
        send("playlist.create", payload)
    }

    func renamePlaylist(_ id: String, _ name: String) { send("playlist.rename", ["id": id, "name": name]) }

    /** Gone from the library at once; the account is told when the toast (and its Undo) has gone. */
    func deletePlaylist(_ id: String) {
        let name = state.playlists.first { $0.id == id }?.name ?? ""
        let before = state.library
        deletedPlaylists.insert(id)
        state.library = before.filter { $0.isHeader || $0.source != "local" || $0.id != id }
        func restore() {
            deletedPlaylists.remove(id)
            guard let at = before.firstIndex(where: { !$0.isHeader && $0.source == "local" && $0.id == id }),
                  !state.library.contains(where: { !$0.isHeader && $0.source == "local" && $0.id == id }) else { return }
            state.library.insert(before[at], at: min(at, state.library.count))
        }
        showUndo("Deleted \(name.ifBlank("the playlist"))", commit: { [weak self] in
            self?.sendPlaylistEdit("playlist.delete", ["id": id], failed: restore)
        }, undo: { [weak self] in
            restore()
            self?.showStatus("Playlist restored", "info")
        })
    }

    /** Playlist edits reach the account in the order they were made. */
    private func sendPlaylistEdit(_ action: String, _ payload: JSON, failed: @escaping () -> Void) {
        let before = playlistEdits, client = client
        playlistEdits = Task { @MainActor in
            await before?.value
            if !(await client.postAction(action, payload)) {
                failed()
                showStatus("Command not delivered to the desktop.", "error")
            }
        }
    }

    func addToPlaylist(_ row: LibraryRow, _ t: Track) {
        let client = client
        Task {
            let ok = await client.postAction("playlist.add", ["id": row.id, "track": t.toJSON()])
            showStatus(ok ? "Added to \(row.name.ifBlank("playlist"))" : "Command not delivered to the desktop.", ok ? "ok" : "error")
        }
    }

    /** One song out of a playlist of our own: sent when the toast has gone, so Undo only puts the row back. */
    func removeFromPlaylist(_ row: LibraryRow, _ index: Int, _ t: Track) {
        // The toast before this one settles first: its edit must go out ahead of this one's index.
        settleUndo()
        guard state.selectedPlaylist?.id == row.id, state.playlistTracks[safe: index]?.sameAs(t) == true else { return }
        let gone = state.playlistTracks[index]
        state.playlistTracks.remove(at: index)
        state.playlistTotal = max(0, state.playlistTotal - 1)
        keepOpenList(row)
        func restore() {
            guard state.selectedPlaylist?.id == row.id, state.selectedPlaylist?.source == row.source else {
                // Closed since: its kept copy is read again from the account when it opens.
                let key = playlistKey(row), cache = deviceCache
                Task.detached {
                    guard let c = cache.playlist(key) else { return }
                    var tracks = c.tracks
                    tracks.insert(gone, at: min(index, tracks.count))
                    cache.savePlaylist(key, tracks, total: c.total + 1, hasMore: c.hasMore)
                }
                return
            }
            state.playlistTracks.insert(gone, at: min(index, state.playlistTracks.count))
            state.playlistTotal += 1
            keepOpenList(row)
        }
        showUndo("Removed from \(row.name.ifBlank("the playlist")): \(t.title)", commit: { [weak self] in
            self?.sendPlaylistEdit("playlist.removeTrack", ["id": row.id, "index": index], failed: restore)
        }, undo: { [weak self] in
            restore()
            self?.showStatus("Back in the playlist", "info")
        })
    }

    /** The open list as it now is, in its kept copy and its row's count. */
    private func keepOpenList(_ row: LibraryRow) {
        let key = playlistKey(row), cache = deviceCache, s = state
        Task.detached { cache.savePlaylist(key, s.playlistTracks, total: s.playlistTotal, hasMore: s.playlistHasMore) }
        if !s.playlistHasMore {
            keptCounts["\(row.source):\(row.id)"] = s.playlistTracks.count
            recount()
        }
    }

    /** Save offline on the desktop; the count said is the songs we hold for it. */
    func savePlaylistOffline(_ row: LibraryRow) {
        var payload: JSON = ["source": row.source, "id": row.id, "name": row.name]
        if let n = heldTracks(row)?.count {
            payload["count"] = n
            showStatus("Saving \(n) \(n == 1 ? "song" : "songs") offline", "info")
        }
        send("playlist.download", payload)
    }

    // -- Discover -----------------------------------------------------------

    /** What the home pages offered (Discover.swift); "at" is when they were read. */
    private var discoverRaw: JSON = [:]
    private var discoverYtm = false

    private func drawDiscover() {
        state.discover = DiscoverPage.build(discoverRaw, recent: state.recent, spotify: Spotify.shared.hasLogin, ytm: discoverYtm)
    }

    /** The tab: what is kept, at once; the home pages read again when older than an hour (or `force`). */
    func loadDiscover(force: Bool = false) {
        if discoverRaw.isEmpty, let kept = DiscoverStore.shared.page() { discoverRaw = kept }
        Task {
            discoverYtm = await YouTubeMusic.shared.signedIn
            drawDiscover()
            let spotify = Spotify.shared.hasLogin, ytm = discoverYtm
            let age = Date().timeIntervalSince1970 - discoverRaw.double("at")
            let wantsGuest = !spotify && !ytm
            let needsGuest = wantsGuest && discoverRaw.obj("ytmGuest") == nil
            guard !state.discoverBusy, force || age > 3600 || needsGuest else { return }
            state.discoverBusy = true
            if spotify { Spotify.shared.start() }
            let fromSpotify = spotify ? await SpotifyHome.sections() : nil
            let yt = (ytm || wantsGuest) ? (try? await YouTubeMusic.shared.home(signed: ytm)) : nil
            var raw = discoverRaw
            if let fromSpotify { raw["spotify"] = ["sections": fromSpotify] as JSON }
            if let yt {
                raw["ytm"] = ["mixes": yt.mixes, "radios": yt.radios] as JSON
                if wantsGuest { raw["ytmGuest"] = ["sections": yt.guestSections] as JSON }
            }
            if fromSpotify != nil || yt != nil {
                raw["at"] = Date().timeIntervalSince1970
                discoverRaw = raw
                let page = raw
                Task.detached { DiscoverStore.shared.savePage(page) }
            } else {
                showStatus("Couldn't read Discover - check the connection", "error")
            }
            state.discoverBusy = false
            drawDiscover()
        }
    }

    /** A mix or radio: its kept songs at once, read again behind them when old (six hours; a radio, a day). */
    func openDiscover(_ item: DiscoverItem) {
        var s = state
        s.discoverOpen = item
        s.discoverTracks = []
        s.discoverAt = 0
        s.discoverLoading = true
        if let kept = DiscoverStore.shared.list(item.id), !kept.tracks.isEmpty {
            s.discoverTracks = kept.tracks
            s.discoverAt = kept.at
            s.discoverLoading = false
        }
        state = s
        let age = Date().timeIntervalSince1970 - state.discoverAt
        if state.discoverTracks.isEmpty || age > (item.id.contains(":radio:") ? 86400 : 21600) { refreshDiscoverList() }
    }

    /** The open mix or radio, read from its service again. */
    func refreshDiscoverList() {
        guard let item = state.discoverOpen else { return }
        if state.discoverTracks.isEmpty { state.discoverLoading = true }
        Task {
            let got = await DiscoverPage.fetch(item.id)
            guard state.discoverOpen?.id == item.id else { return }
            state.discoverLoading = false
            if let got, !got.isEmpty {
                state.discoverTracks = got
                state.discoverAt = Date().timeIntervalSince1970
                Task.detached { DiscoverStore.shared.saveList(item.id, got) }
            } else if state.discoverTracks.isEmpty {
                showStatus("Couldn't open \(item.name)", "error")
            }
        }
    }

    func closeDiscover() {
        var s = state
        s.discoverOpen = nil
        s.discoverTracks = []
        s.discoverLoading = false
        state = s
    }

    /** Play a mix or radio from the start, opened or not. */
    func playDiscover(_ item: DiscoverItem) {
        if state.discoverOpen?.id == item.id && !state.discoverTracks.isEmpty {
            return playList(state.discoverTracks, 0, name: item.name)
        }
        Task {
            var tracks = DiscoverStore.shared.list(item.id)?.tracks ?? []
            if tracks.isEmpty { tracks = await DiscoverPage.fetch(item.id) ?? [] }
            if tracks.isEmpty { return showStatus("Couldn't open \(item.name)", "error") }
            let list = tracks
            Task.detached { DiscoverStore.shared.saveList(item.id, list) }
            playList(tracks, 0, name: item.name)
        }
    }

    /**
     * Radio from a song: Spotify's when it is a Spotify song (and Spotify is
     * signed in here), YouTube Music's otherwise. From the song playing on
     * this phone it keeps playing and the radio becomes the queue after it;
     * any other song plays first.
     */
    func startRadio(_ t: Track) {
        showStatus("Starting radio from \(t.title)…", "info")
        Task {
            var id = "", tracks: [Track] = []
            if t.source == "spotify" && Spotify.shared.hasLogin {
                Spotify.shared.start()
                if let r = await Spotify.shared.radio(t.id) {
                    id = "sp:radio:" + t.id
                    tracks = r.tracks
                }
            }
            if tracks.isEmpty {
                var vid = videoIdOf(t).ifEmpty(t.videoId)
                if vid.isEmpty && t.source == "ytm" { vid = t.id }
                if vid.isEmpty {
                    let found = await YouTubeDirect.shared.search("\(t.title) \(t.artist)")
                    vid = (found.first(where: { Match.sameSong($0, t) }) ?? found.first)?.id ?? ""
                }
                if !vid.isEmpty, let r = try? await YouTubeMusic.shared.radio(vid) {
                    id = "yt:radio:" + vid
                    tracks = r
                }
            }
            guard !tracks.isEmpty else { return showStatus("No radio for \(t.title)", "error") }
            let name = t.title + " Radio", list = tracks, key = id
            Task.detached { DiscoverStore.shared.saveList(key, list) }
            if isPhone, state.localPlaying, let cur = state.localTrack, cur.sameAs(t) {
                let q = [cur] + tracks.filter { !$0.sameAs(cur) }
                var s = state
                s.localQueue = q
                s.localQueueIndex = 0
                s.localQueueName = name
                state = s
                localDirty = true
                warm(Array(q.dropFirst().prefix(3)))
                showStatus("\(name) is up next", "ok")
                return
            }
            playList([t] + tracks.filter { !$0.sameAs(t) }, 0, name: name)
            showStatus("Playing \(name)", "ok")
        }
    }

    // -- downloading a playlist to this phone -----------------------------

    private func setDownload(_ key: String, _ job: DownloadJob) { state.downloads[key] = job }

    /** The run of each playlist's download; one that is no longer here was stopped. */
    private var downloadRuns: [String: UUID] = [:]

    /** Stop (the desktop's x): the songs already saved stay, the rest are not fetched. */
    func stopDownload(_ row: LibraryRow) {
        let key = playlistKey(row)
        guard state.downloads[key]?.running == true else { return }
        downloadRuns[key] = nil
        state.downloads[key] = nil
        // The server's late answers for it are no longer waited for.
        pending = pending.filter { entry in
            if case .download(let of) = entry.value.purpose { return of != key }
            return true
        }
        showStatus("Stopped downloading \(row.name)", "info")
    }

    /**
     * Queue and copy every song of this playlist onto the phone, with progress
     * on the playlist row. Songs the droplet already has stream straight to
     * the music folder; the rest ride {cloud.prepare}, which puts them there
     * first, and are copied as each finishes.
     */
    func downloadPlaylist(_ row: LibraryRow) {
        if row.id.isEmpty { return }
        let key = playlistKey(row)
        if state.downloads[key]?.running == true { return }
        setDownload(key, DownloadJob(running: true))
        let run = UUID()
        downloadRuns[key] = run
        Task {
            // The songs we hold for it (Liked: the liked list itself, never a
            // copy kept from an older build's first pages), else read in full.
            var tracks = heldTracks(row) ?? []
            if tracks.isEmpty { tracks = await fetchAccountList(row) ?? [] }
            if tracks.isEmpty { tracks = await fetchSpotifyList(row) ?? [] }
            if tracks.isEmpty && row.source != "liked" && downloadRuns[key] == run {
                await ensurePlaylistFull(row)
                if state.selectedPlaylist?.id == row.id { tracks = state.playlistTracks }
            }
            if downloadRuns[key] != run { return }
            if tracks.isEmpty {
                setDownload(key, DownloadJob(failed: 1))
                showStatus("Could not load \(row.name) - is this phone online?", "error")
                return
            }
            // The count is the list's real songs, never a stored number.
            let total = tracks.count
            setDownload(key, DownloadJob(total: total, running: true))
            await downloadTracks(key, run: run, total: total, tracks)
        }
    }

    /** Make sure every page of [row] is in [UiState.playlistTracks]. */
    private func ensurePlaylistFull(_ row: LibraryRow) async {
        let key = playlistKey(row), cache = deviceCache
        let cached = await Task.detached { cache.playlist(key) }.value
        if let cached, !cached.tracks.isEmpty {
            var s = state
            s.selectedPlaylist = row
            s.playlistTracks = cached.tracks
            s.playlistLoading = false
            s.playlistLoadingMore = false
            s.playlistHasMore = cached.hasMore
            s.playlistTotal = cached.total
            s.playlistError = ""
            state = s
        } else {
            openPlaylist(row)
        }
        // Then page through, one page as it lands, like the detail view does.
        var guardCount = 0
        while guardCount < 150 {
            let s = state
            if s.selectedPlaylist?.id != row.id || !s.playlistHasMore { return }
            if s.playlistLoading || s.playlistLoadingMore || s.playlistTracks.isEmpty {
                await sleep(seconds: 0.5)
                guardCount += 1
                continue
            }
            let known = s.playlistTotal > 0 ? s.playlistTotal : s.playlistTracks.count
            if s.playlistTracks.count >= known { return }
            loadMorePlaylist()
            var waited = 0
            while waited < 32 && state.playlistLoadingMore {
                await sleep(seconds: 0.5)
                waited += 1
            }
            guardCount += 1
        }
    }

    /**
     * Whether a song is saved on this phone already: its file under its
     * video id, or any of its ids (source id, matched copy) mapping to a
     * saved file.
     */
    private func savedOnPhone(_ t: Track) -> Bool {
        let v = videoIdOf(t)
        if !v.isEmpty && localFiles[v] != nil { return true }
        return t.trackIds.contains { state.localAvailable.contains($0) }
    }

    /** Why a song can't be saved any more (marked by an earlier download or play), or nil. */
    private func unavailableReason(_ t: Track) -> String? {
        let why = state.goneReason(t)
        if !why.isEmpty { return why }
        let v = videoIdOf(t)
        return v.isEmpty ? nil : state.gone[v]
    }

    /**
     * The service's answer when it removed a song for good (YouTube "video
     * unavailable", private, taken down; not playable; 404), or nil for a
     * failure worth trying again (no connection, a timeout, no match yet).
     */
    private static func removedReason(_ error: String) -> String? {
        let e = error.lowercased()
        let signs = ["video unavailable", "unavailable", "removed", "private", "not available", "terminated",
                     "copyright", "deleted", "404", "no longer", "not playable", "taken down"]
        return signs.contains { e.contains($0) } ? error : nil
    }

    /** A song the service removed: marked in every list with the reason, and never asked for again. */
    private func markUnavailable(_ t: Track, _ reason: String) {
        let v = videoIdOf(t).ifEmpty(t.videoId)
        if !v.isEmpty { markGone(v, reason) }
        if !t.id.isEmpty && t.source != "ytm" {
            state.gone["\(t.source):\(t.id)"] = reason
            UserDefaults.standard.set(state.gone, forKey: "goneSongs")
        }
    }

    /**
     * Save a playlist's songs on this phone (round 2 D.4): the list's real
     * songs, every one already saved here skipped, a removed one marked
     * unavailable instead of failing again; only the missing ones are fetched.
     * With nothing missing it is done at once.
     */
    private func downloadTracks(_ key: String, run: UUID, total: Int, _ tracks: [Track]) async {
        let already = tracks.filter(savedOnPhone)
        var unavailable = 0
        var missing: [Track] = []
        for t in tracks where !savedOnPhone(t) {
            if unavailableReason(t) != nil { unavailable += 1 } else { missing.append(t) }
        }
        let wanted = missing.count
        var done = 0, failed = 0
        func job(_ running: Bool) -> DownloadJob {
            DownloadJob(total: total, done: done, failed: failed, running: running,
                        already: already.count, unavailable: unavailable, wanted: wanted)
        }
        func stopped() -> Bool { downloadRuns[key] != run }
        func bump() { if !stopped() { setDownload(key, job(true)) } }
        func notAvailable(_ n: Int) -> String { n == 1 ? "1 isn't available any more" : "\(n) aren't available any more" }
        if missing.isEmpty {
            setDownload(key, job(false))
            showStatus("All \(already.count) \(already.count == 1 ? "song is" : "songs are") saved on this phone"
                       + (unavailable > 0 ? ", \(notAvailable(unavailable))" : ""), "ok")
            return
        }
        showStatus("\(wanted) of \(total) to download" + (already.isEmpty ? "" : ", \(already.count) already saved"), "info")
        // A previous job that timed out may have left results behind.
        downloadInbox.removeAll()
        bump()
        // Every song to fetch on the Transfers list, waiting its turn.
        var rows: [String: Int] = [:]
        for t in missing { rows[t.id] = Transfers.shared.open(t.title.ifBlank(t.id), sub: t.artist, queued: true) }
        var todo = missing[...]
        while !todo.isEmpty && !stopped() {
            var asks: [JSON] = []
            var asked = 0
            while !stopped(), asks.count < downloadBatch, let t = todo.first {
                todo = todo.dropFirst()
                let videoId = videoIdOf(t)
                if !videoId.isEmpty && serverCached.contains(videoId) {
                    if await saveLocalNow(t.with(videoId: videoId), videoId, transfer: rows.removeValue(forKey: t.id)) { done += 1 } else { failed += 1 }
                } else {
                    let requestId = UUID().uuidString.lowercased()
                    let track = videoId.isEmpty ? t : t.with(videoId: videoId)
                    pending[requestId] = Pending(track: track, purpose: .download(key: key))
                    asks.append(["requestId": requestId, "track": track.toJSON()])
                    asked += 1
                }
                bump()
            }
            guard !asks.isEmpty, !stopped() else { continue }
            if await client.postAction("cloud.prepare", ["tracks": asks]) {
                var got = 0
                let deadline = uptime() + 600
                var lastResult = uptime()
                while !stopped() && got < asked && uptime() < deadline && uptime() - lastResult < 30 {
                    if downloadInbox.isEmpty {
                        await sleep(seconds: 0.25)
                        continue
                    }
                    let r = downloadInbox.removeFirst()
                    lastResult = uptime()
                    got += 1
                    let row = rows.removeValue(forKey: r.track.id)
                    if r.ready, await saveLocalNow(r.track, r.track.videoId, transfer: row) {
                        done += 1
                    } else if !r.ready, let why = Self.removedReason(r.error) {
                        markUnavailable(r.track, why)
                        if let row { Transfers.shared.fail(row, why) }
                        unavailable += 1
                    } else {
                        if let row, !r.ready { Transfers.shared.fail(row, r.error.ifEmpty("the server could not get it")) }
                        failed += 1
                    }
                    bump()
                }
                failed += asked - got
            } else {
                // The relay is down (probably offline): the rest of this chunk
                // cannot be prepared either.
                markOnline(false)
                failed += asked
            }
            if stopped() { break }
            // Asked for and never answered.
            for a in asks {
                let id = (a["track"] as? JSON)?.str("id") ?? ""
                if let row = rows.removeValue(forKey: id) { Transfers.shared.fail(row, "no answer from the server") }
            }
            bump()
        }
        if stopped() {
            // The songs still waiting leave the Transfers list.
            for row in rows.values { Transfers.shared.drop(row) }
            return
        }
        setDownload(key, job(false))
        var parts = ["\(already.count + done) saved"]
        if unavailable > 0 { parts.append(notAvailable(unavailable)) }
        if failed > 0 { parts.append("\(failed) couldn't be saved - try again") }
        showStatus(parts.joined(separator: ", "), failed == 0 ? "ok" : "info")
    }

    // -- settings -----------------------------------------------------------

    // -- health -------------------------------------------------------------

    private var healthAt: Double = -.infinity

    /**
     * Settings > Health: whether each account answers right now - the
     * Jukebox account, then Spotify, YouTube Music and SoundCloud with the
     * sessions this phone holds. At most once a minute unless forced.
     */
    func checkHealth(force: Bool = false, only: String? = nil) {
        if only == nil {
            if !force && uptime() - healthAt < 60 { return }
            healthAt = uptime()
        }
        let scToken = ServiceSessions.shared.session(ServiceSessions.soundcloud)?.str("token") ?? ""
        let ytmOn = YtmDevice.shared.signedIn
        var signed: [String: Bool] = ["maro": state.signedIn, "spotify": Spotify.shared.hasLogin, "ytm": ytmOn, "sc": !scToken.isEmpty,
                                      "am": WebSvc.am.signedIn, "ang": WebSvc.ang.signedIn]
        // One row's Check now: only that service.
        if let only { signed = signed.filter { $0.key == only } }
        let online = state.online
        var health = state.health
        for (key, on) in signed {
            if !on {
                health[key] = HealthState(state: "off")
            } else if !online {
                health[key] = HealthState(state: "offline", why: "No internet connection")
            } else {
                health[key] = HealthState(state: "checking")
            }
        }
        state.health = health
        guard online else { return }
        let client = client
        if signed["maro"] == true {
            Task {
                let ok = await client.account() != nil
                state.health["maro"] = ok ? HealthState(state: "yes") : HealthState(state: "no", why: "The account did not answer")
            }
        }
        if signed["spotify"] == true {
            Task {
                Spotify.shared.start()
                let found = await Spotify.shared.search("music")
                let why = Spotify.shared.ready ? "Search did not answer" : "The player did not connect"
                state.health["spotify"] = !found.isEmpty ? HealthState(state: "yes") : HealthState(state: "no", why: why)
            }
        }
        if signed["ytm"] == true {
            Task {
                state.health["ytm"] = await ytmHealth()
                state.services = currentServices()
            }
        }
        if signed["sc"] == true {
            Task {
                let me = await SoundCloud.shared.me(token: scToken)
                state.health["sc"] = me != nil ? HealthState(state: "yes") : HealthState(state: "no", why: "SoundCloud refused the sign-in")
                if let me { Plans.shared.set("sc", me.str("name"), me.str("plan")) }
            }
        }
        // Apple Music and Anghami: asked in this phone's own signed-in web player.
        for svc in WebSvc.all where signed[svc.key] == true {
            Task {
                do {
                    if try await svc.check() {
                        state.health[svc.key] = HealthState(state: "yes", why: "Signed in on this phone")
                    } else {
                        svc.markLost()
                        webServicesChanged()
                        state.health[svc.key] = HealthState(state: "no", why: "\(svc.name) signed this phone out - Sign in again")
                    }
                } catch {
                    state.health[svc.key] = HealthState(state: "no", why: "\(svc.name)'s web player didn't answer")
                }
            }
        }
    }

    /**
     * YouTube Music's health is this phone's own session (round 2 H), asked
     * of YouTube Music itself: "Signed in on this device as <account>", or
     * "Google signed this device out" with a one-tap sign-in (the web view
     * remembers the account, so usually no password).
     */
    private func ytmHealth() async -> HealthState {
        let name = await YouTubeMusic.shared.accountName()
        YtmDevice.shared.setAccount(name)
        // Its plan, from the Paid memberships page: at most every 6 hours, or
        // now when none is kept for this account.
        if !name.isEmpty && (Plans.shared.ytmDue || Plans.shared.of("ytm", name).isEmpty) {
            let page = try? await YouTubeMusic.shared.call("browse", ["browseId": "FEmemberships_and_purchases"], signed: true)
            let plan = page.flatMap { Plans.youtube($0) }
            Plans.shared.ytmAsked(answered: plan != nil)
            if let plan { Plans.shared.set("ytm", name, plan) }
        }
        return !name.isEmpty
            ? HealthState(state: "yes", why: "Signed in on this device as \(name)")
            : HealthState(state: "no", why: "Google signed this device out - Sign in")
    }

    /** "Purge and sign in": a new sign-in, whose session replaces the one that stopped working. */
    func purgeAndSignIn(_ key: String) {
        // Jukebox: its password, in its own card; nothing else opens.
        if key == "maro" { return setFlow("maro", SignInFlow(step: .password, detail: "Enter your Jukebox password")) }
        if let svc = WebSvc.get(key) {
            // A sign-in the service stopped accepting: cleared here, then its page again.
            Task {
                await svc.signOut()
                webServicesChanged()
                startSignIn(key)
            }
            return
        }
        startSignIn(key)
    }

    /**
     * The Jukebox account signed in again from its card: the same account,
     * its password checked by the server, and the key that opens the
     * account's music services taken from it.
     */
    func jukeboxSignIn(_ password: String) {
        let email = state.email.isEmpty ? (client.email ?? "") : state.email
        guard !password.isEmpty, !email.isEmpty else { return }
        setFlow("maro", SignInFlow(step: .connecting, detail: "Signing in"))
        Task {
            guard await client.login(email, password) else {
                setFlow("maro", SignInFlow(step: .failed, detail: "Sign in failed. Check the password."))
                return
            }
            _ = await ServiceSessions.shared.unlock(password: password, email: email)
            state.signedIn = true
            state.email = client.email ?? email
            setFlow("maro", SignInFlow(step: .done, detail: "Connected"))
            await refreshServices()
            checkHealth(force: true, only: "maro")
        }
    }

    func purge(_ scope: String) {
        // Songs on disk are this phone's own; the rest is cleared on the desktop too.
        if scope != "songs" { send("purge", ["scope": scope]) }
        // The phone's own copies of the same things.
        if scope == "artwork" || scope == "all" { ArtLoader.shared.clear() }
        if scope == "playlists" || scope == "all" { deviceCache.clearPlaylists() }
        if scope == "all" || scope == "songs" {
            AudioCache.clear()
            try? FileManager.default.removeItem(at: keptDirectory())
            keptFiles = [:]
        }
        refreshPhoneStorage()
    }

    func setQuality(_ kind: String, _ tier: String) {
        pInfo("Quality setting: \(kind == "stream" ? "streaming" : "downloads") \u{2192} \(tier)", nil, "jukebox")
        if kind == "stream" { state.quality = tier }
        if kind == "download" { state.downloadQuality = tier }
        send("quality.set", ["kind": kind, "tier": tier])
    }

    func setSavingOffline(_ enabled: Bool) {
        state.savingOffline = enabled
        prefs.set(enabled, forKey: "savingOffline")
    }

    // -- account preferences (round 2 D.3) ---------------------------------
    //
    // The preferred source is the account's, the same on every device
    // (GET/PUT /cache/prefs). It is written only when the user picks one and
    // never changed on its own: a phone that can't follow it (Spotify not
    // signed in here) plays what it can and says so, leaving the choice.

    private var prefsRev = -1
    private var prefsAt: Double = -.infinity
    private var preferNoteShown = false

    /** The account's preferences, at start and every few minutes (the relay tells of changes at once). */
    private func pullPrefs(force: Bool = false) async {
        if !force && uptime() - prefsAt < 240 { return }
        prefsAt = uptime()
        guard let doc = await client.prefs() else { return }
        applyPrefs(doc)
    }

    private func applyPrefs(_ doc: JSON) {
        guard let p = doc.obj("prefs") else { return }
        let rev = doc.int("rev", -1)
        if rev >= 0 && rev < prefsRev { return }
        prefsRev = max(prefsRev, rev)
        let source = p.str("preferredSource")
        guard Omp.sourceOptions.contains(where: { $0.0 == source }) else { return }
        prefs.set(source, forKey: "preferredSource")
        if source != state.playbackSource { state.playbackSource = source }
    }

    /** The user picked a preferred source: onto the account, for every device. */
    func setPlaybackSource(_ value: String) {
        state.playbackSource = value
        prefs.set(value, forKey: "preferredSource")
        preferNoteShown = false
        // Older desktops still listen for this.
        send("playback.source", ["value": value])
        let device = deviceId(), label = Omp.sourceOptions.first { $0.0 == value }?.1 ?? value
        Task {
            if let doc = await client.putPrefs(["preferredSource": value], device: device) {
                applyPrefs(doc)
                showStatus("Preferred source: \(label), on every device", "ok")
            } else {
                showStatus("Couldn't save the preferred source to your account - try again", "error")
            }
        }
    }

    /** Rename this phone everywhere: the picker here, the account, the desktop panel. */
    func setDeviceName(_ name: String) {
        let clean = String(name.trimmingCharacters(in: .whitespaces).prefix(80))
        let custom = clean == Omp.defaultPhoneName ? "" : clean
        Omp.customPhoneName = custom
        prefs.set(custom, forKey: "deviceName")
        state.deviceName = Omp.phoneName
        let body: JSON = ["device": deviceId(), "name": Omp.phoneName]
        Task { _ = await client.postAction("phone.state", body) }
        showStatus("This phone is now called \(Omp.phoneName)", "ok")
    }

    func selectAccount(_ account: String) {
        state.selectedAccount = account
        prefs.set(account, forKey: "selectedAccount")
    }

    /**
     * Make `device` the one that plays. Like Spotify Connect, only the sound
     * moves: the same queue and song carry on there from the same second.
     */
    func selectDevice(_ device: Device) {
        if !device.connected && !device.id.isEmpty { return }
        if solo { return showStatus("This phone plays on its own. Turn off \u{201C}Play music on this device only\u{201D} first.", "error") }
        if jamFollow { return showStatus("In a jam this phone plays the host's music. Leave the jam to play on another device.", "info") }
        let target = device.id.ifEmpty(deviceId())
        Task {
            // The latest word from this phone before the sound leaves it.
            if isPhone { await publishPlayer(force: true) }
            guard let doc = await client.playerDevice(target) else {
                showStatus("Could not switch devices", "error")
                return
            }
            await applyPlayer(doc)
        }
    }

    /** What the desktop needs to go on from here, or nil when nothing plays. */
    private func transferOut() -> JSON? {
        let s = state
        guard isPhone, s.localPlaying, !s.localQueue.isEmpty, s.localQueueIndex >= 0 else { return nil }
        let start = max(s.localQueueIndex - 50, 0)
        let window = s.localQueue[start..<min(start + 300, s.localQueue.count)]
        return [
            "tracks": window.map { $0.toJSON() },
            "index": s.localQueueIndex - start,
            "name": s.localQueueName,
            "position": phone.currentPosition,
            "playing": true,
        ]
    }

    // -- lyrics ---------------------------------------------------------------

    private func remember(_ found: SongLyrics, _ key: String) {
        if lyricsMem.updateValue(found, forKey: key) == nil { lyricsOrder.append(key) }
        if lyricsOrder.count > 200 { lyricsMem.removeValue(forKey: lyricsOrder.removeFirst()) }
    }

    /**
     * Find the song's lyrics: memory, then the droplet (the desktop looks up
     * everything it plays, and the next song too), then the desktop engine
     * with all its sources, then LRCLib directly if the desktop is away. A
     * droplet copy that may be another version's is looked up again here.
     */
    private func loadLyrics(_ track: Track?) {
        lyricsTask?.cancel()
        guard let track, !track.title.isEmpty else {
            lyrics = SongLyrics()
            return
        }
        let id = track.id
        let key = track.lyricsKey
        if var hit = lyricsMem[key] {
            hit.trackId = id
            lyrics = hit
            return
        }
        lyrics = SongLyrics(trackId: id, loading: true)
        let song = track.lyricSong
        lyricsTask = Task {
            var stored: SongLyrics?
            if LyricsLogic.validKey(key) {
                stored = SongLyrics.from(id, await client.lyrics(key))
            }
            if Task.isCancelled { return }
            if let stored, !LyricsLogic.doubtful(stored, song) {
                return lyricsFound(stored, id, key)
            }
            if stored == nil && state.signedIn {
                send("lyrics.get", ["track": track.toJSON()])
                await sleep(seconds: 6)
                if Task.isCancelled || lyrics.trackId != id || !lyrics.loading { return }
            }
            let found = await client.lrclib(track)
            if Task.isCancelled { return }
            if var found {
                found.trackId = id
                return lyricsFound(found, id, key)
            }
            // Nothing found: the doubted copy stays unless it runs past the end.
            // It is not remembered, so the next play looks again.
            if let stored, !LyricsLogic.runsPast(stored, song) {
                lyrics = stored
                return
            }
            lyricsFound(SongLyrics(trackId: id), id, key)
        }
    }

    private func lyricsFound(_ found: SongLyrics, _ id: String, _ key: String) {
        // A lookup that ends after the user chose their own never replaces it.
        if !found.own && lyricsMem[key]?.own == true { return }
        remember(found, key)
        if lyrics.trackId == id { lyrics = found }
    }

    // -- changing a song's lyrics ---------------------------------------------

    func openLyricsPage(_ track: Track) {
        lyricsPage = track
    }

    /** What is shown or remembered for `track`; empty when nothing is. */
    func lyricsInUse(_ track: Track) -> SongLyrics {
        if lyrics.trackId == track.id { return lyrics }
        return lyricsMem[track.lyricsKey] ?? SongLyrics()
    }

    /**
     * Keep the lyrics the user chose or wrote: on their account, then on
     * screen. False when the server could not be reached: nothing changes.
     */
    func useLyrics(_ got: SongLyrics, for track: Track) async -> Bool {
        let key = track.lyricsKey
        var mine = got
        mine.own = true
        mine.loading = false
        dropShift(key)
        if LyricsLogic.validKey(key) {
            guard await client.putOwnLyrics(key, mine) else { return false }
        }
        showOwn(mine, for: track)
        return true
    }

    /** Back to automatic: the user's own are dropped and the song looked up again. */
    func useAutomaticLyrics(for track: Track) async -> Bool {
        let key = track.lyricsKey
        dropShift(key)
        if LyricsLogic.validKey(key) {
            guard await client.deleteOwnLyrics(key) else { return false }
        }
        lyricsMem[key] = nil
        lyricsOrder.removeAll { $0 == key }
        if let shown = state.displayState().track, shown.lyricsKey == key { loadLyrics(shown) }
        return true
    }

    private func showOwn(_ mine: SongLyrics, for track: Track) {
        let key = track.lyricsKey
        var kept = mine
        kept.trackId = track.id
        remember(kept, key)
        if let shown = state.displayState().track, shown.lyricsKey == key {
            lyricsTask?.cancel()
            kept.trackId = shown.id
            lyrics = kept
        }
    }

    /** Earlier (negative) or Later: presses within 400 ms are one save. */
    func shiftLyrics(_ by: Double) {
        guard let track = state.displayState().track else { return }
        if let held = shiftTrack, held.lyricsKey != track.lyricsKey { saveShift() }
        shiftTrack = track
        pendingShift += by
        shiftTask?.cancel()
        shiftTask = Task {
            await sleep(seconds: 0.4)
            if !Task.isCancelled { saveShift() }
        }
    }

    /** The move shows at once; saving it to the account follows. */
    private func saveShift() {
        let by = pendingShift, held = shiftTrack
        shiftTask?.cancel()
        shiftTrack = nil
        pendingShift = 0
        guard by != 0, let track = held else { return }
        let now = lyricsInUse(track)
        guard now.synced else { return }
        var shifted = LyricsLogic.shifted(now, by: by)
        shifted.own = true
        let moved = shifted
        showOwn(moved, for: track)
        let key = track.lyricsKey
        guard LyricsLogic.validKey(key) else { return }
        Task {
            if !(await client.putOwnLyrics(key, moved)) {
                showStatus("Your account could not be reached. The lyrics timing is kept only until Jukebox closes.", "error")
            }
        }
    }

    /** Presses not saved yet do not move lyrics chosen after them. */
    private func dropShift(_ key: String) {
        guard shiftTrack?.lyricsKey == key else { return }
        shiftTask?.cancel()
        shiftTrack = nil
        pendingShift = 0
    }

    // -- remote control from the desktop -----------------------------------

    /** A command from the desktop panel, for this phone. */
    private func onControl(_ p: JSON) {
        let command = p.str("command")
        log.info("control '\(command, privacy: .public)' for \(p.str("device"), privacy: .public)")
        if p.str("device") != deviceId() { return }
        // Following a jam, the sound stays here with the host's music.
        if jamFollow && ["handoff", "transfer", "playtracks"].contains(command) { return }
        if command == "handoff" {
            let transfer = transferOut()
            phonePlayer?.pause()
            setPlaybackMode(.remoteDesktop)
            var body: JSON = ["device": p.str("to")]
            if let transfer { body["transfer"] = transfer }
            send("device.select", body)
            return
        }
        // Anything else means this phone is the one playing now.
        if !isPhone { setPlaybackMode(.standalonePhone) }
        let offset = reportedOffset
        switch command {
        case "transfer", "playtracks":
            let tracks = Sync.tracks(p.arr("tracks"))
            if tracks.isEmpty { return }
            if command == "transfer" && !p.bool("playing", true) { return }
            pendingSeek = p.double("position")
            playLocalQueue(tracks, min(max(p.int("index"), 0), tracks.count - 1), name: p.str("name").isEmpty ? nil : p.str("name"))
        case "toggle": playPause()
        case "next": next()
        case "previous": previous()
        case "restart": restart()
        case "seek": seek(p.double("position"))
        case "volume": setVolume(p.int("value", state.volume))
        case "play.queue": playQueueIndex(p.int("index") + offset)
        case "queue.add": addToQueue(Track.from(p.obj("track")))
        case "queue.addNext": queueNext(Track.from(p.obj("track")))
        case "playtrack": playSingle(Track.from(p.obj("track")))
        case "queue.remove": removeQueueIndex(p.int("index") + offset)
        case "queue.move": moveQueue(p.int("from") + offset, p.int("to") + offset)
        case "queue.clear": clearQueue()
        case "repeat": setRepeat(p.str("mode", "off"))
        case "queue.shuffle": state.localShuffle = p.bool("enabled")
        default: break
        }
    }

    /**
     * Tell the desktop what this phone is playing, so its panel can show it
     * and drive it. Sent when something changes (checked four times a second,
     * which costs nothing when nothing did) and every 15 s while playing. The
     * queue goes along only when it changed, as a window of 300 around the song.
     */
    private func startStateReports() {
        Task { [weak self] in
            var lastKey: [AnyHashable] = []
            var lastQueue: [Track]?
            var lastOffset = -1
            var lastSaved: Set<String>?
            var sentAt: Double = 0
            var sentPos: Double = 0
            while true {
                await sleep(seconds: 0.25)
                guard let self else { return }
                if self.pump == nil { return }
                let s = self.state
                // Following a jam: the host's music is not this account's to report.
                guard s.signedIn, self.isPhone, !self.jamFollow else {
                    lastKey = []
                    continue
                }
                // The shared player first: it decides what every device shows.
                await self.publishPlayer()
                let key: [AnyHashable] = [s.localTrack?.id, s.localPlaying, s.localQueueIndex, s.volume, s.localRepeat,
                                          s.localShuffle, s.localPreparing, s.localQueueName, s.localQueue.count, s.localAvailable]
                let now = uptime()
                let pos = self.progress.at(now)
                let expected = sentPos + (s.localPlaying ? now - sentAt : 0)
                // The whole queue goes to the shared player now; the desktop's
                // indices are the same as this phone's.
                let offset = 0
                let queueChanged = s.localQueue != lastQueue || offset != lastOffset
                let jumped = abs(pos - expected) > 2
                let due = s.localPlaying && now - sentAt > 15
                if key == lastKey && !queueChanged && !jumped && !due { continue }
                lastKey = key
                sentAt = now
                sentPos = pos
                var body: JSON = [
                    "device": self.deviceId(),
                    "name": Omp.phoneName,
                    "track": s.localTrack.map { $0.toJSON() as Any } ?? NSNull(),
                    "playing": s.localPlaying,
                    "position": pos,
                    "duration": self.progress.duration,
                    "queueName": s.localQueueName,
                    "queueIndex": s.localQueueIndex - offset,
                    "volume": s.volume,
                    "repeat": s.localRepeat,
                    "shuffle": s.localShuffle,
                    "preparing": s.localPreparing,
                ]
                if queueChanged {
                    lastQueue = s.localQueue
                    lastOffset = offset
                    self.reportedOffset = offset
                }
                // The whole offline set, but only when it moves.
                if s.localAvailable != lastSaved {
                    lastSaved = s.localAvailable
                    body["saved"] = s.localAvailable.sorted()
                }
                let client = self.client, payload = body
                Task { _ = await client.postAction("phone.state", payload) }
            }
        }
    }

    // -- search -------------------------------------------------------------

    private var searchDebounce: Task<Void, Never>?

    /**
     * Search as you type: 200 ms after the last keystroke, from two
     * characters. A query kept in the search cache draws at once; a longer
     * one whose start is kept shows that start's songs, narrowed to the
     * typed words, until its own answer lands.
     */
    func setSearchText(_ text: String) {
        state.searchText = text
        searchDebounce?.cancel()
        let q = text.trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            searchToken += 1
            state.searching = false
            state.searchResults = []
            state.searchLink = ""
            return
        }
        if q.count < 2 { return }
        if !Self.isLink(q) { showKept(q) }
        searchDebounce = Task { [weak self] in
            await sleep(seconds: 0.2)
            guard let self, !Task.isCancelled else { return }
            self.runSearch(announce: false)
        }
    }

    func pickSearchSource(_ key: String) {
        state.searchSource = key
        doSearch()
    }

    private static func isLink(_ q: String) -> Bool {
        q.hasPrefix("http") || q.contains("spotify.com/") || q.contains("soundcloud.com/") || q.contains("snd.sc/") || q.contains("youtu")
    }

    /** What the cache already knows for this query: its own answer, or a kept start of it narrowed down. */
    private func showKept(_ q: String) {
        let cache = SearchCache.shared, source = state.searchSource
        if let hit = cache.get(SearchCache.key(q, source: source)) {
            state.searchResults = hit.tracks
            state.searchLink = ""
            state.searching = false
            return
        }
        let lower = q.lowercased()
        let words = lower.split(separator: " ").map(String.init)
        var n = lower.count - 1
        while n >= 2 {
            let prefix = String(lower.prefix(n)).trimmingCharacters(in: .whitespaces)
            let key = SearchCache.key(prefix, source: source)
            if prefix.count >= 2, cache.has(key), let hit = cache.get(key) {
                state.searchResults = hit.tracks.filter { t in
                    let hay = (t.title + " " + t.artist).lowercased()
                    return words.allSatisfy { hay.contains($0) }
                }
                state.searchLink = ""
                state.searching = true
                return
            }
            n -= 1
        }
        state.searching = true
    }

    /**
     * Search every service from this phone itself - Spotify through its own
     * player, YouTube Music and SoundCloud through their sites - and merge
     * them into one row per song. Nothing goes through another device.
     */
    private var searchToken = 0

    /** Enter, the Search button or a source: at once, saying so when nothing is found. */
    func doSearch() {
        searchDebounce?.cancel()
        runSearch(announce: true)
    }

    private func runSearch(announce: Bool) {
        let q = state.searchText.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return }
        searchToken += 1
        let token = searchToken
        state.searchLink = ""
        let link = Self.isLink(q)
        let cacheKey = SearchCache.key(q, source: state.searchSource)
        if !link, let hit = SearchCache.shared.get(cacheKey) {
            // Kept: drawn now, with no spinner; asked again quietly when older than ten minutes.
            state.searchResults = hit.tracks
            state.searching = false
            if Date().timeIntervalSince1970 - hit.at < 600 { return }
        } else {
            // A narrowed kept start stays on screen until the answer lands.
            if link { state.searchResults = [] }
            state.searching = true
        }
        // `list`: a pasted playlist, album or Mix - its songs play as one list, under this name.
        func done(_ found: [Track], _ empty: String, list: String = "") {
            guard token == searchToken else { return }
            state.searching = false
            state.searchResults = found
            state.searchLink = found.count > 1 ? list : ""
            if found.isEmpty && announce { showStatus(empty, "error") }
        }
        func first(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: q, range: NSRange(q.startIndex..., in: q)), m.numberOfRanges > 1,
                  let r = Range(m.range(at: 1), in: q) else { return nil }
            return String(q[r])
        }
        // A pasted link opens the song (or set, playlist, album, Mix, profile) itself.
        if q.contains("soundcloud.com/") || q.contains("snd.sc/") {
            Task { @MainActor in
                let found = (try? await SoundCloud.shared.open(link: q)) ?? []
                done(found, "SoundCloud didn't recognise that link", list: q.contains("/sets/") ? "SoundCloud playlist" : "SoundCloud")
            }
            return
        }
        if q.contains("spotify.com/"), let kind = first(#"open\.spotify\.com/(?:intl-[a-z]+/)?(track|playlist|album)/"#),
           let id = first(#"open\.spotify\.com/(?:intl-[a-z]+/)?(?:track|playlist|album)/([A-Za-z0-9]+)"#) {
            Spotify.shared.start()
            let empty = Spotify.shared.hasLogin ? "Spotify didn't open that link" : "Sign in to Spotify in Settings to open Spotify links"
            Task { @MainActor in
                if kind == "track" {
                    let found = ((await Spotify.shared.ask("tracks", ["uris": ["spotify:track:" + id]])) as? [JSON] ?? []).map(Spotify.track)
                    return done(found, empty)
                }
                var got = await SpotifyLinks.open(kind: kind, id: id, share: first(#"[?&]pt=([A-Za-z0-9]+)"#) ?? "")
                if got == nil, kind == "playlist", let own = await Spotify.shared.playlist(id) { got = ("", own) }
                let name = (got?.name ?? "").ifEmpty(kind == "album" ? "Spotify album" : "Spotify playlist")
                done(got?.tracks ?? [], empty, list: name)
            }
            return
        }
        if q.contains("youtu"), let list = first(#"[?&]list=([A-Za-z0-9_-]{10,})"#) {
            Task { @MainActor in
                if list.hasPrefix("RD") {
                    let got = try? await YouTubeMusic.shared.mix(list, videoId: first(#"[?&]v=([A-Za-z0-9_-]{11})"#) ?? "")
                    return done(got?.tracks ?? [], "YouTube didn't open that Mix", list: (got?.title ?? "").ifEmpty("YouTube Mix"))
                }
                let found = (try? await YouTubeMusic.shared.playlist(list)) ?? []
                done(found, "YouTube didn't open that playlist", list: "YouTube Music playlist")
            }
            return
        }
        if q.contains("youtu"), let video = first(#"(?:youtu\.be/|[?&]v=|/shorts/)([A-Za-z0-9_-]{11})"#) {
            Task { @MainActor in
                // The song itself is the first of its radio, with its title and artist.
                let found = ((try? await YouTubeMusic.shared.radio(video)) ?? []).prefix(1)
                done(Array(found), "YouTube didn't open that link")
            }
            return
        }
        // A pasted Apple Music or Anghami link goes whole to its reader, which says what it is.
        if let svc = WebSvc.get(WebSvcIds.linkService(q)) {
            Task { @MainActor in
                guard svc.signedIn else { return done([], "Sign in to \(svc.name) in Settings > Accounts to open its links") }
                do {
                    let got = try await svc.resolve(q)
                    let name = got.name.ifEmpty(got.kind == "album" ? "\(svc.name) album" : "\(svc.name) playlist")
                    done(got.tracks.map { self.giveVideoId($0) }, "Couldn't open that link.", list: name)
                } catch {
                    let why = (error as? WebSvc.Failure)?.why ?? error.localizedDescription
                    ConsoleLog.shared.log(svc.name, "could not open a pasted link: \(why)")
                    done([], "Couldn't open that link.")
                }
            }
            return
        }
        let source = state.searchSource
        if let svc = WebSvc.get(source), !svc.signedIn {
            return done([], "Sign in to \(svc.name) in Settings to search it")
        }
        let wantSpotify = (source.isEmpty || source == "spotify") && Spotify.shared.hasLogin
        let wantYouTube = source.isEmpty || source == "ytm"
        let wantSoundCloud = source.isEmpty || source == "sc"
        // Apple Music and Anghami: searched in their signed-in page, when signed in here.
        let wantWeb = WebSvc.all.filter { $0.signedIn && (source.isEmpty || source == $0.key) }
        if wantSpotify { Spotify.shared.start() }
        Task { @MainActor in
            let webAsks: [(key: String, ask: Task<[Track], Never>)] = wantWeb.map { svc in
                (key: svc.key, ask: Task { @MainActor () -> [Track] in
                    do {
                        return try await svc.search(q)
                    } catch {
                        let why = (error as? WebSvc.Failure)?.why ?? error.localizedDescription
                        ConsoleLog.shared.log(svc.name, "search failed: \(why)")
                        return []
                    }
                })
            }
            async let sp: [Track] = wantSpotify ? Spotify.shared.search(q) : []
            async let yt: [Track] = wantYouTube ? YouTubeDirect.shared.search(q) : []
            async let sc: [Track] = wantSoundCloud ? ((try? await SoundCloud.shared.search(q)) ?? []) : []
            let (a, b, c) = await (sp, yt, sc)
            // The preferred service's copy first, then Spotify, YouTube, SoundCloud, Apple Music, Anghami.
            var lists = ["spotify": a, "ytm": b, "sc": c]
            for web in webAsks { lists[web.key] = await web.ask.value.map { self.giveVideoId($0) } }
            let order = [state.playbackSource] + ["spotify", "ytm", "sc", "am", "ang"]
            var merged: [Track] = []
            for key in order where lists[key] != nil {
                merged = Self.merge(merged, lists[key] ?? [])
                lists[key] = nil
            }
            if !merged.isEmpty { SearchCache.shared.put(cacheKey, merged) }
            // Only the newest query's answer draws; a late one is dropped.
            guard token == searchToken else { return }
            state.searching = false
            state.searchResults = merged
            if merged.isEmpty && announce { showStatus("Nothing found for \(q)", "info") }
        }
    }

    /**
     * One row per song: a SoundCloud result the list already has from another
     * service is left out, as the desktop's own merge does.
     */
    static func merge(_ rows: [Track], _ extra: [Track]) -> [Track] {
        var out = rows
        for t in extra where !out.contains(where: { $0.id == t.id || Match.sameSong($0, t) }) {
            out.append(t)
        }
        return out
    }

    // -- view ---------------------------------------------------------------

    func selectTab(_ key: String) {
        var s = state
        s.view = key
        s.pages = []
        state = s
        if key == Sync.viewDiscover { loadDiscover() }
    }

    // -- artist and album pages ---------------------------------------------

    func openArtist(_ name: String, id: String = "", art: String = "") {
        let name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty && id.isEmpty { return }
        // Already on it (a song on this artist's own page).
        if case .artist(let n, let i, _)? = state.pages.last,
           (!id.isEmpty && i == id) || (!name.isEmpty && YTMParse.fold(n) == YTMParse.fold(name)) { return }
        push(.artist(name: name, id: id, art: art))
    }

    func openAlbum(_ name: String, id: String = "", art: String = "", artist: String = "") {
        let name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty && id.isEmpty { return }
        if case .album(let n, let i, _, _)? = state.pages.last, (!id.isEmpty && i == id) || (id.isEmpty && n == name) { return }
        push(.album(name: name, id: id, art: art, artist: artist))
    }

    func openAlbum(of t: Track) {
        openAlbum(t.album, id: t.albumId, art: t.artUrl, artist: t.artistNames.first ?? "")
    }

    func openReleases(_ title: String, artist: String, ref: BrowseRef) {
        push(.releases(title: title, artist: artist, ref: ref))
    }

    func pageBack() {
        if !state.pages.isEmpty { state.pages.removeLast() }
    }

    private func push(_ page: DetailPage) {
        if state.pages.last == page { return }
        PageStore.shared.load(page)
        var s = state
        s.pages.append(page)
        if s.pages.count > 40 { s.pages.removeFirst() }
        s.settingsOpen = false
        state = s
    }

    /** What this phone already holds of an artist or an album: the page when YouTube Music cannot be reached. */
    func knownTracks(artist: String = "", album: String = "") -> [Track] {
        let s = state
        let pool = likedTracks + s.recent + s.songs + s.localQueue + s.queue + s.playlistTracks + s.searchResults + s.discoverTracks
        let a = YTMParse.fold(artist), b = YTMParse.fold(album)
        var seen = Set<String>(), out: [Track] = []
        for t in pool where !t.id.isEmpty && !seen.contains(t.id) {
            let match = !a.isEmpty ? t.artistNames.contains { YTMParse.fold($0) == a } : (!b.isEmpty && YTMParse.fold(t.album) == b)
            if match {
                seen.insert(t.id)
                out.append(t)
            }
        }
        return out
    }

    // -- launch route (testing) ---------------------------------------------

    /**
     * `-jbRoute <route>` at launch opens a screen: artist:<name>,
     * album:<name>[|<artist>], search:<query>, settings, library,
     * playlist:liked, tab:<key>, jam (full screen). Only for looking at screens on a device.
     */
    private func applyLaunchRoute() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-jbRoute"), i + 1 < args.count else { return }
        let parts = args[i + 1].split(separator: ":", maxSplits: 1).map(String.init)
        let kind = parts.first ?? "", value = parts.count > 1 ? parts[1] : ""
        Task {
            await sleep(seconds: 2)
            switch kind {
            case "artist": openArtist(value)
            case "album":
                let bits = value.components(separatedBy: "|")
                openAlbum(bits[0], artist: bits.count > 1 ? bits[1] : "")
            case "search":
                selectTab(Sync.viewSearch)
                setSearchText(value)
            case "settings":
                if !value.isEmpty { SettingsPage.scrollTo = value }
                if !state.settingsOpen { toggleSettings() }
            case "library": selectTab(Sync.viewPlaylists)
            case "jam": jamRequest += 1
            case "tab": selectTab(value)
            case "playlist":
                selectTab(Sync.viewPlaylists)
                for _ in 0..<30 {
                    if let row = state.library.first(where: { !$0.isHeader && ($0.source == value || $0.name == value) }) {
                        openPlaylist(row)
                        break
                    }
                    await sleep(seconds: 0.5)
                }
            default: break
            }
        }
    }

    func toggleStats() {
        state.statsOpen.toggle()
    }

    func toggleSettings() {
        state.settingsOpen.toggle()
        if state.settingsOpen {
            refreshPhoneStorage()
            checkHealth()
        }
    }

    /** Open the Console on one entry (a failure toast's "Details"). */
    func openConsoleAt(_ entry: Int) {
        state.statusMsg = ""
        state.consoleFocus = entry
        if !state.settingsOpen { toggleSettings() }
    }

    func consoleFocusSeen() { state.consoleFocus = 0 }

    /** A change the user made, with Undo while its toast shows (the desktop's undoToast). */
    func showUndo(_ msg: String, commit: @escaping () -> Void = {}, undo: @escaping () -> Void) {
        showStatus(msg, "ok")               // settles the toast before it
        toastUndoId += 1
        toastUndo = ToastUndo(id: toastUndoId, commit: commit, undo: undo)
    }

    func pressUndo() {
        guard let u = toastUndo else { return }
        toastUndo = nil
        u.undo()
    }

    /** The toast has gone (or the app is leaving): the change stands. */
    private func settleUndo() {
        guard let u = toastUndo else { return }
        toastUndo = nil
        u.commit()
    }

    func showStatus(_ msg: String, _ kind: String, entry: Int = 0) {
        settleUndo()
        state.statusMsg = msg
        state.statusKind = kind
        state.statusEntry = entry
    }

    func clearStatus() {
        settleUndo()
        state.statusMsg = ""
    }

    func dismissLogin() { state.loginPrompt = nil }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

extension ISO8601DateFormatter {
    /** The droplet writes sentAt with milliseconds; tolerate either form. */
    static func flexible(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

// -- shared Spotify and SoundCloud sessions ----------------------------------

extension MaroViewModel: DeviceLinkHost {
    func linkChanged() {
        state.services = currentServices()
        if ServiceSessions.shared.session(ServiceSessions.librespot) != nil { Spotify.shared.start() }
        state.accountSources = accountSources()
        Task { await DeviceLink.shared.register() }
    }

    /**
     * Each service's source line, as onboarding ("Checking your accounts")
     * and Settings > Accounts show it.
     */
    func accountSources() -> [String: String] {
        let link = DeviceLink.shared
        link.updateSources()
        var out: [String: String] = [:]
        for service in ["spotify", "soundcloud"] {
            let s = link.sources[service] ?? ""
            if s == "here" {
                out[service] = "This device"
            } else if s.hasPrefix("peer:") {
                out[service] = "From " + String(s.dropFirst("peer:".count))
            } else if s == "account" {
                out[service] = "On your account"
            } else {
                out[service] = "Not connected"
            }
        }
        out["ytm"] = YtmDevice.shared.signedIn ? "Signed in on this iPhone" : "Sign in to YouTube Music on this iPhone"
        return out
    }

    /**
     * Who has which service, checked with the other devices: this device on
     * the account, the account's copies, a session from a device that holds
     * one. YouTube Music uses only this phone's session. Quiet on every start; behind
     * "Checking your accounts" on the first.
     */
    func checkAccounts() async {
        let link = DeviceLink.shared
        link.startLan()
        await link.register()
        await link.refreshPeers()
        await link.askForSessions()
        state.services = currentServices()
        state.accountSources = accountSources()
        // A service only an unreachable device has, with no copy on the account.
        var unreachable: [String] = []
        if ServiceSessions.shared.session(ServiceSessions.librespot) == nil, link.peers.contains(where: { $0.spotify && !$0.online }) { unreachable.append("spotify") }
        if ServiceSessions.shared.session(ServiceSessions.soundcloud) == nil, link.peers.contains(where: { $0.soundcloud && !$0.online }) { unreachable.append("sc") }
        state.unreachableServices = unreachable
    }

    /** The app came to the front or went away (scene phase). */
    func appActive(_ active: Bool) {
        let link = DeviceLink.shared
        link.active = active
        if active {
            if state.signedIn { link.startLan() }
            return
        }
        link.stopLan()
        // iOS may end the app from here: a change still waiting on its toast goes out now.
        settleUndo()
    }

}
