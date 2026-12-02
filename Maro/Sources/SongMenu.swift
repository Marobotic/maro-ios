import SwiftUI

/** Where a song's row is: the queue and a playlist of our own add one action of their own. */
enum SongPlace {
    case list
    case queue(Int)
    case playlist(LibraryRow, Int)
}

/**
 * A song's menu, as the desktop's: Play, Library, Download and Share, each
 * opening its own list, then the one action that belongs to where the row is.
 * Artist and album open from the row itself, so they are not in here.
 */
@MainActor
func trackMenu(_ track: Track, at place: SongPlace = .list, vm: MaroViewModel, present: @escaping (OmpDialog?) -> Void) -> OmpDialog {
    SongMenu(track: track, place: place, vm: vm, present: present).top()
}

@MainActor
private struct SongMenu {
    typealias Item = OmpDialog.Item
    let track: Track
    let place: SongPlace
    let vm: MaroViewModel
    let present: (OmpDialog?) -> Void

    private func menu(_ items: [Item]) -> OmpDialog { .songMenu(track: track, items: items) }

    /** A row that opens another list of this menu. */
    private func sub(_ icon: Glyph, _ label: String, _ next: @escaping @MainActor () -> OmpDialog) -> Item {
        Item(icon: icon, label: label, closes: false, opens: true) { present(next()) }
    }

    private func back(_ to: @escaping @MainActor () -> OmpDialog) -> Item {
        Item(icon: nil, label: "\u{2039}  Back", closes: false, tint: Omp.t2) { present(to()) }
    }

    func top() -> OmpDialog {
        var items = [
            sub(.playSmall, "Play", play),
            sub(.heart, "Library", library),
            sub(.download, "Download", download),
            sub(.link, "Share", share),
        ]
        switch place {
        case .queue(let i):
            items.append(Item(icon: .close, label: "Remove from queue", tint: Omp.danger) { vm.removeQueueIndex(i) })
        case .playlist(let row, let i) where row.source == "local":
            items.append(Item(icon: .close, label: "Remove from playlist", tint: Omp.danger) { vm.removeFromPlaylist(row, i, track) })
        default:
            break
        }
        return menu(items)
    }

    private func play() -> OmpDialog {
        var items = [
            back(top),
            Item(icon: .next, label: "Play next") { vm.queueNext(track) },
            // Songs like this one: Spotify's radio for a Spotify song, YouTube Music's otherwise.
            Item(icon: .radio, label: "Start radio") { vm.startRadio(track) },
        ]
        // Only for a song that is not queued yet; "Play next" moves one that is.
        if !vm.isQueued(track) { items.append(Item(icon: .addQueue, label: "Add to queue") { vm.addToQueue(track) }) }
        items.append(.section("Play on"))
        // Jukebox only for a song the server already stores.
        if vm.onServer(track) { items.append(Item(icon: .pixelNote, label: "Jukebox", logo: "jukebox") { vm.playOn(track, "jukebox") }) }
        items += [
            Item(icon: .ytm, label: "YouTube Music", logo: "ytm") { vm.playOn(track, "ytm") },
            Item(icon: .spotify, label: "Spotify", logo: "spotify") { vm.playOn(track, "spotify") },
            Item(icon: .sc, label: "SoundCloud", logo: "sc") { vm.playOn(track, "sc") },
        ]
        return menu(items)
    }

    private func library() -> OmpDialog {
        let liked = vm.state.isLiked(track)
        return menu([
            back(top),
            // Unlike asks first: the menu gives way to the Yes / No question.
            Item(icon: .heart, label: liked ? "Remove from Liked" : "Like", closes: !liked) {
                if liked {
                    present(.unlike(title: track.title, onYes: { vm.likeTrack(track) }))
                } else {
                    vm.likeTrack(track)
                }
            },
            sub(.plus, "Add to playlist", playlists),
            Item(icon: .bell, label: "Set as alarm") { vm.setAsAlarm(track) },
            // A cover that is wrong, broken or blurry: thrown away and fetched again.
            Item(icon: .refresh, label: "Fix artwork") { vm.fixArtwork(track) },
        ])
    }

    private func playlists() -> OmpDialog {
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
        return menu(items)
    }

    private func download() -> OmpDialog {
        var items = [back(top)]
        if vm.isDownloaded(track) {
            items.append(Item(icon: .clear, label: "Remove download") { vm.removeDownload(track) })
        } else {
            items.append(Item(icon: .download, label: "Save offline") { vm.saveOffline(track) })
        }
        // SoundCloud has one quality: nothing to choose.
        if track.source != "sc" {
            let cur = vm.storedLabel(track)
            items.append(sub(.download, cur.isEmpty ? "Quality" : "Quality  \u{B7}  " + cur) {
                .songQuality(track: track, vm: vm, back: back(download), present: present)
            })
        }
        return menu(items)
    }

    private func share() -> OmpDialog {
        // Every list in one order: Jukebox, YouTube, Spotify, SoundCloud.
        let services: [(Glyph, String, String)] = [
            (.ytm, "YouTube Music", "ytm"), (.ytm, "YouTube", "youtube"), (.spotify, "Spotify", "spotify"), (.sc, "SoundCloud", "sc"),
        ]
        var items = [back(top), Item.section("Copy a link")]
        items.append(Item(icon: .pixelNote, label: "Jukebox", logo: "jukebox") { vm.copyJukeboxLink(track) })
        for (icon, label, key) in services {
            items.append(Item(icon: icon, label: label, logo: key) { vm.copyLink(track, on: key) })
        }
        items.append(Item(icon: .link, label: "Copy link") { vm.copySongLink(track) })
        items.append(.section("Open in"))
        for (icon, label, key) in services {
            items.append(Item(icon: icon, label: label, logo: key) { vm.openIn(track, key) })
        }
        return menu(items)
    }
}
