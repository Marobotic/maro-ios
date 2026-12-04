import PhotosUI
import SwiftUI
import UIKit

/**
 * The profile pages (plans/profiles.md, "What each app shows"): full pages
 * over the app, each with Back top-left; Back or Esc goes down one page,
 * to where the person came from. Square corners everywhere, the pictures too;
 * only the app's own tokens and widgets.
 */
struct ProfileLayer: View {
    @ObservedObject var profiles: Profiles
    @ObservedObject var vm: MaroViewModel

    var body: some View {
        if let top = profiles.stack.last {
            Group {
                switch top {
                case .person(let id): ProfilePage(id: id, profiles: profiles, vm: vm, together: vm.together)
                case .edit: EditProfilePage(profiles: profiles)
                case .crop: CropPage(profiles: profiles)
                case .playlist: ProfileListPage(profiles: profiles, vm: vm)
                }
            }
            .id(profiles.stack.count)
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Omp.page.ignoresSafeArea())
            .overlay(alignment: .bottom) { Toast(state: vm.state, vm: vm) }
            .focusable()
            .onKeyPress(.escape) {
                profiles.back()
                return .handled
            }
            .transition(.opacity)
        }
    }
}

/** A person's picture in the top bar (or the letters): a tap opens your profile. */
struct MyPictureButton: View {
    @ObservedObject var profiles: Profiles
    let email: String

    var body: some View {
        let me = profiles.me?.person ?? Person(id: profiles.myId, name: email.split(separator: "@").first.map(String.init) ?? "")
        Button { profiles.openMine() } label: {
            Pfp(person: me, size: 24)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle(scale: 0.9))
        .accessibilityLabel("Your profile")
    }
}

// -- someone's profile, or your own ------------------------------------------------

private struct ProfilePage: View {
    @Environment(\.presentDialog) private var present
    let id: String
    @ObservedObject var profiles: Profiles
    @ObservedObject var vm: MaroViewModel
    @ObservedObject var together: Together

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsTop(title: "Profile", onBack: { profiles.back() })
            if let p = profiles.profile(id) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ProfileHeader(profile: p)
                        actions(p).padding(.top, 14)
                        if p.you { privacy(p) }
                        listening(p)
                        playlists(p)
                        if p.you { friends }
                    }
                    .padding(.bottom, 56)
                }
                .scrollIndicators(.hidden)
                .refreshable { await profiles.load(id) }
            } else if let error = profiles.failed[id] {
                VStack(spacing: 12) {
                    OmpText(error, size: Omp.TypeSize.secondary, color: Omp.danger, maxLines: 3, align: .center)
                    MButton("Try again") { Task { await profiles.load(id) } }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
            } else {
                OmpSpinner(size: 16).frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
    }

    // -- the one action, by how you stand with them --------------------------------

    @ViewBuilder private func actions(_ p: Profile) -> some View {
        let pid = p.person.id
        HStack(spacing: 8) {
            switch p.relation {
            case "you":
                MButton("Edit profile", icon: .edit) { profiles.openEdit() }
            case "friend":
                MButton("Friends \u{2713}") {
                    present(.menu(title: p.person.name, items: [
                        OmpDialog.Item(icon: .trash, label: "Unfriend", closes: false, tint: Omp.danger) {
                            present(.confirm(message: "Remove \(p.person.name) from your friends?", confirm: "Unfriend") {
                                Task { await profiles.relate("remove", p) }
                            })
                        },
                    ]))
                }
            case "requested":
                MButton("Requested", kind: .ghost, enabled: !together.isBusy("x:" + pid)) {
                    present(.confirm(message: "Take back your friend request to \(p.person.name)?", confirm: "Take back") {
                        Task { await profiles.relate("remove", p) }
                    })
                }
            case "incoming":
                MButton("Accept", kind: .primary, enabled: !together.isBusy("a:" + pid)) { Task { await profiles.relate("accept", p) } }
                MButton("Decline", kind: .ghost, enabled: !together.isBusy("d:" + pid)) { Task { await profiles.relate("decline", p) } }
            default:
                MButton("Add friend", icon: .plus, kind: .primary, enabled: !together.isBusy("r:" + pid)) {
                    Task { await profiles.relate("request", p) }
                }
            }
            Spacer(minLength: 0)
        }
    }

    // -- your own: what the page shows ---------------------------------------------

    @ViewBuilder private func privacy(_ p: Profile) -> some View {
        SettingsHead(label: "Privacy")
        ProfileSwitch(label: "Show my playlists on my profile", on: p.showPlaylists) { profiles.setShow("show_playlists", $0) }
        ProfileSwitch(label: "Show how many songs I like", on: p.showLiked) { profiles.setShow("show_liked", $0) }
    }

    // -- what they play now ------------------------------------------------------

    @ViewBuilder private func listening(_ p: Profile) -> some View {
        if let l = p.listening, let t = l.track, !t.title.isEmpty {
            SettingsHead(label: "Listening now")
            HStack(spacing: 10) {
                CoverArt(track: t, icon: Omp.sourceGlyph(t.source), size: Omp.rowArt)
                VStack(alignment: .leading, spacing: 3) {
                    OmpText(t.title, size: Omp.TypeSize.body, color: Omp.foreground, bold: true)
                    OmpText(t.artist.ifBlank(l.playing ? "Playing" : "Paused"), size: Omp.TypeSize.secondary, color: Omp.t2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if l.playing { EqBars() }
                if !p.you && l.joinable && l.jamCode != together.jam?.id {
                    MButton("Join", kind: .primary, enabled: !together.isBusy("fj:" + p.person.id)) { Task { await profiles.join(p) } }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(Omp.row)
            .overlay(Rectangle().strokeBorder(Omp.line, lineWidth: 1))
        }
    }

    // -- their shown playlists (yours: all of them) -----------------------------------

    @ViewBuilder private func playlists(_ p: Profile) -> some View {
        if let lists = p.playlists {
            SettingsHead(label: "Playlists")
            if lists.isEmpty {
                OmpText(p.you ? "No playlists on your account yet." : "No playlists yet.", size: Omp.TypeSize.secondary, color: Omp.t3)
                    .padding(.vertical, 8)
            }
            ForEach(lists) { pl in
                Button { profiles.openList(owner: p.person.id, ownerName: p.person.name, pl) } label: {
                    HStack(spacing: 10) {
                        PlaylistCover(row: pl.row, size: Omp.rowArt)
                            .frame(width: Omp.rowArt, height: Omp.rowArt)
                        VStack(alignment: .leading, spacing: 3) {
                            OmpText(pl.name.ifBlank("Playlist"), size: Omp.TypeSize.body, color: Omp.foreground, bold: true)
                            OmpText("\(pl.count) \(pl.count == 1 ? "track" : "tracks")", size: Omp.TypeSize.secondary, color: Omp.t2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Icon(.chevronRight, size: 14, color: Omp.t3)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                    .background(Omp.row)
                    .overlay(Rectangle().strokeBorder(Omp.line, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle(scale: 0.98))
            }
        }
    }

    // -- your friends: a tap opens theirs --------------------------------------------

    @ViewBuilder private var friends: some View {
        if !together.friends.isEmpty {
            SettingsHead(label: "Friends")
            ForEach(together.friends) { f in
                Button { profiles.open(f.id) } label: {
                    HStack(spacing: 10) {
                        Pfp(person: f.person)
                        VStack(alignment: .leading, spacing: 3) {
                            OmpText(f.person.name, size: Omp.TypeSize.body, color: Omp.foreground, bold: true)
                            if !f.person.username.isEmpty {
                                OmpText("@" + f.person.username, size: Omp.TypeSize.secondary, color: Omp.t3)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Icon(.chevronRight, size: 14, color: Omp.t3)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .background(Omp.row)
                    .overlay(Rectangle().strokeBorder(Omp.line, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle(scale: 0.98))
            }
        }
    }
}

/** The header: the square picture at 64 pt (the 128 px copy at 2x, the 256 px original at 3x), the name, @username, "N friends · N liked". */
private struct ProfileHeader: View {
    let profile: Profile

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Pfp(person: profile.person, size: 64)
            VStack(alignment: .leading, spacing: 3) {
                OmpText(profile.person.name.ifBlank(profile.person.username.ifBlank("Someone")), size: Omp.TypeSize.heading,
                        color: Omp.foreground, bold: true, maxLines: 2)
                if !profile.person.username.isEmpty {
                    OmpText("@" + profile.person.username, size: Omp.TypeSize.secondary, color: Omp.t3)
                }
                if !profile.countsLine.isEmpty {
                    OmpText(profile.countsLine, size: Omp.TypeSize.meta, color: Omp.t2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/** A switch row in the Settings look. */
private struct ProfileSwitch: View {
    let label: String
    let on: Bool
    let onChange: (Bool) -> Void

    var body: some View {
        Button { onChange(!on) } label: {
            HStack(spacing: 10) {
                OmpText(label, size: 12, color: Omp.foreground, maxLines: 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                SquareSwitch(on: on)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(Omp.row)
            .overlay(Rectangle().strokeBorder(Omp.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// -- Edit profile -------------------------------------------------------------------

/**
 * Your picture with Change picture (the photo library, then the square crop)
 * and Remove picture; the Name (nickname, 40 at most, with a counter) and
 * the Username ("username taken" under it). Save and Cancel.
 */
private struct EditProfilePage: View {
    @Environment(\.presentDialog) private var present
    @ObservedObject var profiles: Profiles
    @State private var picked: PhotosPickerItem?

    static let nicknameMax = 40

    var body: some View {
        let me = profiles.me
        let nickname = profiles.draftNickname
        VStack(alignment: .leading, spacing: 0) {
            SettingsTop(title: "Edit profile", onBack: { profiles.back() })
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 14) {
                        Pfp(person: me?.person ?? Person(), size: 64)
                        VStack(alignment: .leading, spacing: 8) {
                            PhotosPicker(selection: $picked, matching: .images, photoLibrary: .shared()) {
                                ButtonLook(label: "Change picture")
                            }
                            .disabled(profiles.uploading)
                            if !(me?.person.avatar ?? "").isEmpty {
                                MButton("Remove picture", kind: .danger, enabled: !profiles.uploading) {
                                    present(.confirm(message: "Remove your picture? Everyone sees your letters instead.", confirm: "Remove") {
                                        Task { await profiles.removePicture() }
                                    })
                                }
                            }
                        }
                        Spacer(minLength: 0)
                        if profiles.uploading { OmpSpinner(size: 14) }
                    }
                    SettingsHead(label: "Name")
                    OmpTextField(text: $profiles.draftNickname, placeholder: me.map { "Shown as \($0.person.name)" } ?? "Your name")
                    HStack {
                        OmpText("Everyone sees this name. Empty: your username.", size: Omp.TypeSize.meta, color: Omp.t3, maxLines: 2)
                        Spacer(minLength: 8)
                        OmpText("\(nickname.count)/\(Self.nicknameMax)", size: Omp.TypeSize.meta,
                                color: nickname.count > Self.nicknameMax ? Omp.danger : Omp.t3)
                    }
                    .padding(.top, 6)
                    SettingsHead(label: "Username")
                    OmpTextField(text: $profiles.draftUsername, placeholder: "3-30 letters, digits, . _ -")
                    if !profiles.usernameError.isEmpty {
                        OmpText(profiles.usernameError, size: Omp.TypeSize.meta, color: Omp.danger, maxLines: 2).padding(.top, 6)
                    }
                    HStack(spacing: 8) {
                        MButton("Save", kind: .primary, enabled: !profiles.saving && me != nil && nickname.count <= Self.nicknameMax) {
                            Task { if await profiles.save(nickname: profiles.draftNickname, username: profiles.draftUsername) { profiles.back() } }
                        }
                        MButton("Cancel", kind: .ghost) { profiles.back() }
                        if profiles.saving { OmpSpinner(size: 14) }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 24)
                }
                .padding(.bottom, 56)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
        .onChange(of: profiles.draftNickname) { _, v in
            if v.count > Self.nicknameMax { profiles.draftNickname = String(v.prefix(Self.nicknameMax)) }
        }
        .onChange(of: profiles.draftUsername) { _, _ in if !profiles.usernameError.isEmpty { profiles.usernameError = "" } }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            Task {
                let data = try? await item.loadTransferable(type: Data.self)
                picked = nil
                if let data { profiles.pick(data) }
            }
        }
    }

}

/** MButton's normal look for a label that isn't a Button itself (the photo picker's). */
private struct ButtonLook: View {
    let label: String

    var body: some View {
        OmpText(label, size: Omp.TypeSize.body, color: Omp.foreground, bold: true)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(Omp.raise)
            .overlay(Rectangle().strokeBorder(Omp.edge, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

// -- the square crop -----------------------------------------------------------------

/**
 * The picked photo behind a square: drag to move it, pinch to zoom; the
 * square is what everyone sees. The photo is upright already (its rotation
 * applied), and the crop goes as fractions of it.
 */
private struct CropPage: View {
    @ObservedObject var profiles: Profiles
    @State private var offset: CGSize = .zero
    @State private var zoom: CGFloat = 1
    @GestureState private var drag: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsTop(title: "Crop picture", onBack: { profiles.back() })
            GeometryReader { geo in
                let box = max(120, min(geo.size.width, geo.size.height - 120, 420))
                VStack(spacing: 16) {
                    if let image = profiles.cropSource {
                        let z = min(max(zoom * pinch, 1), CropMath.maxZoom)
                        let o = CropMath.clamp(CGSize(width: offset.width + drag.width, height: offset.height + drag.height),
                                               image: image.size, box: box, zoom: z)
                        let d = CropMath.drawn(image.size, box: box, zoom: z)
                        Image(uiImage: image)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: d.width, height: d.height)
                            .offset(o)
                            .frame(width: box, height: box)
                            .clipped()
                            .overlay(Rectangle().strokeBorder(Omp.foreground.opacity(0.8), lineWidth: 1))
                            .contentShape(Rectangle())
                            .gesture(moveAndZoom(image.size, box: box))
                        OmpText("Drag to move, pinch to zoom", size: Omp.TypeSize.meta, color: Omp.t3)
                        HStack(spacing: 8) {
                            MButton("Use picture", kind: .primary, enabled: !profiles.uploading) {
                                Task { await profiles.upload(offset: offset, box: box, zoom: zoom) }
                            }
                            MButton("Cancel", kind: .ghost) { profiles.back() }
                            if profiles.uploading { OmpSpinner(size: 14) }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
    }

    /** Drag moves the photo, a pinch zooms it; both kept so the square stays covered. */
    private func moveAndZoom(_ size: CGSize, box: CGFloat) -> some Gesture {
        let move = DragGesture()
            .updating($drag) { v, s, _ in s = v.translation }
            .onEnded { v in
                let moved = CGSize(width: offset.width + v.translation.width, height: offset.height + v.translation.height)
                offset = CropMath.clamp(moved, image: size, box: box, zoom: zoom)
            }
        let scale = MagnifyGesture()
            .updating($pinch) { v, s, _ in s = v.magnification }
            .onEnded { v in
                zoom = min(max(zoom * v.magnification, 1), CropMath.maxZoom)
                offset = CropMath.clamp(offset, image: size, box: box, zoom: zoom)
            }
        return move.simultaneously(with: scale)
    }
}

// -- one of their playlists ----------------------------------------------------------

/** Read-only, as a normal playlist page: Play, Shuffle and Add to queue, then the songs. */
private struct ProfileListPage: View {
    @ObservedObject var profiles: Profiles
    @ObservedObject var vm: MaroViewModel

    var body: some View {
        if let list = profiles.list {
            let tracks = list.tracks
            let name = list.card.name.ifBlank("Playlist")
            VStack(spacing: 0) {
                PageHeader(
                    backLabel: "Back",
                    kind: "Playlist",
                    name: name,
                    canPlay: !tracks.isEmpty,
                    onBack: { profiles.back() },
                    onPlay: { if let first = tracks.first { vm.playTrack(first, context: tracks, name: name, index: 0) } },
                    onShuffle: { playShuffled(tracks, name: name, vm: vm) },
                    onQueue: { vm.addAllToQueue(tracks) },
                    cover: { PlaylistCover(row: list.card.row, size: 64, tracks: tracks) },
                    meta: {
                        let n = list.loading ? list.card.count : tracks.count
                        PageMeta("\(n) \(n == 1 ? "track" : "tracks")" + (list.ownerName.isEmpty ? "" : " \u{B7} " + list.ownerName))
                    }
                )
                if list.loading {
                    LoadingNote()
                } else if !list.error.isEmpty {
                    OmpText(list.error, size: 12, color: Omp.urgent, maxLines: 3)
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if tracks.isEmpty {
                    EmptyNote(message: "This playlist is empty.", boxed: true).padding(.horizontal, 6)
                } else {
                    TrackList(tracks: tracks, state: vm.state, vm: vm) { index, track in
                        vm.playTrack(track, context: tracks, name: name, index: index)
                    }
                    .padding(.horizontal, 6)
                }
            }
            .padding(.top, 12)
        }
    }
}
