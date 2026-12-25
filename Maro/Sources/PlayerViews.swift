import SwiftUI
import UIKit

/**
 * The player tile. On a phone it starts as one slim bar (cover, title, the
 * white play square, next, and an arrow) that opens into the full player;
 * the choice is remembered. Wide, it is always the full player.
 */
struct PlayerTile: View {
    let state: UiState
    @ObservedObject var vm: MaroViewModel
    let mini: Bool
    /** Room kept clear inside the tile for the home indicator over it. */
    var homeBar: CGFloat = 0
    /** nil: no arrow (the wide layout keeps the full player). */
    var toggle: (() -> Void)? = nil

    var body: some View {
        let tint = state.track.map { Omp.sourceColor($0.source) } ?? Omp.themeAccent
        VStack(spacing: 0) {
            // "Listening together with Name" while in a jam.
            TogetherLine(vm: vm, together: vm.together)
            if mini {
                MiniPlayer(state: state, vm: vm, expand: { toggle?() })
            } else {
                FullPlayer(state: state, vm: vm, collapse: toggle)
            }
        }
        .padding(.bottom, homeBar)
        .frame(maxWidth: .infinity)
        // The desktop's ambient: the song's colour glowing in from the top left.
        .background(
            GeometryReader { geo in
                RadialGradient(colors: [tint.opacity(0.27 * 0.72), tint.opacity(0)],
                               center: UnitPoint(x: 0.28, y: 0), startRadius: 0,
                               endRadius: max(geo.size.width, geo.size.height) * 0.75)
            }
        )
        .background(Omp.tile)
        .overlay(corners.strokeBorder(Omp.line, lineWidth: 1))
        .clipShape(corners)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { placed = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { _, f in placed = f }
            }
        )
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: mini)
    }

    @State private var placed: CGRect = .zero

    /// The bottom corners follow the screen's, the iPhone way: one radius,
    /// concentric with the display's corner (its radius minus the tile's
    /// distance from the edge), on Apple's continuous curve. Square screens stay square.
    private var corners: UnevenRoundedRectangle {
        let r = ScreenCorners.radius
        guard r > 0, placed != .zero else { return UnevenRoundedRectangle() }
        let screen = UIScreen.main.bounds
        let bottom = screen.maxY - placed.maxY
        func corner(_ side: CGFloat) -> CGFloat { max(r - max(side, bottom), r / 3) }
        return UnevenRoundedRectangle(bottomLeadingRadius: corner(placed.minX),
                                      bottomTrailingRadius: corner(screen.maxX - placed.maxX),
                                      style: .continuous)
    }
}

enum ScreenCorners {
    /// The display's corner radius in points (47.33 on an iPhone 13); 0 on a square screen.
    static let radius: CGFloat = {
        let screen = UIScreen.main
        guard screen.responds(to: Selector(("_displayCornerRadius"))) else { return 0 }
        return (screen.value(forKey: "_displayCornerRadius") as? CGFloat) ?? 0
    }()
}

/** The cover in the player: square, a 1 pt red border. */
private struct PlayerCover: View {
    let state: UiState
    let size: CGFloat

    var body: some View {
        let track = state.track
        CoverArt(track: track, icon: Omp.sourceGlyph(track?.source ?? ""), size: size - 2,
                 busy: track.map { state.artworkProgress[$0.artKey] != nil } ?? false)
            .padding(1)
            .overlay(Rectangle().strokeBorder(track.map { Omp.playingColor($0.source) } ?? Omp.foreground.opacity(0.4), lineWidth: 1))
            .id(track?.id ?? "")
            .transition(.scale(scale: 0.92).combined(with: .opacity))
    }
}

/**
 * The one play button, the same in every layout: a white circle with a black
 * glyph (the play triangle nudged right so it looks centred). The glyph scales
 * with the circle, and the tap target never drops under 44 pt.
 *
 * The circle is a filled shape, not `.background(Color)`: a plain colour
 * background runs on into the safe area, which stretched the mini player's
 * button down under the home indicator into a tall rectangle.
 */
struct PlayButton: View {
    let playing: Bool
    var diameter: CGFloat = 44
    var enabled = true
    let action: () -> Void

    var body: some View {
        let glyph = (diameter * 0.4).rounded()
        Button(action: action) {
            Icon(playing ? .pause : .play, size: glyph, color: .black)
                .offset(x: playing ? 0 : glyph * 0.07)
                .frame(width: diameter, height: diameter)
                .background(Circle().fill(Color.white))
                .frame(width: max(diameter, 44), height: max(diameter, 44))
                .contentShape(Circle())
        }
        .buttonStyle(PressStyle(scale: 0.92))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(playing ? "Pause" : "Play")
    }
}

private struct MiniPlayer: View {
    let state: UiState
    @ObservedObject var vm: MaroViewModel
    let expand: () -> Void

    var body: some View {
        let track = state.track
        HStack(spacing: 2) {
            HStack(spacing: 10) {
                PlayerCover(state: state, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    OmpText(track?.title.ifBlank("Nothing playing") ?? "Nothing playing", size: 13, color: Omp.foreground, bold: true)
                    if let track, !track.artist.isEmpty {
                        // Round 2 K: the artist and the album.
                        OmpText(track.artist + (track.album.isEmpty ? "" : " \u{B7} " + track.album), size: 11, color: Omp.sourceColor(track.source))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: expand)
            // Same circle as the full screen, smaller; every button a 44 pt target.
            PlayButton(playing: state.playing, diameter: 40, enabled: state.isCurrent || !state.queue.isEmpty) { vm.playPause() }
            TButton(.next, size: 18, box: 44, enabled: state.isCurrent) { vm.next() }
            TButton(.chevronUp, size: 18, box: 40, color: Omp.iconTint, action: expand)
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 8)
    }
}

/**
 * The bitrate of what is sounding, at this second of the song, as the device
 * making the sound measured it (UiState.audioRate); nothing until it has.
 * Coloured by how high it is (Omp.kbpsColor), the same scale everywhere.
 */
struct LiveBitrate: View {
    let state: UiState
    let separator: Bool
    // A copy of this song being saved on this phone at a chosen quality.
    @ObservedObject private var prep = SongPrep.shared
    @ObservedObject private var transfers = Transfers.shared

    var body: some View {
        if let kbps = state.audioRate?.kbps {
            OmpText((separator ? "  ·  " : "") + line(kbps), size: 10, color: Omp.kbpsColor(kbps), maxLines: 2)
        }
    }

    private func line(_ kbps: Int) -> String {
        // Both are about this phone's own playing, not a device it controls.
        guard state.playbackMode == .standalonePhone else { return "\(kbps) kbps" }
        let saving = state.track.flatMap { prep.saving[SongPrep.key($0)] }
        let text = saving.map { $0.failed.isEmpty ? prep.savingText($0, transfers.list) : "\($0.kbps) not saved" } ?? ""
        return SongQuality.bitrateLine(kbps, getting: state.gettingKbps, savingKbps: saving?.kbps ?? 0, saving: text)
    }
}

private struct FullPlayer: View {
    @Environment(\.openJam) private var openJam
    @Environment(\.presentDialog) private var present
    let state: UiState
    @ObservedObject var vm: MaroViewModel
    let collapse: (() -> Void)?

    var body: some View {
        let track = state.track
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                PlayerCover(state: state, size: 56)
                    .onTapGesture { if track != nil { openJam() } }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 3) {
                        OmpText(track?.title.ifBlank("Nothing playing") ?? "Nothing playing", size: 15, color: Omp.foreground, bold: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HeartButton(liked: state.isLiked(track), size: 18, box: 32, color: Omp.iconTint, enabled: track != nil, songTitle: track?.title ?? "") {
                            if let track { vm.likeTrack(track) }
                        }
                    }
                    if let track, !track.artist.isEmpty {
                        // The artist and the album open their pages.
                        HStack(spacing: 0) {
                            OmpText(track.artist, size: 11, color: Omp.sourceColor(track.source))
                                .layoutPriority(1)
                                .contentShape(Rectangle())
                                .onTapGesture { openArtists(of: track, vm: vm, present: present) }
                            if !track.album.isEmpty {
                                OmpText(" \u{B7} " + track.album, size: 11, color: Omp.t3)
                                    .contentShape(Rectangle())
                                    .onTapGesture { vm.openAlbum(of: track) }
                            }
                        }
                    }
                    if !state.loadingKey.isEmpty {
                        HStack(spacing: 5) {
                            OmpSpinner(size: 10, color: Omp.themeAccent)
                            OmpText(state.loadingStage.ifBlank("Loading…"), size: 10, color: Omp.themeAccent)
                        }
                    } else if let track {
                        HStack(spacing: 0) {
                            if !track.album.isEmpty {
                                OmpText(track.album, size: 10, color: Omp.t3)
                                    .contentShape(Rectangle())
                                    .onTapGesture { vm.openAlbum(of: track) }
                            }
                            LiveBitrate(state: state, separator: !track.album.isEmpty)
                        }
                    }
                }
                .padding(.trailing, collapse == nil ? 0 : 34)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // The desktop's order (0.5.0): volume above the buttons, the seek row under them.
            HStack(spacing: 10) {
                Button { vm.setVolume(state.volume > 0 ? 0 : 100) } label: {
                    Icon(state.volume <= 0 ? .volumeMute : state.volume < 50 ? .volumeLow : .volume, size: 16, color: Omp.iconTint)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle(scale: 0.9))
                VolumeSlider(fraction: Double(state.volume) / 100) { f in vm.setVolume(Int((f * 100).rounded())) }
                OmpText("\(state.volume)%", size: 11, color: Omp.t3)
                    .frame(width: 34, alignment: .trailing)
                // Listen together: start a jam, or open the one you are in.
                JamButton(vm: vm, together: vm.together)
                TButton(.expand, size: 15, box: 32, color: Omp.t3, enabled: track != nil) { openJam() }
            }
            TransportBar(state: state, vm: vm)
            SeekRow(state: state, vm: vm)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .overlay(alignment: .topTrailing) {
            if let collapse {
                TButton(.chevronDown, size: 18, box: 32, color: Omp.iconTint, action: collapse)
                    .padding(8)
            }
        }
    }
}

/**
 * The playhead on the waveform. It runs off the view model's progress on its
 * own clock via TimelineView, so nothing else on screen redraws while a song plays.
 */
private struct SeekRow: View {
    let state: UiState
    @ObservedObject var vm: MaroViewModel

    var body: some View {
        let progress = vm.progress
        TimelineView(.periodic(from: .now, by: progress.playing ? 0.25 : 3600)) { _ in
            let duration = progress.duration > 0 ? progress.duration : state.track?.duration ?? 0
            let enabled = state.isCurrent && duration > 0
            let at = progress.at(uptime())
            HStack(spacing: 10) {
                OmpText(Omp.fmtTime(at), size: 11, color: Color(hex: 0xC8C8C8))
                    .frame(width: 34, alignment: .leading)
                WaveSeek(key: state.track?.trackIds.joined(separator: ":") ?? "",
                         fraction: duration > 0 ? at / duration : 0,
                         enabled: enabled,
                         loading: !state.loadingKey.isEmpty) { f in
                    if enabled { vm.seek(duration * f) }
                }
                OmpText(Omp.fmtTime(duration), size: 11, color: Color(hex: 0xC8C8C8))
                    .frame(width: 34, alignment: .trailing)
            }
        }
    }
}

/**
 * Restart, previous, play, next, shuffle, repeat: spread across the tile in
 * the player, packed into a bordered tile in the full-screen view.
 */
struct TransportBar: View {
    let state: UiState
    @ObservedObject var vm: MaroViewModel
    var compact = false

    var body: some View {
        let box: CGFloat = compact ? 30 : 34
        let shuffleOn = state.shuffle
        let rep = state.repeat
        HStack(spacing: 0) {
            TButton(.restart, size: 15, box: box, enabled: state.isCurrent) { vm.restart() }
            Spacer(minLength: 0)
            TButton(.prev, size: 17, box: box, enabled: state.isCurrent) { vm.previous() }
            Spacer(minLength: 0)
            PlayButton(playing: state.playing, diameter: compact ? 40 : 48, enabled: state.isCurrent || !state.queue.isEmpty) { vm.playPause() }
                .padding(.horizontal, compact ? 0 : 4)
            Spacer(minLength: 0)
            TButton(.next, size: 17, box: box, enabled: state.isCurrent) { vm.next() }
            Spacer(minLength: 0)
            TButton(.shuffle, size: 16, box: box, color: shuffleOn ? Omp.soft : Omp.t3,
                    on: compact && shuffleOn, enabled: state.queue.count > 1) { vm.toggleShuffle() }
            Spacer(minLength: 0)
            ZStack {
                TButton(.repeatAll, size: 16, box: box, color: rep == "off" ? Omp.t3 : Omp.soft, on: compact && rep != "off") {
                    vm.setRepeat(rep == "off" ? "all" : rep == "all" ? "one" : "off")
                }
                if rep == "one" {
                    OmpText("1", size: 8, color: Omp.soft, bold: true)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(compact ? 2 : 0)
        .background(compact ? Omp.tile : Color.clear)
        .overlay { if compact { Rectangle().strokeBorder(Omp.line, lineWidth: 1) } }
    }
}

/**
 * The full-screen view (the desktop's Jamming mode): the red glow from the
 * left, the cover with its title, heart and controls, and the lyrics large
 * below, following the song. Hiding lyrics leaves the big cover alone; a song
 * with no lyrics at all gets that layout only, with no button, and the choice
 * made comes back with the next song that has lyrics.
 */
struct JamView: View {
    let state: UiState
    @ObservedObject var vm: MaroViewModel
    let close: () -> Void
    @AppStorage("jb.jamLyrics") private var showLyrics = true

    var body: some View {
        let lyrics = vm.lyrics
        // Known to have none: the lookup finished empty. While it runs, the chosen layout stays.
        let noLyrics = state.track == nil || (!lyrics.loading && lyrics.lines.isEmpty)
        let lyricsMode = !noLyrics && showLyrics
        GeometryReader { geo in
            ZStack {
                JamAmbient().ignoresSafeArea()
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image("LaunchNote").resizable().scaledToFit().frame(width: 26, height: 26)
                        Spacer(minLength: 0)
                        if !noLyrics {
                            MButton("", icon: showLyrics ? .chevronDown : .chevronUp, iconSize: 18, kind: .dark) {
                                withAnimation(.easeOut(duration: 0.22)) { showLyrics.toggle() }
                            }
                            .transition(.opacity)
                        }
                        MButton("", icon: .close, iconSize: 13, kind: .dark, action: close)
                            .accessibilityLabel("Close")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .frame(minHeight: 52)
                    if lyricsMode {
                        VStack(spacing: 0) {
                            JamLyrics(lyrics: lyrics, vm: vm)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            JamDock(state: state, vm: vm)
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                        .transition(.opacity.combined(with: .offset(y: 12)))
                    } else {
                        let side = min(360, geo.size.height * 0.42, geo.size.width - 48)
                        VStack(spacing: 12) {
                            artColumn(side: side, titleSize: 22, big: true)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                        .transition(.opacity.combined(with: .offset(y: -12)))
                    }
                }
                .animation(.easeOut(duration: 0.22), value: lyricsMode)
                .animation(.easeOut(duration: 0.22), value: noLyrics)
            }
        }
        .background(Omp.page.ignoresSafeArea())
    }

    @ViewBuilder
    private func artColumn(side: CGFloat, titleSize: CGFloat, big: Bool) -> some View {
        let track = state.track
        VStack(spacing: big ? 14 : 10) {
            CoverArt(track: track, icon: Omp.sourceGlyph(track?.source ?? ""), size: side - 2)
                .padding(1)
                .overlay(Rectangle().strokeBorder(Omp.themeAccent, lineWidth: 1))
                .shadow(color: .black.opacity(0.7), radius: 22, y: 16)
                .id(track?.id ?? "")
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    OmpText(track?.title.ifBlank("Nothing playing") ?? "Nothing playing", size: titleSize, color: Omp.foreground, bold: true)
                    if let track, !track.artist.isEmpty {
                        HStack(spacing: 0) {
                            OmpText(track.artist, size: 13, color: Color.mix(Omp.sourceColor(track.source), Omp.t2, 0.55))
                                .layoutPriority(1)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    close()
                                    vm.openArtist(track.artistNames.first ?? track.artist, id: track.artistId)
                                }
                            // Round 2 K: the album, which opens its page.
                            if !track.album.isEmpty {
                                OmpText(" \u{B7} " + track.album, size: 13, color: Omp.t3)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        close()
                                        vm.openAlbum(of: track)
                                    }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HeartButton(liked: state.isLiked(track), size: 20, box: 44, color: Omp.iconTint, enabled: track != nil, songTitle: track?.title ?? "") {
                    if let track { vm.likeTrack(track) }
                }
            }
            JamControls(state: state, vm: vm, big: big)
        }
        .frame(width: side)
    }
}

/** Compact song and transport dock used only while full-screen lyrics are visible. */
private struct JamDock: View {
    let state: UiState
    @ObservedObject var vm: MaroViewModel

    var body: some View {
        let track = state.track
        VStack(spacing: 2) {
            JamSeek(state: state, vm: vm)
            HStack(spacing: 10) {
                CoverArt(track: track, icon: Omp.sourceGlyph(track?.source ?? ""), size: 46)
                    .padding(1)
                    .overlay(Rectangle().strokeBorder(Omp.sourceColor(track?.source ?? ""), lineWidth: 1))
                    .id(track?.id ?? "")
                VStack(alignment: .leading, spacing: 3) {
                    OmpText(track?.title.ifBlank("Nothing playing") ?? "Nothing playing", size: 13, color: Omp.foreground, bold: true)
                        .lineLimit(1)
                    if let track, !track.artist.isEmpty {
                        OmpText(track.artist, size: 11, color: Omp.sourceColor(track.source)).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HeartButton(liked: state.isLiked(track), size: 20, box: 44, color: Omp.iconTint, enabled: track != nil, songTitle: track?.title ?? "") {
                    if let track { vm.likeTrack(track) }
                }
                JamSkip(glyph: .prev, enabled: state.isCurrent, label: "Previous", iconSize: 20, targetSize: 44) { vm.previous() }
                PlayButton(playing: state.playing, diameter: 40, enabled: state.isCurrent || !state.queue.isEmpty) { vm.playPause() }
                JamSkip(glyph: .next, enabled: state.isCurrent, label: "Next", iconSize: 20, targetSize: 44) { vm.next() }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(Color.black.opacity(0.4))
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }
}

/** The lyrics column: synced lines following the song, plain ones to scroll, nothing while they load. */
private struct JamLyrics: View {
    let lyrics: SongLyrics
    @ObservedObject var vm: MaroViewModel

    var body: some View {
        Group {
            if lyrics.lines.isEmpty {
                Color.clear
            } else if lyrics.synced {
                LyricLines(lyrics: lyrics, vm: vm, size: 26, minLine: 58, inset: 0, anchor: 0.38, fadeTop: 0.2, fadeBottom: 0.74)
            } else {
                PlainLyrics(lyrics: lyrics)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/**
 * The full screen's controls, open and exactly the cover's width: the thin
 * seek line with its times, then shuffle, previous, the white round play,
 * next and repeat, evenly spread. No box.
 */
private struct JamControls: View {
    let state: UiState
    @ObservedObject var vm: MaroViewModel
    let big: Bool

    var body: some View {
        let rep = state.repeat
        VStack(spacing: big ? 16 : 10) {
            JamSeek(state: state, vm: vm)
            HStack(spacing: 0) {
                JamToggle(glyph: .shuffle, on: state.shuffle, enabled: state.queue.count > 1, label: "Shuffle") { vm.toggleShuffle() }
                Spacer(minLength: 0)
                JamSkip(glyph: .prev, enabled: state.isCurrent, label: "Previous") { vm.previous() }
                Spacer(minLength: 0)
                PlayButton(playing: state.playing, diameter: 60, enabled: state.isCurrent || !state.queue.isEmpty) { vm.playPause() }
                Spacer(minLength: 0)
                JamSkip(glyph: .next, enabled: state.isCurrent, label: "Next") { vm.next() }
                Spacer(minLength: 0)
                JamToggle(glyph: .repeatAll, on: rep != "off", enabled: true, label: rep == "one" ? "Repeat one" : rep == "all" ? "Repeat all" : "Repeat off",
                          badge: rep == "one" ? "1" : "") {
                    vm.setRepeat(rep == "off" ? "all" : rep == "all" ? "one" : "off")
                }
            }
        }
    }
}

/** Previous / next: 26 pt white icons on 44 pt tap targets. */
private struct JamSkip: View {
    let glyph: Glyph
    let enabled: Bool
    let label: String
    var iconSize: CGFloat = 26
    var targetSize: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Icon(glyph, size: iconSize, color: .white)
                .frame(width: targetSize, height: targetSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle(scale: 0.9))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(label)
    }
}

/** Shuffle / repeat: 20 pt, grey off, red on with a 4 pt dot under; repeat-one adds a small "1". */
private struct JamToggle: View {
    let glyph: Glyph
    let on: Bool
    let enabled: Bool
    let label: String
    var badge = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                ZStack(alignment: .topTrailing) {
                    Icon(glyph, size: 20, color: on ? Omp.markRed : Omp.iconTint)
                    if !badge.isEmpty {
                        OmpText(badge, size: 8, color: Omp.markRed, bold: true)
                            .offset(x: 5, y: -4)
                    }
                }
                Circle().fill(on ? Omp.markRed : Color.clear).frame(width: 4, height: 4)
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle(scale: 0.9))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/**
 * The full screen's seek line: 3 pt, the played part red; dragging shows a
 * 12 pt knob and the time under the finger. Times in tabular figures.
 */
private struct JamSeek: View {
    let state: UiState
    @ObservedObject var vm: MaroViewModel
    @State private var drag: Double? = nil

    var body: some View {
        let progress = vm.progress
        TimelineView(.periodic(from: .now, by: progress.playing && drag == nil ? 0.25 : 3600)) { _ in
            let duration = progress.duration > 0 ? progress.duration : state.track?.duration ?? 0
            let enabled = state.isCurrent && duration > 0
            let at = progress.at(uptime())
            let f = min(max(drag ?? (duration > 0 ? at / duration : 0), 0), 1)
            VStack(spacing: 4) {
                GeometryReader { geo in
                    seekLine(width: geo.size.width, fraction: f, duration: duration, enabled: enabled)
                }
                .frame(height: 22)
                HStack {
                    OmpText(Omp.fmtTime(drag.map { duration * $0 } ?? at), size: 11, color: Omp.t3).monospacedDigit()
                    Spacer(minLength: 0)
                    OmpText(Omp.fmtTime(duration), size: 11, color: Omp.t3).monospacedDigit()
                }
            }
        }
    }

    private func seekLine(width w: CGFloat, fraction f: Double, duration: Double, enabled: Bool) -> some View {
        ZStack(alignment: .leading) {
            Rectangle().fill(Color.white.opacity(0.18)).frame(height: 3)
            Rectangle().fill(Omp.markRed).frame(width: w * f, height: 3)
            if drag != nil {
                Circle().fill(Color.white).frame(width: 12, height: 12).offset(x: w * f - 6)
                OmpText(Omp.fmtTime(duration * f), size: 11, color: .white).monospacedDigit()
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.75))
                    .offset(x: min(max(w * f - 20, 0), max(w - 40, 0)), y: -22)
            }
        }
        .frame(width: w, height: 22, alignment: .leading)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in if enabled && w > 0 { drag = min(max(v.location.x / w, 0), 1) } }
                .onEnded { v in
                    if enabled && w > 0 { vm.seek(duration * min(max(v.location.x / w, 0), 1)) }
                    drag = nil
                }
        )
        .accessibilityLabel("Seek")
    }
}

/** The jam view's glow: the accent from the left edge, fading to the page on the right. */
private struct JamAmbient: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let c = Omp.themeAccent
            ZStack {
                Omp.page
                RadialGradient(stops: [
                    .init(color: c.opacity(0.42), location: 0),
                    .init(color: c.opacity(0.16), location: 0.42),
                    .init(color: c.opacity(0), location: 0.74),
                ], center: UnitPoint(x: 0.04, y: 0.48), startRadius: 0, endRadius: max(w, h) * 1.0)
                RadialGradient(stops: [
                    .init(color: c.opacity(0.22), location: 0),
                    .init(color: c.opacity(0), location: 0.68),
                ], center: UnitPoint(x: 0.18, y: 0.95), startRadius: 0, endRadius: max(w, h) * 0.7)
                LinearGradient(stops: [
                    .init(color: Omp.page.opacity(0.18), location: 0),
                    .init(color: Omp.page.opacity(0.78), location: 0.58),
                    .init(color: Omp.page, location: 1),
                ], startPoint: .leading, endPoint: .trailing)
            }
        }
    }
}
