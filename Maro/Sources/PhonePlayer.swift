import AVFoundation
import Foundation
import MediaPlayer
import UIKit

/**
 * The droplet's audio as the phone sees it.
 *
 * A tap is only instant when the start of the song is already on the phone,
 * because the droplet is a 4G round trip away. Android keeps the first few
 * hundred KB in ExoPlayer's cache; here the songs a tap is likely to hit get
 * an AVURLAsset loaded ahead of time, which fetches the header and the first
 * seconds, and the player picks that asset up instead of starting cold.
 */
@MainActor
enum AudioCache {
    static var session: () -> String? = { nil }
    static var tier: () -> String = { "max" }
    static var client: MaroClient?

    /**
     * Which stored copy of a song the droplet plays at the chosen tier: the
     * best at or below it, else the original. The droplet keeps one copy per
     * bitrate; `name` is the file ("m4a" is the original, "max.m4a" an
     * upgrade) and `kbps` what it measures - the number the player shows.
     */
    struct Variant: Equatable, Sendable {
        let name: String
        let kbps: Int
        let inTier: Bool
        let tier: String
        var at: Double
    }

    private static var variants: [String: Variant] = [:]

    /** The tier as a rung the droplet stores: Spotify's 320 has no YouTube copy. */
    static func rung() -> String {
        let t = tier()
        return t.isEmpty || t == "spotify" ? "max" : t
    }

    /** The copy picked for one song in Song prep: it plays whatever the tier says. */
    static var picked: [String: Variant] = [:]

    static func variant(_ videoId: String) -> Variant? {
        if let p = picked[videoId] { return p }
        guard let v = variants[videoId], v.tier == rung() else { return nil }
        return v
    }

    /** Ask which copy each song plays as; songs asked recently are skipped. */
    static func lookup(_ ids: [String], maxAge: Double = 120) async {
        let now = Date().timeIntervalSince1970
        let want = Array(Set(ids.filter { id in
            !id.isEmpty && (variant(id).map { now - $0.at > maxAge } ?? true)
        }))
        guard !want.isEmpty, let client else { return }
        let rung = rung()
        if let found = await client.variants(want, tier: rung) {
            for (id, var v) in found {
                v.at = now
                variants[id] = v
            }
        }
    }

    /** Whether a copy measuring `kbps` is the tier chosen - the droplet's own windows. */
    static func inTier(_ kbps: Int) -> Bool {
        switch rung() {
        case "low": return kbps < 100
        case "normal", "high": return kbps >= 100 && kbps < 200
        default: return kbps >= 200
        }
    }

    /** Key of the asset for the copy that plays now: a new copy is a new key. */
    private static func key(_ videoId: String) -> String {
        guard let v = variant(videoId), v.name.contains(".") else { return videoId }
        return videoId + "/" + v.name
    }

    private static var warmed: [String: AVURLAsset] = [:]
    private static var warmOrder: [String] = []
    // A loading asset streams its song: on 4G, 16 of them at once starved the
    // song tapped for 9-30 s (seen in the phone's log). The next song only.
    private static let warmLimit = 2

    /** The droplet's address of the copy that plays now, and the session to ask with. */
    static func source(_ videoId: String) -> (URL, [String: String]) {
        var headers: [String: String] = [:]
        if let token = session(), !token.isEmpty { headers["Authorization"] = "Bearer \(token)" }
        if let v = variant(videoId), v.name.contains(".") {
            return (MaroClient.audioURL(videoId, copy: v.name), headers)
        }
        return (MaroClient.audioURL(videoId), headers)
    }

    static func asset(_ videoId: String) -> AVURLAsset {
        if let asset = warmed[key(videoId)] { return asset }
        let (url, headers) = source(videoId)
        return StreamLoader.shared.asset(url, headers: headers, exact: exactCopy(videoId))
    }

    /**
     * The address of exactly the copy the droplet answered with (it names it
     * in X-Audio-Variant): the rest of the song is asked there, so a better
     * copy stored while it plays is never joined to this one's start.
     */
    nonisolated static func exactCopy(_ videoId: String) -> StreamLoader.Exact {
        { http in
            guard let name = http.value(forHTTPHeaderField: "X-Audio-Variant"), !name.isEmpty else { return nil }
            return MaroClient.audioURL(videoId, copy: name)
        }
    }

    /** The start of these songs onto the phone (StreamLoader), so a tap plays at once. */
    static func prefetchHeads(_ videoIds: [String]) {
        for v in videoIds where !v.isEmpty {
            let (url, headers) = source(v)
            StreamLoader.shared.prefetch(url, headers: headers, exact: exactCopy(v))
        }
    }

    static func isWarm(_ videoId: String) -> Bool { warmed[key(videoId)] != nil }

    /** Load the start of a song in the background, once. */
    static func precache(_ videoId: String) {
        guard !videoId.isEmpty, warmed[key(videoId)] == nil else { return }
        let asset = asset(videoId)
        let videoId = key(videoId)
        warmed[videoId] = asset
        warmOrder.append(videoId)
        if warmOrder.count > warmLimit { warmed.removeValue(forKey: warmOrder.removeFirst()) }
        Task {
            // Not on the droplet yet, or offline: forget it so the tap takes the slow path.
            if (try? await asset.load(.isPlayable)) != true { forget(videoId) }
        }
    }

    /**
     * YouTube's own stream (YouTubeDirect) for a song the droplet has no copy
     * of, loaded ahead the same way: found, asked for and started before the
     * tap, so the tap plays at once (1.4-2.5 s before, measured on Android).
     */
    private static var youtube: [String: AVURLAsset] = [:]
    private static var youtubeOrder: [String] = []

    static func youtubeAsset(_ videoId: String, url: URL) -> AVURLAsset {
        if let asset = youtube[videoId] { return asset }
        return StreamLoader.shared.asset(url, headers: ["User-Agent": YouTubeDirect.ua])
    }

    /** SoundCloud's own stream, through StreamLoader like the others so its bitrate is measured. */
    static func soundCloudAsset(_ stream: SoundCloud.Stream) async -> AVURLAsset {
        let headers = ["User-Agent": SoundCloud.ua]
        return stream.hls ? await StreamLoader.shared.hlsAsset(stream.url, headers: headers)
            : StreamLoader.shared.asset(stream.url, headers: headers)
    }

    static func prefetchYouTubeHead(_ url: URL) {
        StreamLoader.shared.prefetch(url, headers: ["User-Agent": YouTubeDirect.ua])
    }

    static func precacheYouTube(_ videoId: String, url: URL) {
        if youtube[videoId]?.url == url { return }
        let asset = youtubeAsset(videoId, url: url)
        youtube[videoId] = asset
        youtubeOrder.removeAll { $0 == videoId }
        youtubeOrder.append(videoId)
        if youtubeOrder.count > warmLimit { youtube.removeValue(forKey: youtubeOrder.removeFirst()) }
        Task {
            if (try? await asset.load(.isPlayable)) != true {
                youtube.removeValue(forKey: videoId)
                youtubeOrder.removeAll { $0 == videoId }
            }
        }
    }

    static func forget(_ videoId: String) {
        for k in [videoId, key(videoId)] {
            warmed.removeValue(forKey: k)
            warmOrder.removeAll { $0 == k }
        }
    }

    /**
     * A tap: every song loading ahead except this one stops, so the one that
     * plays has the whole connection.
     */
    static func onlyFor(_ videoId: String) {
        StreamLoader.shared.dropWaiting()
        for (k, asset) in warmed where !k.hasPrefix(videoId) {
            asset.cancelLoading()
            warmed.removeValue(forKey: k)
            warmOrder.removeAll { $0 == k }
        }
        for (k, asset) in youtube where k != videoId {
            asset.cancelLoading()
            youtube.removeValue(forKey: k)
            youtubeOrder.removeAll { $0 == k }
        }
    }

    static func clear() {
        warmed.removeAll()
        warmOrder.removeAll()
        youtube.removeAll()
        youtubeOrder.removeAll()
    }

    /**
     * Cover for the lock screen. MPNowPlayingInfoCenter wants an image, so the
     * art is loaded the same way the rows load it.
     */
    static func artwork(_ track: Track) async -> UIImage? {
        await ArtLoader.shared.loadSong(track, px: 600)
    }
}

/** Write the whole song to [dir]. Runs off the main actor; `transfer` (a Transfers row) follows its bytes. */
enum AudioSaver {
    /**
     * A stream straight from a service's CDN (YouTube) as one file, in 1 MB
     * ranges: YouTube slows a single whole-file request to playing speed.
     */
    static func fetchRanged(_ url: URL, headers: [String: String], to target: URL) async throws {
        let chunk: Int64 = 1 << 20
        var out = Data()
        var total: Int64 = -1
        var from: Int64 = 0
        while total < 0 || from < total {
            try Task.checkCancellation()
            var req = URLRequest(url: url, timeoutInterval: 30)
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("bytes=\(from)-\(from + chunk - 1)", forHTTPHeaderField: "Range")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 206 || http.statusCode == 200, !data.isEmpty else {
                throw NSError(domain: "maro", code: (resp as? HTTPURLResponse)?.statusCode ?? 0,
                              userInfo: [NSLocalizedDescriptionKey: "the stream refused a range"])
            }
            out.append(data)
            if http.statusCode == 200 { break }
            if total < 0 {
                let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
                total = range.split(separator: "/").last.flatMap { Int64($0) } ?? Int64(data.count)
            }
            from += Int64(data.count)
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try out.write(to: target, options: .atomic)
    }

    static func saveTo(_ videoId: String, dir: URL, client: MaroClient, transfer: Int? = nil, copy: String = "") async throws -> URL {
        if let transfer { await Transfers.shared.begin(transfer) }
        do {
            let target = try await download(videoId, dir: dir, client: client, transfer: transfer, copy: copy)
            if let transfer {
                let size = ((try? FileManager.default.attributesOfItem(atPath: target.path))?[.size] as? NSNumber)?.int64Value ?? 0
                await Transfers.shared.progress(transfer, done: size, total: size)
                await Transfers.shared.finish(transfer)
            }
            return target
        } catch {
            if let transfer { await Transfers.shared.fail(transfer, error.localizedDescription) }
            throw error
        }
    }

    private static func download(_ videoId: String, dir: URL, client: MaroClient, transfer: Int?, copy: String) async throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A named copy ("max.m4a") is the one at the tier chosen; "" the original.
        let url = copy.contains(".") ? MaroClient.audioURL(videoId, copy: copy) : MaroClient.audioURL(videoId)
        let req = client.request(url.absoluteString, timeout: 60)
        // The bytes so far, four times a second, while the row is on the list.
        let watch = TransferWatch()
        let poll = transfer.map { id in
            Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    let (got, of) = watch.bytes
                    await Transfers.shared.progress(id, done: got, total: of)
                }
            }
        }
        defer { poll?.cancel() }
        let (temp, resp) = try await client.http.download(for: req, delegate: watch)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            try? FileManager.default.removeItem(at: temp)
            throw NSError(domain: "maro", code: code, userInfo: [NSLocalizedDescriptionKey: "Cloud audio is unavailable"])
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: temp.path)
        guard ((attrs?[.size] as? NSNumber)?.int64Value ?? 0) > 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw NSError(domain: "maro", code: 0, userInfo: [NSLocalizedDescriptionKey: "Cloud audio was empty"])
        }
        let target = dir.appendingPathComponent(videoId + extensionOf(temp))
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temp, to: target)
        return target
    }

    private static func extensionOf(_ file: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return ".m4a" }
        defer { try? handle.close() }
        let head = [UInt8](handle.readData(ofLength: 12))
        guard head.count >= 8 else { return ".m4a" }
        if String(decoding: head[4..<8], as: UTF8.self) == "ftyp" { return ".m4a" }
        if head[0] == 0x1A && head[1] == 0x45 { return ".webm" }
        if String(decoding: head[0..<4], as: UTF8.self) == "OggS" { return ".ogg" }
        if String(decoding: head[0..<3], as: UTF8.self) == "ID3" { return ".mp3" }
        return ".m4a"
    }
}

@MainActor
protocol PhonePlayerEvents: AnyObject {
    func onProgress(position: Double, duration: Double, playing: Bool)
    func onStarted(tag: Int)
    func onEnded()
    /**
     * The file ran out at `at` seconds, well short of the song's length
     * (CopyLength.endedEarly). True when the view model takes it as a wrong
     * copy and plays the song another way; false: the usual end.
     */
    func onEndedEarly(tag: Int, at: Double) -> Bool
    func onFailed(tag: Int, notOnServer: Bool, message: String, details: String)
    /**
     * A song that had started stopped making progress: stalled, or "playing"
     * with the position frozen, for `stuck` seconds (0: the player gave up
     * outright). The view model moves it to a fresh stream at the same second.
     */
    func onStalled(tag: Int, position: Double, stuck: Double, why: String)
    /**
     * What is wrong with the song right now, in plain words, for the player
     * bar ("" once audio flows again): a stall, the system holding the audio.
     */
    func onTrouble(tag: Int, _ text: String)
    /** Something the listener should hear about once (a toast). */
    func onNotice(_ text: String)
    /**
     * The song staged behind this one (stage(_:key:duration:)) is now playing:
     * AVQueuePlayer moved to it by itself, with no gap and no network. The view
     * model makes it the queue's song and answers its new tag (0: not the song
     * it expected - the player then ends the old one the usual way).
     */
    func onStagedStarted(key: String) -> Int
}

/**
 * AVPlayer for standalone phone playback. The queue lives in the view model;
 * this plays one song at a time, like the Android PhonePlayer.
 */
@MainActor
final class PhonePlayer {
    private weak var events: PhonePlayerEvents?
    /**
     * A queue player: the next song waits loaded behind the playing one and
     * starts the instant it ends, inside AVFoundation - no gap, no network
     * round trip, nothing for iOS to suspend the app in between.
     */
    private let player = AVQueuePlayer()
    /** The next song, staged behind the playing one. */
    private var staged: (item: AVPlayerItem, key: String, duration: Double)?
    private var currentObservation: NSKeyValueObservation?
    /** Held while a song is stalled: a suspended app could not recover it. */
    private var stallTask: UIBackgroundTaskIdentifier = .invalid
    private var tag = 0
    private var started = false
    private var statusObservation: NSKeyValueObservation?
    private var keepUpObservation: NSKeyValueObservation?
    /** Playing, as far as the listener is concerned (a stall is not a pause). */
    private var wantsToPlay = false
    private var controlObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var boundaryObserver: Any?
    /** The song's real length from its metadata, 0 when unknown. */
    private var expected: Double = 0
    /** The song playing, for the playback log. */
    var nowTrack: () -> Track? = { nil }
    /** Since when (uptime) a started song has been stalled, 0 when it is not. */
    private var bufferingSince: Double = 0
    /** The system holds the audio (a call, Siri): not a stall. */
    private var interrupted = false
    private var stallObserver: NSObjectProtocol?
    /** The song whose stream was refused already (reported once). */
    private var refusedTag = 0

    /** Buffering this long after the song started: the stream is gone, a fresh one is fetched. */
    private static let stallBuffering: Double = 12
    /** "Playing" with the position not moving this long: the decoder or audio output is stuck. */
    private static let stallFrozen: Double = 8

    private func secs(_ s: Double) -> String { String(format: "%.1f s", s) }

    /**
     * The loaded media's own length, 0 when unknown or on Spotify. AVPlayer
     * estimates a fragmented MP4's length (sometimes too long), so only a copy
     * that is clearly too short can be told apart by it.
     */
    var mediaDuration: Double {
        guard spotifyUri == nil, let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 else { return 0 }
        return d
    }

    init(events: PhonePlayerEvents) {
        self.events = events
        // Play from the first audio that arrives. Waiting "to minimise
        // stalling" held songs silent for 9-30 s on 4G while AVPlayer guessed
        // at the connection; a stall now resumes as soon as audio is back.
        player.automaticallyWaitsToMinimizeStalling = false
        let session = AVAudioSession.sharedInstance()
        // Category only: activating here would silence the listener's other audio
        // every time Jukebox opens. Each play path calls activate() instead.
        // (No .longFormAudio policy: it asks for activate(options:completionHandler:)
        // and a plain setActive can fail under it, which try? hid.)
        do { try session.setCategory(.playback, mode: .default) } catch { ConsoleLog.shared.log("Audio", "category failed: \(error.localizedDescription)") }
        controlObservation = player.observe(\.timeControlStatus) { [weak self] _, _ in
            Task { @MainActor in
                self?.report()
                self?.holdWhileStalled()
            }
        }
        currentObservation = player.observe(\.currentItem) { [weak self] _, _ in
            Task { @MainActor in self?.currentItemChanged() }
        }
        // A heartbeat so the playhead estimate never drifts far.
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.report() }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let ended = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.ended.rawValue
            MainActor.assumeIsolated {
                guard let self else { return }
                let resume = AVAudioSession.InterruptionOptions(rawValue: raw).contains(.shouldResume)
                self.interrupted = !ended
                if self.tag > 0 {
                    let src = self.spotifyUri != nil ? "spotify" : nil
                    if !ended {
                        ConsoleLog.shared.warn("Player", "Held: the audio was interrupted (a call, Siri, an alarm or another app)", self.nowTrack(), source: src)
                        self.events?.onTrouble(tag: self.tag, "Paused by iOS: a call, Siri, an alarm or another app took the sound")
                    } else {
                        ConsoleLog.shared.info("Player", resume ? "Interruption over; playing on" : "Interruption over; left paused (the system did not ask to resume)", self.nowTrack(), source: src)
                        self.events?.onTrouble(tag: self.tag, "")
                        if !resume && (self.wantsToPlay || self.spotifyPlaying) {
                            self.events?.onNotice("Paused: another app took the sound and iOS didn't give it back. Press play to carry on.")
                        }
                    }
                }
                if ended && resume { self.resumeAfterInterruption() }
                else if !ended { self.report() }
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            MainActor.assumeIsolated {
                guard let self, self.tag > 0, raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                ConsoleLog.shared.info("Player", "Paused: headphones unplugged", self.nowTrack(), source: self.spotifyUri != nil ? "spotify" : nil)
                self.pause()
            }
        }
        StreamLoader.shared.onRefused = { [weak self] url, status in self?.streamRefused(url, status) }
    }

    /**
     * The stream of the song playing answered an error page (YouTube hands
     * this phone the first seconds of a song, then 403 for the rest). Moved
     * on at once: before, the head played out, the song stalled at 0:12 and
     * a fresh YouTube address was tried, which was refused the same way.
     */
    private func streamRefused(_ url: URL, _ status: Int) {
        guard tag > 0, spotifyUri == nil, refusedTag != tag,
              let asset = player.currentItem?.asset as? AVURLAsset,
              StreamLoader.source(of: asset) == url.absoluteString else { return }
        refusedTag = tag
        let host = url.host ?? ""
        let who = host.contains("googlevideo") || host.contains("youtube") ? "YouTube" : host.ifEmpty("The stream")
        let why = "refused: \(who) answered HTTP \(status)"
        ConsoleLog.shared.warn("Player", "Stream refused at \(Omp.fmtTime(currentPosition)): \(who) answered HTTP \(status)", nowTrack(), details: host)
        if started {
            events?.onStalled(tag: tag, position: currentPosition, stuck: 0, why: why)
        } else {
            events?.onFailed(tag: tag, notOnServer: false, message: "HTTP \(status) from \(who)", details: host)
        }
    }

    /** Make Jukebox the app that owns audio, right before something plays. */
    static func activate() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            ConsoleLog.shared.log("Audio", "session activation failed: \(error.localizedDescription)")
        }
    }

    /** True once a real song is loaded. */
    var hasMedia: Bool { tag > 0 && (spotifyUri != nil || player.currentItem != nil) }

    var isPlaying: Bool { spotifyUri != nil ? spotifyPlaying : player.timeControlStatus != .paused }

    var currentPosition: Double {
        if spotifyUri != nil {
            let at = spotifyPlaying ? spotifyMs / 1000 + (uptime() - spotifyAt) : spotifyMs / 1000
            return max(0, at)
        }
        let t = player.currentTime().seconds
        return t.isFinite ? max(0, t) : 0
    }

    var volume: Float {
        get { player.volume }
        set {
            player.volume = newValue
            Spotify.shared.volume(Double(newValue))
        }
    }

    // -- Spotify: the same controls, the librespot player behind them ------

    /** The Spotify song this player is on, or nil when AVPlayer is. */
    private var spotifyUri: String?
    private var spotifyPlaying = false
    private(set) var spotifyLoaded = false
    private var spotifyMs: Double = 0
    private var spotifyAt: Double = 0
    private var spotifyTick: Task<Void, Never>?
    /** The rate Spotify names for the file it plays (a label; `measured` has the real one). */
    var onSpotifyNominal: ((Int) -> Void)?
    /** Spotify's per-second bitrate of the song playing, as its player counts it. */
    private var spotifyLine: [Int] = []

    /** The song loaded here, as the view model numbered it (0: none). */
    var songTag: Int { hasMedia ? tag : 0 }

    /** Where the real bitrate of what is loaded here comes from. */
    enum Measured {
        /** kbps of each second known so far. */
        case line([Int])
        /** A file on this phone, for RateMeter. */
        case file(URL)
        /** Nothing sees this one's bytes. */
        case none
    }

    var measured: Measured {
        if spotifyUri != nil { return .line(spotifyLine) }
        guard let asset = player.currentItem?.asset as? AVURLAsset else { return .none }
        if asset.url.isFileURL { return .file(asset.url) }
        return StreamLoader.shared.meter(of: asset).map { .line($0.line) } ?? .none
    }

    func playSpotify(_ uri: String, tag: Int, duration: Double, at ms: Int = 0, play: Bool = true) {
        watchdog?.cancel()
        player.pause()
        unstage()
        player.removeAllItems()
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        self.tag = tag
        started = false
        expected = duration
        spotifyUri = uri
        spotifyPlaying = false
        spotifyLoaded = false
        spotifyMs = Double(ms)
        spotifyAt = uptime()
        spotifyLine = []
        Self.activate()
        let sp = Spotify.shared
        sp.onEvent = { [weak self] ev in self?.spotifyEvent(ev, tag: tag) }
        sp.load(uri, play: play, ms: ms)
        // librespot reports a position only when it changes state: the lock
        // screen and the bar are kept moving from here.
        spotifyTick?.cancel()
        spotifyTick = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.tag == tag, self.spotifyUri != nil else { return }
                if self.spotifyPlaying { self.report() }
            }
        }
    }

    /**
     * The Spotify player has a new connection (the phone changed networks):
     * its players are new too, so the song is loaded again where it was, and
     * plays on if it was playing or had not started yet.
     */
    func reloadSpotify() {
        guard let uri = spotifyUri else { return }
        let ms = Int(currentPosition * 1000)
        Spotify.shared.load(uri, play: spotifyPlaying || !started, ms: ms)
    }

    /** The loaded Spotify song from its start again (repeat one). */
    func replaySpotify() {
        guard let uri = spotifyUri else { return }
        // librespot takes neither a seek nor a play once a song has ended:
        // it is loaded again, from what it already holds.
        spotifyMs = 0
        spotifyAt = uptime()
        Self.activate()
        Spotify.shared.load(uri, play: true, ms: 0)
    }

    /** Whether a Spotify song is loaded on this player. */
    var onSpotify: Bool { spotifyUri != nil }

    /** Queue the next Spotify song on a standby player: it starts at once. */
    func stageSpotify(_ uri: String) { Spotify.shared.stage(uri) }

    private func spotifyEvent(_ ev: Spotify.Event, tag: Int) {
        guard tag == self.tag, let mine = spotifyUri else { return }
        switch ev {
        case .playing(let uri, let ms) where uri == mine:
            spotifyLoaded = true
            spotifyPlaying = true
            spotifyMs = Double(ms)
            spotifyAt = uptime()
            if !started {
                started = true
                events?.onStarted(tag: tag)
            }
            report()
        case .paused(let uri, let ms) where uri == mine:
            spotifyLoaded = true
            spotifyPlaying = false
            spotifyMs = Double(ms)
            spotifyAt = uptime()
            report()
        case .ended(let uri) where uri == mine:
            spotifyPlaying = false
            events?.onEnded()
        case .unavailable(let uri) where uri == mine:
            events?.onFailed(tag: tag, notOnServer: true, message: "Spotify won't play this song here (unavailable)", details: "librespot: track unavailable \u{B7} \(mine)")
        case .bitrate(let uri, let ms, let kbps, let nominal) where uri == mine:
            let second = ms / 1000
            if second >= 0 && second < 7200 {
                if spotifyLine.count <= second { spotifyLine += Array(repeating: 0, count: second - spotifyLine.count + 1) }
                spotifyLine[second] = kbps
            }
            onSpotifyNominal?(nominal)
        case .signedOut(let message):
            if !started {
                events?.onFailed(tag: tag, notOnServer: true, message: "Spotify sign-in/player refused: \(message)", details: "librespot: signed out \u{B7} \(mine)")
            } else {
                ConsoleLog.shared.warn("Spotify", "Spotify signed out mid-song: \(message)", nowTrack(), source: "spotify")
                events?.onStalled(tag: tag, position: currentPosition, stuck: 0, why: "Spotify signed out: \(message)")
            }
        case .error(let message):
            if !started {
                events?.onFailed(tag: tag, notOnServer: true, message: "Spotify playback failed: \(message)", details: "librespot error \u{B7} \(mine)")
            } else {
                events?.onStalled(tag: tag, position: currentPosition, stuck: 0, why: "Spotify player error: \(message)")
            }
        default:
            break
        }
    }

    private func leaveSpotify() {
        guard spotifyUri != nil else { return }
        Spotify.shared.stop()
        spotifyUri = nil
        spotifyPlaying = false
        spotifyLoaded = false
        spotifyTick?.cancel()
        spotifyTick = nil
    }

    func playFile(_ file: URL, tag: Int, duration: Double, at: Double = 0) { start(AVURLAsset(url: file), tag: tag, duration: duration, at: at) }

    /** A stream straight from SoundCloud's own CDN (`AudioCache.soundCloudAsset`). */
    func playAsset(_ asset: AVURLAsset, tag: Int, duration: Double, at: Double = 0) { start(asset, tag: tag, duration: duration, at: at) }

    /** YouTube's own CDN wants the same browser the URL was asked for as. */
    func playYouTube(_ url: URL, videoId: String, tag: Int, duration: Double, at: Double = 0, play: Bool = true) {
        let asset = AudioCache.youtubeAsset(videoId, url: url)
        AudioCache.onlyFor(videoId)
        start(asset, tag: tag, duration: duration, at: at, play: play)
    }

    func playStream(_ videoId: String, tag: Int, duration: Double, at: Double = 0, play: Bool = true) {
        let asset = AudioCache.asset(videoId)
        AudioCache.onlyFor(videoId)
        AudioCache.forget(videoId)
        start(asset, tag: tag, duration: duration, at: at, play: play)
    }

    private func start(_ asset: AVURLAsset, tag: Int, duration: Double, at: Double = 0, play: Bool = true) {
        leaveSpotify()
        // Whatever was staged was for the song before: this one starts afresh.
        unstage()
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10
        // Play from the first audio that arrives (fast start); once started,
        // a stall waits with the rate kept (see itemStatusChanged).
        player.automaticallyWaitsToMinimizeStalling = false
        bind(item, tag: tag, duration: duration, play: play)
        Self.activate()
        player.removeAllItems()
        player.insert(item, after: nil)
        if at > 0 { player.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        if play { player.play() } else { player.pause() }
        watch(tag)
    }

    /** Observers, the end of the song and the stall clock for `item`, as song `tag`. */
    private func bind(_ item: AVPlayerItem, tag: Int, duration: Double, play: Bool) {
        self.tag = tag
        started = false
        expected = duration
        bufferingSince = 0
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        // The droplet's files are fragmented MP4 (YouTube's streaming layout),
        // whose length AVPlayer estimates, sometimes minutes too long: the song
        // then ran into silence. The metadata's length is the real one, so the
        // song ends there.
        if duration > 1 {
            boundaryObserver = player.addBoundaryTimeObserver(
                forTimes: [NSValue(time: CMTime(seconds: duration - 0.25, preferredTimescale: 600))], queue: .main
            ) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.tag == tag else { return }
                    self.songEnded()
                }
            }
        }
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in self?.itemStatusChanged(item, tag: tag) }
        }
        // Without waiting to minimise stalls, a stall pauses the player: it
        // plays on once audio is coming again, unless paused meanwhile.
        keepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.tag == tag, self.wantsToPlay, item.isPlaybackLikelyToKeepUp,
                      self.player.timeControlStatus != .playing else { return }
                self.player.play()
            }
        }
        wantsToPlay = play
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] note in
            let ranTo = (note.object as? AVPlayerItem)?.currentTime().seconds ?? 0
            MainActor.assumeIsolated {
                guard let self, self.tag == tag else { return }
                // A copy that ran out well before the song's length is another,
                // shorter recording: the view model plays the song another way
                // (it stops this player, the staged next song with it).
                if CopyLength.endedEarly(want: self.expected, at: ranTo),
                   self.events?.onEndedEarly(tag: tag, at: ranTo) == true { return }
                // A staged song follows by itself (currentItemChanged adopts it).
                if self.staged != nil { return }
                self.events?.onEnded()
            }
        }
        failObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated { self?.fail(error, tag: tag) }
        }
        // A stall: the song ran out of audio. Timed, and logged once it plays on.
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
        stallObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.tag == tag, self.started, self.bufferingSince == 0 else { return }
                self.bufferingSince = uptime()
                ConsoleLog.shared.warn("Player", "Stalled at \(Omp.fmtTime(self.currentPosition)): the stream ran dry", self.nowTrack())
                self.events?.onTrouble(tag: tag, "Buffering at \(Omp.fmtTime(self.currentPosition)): no audio is arriving")
                self.holdWhileStalled()
            }
        }
    }

    // -- the next song, staged ------------------------------------------------

    /**
     * Load `asset` behind the playing song: it starts the instant this one
     * ends. `key` names it for the view model ("index|trackId"). Not for
     * Spotify, whose own player stages its songs.
     */
    func stage(_ asset: AVURLAsset, key: String, duration: Double) {
        guard spotifyUri == nil, let current = player.currentItem else { return }
        if staged?.key == key { return }
        unstage()
        let item = AVPlayerItem(asset: asset)
        if player.canInsert(item, after: current) {
            player.insert(item, after: current)
            staged = (item, key, duration)
        }
    }

    /** The key of the song staged now, nil when none. */
    var stagedKey: String? { staged?.key }

    func unstage() {
        guard let s = staged else { return }
        staged = nil
        if player.items().contains(where: { $0 === s.item }) { player.remove(s.item) }
    }

    /** The playing song is over (its real length reached, or the file's end). */
    private func songEnded() {
        if let s = staged, player.items().contains(where: { $0 === s.item }) {
            // The next one is loaded right behind: straight to it.
            player.advanceToNextItem()
            return
        }
        events?.onEnded()
    }

    private func currentItemChanged() {
        guard let s = staged, player.currentItem === s.item else { return }
        staged = nil
        let newTag = events?.onStagedStarted(key: s.key) ?? 0
        guard newTag > 0 else {
            // Not the song the queue wants now: stop it; the view model plays the right one.
            player.pause()
            events?.onEnded()
            return
        }
        bind(s.item, tag: newTag, duration: s.duration, play: true)
        wantsToPlay = true
        if player.timeControlStatus == .paused { player.play() }
        watch(newTag)
    }

    /**
     * While a started song waits for audio, the app holds a background task:
     * with the screen locked, iOS suspends an app whose audio has stopped, and
     * a suspended app never notices the stream is back or moves it to a fresh
     * one - the music just stopped for good.
     */
    private func holdWhileStalled() {
        let waiting = tag > 0 && spotifyUri == nil && wantsToPlay && started && !interrupted
            && player.timeControlStatus != .playing
        if waiting && stallTask == .invalid {
            stallTask = UIApplication.shared.beginBackgroundTask(withName: "stalled") { [weak self] in
                MainActor.assumeIsolated { self?.releaseStall() }
            }
            // A background task lasts ~30 s; silence keeps the app alive for as long as the stall does.
            AudioKeepAlive.shared.hold("stall")
        } else if !waiting {
            releaseStall()
        }
    }

    private func releaseStall() {
        AudioKeepAlive.shared.release("stall")
        guard stallTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(stallTask)
        stallTask = .invalid
    }

    // -- the stall watchdog ---------------------------------------------------

    private var watchdog: Task<Void, Never>?

    /** Watch a song once it has started: one that stops moving is reported, never left silent. */
    private func watch(_ tag: Int) {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            var lastPos = -1.0
            var since = uptime()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.tag == tag, self.spotifyUri == nil, !Task.isCancelled else { return }
                let now = uptime()
                // Not started yet: the view model's start watchdog has it.
                guard self.started else { lastPos = -1; since = now; continue }
                let pos = self.currentPosition
                let ended = self.expected > 1 && pos >= self.expected - 1
                if !self.wantsToPlay || self.interrupted || ended || abs(pos - lastPos) > 0.3 {
                    lastPos = pos
                    since = now
                    continue
                }
                let buffering = self.player.timeControlStatus != .playing || self.bufferingSince > 0
                    || !(self.player.currentItem?.isPlaybackLikelyToKeepUp ?? true)
                let stuck = now - since
                if stuck >= (buffering ? Self.stallBuffering : Self.stallFrozen) {
                    lastPos = -1
                    since = now
                    self.events?.onStalled(tag: tag, position: pos, stuck: stuck, why: buffering ? "buffering" : "playing with the position frozen")
                }
            }
        }
    }

    private func itemStatusChanged(_ item: AVPlayerItem, tag: Int) {
        guard tag == self.tag else { return }
        switch item.status {
        case .readyToPlay:
            if !started {
                started = true
                // Started: from now on a stall keeps the player "playing" and
                // waiting (rate 1), not paused - iOS keeps a playing app
                // running in the background; a paused one it suspends.
                player.automaticallyWaitsToMinimizeStalling = true
                events?.onStarted(tag: tag)
                logAudible(item)
            }
            report()
        case .failed:
            fail(item.error, tag: tag)
        default:
            break
        }
    }

    /**
     * Whether a song that starts can be heard, once per start: where the
     * sound goes, how loud, and whether the item has sound at all. A song
     * "playing" in silence (reported 2026-12-23 for songs not on the phone,
     * gone after a restart) then says which of these it was.
     */
    private func logAudible(_ item: AVPlayerItem) {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: "+")
        let audio = item.tracks.filter { $0.assetTrack?.mediaType == .audio }
        let enabled = audio.filter(\.isEnabled).count
        let line = "out \(route.isEmpty ? "none" : route) \u{B7} system volume \(Int(session.outputVolume * 100))% \u{B7} player \(Int(player.volume * 100))%"
            + (player.isMuted ? " muted" : "") + " \u{B7} audio tracks \(enabled)/\(audio.count)"
            + " \u{B7} session \(session.category.rawValue)" + (session.isOtherAudioPlaying ? " \u{B7} another app is playing" : "")
        if route.isEmpty || player.volume == 0 || player.isMuted || (!audio.isEmpty && enabled == 0) {
            ConsoleLog.shared.warn("Audio", "This song would be silent: " + line, nowTrack())
            // A player left muted or at zero is never what the listener set
            // (the volume control stops at the system's): put it back.
            if player.isMuted { player.isMuted = false }
        } else {
            ConsoleLog.shared.log("Audio", "Started audible: " + line)
        }
    }

    private func fail(_ error: Error?, tag: Int) {
        guard tag == self.tag else { return }
        let ns = error as NSError?
        // CoreMedia reports an HTTP 404 as -12938.
        let codes = [ns?.code, (ns?.userInfo[NSUnderlyingErrorKey] as? NSError)?.code]
        let notOnServer = codes.contains(-12938) || (ns?.localizedDescription.contains("404") ?? false)
        let message = ns?.localizedDescription ?? "Phone playback failed"
        var chain: [NSError] = []
        var e = ns
        while let cur = e, chain.count < 5 {
            chain.append(cur)
            e = cur.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        let asset = player.currentItem?.asset as? AVURLAsset
        let host = asset.flatMap { StreamLoader.source(of: $0) }.flatMap { URL(string: $0)?.host } ?? asset?.url.host ?? ""
        // The loader's own "refused" error (StreamLoader.onRefused) may reach the
        // player first: the same plain reason, so the song goes to the server.
        if let r = chain.first(where: { $0.domain == "dev.marobotic.maro.stream" && (400..<500).contains($0.code) && $0.code != 404 }) {
            guard refusedTag != tag else { return }     // reported already; the song is being moved
            refusedTag = tag
            let who = host.contains("googlevideo") || host.contains("youtube") ? "YouTube" : host.ifEmpty("The stream")
            ConsoleLog.shared.warn("Player", "Stream refused at \(Omp.fmtTime(currentPosition)): \(who) answered HTTP \(r.code)", nowTrack(), details: host)
            events?.onFailed(tag: tag, notOnServer: false, message: "HTTP \(r.code) from \(who)", details: host)
            return
        }
        var details = chain.map { "\($0.domain) \($0.code): \(String($0.localizedDescription.prefix(300)))" }.joined(separator: "\n")
        if !host.isEmpty { details = host + "\n" + details }
        details += "\nat " + Omp.fmtTime(currentPosition)
        if let last = player.currentItem?.errorLog()?.events.last {
            details += "\nerror log: \(last.errorStatusCode) \(last.errorDomain) \(last.errorComment ?? "")"
        }
        let code = codes.contains(-12938) ? "HTTP 404" : ns.map { "\($0.domain) \($0.code)" } ?? "error"
        events?.onFailed(tag: tag, notOnServer: notOnServer, message: "\(code): \(message)", details: details)
    }

    private func report() {
        guard tag > 0 else { return }
        if bufferingSince > 0 && spotifyUri == nil && player.timeControlStatus == .playing {
            let s = uptime() - bufferingSince
            bufferingSince = 0
            events?.onTrouble(tag: tag, "")
            if s >= 0.7 {
                let at = Omp.fmtTime(currentPosition)
                if s >= 3 {
                    ConsoleLog.shared.warn("Player", "Buffered \(secs(s)) at \(at)", nowTrack(), details: "stream ran dry; AVPlayer waited for data")
                } else {
                    ConsoleLog.shared.info("Player", "Buffered \(secs(s)) at \(at)", nowTrack())
                }
            }
        }
        if spotifyUri != nil {
            events?.onProgress(position: min(currentPosition, expected > 0 ? expected : .infinity), duration: expected, playing: spotifyPlaying)
            return
        }
        let d = player.currentItem?.duration.seconds ?? 0
        let length = expected > 1 ? expected : (d.isFinite ? d : 0)
        events?.onProgress(position: min(currentPosition, length > 0 ? length : .infinity), duration: length, playing: player.timeControlStatus != .paused)
    }

    func play() {
        Self.activate()
        if spotifyUri != nil { return Spotify.shared.play() }
        wantsToPlay = true
        player.play()
    }

    /** A call or alarm ended: play on only if the listener had not paused. */
    private func resumeAfterInterruption() {
        guard wantsToPlay || spotifyPlaying else { return }
        play()
    }

    func pause() {
        wantsToPlay = false
        AudioKeepAlive.shared.releaseAll()
        if spotifyUri != nil { return Spotify.shared.pause() }
        player.pause()
    }

    func seek(to seconds: Double) {
        if spotifyUri != nil {
            spotifyMs = max(0, seconds) * 1000
            spotifyAt = uptime()
            Spotify.shared.seek(ms: Int(spotifyMs))
            return report()
        }
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.report() }
        }
    }

    func stop() {
        leaveSpotify()
        watchdog?.cancel()
        tag = 0
        wantsToPlay = false
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        player.pause()
        staged = nil
        player.removeAllItems()
        releaseStall()
    }
}

/**
 * The lock screen, Control Center, headset and CarPlay buttons. The queue
 * lives in the view model, so every command is routed there.
 */
@MainActor
final class NowPlaying {
    struct Handlers {
        var play: () -> Void
        var pause: () -> Void
        var toggle: () -> Void
        var next: () -> Void
        var previous: () -> Void
        var seek: (Double) -> Void
    }

    private var artKey = ""

    init(_ h: Handlers) {
        let c = MPRemoteCommandCenter.shared()
        // Registered once (the view model builds this once) and switched on
        // explicitly: a command without isEnabled gets no lock-screen button.
        for cmd in [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.nextTrackCommand, c.previousTrackCommand, c.changePlaybackPositionCommand] as [MPRemoteCommand] {
            cmd.removeTarget(nil)
            cmd.isEnabled = true
        }
        c.playCommand.addTarget { _ in h.play(); return .success }
        c.pauseCommand.addTarget { _ in h.pause(); return .success }
        c.togglePlayPauseCommand.addTarget { _ in h.toggle(); return .success }
        c.nextTrackCommand.addTarget { _ in h.next(); return .success }
        c.previousTrackCommand.addTarget { _ in h.previous(); return .success }
        c.changePlaybackPositionCommand.addTarget { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            h.seek(e.positionTime)
            return .success
        }
    }

    /** Built outside the main actor: the system calls the handler on its own queue. */
    nonisolated private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    func update(track: Track?, position: Double, duration: Double, playing: Bool) {
        let center = MPNowPlayingInfoCenter.default()
        guard let track else {
            center.nowPlayingInfo = nil
            artKey = ""
            return
        }
        var info = center.nowPlayingInfo ?? [:]
        let key = track.artKey + "|" + track.artUrl
        if key != artKey { info[MPMediaItemPropertyArtwork] = nil }
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        info[MPNowPlayingInfoPropertyIsLiveStream] = false
        info[MPMediaItemPropertyTitle] = track.title
        info[MPMediaItemPropertyArtist] = track.artist
        info[MPMediaItemPropertyAlbumTitle] = track.album
        info[MPMediaItemPropertyPlaybackDuration] = duration > 0 ? duration : track.duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        center.nowPlayingInfo = info
        center.playbackState = playing ? .playing : .paused
        if key != artKey {
            artKey = key
            Task {
                guard let image = await AudioCache.artwork(track), self.artKey == key else { return }
                var info = center.nowPlayingInfo ?? [:]
                info[MPMediaItemPropertyArtwork] = Self.artwork(image)
                center.nowPlayingInfo = info
            }
        }
    }
}
