import SwiftUI

/** Where a song's row is: the queue and a playlist of our own add one action of their own. */
enum SongPlace {
    case list
    case queue(Int)
    case playlist(LibraryRow, Int)
}

/**
 * A song's menu, as the desktop's: Play, Library, Download and Share, each
 * opening its own list, then the song's artist and album and the one action
 * that belongs to where the row is.
 *
 * Every entry follows the song (Maro: "SMART, automatically, instead of just
 * STATIC"; SongMenuFacts holds the rules): a service shows only where the
 * song really is, looked up when the menu opens (SongLinks). Until that
 * answer is in, a quiet "Checking…" stands where those rows will be, after
 * every row already known, so nothing moves or goes under the finger.
 */
@MainActor
func trackMenu(_ track: Track, at place: SongPlace = .list, vm: MaroViewModel, present: @escaping (OmpDialog?) -> Void) -> OmpDialog {
    SongLinks.shared.look(track, vm: vm)
    return SongMenu(track: track, place: place, vm: vm, present: present).top()
}

@MainActor
private struct SongMenu {
    typealias Item = OmpDialog.Item
    let track: Track
    let place: SongPlace
    let vm: MaroViewModel
    let present: (OmpDialog?) -> Void

    /** A live list: built again from the song's facts each time they change. */
    private func menu(_ build: @escaping (SongMenuFacts) -> [Item]) -> OmpDialog {
        .songMenu(track: track, vm: vm) { build(vm.menuFacts(track)) }
    }

    /** A row that opens another list of this menu. */
    private func sub(_ icon: Glyph, _ label: String, _ next: @escaping @MainActor () -> OmpDialog) -> Item {
        Item(icon: icon, label: label, closes: false, opens: true) { present(next()) }
    }

    private func back(_ to: @escaping @MainActor () -> OmpDialog) -> Item {
        Item(icon: nil, label: "\u{2039}  Back", closes: false, tint: Omp.t2) { present(to()) }
    }

    /** The quiet row standing in for what the lookup has not answered yet. */
    private var checking: Item { .section("Checking\u{2026}") }

    /** A service's row: its logo, its name. */
    private func service(_ key: String, _ action: @escaping () -> Void) -> Item {
        let s = SongLinks.service(key)
        return Item(icon: s?.glyph ?? .link, label: s?.label ?? Omp.sourceLabel(key), logo: key, action: action)
    }

    func top() -> OmpDialog {
        menu { f in
            var items = [
                sub(.playSmall, "Play", play),
                sub(.heart, "Library", library),
                sub(.download, "Download", download),
                sub(.link, "Share", share),
            ]
            // Only when the song names them.
            if f.artist {
                let several = track.artistNames.count > 1
                items.append(Item(icon: .user, label: several ? "Go to artists" : "Go to artist", closes: !several) {
                    openArtists(of: track, vm: vm, present: present)
                })
            }
            if f.album { items.append(Item(icon: .disc, label: "Go to album") { vm.openAlbum(of: track) }) }
            // The way in when no lyrics were found: the Lyrics tab is hidden then.
            if vm.state.displayState().track?.sameAs(track) == true {
                items.append(Item(icon: .edit, label: "Change lyrics") { vm.openLyricsPage(track) })
            }
            switch place {
            case .queue(let i):
                items.append(Item(icon: .close, label: "Remove from queue", tint: Omp.danger) { vm.removeQueueIndex(i) })
            case .playlist(let row, let i) where row.source == "local":
                items.append(Item(icon: .close, label: "Remove from playlist", tint: Omp.danger) { vm.removeFromPlaylist(row, i, track) })
            default:
                break
            }
            return items
        }
    }

    private func play() -> OmpDialog {
        menu { f in
            var items = [back(top)]
            switch f.playNext {
            case .add: items.append(Item(icon: .next, label: "Play next") { vm.queueNext(track) })
            // Already queued further down: it moves up, never a second copy.
            case .move: items.append(Item(icon: .next, label: "Move to play next") { vm.queueNext(track) })
            case .hidden: break
            }
            if f.addToQueue { items.append(Item(icon: .addQueue, label: "Add to queue") { vm.addToQueue(track) }) }
            // Radio needs a YouTube copy (or Spotify's own song): known only
            // once the lookup is in, so the rest waits with it.
            guard let radio = f.radio else { return items + [checking] }
            // Songs like this one: Spotify's radio for a Spotify song, YouTube Music's otherwise.
            if radio { items.append(Item(icon: .radio, label: "Start radio") { vm.startRadio(track) }) }
            let services = f.found(SongLinks.services.filter(\.plays).map(\.key)) ?? []
            let jukebox = vm.onServer(track)
            if jukebox || !services.isEmpty { items.append(.section("Play on")) }
            // Jukebox only for a song the server already stores.
            if jukebox { items.append(Item(icon: .pixelNote, label: "Jukebox", logo: "jukebox") { vm.playOn(track, "jukebox") }) }
            for key in services { items.append(service(key) { vm.playOn(track, key) }) }
            return items
        }
    }

    private func library() -> OmpDialog {
        menu { f in
            var items = [
                back(top),
                // Unlike asks first: the menu gives way to the Yes / No question.
                Item(icon: .heart, label: f.liked ? "Remove from Liked" : "Like", closes: !f.liked) {
                    if f.liked {
                        present(.unlike(title: track.title, onYes: { vm.likeTrack(track) }))
                    } else {
                        vm.likeTrack(track)
                    }
                },
                sub(.plus, "Add to playlist", playlists),
            ]
            // The alarm rings on the account's Hourglass devices.
            if f.signedIn { items.append(Item(icon: .bell, label: "Set as alarm") { vm.setAsAlarm(track) }) }
            // A cover that is wrong, broken or blurry: thrown away and fetched again.
            if f.fixingArt {
                items.append(Item(icon: .refresh, label: "Fixing artwork\u{2026}", closes: false, tint: Omp.t3) {})
            } else if f.art {
                items.append(Item(icon: .refresh, label: "Fix artwork") { vm.fixArtwork(track) })
            }
            return items
        }
    }

    private func playlists() -> OmpDialog {
        menu { _ in
            let mine = vm.state.playlists.filter { $0.source == "local" }
            var items = [back(library)]
            if mine.isEmpty { items.append(.section("No playlists yet.")) }
            for p in mine {
                items.append(Item(icon: nil, label: "\(p.name)  (\(vm.state.countFor(p)))") { vm.addToPlaylist(p, track) })
            }
            items.append(Item(icon: .plus, label: "New playlist\u{2026}", closes: false, tint: Omp.soft) {
                present(.name(title: "New playlist", placeholder: "Playlist name\u{2026}", confirm: "Create", initial: "") {
                    vm.createPlaylist($0, from: track)
                })
            })
            return items
        }
    }

    private func download() -> OmpDialog {
        menu { f in
            var items = [back(top)]
            if f.onPhone {
                items.append(Item(icon: .clear, label: "Remove download") { vm.removeDownload(track) })
            } else {
                items.append(Item(icon: .download, label: "Save offline") { vm.saveOffline(track) })
            }
            // A choice only when there is one: the qualities come from a
            // YouTube copy; SoundCloud has the one it streams.
            switch f.quality {
            case .none:
                items.append(checking)
            case .some(true):
                let cur = vm.storedLabel(track)
                items.append(sub(.download, cur.isEmpty ? "Quality" : "Quality  \u{B7}  " + cur) {
                    .songQuality(track: track, vm: vm, back: back(download), present: present)
                })
            case .some(false):
                break
            }
            return items
        }
    }

    private func share() -> OmpDialog {
        menu { f in
            // Jukebox's own link and the song's own page always; then, in the
            // one order, only the services that really have it.
            var items = [back(top), Item.section("Copy a link")]
            items.append(Item(icon: .pixelNote, label: "Jukebox", logo: "jukebox") { vm.copyJukeboxLink(track) })
            items.append(Item(icon: .link, label: "Copy link") { vm.copySongLink(track) })
            let all = SongLinks.services.map(\.key)
            guard let found = f.found(all) else { return items + [checking] }
            for key in found { items.append(service(key) { vm.copyLink(track, on: key) }) }
            items.append(.section(found.isEmpty ? "Not found on any service" : "Open in"))
            for key in found { items.append(service(key) { vm.openIn(track, key) }) }
            return items
        }
    }
}
