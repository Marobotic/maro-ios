import SwiftUI

/**
 * One service the song menu can name: Share > Copy a link / Open in, and Play
 * on when this app can play from it. Apple Music and Anghami come in as one
 * entry each in `SongLinks.services`.
 */
struct SongService {
    let key: String
    let label: String
    let glyph: Glyph
    /** Has a "Play on" entry. */
    let plays: Bool
    /** The song's own page there, "" when there is no real match. Never a search link. */
    let find: @MainActor (Track, MaroViewModel) async -> String
}

/**
 * Where one song really is, service by service, for the song menu (Maro: "only
 * the services where this song is actually AVAILABLE"). Looked up when the
 * menu opens - every service at once, the way Share already resolved links -
 * and kept per song for the session. The menu shows "Checking…" until the
 * whole answer is in, so no list loses rows under the finger.
 */
@MainActor
final class SongLinks: ObservableObject {
    static let shared = SongLinks()

    /**
     * Every service in the one order: YouTube, Spotify, SoundCloud, Apple
     * Music, Anghami. Apple Music and Anghami are never played from (their
     * audio is DRM; their songs play as the YouTube twin), so no Play on.
     */
    static let services: [SongService] = [
        SongService(key: "ytm", label: "YouTube Music", glyph: .ytm, plays: true) { t, vm in
            let id = await vm.youtubeTwin(t)
            return id.isEmpty ? "" : "https://music.youtube.com/watch?v=" + id
        },
        SongService(key: "youtube", label: "YouTube", glyph: .ytm, plays: false) { t, vm in
            let id = await vm.youtubeTwin(t)
            return id.isEmpty ? "" : "https://www.youtube.com/watch?v=" + id
        },
        SongService(key: "spotify", label: "Spotify", glyph: .spotify, plays: true) { t, vm in
            let id = await vm.spotifyTwin(t)
            return id.isEmpty ? "" : "https://open.spotify.com/track/" + id
        },
        SongService(key: "sc", label: "SoundCloud", glyph: .sc, plays: true) { t, _ in
            var id = t.source == "sc" ? t.id : ""
            if id.isEmpty, let match = await SoundCloud.shared.equivalent(of: t, loose: false) { id = match.id }
            if id.isEmpty { return "" }
            return await SoundCloud.shared.pageUrl(id)
        },
        SongService(key: "am", label: "Apple Music", glyph: .note, plays: false) { t, vm in await vm.webTwin(t, "am") },
        SongService(key: "ang", label: "Anghami", glyph: .note, plays: false) { t, vm in await vm.webTwin(t, "ang") },
    ]

    static func service(_ key: String) -> SongService? { services.first { $0.key == key } }

    /** "source:id" -> service key -> its page, once the whole lookup is in. */
    @Published private(set) var found: [String: [String: String]] = [:]
    private var running = Set<String>()

    static func key(_ t: Track) -> String { t.source + ":" + t.id }

    /** This song's pages by service; nil while still looking. */
    func links(_ t: Track) -> [String: String]? { found[Self.key(t)] }

    /** Look the song up, once per session; the menu redraws when it is in. */
    func look(_ t: Track, vm: MaroViewModel) {
        let key = Self.key(t)
        if t.id.isEmpty || found[key] != nil || running.contains(key) { return }
        running.insert(key)
        Task { @MainActor in
            // All at once; the slowest one is given up on after 8 s, as not there.
            let asks = Self.services.map { s in (s.key, Task { @MainActor in await s.find(t, vm) }) }
            let deadline = Date().addingTimeInterval(8)
            var out: [String: String] = [:]
            for (service, ask) in asks {
                let url = await Self.within(max(0, deadline.timeIntervalSinceNow), ask)
                if url.hasPrefix("https://") { out[service] = url }
            }
            found[key] = out
            running.remove(key)
        }
    }

    /** The task's answer, or "" once `seconds` have passed. */
    private static func within(_ seconds: Double, _ ask: Task<String, Never>) async -> String {
        let box = Once()
        return await withCheckedContinuation { (k: CheckedContinuation<String, Never>) in
            Task { @MainActor in
                let value = await ask.value
                box.finish(k, value)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                box.finish(k, "")
            }
        }
    }

    @MainActor private final class Once {
        private var done = false
        func finish(_ k: CheckedContinuation<String, Never>, _ value: String) {
            if done { return }
            done = true
            k.resume(returning: value)
        }
    }
}
