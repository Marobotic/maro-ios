import AVFoundation
import SwiftUI

/**
 * Song prep (the desktop's Transfers > Song prep) and the menu's Quality: per
 * song, every real quality this phone can reach, one picked to play at and one
 * to keep. The picks are this phone's own, under each of the song's ids;
 * playback honours the play pick over Settings, and a keep pick this phone
 * lacks is fetched, with its progress in the row.
 */
@MainActor
final class SongPrep: ObservableObject {
    static let shared = SongPrep()

    struct Pick: Equatable {
        var play = ""
        var save = ""
        var isEmpty: Bool { play.isEmpty && save.isEmpty }
    }

    /** A chosen copy on its way, or why it did not come: a lower one never passes for it. */
    struct Saving: Equatable {
        let kbps: Int
        let transfer: Int
        var failed = ""
    }

    /** The Transfers tab shows Song prep instead of the list. */
    @Published var on = false
    /** "queue", "playlist", "search" or "one" (opened from a song's menu). */
    @Published var source = "queue"
    @Published var one: Track?
    @Published var open: Set<String> = []
    @Published var answers: [String: [PrepOption]] = [:]
    @Published private(set) var saving: [String: Saving] = [:]
    @Published private(set) var picks: [String: Pick] = [:]
    /** Bumped when a copy on this phone changes, so open screens measure it again. */
    @Published private(set) var revision = 0

    /** Songs saved at a quality chosen by hand (file key to quality): never swapped for the Settings one. */
    private(set) var chosen: [String: String]
    private let defaults = UserDefaults.standard

    private init() {
        chosen = defaults.dictionary(forKey: "savedAtQuality") as? [String: String] ?? [:]
        for (id, v) in defaults.dictionary(forKey: "songPrep") as? [String: [String: String]] ?? [:] {
            picks[id] = Pick(play: v["play"] ?? "", save: v["save"] ?? "")
        }
    }

    static func key(_ t: Track) -> String { t.source + ":" + t.id }

    func pick(_ t: Track) -> Pick {
        for id in t.trackIds { if let p = picks[id] { return p } }
        return Pick()
    }

    func setPick(_ t: Track, _ pick: Pick) {
        for id in t.trackIds { picks[id] = pick.isEmpty ? nil : pick }
        defaults.set(picks.mapValues { ["play": $0.play, "save": $0.save] }, forKey: "songPrep")
    }

    func setChosen(_ fileKey: String, _ tier: String?) {
        chosen[fileKey] = tier
        defaults.set(chosen, forKey: "savedAtQuality")
    }

    func begin(_ t: Track, kbps: Int, transfer: Int) { saving[Self.key(t)] = Saving(kbps: kbps, transfer: transfer) }

    /** Saved (""): forgotten. Failed: kept with why, for the song's rows. */
    func end(_ t: Track, failed: String) {
        let k = Self.key(t)
        if failed.isEmpty { saving[k] = nil } else { saving[k]?.failed = failed }
        revision += 1
    }

    func changed() { revision += 1 }

    /** "256 saving 42%", from its Transfers row. */
    func savingText(_ s: Saving, _ list: TransferList) -> String {
        let row = list.items.first { $0.id == s.transfer }
        return SongQuality.savingText(s.kbps, queued: row?.state == .queued, done: row?.done ?? 0, total: row?.total ?? 0)
    }
}

/** A whole song from the server at one stored quality, its bytes told to a Transfers row. */
private enum TierSaver {
    struct Failed: LocalizedError {
        let why: String
        var errorDescription: String? { why }
    }

    static func fetch(_ videoId: String, tier: String, key: String, client: MaroClient, transfer: Int) async throws -> URL {
        let watch = TransferWatch()
        let poll = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let (got, of) = watch.bytes
                await Transfers.shared.progress(transfer, done: got, total: of)
            }
        }
        defer { poll.cancel() }
        let url = MaroClient.audioURL(videoId).absoluteString + "?q=" + tier
        let (temp, resp) = try await client.http.download(for: client.request(url, timeout: 60), delegate: watch)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let size = ((try? FileManager.default.attributesOfItem(atPath: temp.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard (200..<300).contains(code), size > 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw Failed(why: "The server answered \(code)")
        }
        let mime = resp.mimeType ?? ""
        let ext = mime.contains("webm") ? "webm" : mime.contains("ogg") ? "ogg" : mime.contains("mpeg") ? "mp3" : "m4a"
        let target = try workFile(key, ext)
        try FileManager.default.moveItem(at: temp, to: target)
        return target
    }

    /** A fresh folder of its own, so two saves never meet. */
    static func workFile(_ key: String, _ ext: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("save-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(key + "." + ext)
    }
}

/** What a file measures: its size over its length (the song's, else the file's own). 0 when neither is known. */
private func measuredKbps(_ file: URL, duration: Double) async -> Int {
    var length = duration
    if length <= 1 {
        length = (try? await AVURLAsset(url: file).load(.duration))?.seconds ?? 0
    }
    return length.isFinite && length > 1 ? Int(Double(ArtLoader.size(of: file)) * 8 / length / 1000) : 0
}

extension MaroViewModel {
    /** The whole copy on this phone a song plays from, saved or kept as it played. */
    func storedCopy(_ t: Track) -> (key: String, file: URL, byHand: Bool)? {
        for key in fileKeys(t) {
            if let f = hotFile(key) { return (key, f, localFiles[key] != nil) }
        }
        return nil
    }

    /** Every name this song's files can have here: SoundCloud's own copy, then YouTube's. */
    func fileKeys(_ t: Track) -> [String] {
        var out: [String] = []
        if t.source == "sc" { out.append(Self.scKey(t.id)) }
        let v = videoIdOf(t)
        if !v.isEmpty { out.append(v) }
        return out
    }

    /** Saved by the user on this phone (the menu's Remove download), not just kept from playing. */
    func isDownloaded(_ t: Track) -> Bool { fileKeys(t).contains { localFiles[$0] != nil } }

    /** nil: not on this phone. 0: here, rate not known. */
    func storedKbps(_ t: Track) async -> Int? {
        guard let c = storedCopy(t) else { return nil }
        return await measuredKbps(c.file, duration: t.duration)
    }

    /** "256 kbps" for the menu's "Quality · …", at once; "" when not stored or not known. */
    func storedLabel(_ t: Track) -> String {
        guard let c = storedCopy(t) else { return "" }
        let kbps = Self.fileKbps(c.file, t.duration)
        return kbps > 0 ? "\(kbps) kbps" : ""
    }

    /** The user chose this copy or how this song plays: Settings' quality must not replace it. */
    func keepsItsCopy(_ videoId: String, _ t: Track) -> Bool {
        if !SongPrep.shared.pick(t).play.isEmpty { return true }
        guard let tier = SongPrep.shared.chosen[videoId], let f = hotFile(videoId) else { return false }
        return SongQuality.rank(SongQuality.meets(Self.fileKbps(f, t.duration))) >= SongQuality.rank(tier)
    }

    // -- saving at a chosen quality -------------------------------------------

    /**
     * Fetch `t` at `pick` ("max", "high", "normal", "low", "server:<quality>",
     * "ytm:normal", "sc") and keep it here in place of what is stored. When
     * that quality can't be had it fails and says why; nothing lower is saved
     * in its name.
     */
    func saveSong(_ t: Track, pick: String) {
        let prep = SongPrep.shared
        let k = SongPrep.key(t)
        if let s = prep.saving[k], s.failed.isEmpty { return showStatus("\(t.title) is already being saved", "info") }
        let tier = pick.hasPrefix("server:") ? String(pick.dropFirst(7)) : pick == "ytm:normal" ? "normal" : pick
        let row = Transfers.shared.open(t.title.ifBlank(t.id), sub: t.artist, queued: false)
        prep.begin(t, kbps: pick == "sc" ? (Plans.shared.of("sc", "") == "Go+" ? 160 : 96) : SongQuality.kbps(tier), transfer: row)
        Task { @MainActor in
            do {
                let (key, file) = try await fetchPicked(t, pick: pick, tier: tier, row: row)
                defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                let size = ArtLoader.size(of: file)
                try await keepSaved(t, key: key, file: file)
                prep.setChosen(key, pick == "sc" ? nil : tier)
                Transfers.shared.progress(row, done: size, total: size)
                Transfers.shared.finish(row)
                prep.end(t, failed: "")
                let kbps = await storedKbps(t) ?? 0
                showStatus("Saved \(t.title) on this phone" + (kbps > 0 ? " at \(kbps) kbps" : ""), "ok")
            } catch {
                let why = (error as? SoundCloud.Unplayable)?.reason ?? (error as? YouTubeDirect.Gone)?.reason
                    ?? (error as? YouTubeDirect.Refused)?.reason ?? error.localizedDescription
                Transfers.shared.fail(row, why)
                prep.end(t, failed: why)
                ConsoleLog.shared.warn("Quality", "\(t.title) was not saved at \(pick): \(why)", t)
                showStatus("\(t.title) was not saved: \(why)", "error")
            }
            askPrep(t)
        }
    }

    private func fetchPicked(_ t: Track, pick: String, tier: String, row: Int) async throws -> (String, URL) {
        if pick == "sc" {
            let key = Self.scKey(t.id)
            let stream = try await SoundCloud.shared.resolve(t.id)
            let file = try TierSaver.workFile(key, "m4a")
            try await Task.detached { try await SoundCloud.download(stream, to: file) }.value
            return (key, file)
        }
        let vid = videoIdOf(t)
        guard !vid.isEmpty else { throw TierSaver.Failed(why: "No YouTube copy of it is known yet") }
        if pick != "ytm:normal" {
            let tiers = await client.audioTiers(vid)
            if tiers?[tier] != nil {
                return (vid, try await TierSaver.fetch(vid, tier: tier, key: vid, client: client, transfer: row))
            }
            if pick != "normal" {
                if tiers == nil { throw TierSaver.Failed(why: "The server did not answer") }
                // Asked for, so it is there next time.
                send("cloud.prepare", ["priority": "warm", "quality": tier,
                                       "tracks": [["requestId": UUID().uuidString.lowercased(), "track": t.with(videoId: vid).toJSON()]]])
                throw TierSaver.Failed(why: "The server has no \(SongQuality.name(tier)) copy of it yet; it was asked for one")
            }
        }
        let stream = try await YouTubeDirect.shared.audio(vid)
        let file = try TierSaver.workFile(vid, "m4a")
        try await Task.detached {
            try await AudioSaver.fetchRanged(stream.url, headers: ["User-Agent": YouTubeDirect.ua], to: file)
        }.value
        return (vid, file)
    }

    /** `file` becomes the song's saved copy `key`, replacing any copy under that name. */
    private func keepSaved(_ t: Track, key: String, file: URL) async throws {
        let fm = FileManager.default
        let dir = musicDirectory()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(key + "." + file.pathExtension)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: file)
        } else {
            try fm.moveItem(at: file, to: target)
        }
        for old in [localFiles[key], keptFiles[key]].compactMap({ $0 }) where old.path != target.path {
            try? fm.removeItem(at: old)
        }
        keptFiles[key] = nil
        localFiles[key] = target
        let song = key == Self.scKey(t.id) ? t : t.with(videoId: key)
        storeSongs(state.songs.filter { !$0.sameAs(t) } + [song])
        restage(t)
    }

    /** The saved list as it now is: on screen, on disk, and what every row's check reads. */
    private func storeSongs(_ songs: [Track]) {
        state.songs = songs
        let cache = deviceCache
        Task.detached { cache.saveDownloadedSongs(songs) }
        publishLocalAvailable()
        refreshPhoneStorage()
    }

    /**
     * Take a song's files off this phone. They wait aside until the toast
     * goes, so Undo puts the very same copy back with nothing to fetch.
     */
    func removeDownload(_ t: Track) {
        let fm = FileManager.default
        let aside = fm.temporaryDirectory.appendingPathComponent("removed-" + UUID().uuidString, isDirectory: true)
        try? fm.createDirectory(at: aside, withIntermediateDirectories: true)
        var moved: [(key: String, from: URL, to: URL, byHand: Bool, tier: String?)] = []
        var freed: Int64 = 0
        for key in fileKeys(t) {
            for (file, byHand) in [(localFiles[key], true), (keptFiles[key], false)] {
                guard let file else { continue }
                let size = ArtLoader.size(of: file)
                let to = aside.appendingPathComponent((byHand ? "saved-" : "kept-") + file.lastPathComponent)
                guard (try? fm.moveItem(at: file, to: to)) != nil else { continue }
                moved.append((key, file, to, byHand, SongPrep.shared.chosen[key]))
                freed += size
                if byHand { localFiles[key] = nil } else { keptFiles[key] = nil }
            }
        }
        guard !moved.isEmpty else { return showStatus("Could not remove it", "error") }
        restage(t)
        for m in moved { SongPrep.shared.setChosen(m.key, nil) }
        let at = state.songs.firstIndex { $0.sameAs(t) }
        let song = at.map { state.songs[$0] }
        storeSongs(state.songs.filter { !$0.sameAs(t) })
        SongPrep.shared.changed()
        ConsoleLog.shared.info("Quality", "Removed the download of \(t.title) (\(TransferList.size(freed)))", t)
        showUndo("Removed \(t.title) from this phone (\(TransferList.size(freed)))",
                 commit: { try? fm.removeItem(at: aside) },
                 undo: { [weak self] in
            guard let self else { return }
            for m in moved where self.localFiles[m.key] == nil || !m.byHand {
                // Fetched again meanwhile: the newer copy stays.
                guard (try? fm.moveItem(at: m.to, to: m.from)) != nil else { continue }
                if m.byHand { self.localFiles[m.key] = m.from } else { self.keptFiles[m.key] = m.from }
                SongPrep.shared.setChosen(m.key, m.tier)
            }
            try? fm.removeItem(at: aside)
            var songs = self.state.songs
            if let song, let at, !songs.contains(where: { $0.sameAs(song) }) { songs.insert(song, at: min(at, songs.count)) }
            self.storeSongs(songs)
            SongPrep.shared.changed()
            self.showStatus("Back on this phone", "info")
        })
    }

    // -- Song prep ------------------------------------------------------------

    /** Look up every quality of a song for its open row. */
    func askPrep(_ t: Track) {
        let k = SongPrep.key(t)
        guard SongPrep.shared.open.contains(k) else { return }
        Task { @MainActor in
            var f = PrepFacts()
            let vid = videoIdOf(t)
            if !state.signedIn {
                f.serverWhy = "Sign in to Jukebox to use the server's copies"
            } else if vid.isEmpty {
                f.server = [:]
            } else {
                f.server = await client.audioTiers(vid)
                f.serverWhy = "The server did not answer"
            }
            let copy = storedCopy(t)
            f.phoneKbps = await storedKbps(t)
            f.phoneByHand = copy?.byHand ?? false
            f.phoneIsSoundCloud = copy?.key == Self.scKey(t.id)
            f.youtubeId = vid
            f.youtubeGone = state.gone[vid] ?? ""
            f.spotifySignedIn = Spotify.shared.hasLogin
            f.spotifyPlan = Plans.shared.of("spotify", "")
            f.isSoundCloud = t.source == "sc"
            f.goPlus = Plans.shared.of("sc", "") == "Go+"
            SongPrep.shared.answers[k] = f.options
        }
    }

    /** From the menu's Quality screen: the song's row, open. */
    func openSongPrep(_ t: Track) {
        let prep = SongPrep.shared
        let s = state.displayState()
        prep.one = nil
        if s.queue.contains(where: { $0.sameAs(t) }) {
            prep.source = "queue"
        } else if s.selectedPlaylist != nil, s.playlistTracks.contains(where: { $0.sameAs(t) }) {
            prep.source = "playlist"
        } else if s.searchResults.contains(where: { $0.sameAs(t) }) {
            prep.source = "search"
        } else {
            prep.source = "one"
            prep.one = t
        }
        prep.open.insert(SongPrep.key(t))
        prep.on = true
        selectTab(Sync.viewTransfers)
        askPrep(t)
    }

    func setPrep(_ t: Track, play: String? = nil, save: String? = nil) {
        let prep = SongPrep.shared
        var p = prep.pick(t)
        if let play { p.play = play }
        if let save { p.save = save }
        prep.setPick(t, p)
        for id in fileKeys(t) { AudioCache.picked[id] = nil }
        restage(t)
        ConsoleLog.shared.info("Quality", "Song prep: \(t.title) plays at \(p.play.ifEmpty("the Settings quality")), kept at \(p.save.ifEmpty("nothing picked"))", t)
        guard let save, !save.isEmpty else { return }
        let have = prep.answers[SongPrep.key(t)]?.first { $0.id == save }?.have ?? false
        if have, let c = storedCopy(t) {
            showStatus("\(t.title) is already on this phone at that quality", "ok")
            if c.byHand { return }
            // Only kept from playing so far: now it is saved, and stays.
            Task { @MainActor in
                guard let work = try? TierSaver.workFile(c.key, c.file.pathExtension),
                      (try? FileManager.default.copyItem(at: c.file, to: work)) != nil else { return }
                try? await keepSaved(t, key: c.key, file: work)
                try? FileManager.default.removeItem(at: work.deletingLastPathComponent())
                prep.changed()
                askPrep(t)
            }
            return
        }
        showStatus("Saving \(t.title)\u{2026}", "info")
        saveSong(t, pick: save)
    }

    /**
     * Start a song the way it was picked in Song prep ("server:<quality>",
     * "phone", "ytm:normal", "sc") or "server" for Play on Jukebox. false:
     * nothing picked here, the usual way. A pick that can't be had now is said,
     * never quietly swapped.
     */
    func playPicked(_ t: Track, _ pick: String, tag: Int) -> Bool {
        let vid = videoIdOf(t)
        func usual(_ why: String) {
            pWarn("Song prep: \(why); the usual way", t)
            showStatus("\(why) - playing it the usual way", "info")
            startUsual(t, tag: tag)
        }
        switch pick {
        case "", "spotify":
            return false
        case "phone", "sc":
            if pick == "phone" && storedCopy(t) == nil { usual("\(t.title) is not on this phone any more") } else { startUsual(t, tag: tag) }
        case "server":
            if vid.isEmpty || !state.online {
                usual("Jukebox has no copy of \(t.title) to play")
            } else {
                playRoute = "stream"
                playStreamAtTier(vid, tag: tag, duration: t.duration)
            }
        case "ytm:normal":
            if vid.isEmpty || !state.online { startUsual(t, tag: tag) } else { playYouTubeDirect(vid, track: t, tag: tag) }
        default:
            guard pick.hasPrefix("server:"), !vid.isEmpty, state.online else {
                startUsual(t, tag: tag)
                return true
            }
            let tier = String(pick.dropFirst(7))
            playRoute = "stream"
            Task { @MainActor in
                if AudioCache.picked[vid] == nil, var v = await client.variants([vid], tier: tier)?[vid], v.inTier {
                    v.at = .infinity                // the pick stands until it is changed
                    AudioCache.picked[vid] = v
                }
                guard tag == playTag else { return }
                guard let v = AudioCache.picked[vid] else { return usual("The server has no \(SongQuality.name(tier)) copy of \(t.title) now") }
                if let f = hotFile(vid), t.source != "sc", abs(Self.fileKbps(f, t.duration) - v.kbps) <= 8 {
                    return startUsual(t, tag: tag)      // the very same copy is on this phone
                }
                pInfo("Song prep: plays the server's \(SongQuality.name(tier)) copy", t, "jukebox")
                playStreamAtTier(vid, tag: tag, duration: t.duration)
            }
        }
        return true
    }
}

// -- the menu's Quality screen --------------------------------------------------

/** How the song is stored here, every quality with a tick on the one held, and the one on its way. */
struct QualityRows: View {
    let track: Track
    let vm: MaroViewModel
    let present: (OmpDialog?) -> Void
    @ObservedObject private var prep = SongPrep.shared
    @ObservedObject private var transfers = Transfers.shared
    @State private var checking = true
    @State private var kbps: Int?

    var body: some View {
        let held = kbps ?? 0
        let meets = SongQuality.meets(held)
        VStack(alignment: .leading, spacing: 2) {
            note(SongQuality.storedLine(checking: checking, kbps: kbps), Omp.t3)
            if let s = prep.saving[SongPrep.key(track)], held == 0 || s.kbps > held + 8 {
                note(s.failed.isEmpty ? prep.savingText(s, transfers.list) : "\(s.kbps) kbps not saved: \(s.failed)",
                     s.failed.isEmpty ? Omp.foreground : Omp.danger)
            }
            ForEach(SongQuality.all, id: \.tier) { q in
                let have = !meets.isEmpty && SongQuality.rank(q.tier) <= SongQuality.rank(meets)
                let verb = kbps == nil || have ? "" : "Upgrade to "
                row(verb + q.label + (q.tier == meets ? "  \u{2713}" : ""), have ? Omp.t3 : Omp.foreground) {
                    present(nil)
                    // Already as good or better: nothing is fetched (never a downgrade).
                    if have { return vm.showStatus("\(track.title) is already stored at \(held) kbps", "info") }
                    if kbps != nil { vm.showStatus("Fetching \(track.title) again at \(SongQuality.name(q.tier))\u{2026}", "info") }
                    vm.saveSong(track, pick: q.tier)
                }
            }
            row("More in Song prep", Omp.foreground) {
                present(nil)
                vm.openSongPrep(track)
            }
        }
        .task(id: prep.revision) {
            kbps = await vm.storedKbps(track)
            checking = false
        }
    }

    private func note(_ text: String, _ color: Color) -> some View {
        OmpText(text, size: 11, color: color, maxLines: 4)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }

    private func row(_ label: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            OmpText(label, size: 12, color: color, maxLines: 2)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(MenuItemStyle())
    }
}

// -- Transfers > Song prep --------------------------------------------------------

struct SongPrepList: View {
    let state: UiState
    let vm: MaroViewModel
    @ObservedObject private var prep = SongPrep.shared

    private var songs: [Track] {
        let list: [Track]
        switch prep.source {
        case "playlist": list = state.selectedPlaylist == nil ? [] : state.playlistTracks
        case "search": list = state.searchResults
        case "one": list = prep.one.map { [$0] } ?? []
        default: list = state.queue
        }
        var seen = Set<String>()
        return list.filter { !$0.title.isEmpty && seen.insert(SongPrep.key($0)).inserted }
    }

    var body: some View {
        let list = songs
        VStack(spacing: 0) {
            FlowRow(spacing: 6) {
                tab("queue", "Queue", true)
                tab("playlist", state.selectedPlaylist?.name.ifBlank("Playlist") ?? "Open playlist", state.selectedPlaylist != nil)
                tab("search", "Search", !state.searchResults.isEmpty)
                if let one = prep.one { tab("one", one.title, true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            if list.isEmpty {
                EmptyNote(message: prep.source == "queue" ? "The queue is empty." : "No songs here.")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(list, id: \.self) { SongPrepRow(track: $0, quality: state.quality, vm: vm) }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private func tab(_ key: String, _ label: String, _ on: Bool) -> some View {
        MButton(label, kind: prep.source == key ? .primary : .normal, enabled: on) { prep.source = key }
            .frame(maxWidth: 220)
            .fixedSize(horizontal: label.count < 24, vertical: false)
    }
}

/** One song: what it plays and keeps, and opened, every quality with a Play and a Keep pick. */
private struct SongPrepRow: View {
    let track: Track
    let quality: String
    let vm: MaroViewModel
    @ObservedObject private var prep = SongPrep.shared
    @ObservedObject private var transfers = Transfers.shared

    var body: some View {
        let key = SongPrep.key(track)
        let open = prep.open.contains(key)
        let options = prep.answers[key]
        VStack(alignment: .leading, spacing: 4) {
            Button {
                if open { prep.open.remove(key) } else { prep.open.insert(key); vm.askPrep(track) }
            } label: {
                HStack(spacing: 10) {
                    CoverArt(track: track, icon: Omp.sourceGlyph(track.source), size: 36)
                    VStack(alignment: .leading, spacing: 3) {
                        OmpText(track.title, size: 13, color: Omp.foreground, bold: true)
                        OmpText(track.artist, size: 11.5, color: Omp.t2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Icon(open ? .chevronDown : .chevronRight, size: 14, color: Omp.t2)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 6) {
                OmpText(summary(options, open), size: 11.5, color: Omp.t2, maxLines: 2)
                if let s = prep.saving[key] {
                    if s.failed.isEmpty {
                        OmpText(prep.savingText(s, transfers.list), size: 11.5, color: Omp.foreground).monospacedDigit()
                        TransferBar(fraction: transfers.list.items.first { $0.id == s.transfer }?.fraction ?? 0, color: Omp.themeAccent)
                    } else {
                        OmpText("Not saved: " + s.failed, size: 11.5, color: Omp.danger, maxLines: 3)
                    }
                }
                if open, let options { grid(options) }
            }
            .padding(.leading, 46)
        }
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(Omp.line).frame(height: 1) }
    }

    private var settingsName: String { SongQuality.name(quality).ifEmpty(quality) }

    private func summary(_ options: [PrepOption]?, _ open: Bool) -> String {
        let p = prep.pick(track)
        guard let options else {
            return open ? "Checking every quality\u{2026}" : p.isEmpty ? "Open to see every quality" : "Picked; open to see every quality"
        }
        func label(_ id: String) -> String { options.first { $0.id == id }?.label ?? id }
        return "Plays: " + (p.play.isEmpty ? "Settings (\(settingsName))" : label(p.play))
            + "  \u{B7}  Keeps: " + (p.save.isEmpty ? "nothing chosen" : label(p.save))
    }

    private func grid(_ options: [PrepOption]) -> some View {
        let p = prep.pick(track)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                OmpText("Quality", size: 11, color: Omp.t3).frame(maxWidth: .infinity, alignment: .leading)
                OmpText("Play", size: 11, color: Omp.t3).frame(width: 48)
                OmpText("Keep", size: 11, color: Omp.t3).frame(width: 48)
            }
            // Follow Settings / keep nothing: the picks cleared.
            line("Settings", "Plays at \(settingsName), the global quality", false,
                 mark(p.play.isEmpty, true) { vm.setPrep(track, play: "") },
                 mark(p.save.isEmpty, true) { vm.setPrep(track, save: "") })
            ForEach(options) { o in
                if o.id == options.first(where: { $0.group == o.group })?.id {
                    OmpText(["server": "Jukebox server", "phone": "On this phone", "service": "Services"][o.group] ?? o.group,
                            size: 11, color: Omp.t3)
                        .padding(.top, 8)
                }
                line(o.label, detail(o), !o.whyPlay.isEmpty && !o.whySave.isEmpty,
                     mark(p.play == o.id, o.whyPlay.isEmpty) { vm.setPrep(track, play: o.id) },
                     mark(p.save == o.id, o.whySave.isEmpty) { vm.setPrep(track, save: o.id) })
            }
        }
        .padding(.top, 4)
    }

    private func detail(_ o: PrepOption) -> String {
        var why = ""
        if !o.whyPlay.isEmpty && !o.whySave.isEmpty {
            why = o.whyPlay
        } else if !o.whyPlay.isEmpty {
            why = "Play: " + o.whyPlay
        } else if !o.whySave.isEmpty {
            why = "Keep: " + o.whySave
        }
        return [o.detail, o.have && o.id != "phone" ? "on this phone" : "", why].filter { !$0.isEmpty }.joined(separator: "  \u{B7}  ")
    }

    private func line<A: View, B: View>(_ label: String, _ detail: String, _ off: Bool, _ play: A, _ keep: B) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                OmpText(label, size: 12.5, color: Omp.foreground, bold: true)
                if !detail.isEmpty { OmpText(detail, size: 11, color: Omp.t2, maxLines: 3) }
            }
            .opacity(off ? 0.5 : 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            play
            keep
        }
        .padding(.vertical, 2)
    }

    /** The desktop's ● / ○ pick. */
    private func mark(_ on: Bool, _ ok: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            OmpText(on ? "\u{25CF}" : "\u{25CB}", size: 16, color: on ? Omp.themeAccent : Omp.t2)
                .frame(width: 48, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!ok)
        .opacity(ok ? 1 : 0.3)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
