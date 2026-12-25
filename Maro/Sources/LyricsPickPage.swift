import SwiftUI

/** The "Change lyrics" page while one is open. */
struct LyricsPageLayer: View {
    @ObservedObject var vm: MaroViewModel

    var body: some View {
        if let song = vm.lyricsPage {
            LyricsPickPage(track: song, vm: vm).id(song.lyricsKey)
        }
    }
}

/**
 * "Change lyrics": a full page over the app to pick another version of a song's
 * lyrics, search for them, or write them. It stays on the song it was opened
 * for. Back top-left; Esc and a swipe from the left edge go back too.
 */
struct LyricsPickPage: View {
    @Environment(\.presentDialog) private var present
    let track: Track
    @ObservedObject var vm: MaroViewModel
    @State private var query = ""
    @State private var found: [SongLyrics] = []
    @State private var note = ""
    @State private var looking = false
    @State private var lookup: Task<Void, Never>? = nil
    @State private var open = -1
    @State private var editing = false
    @State private var text = ""
    /** The editor's text as it opened: anything else is unsaved. */
    @State private var before = ""
    @State private var problem = ""
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MButton("Back", icon: .back, kind: .normal, height: 44) { leave() }
                .padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    head
                    if editing { editor } else { choices }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 56)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Omp.page.ignoresSafeArea())
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { drag in
            let across = drag.translation.width
            if drag.startLocation.x < 32 && across > 80 && abs(drag.translation.height) < across { leave() }
        })
        .accessibilityAction(.escape) { leave() }
        .overlay(alignment: .bottom) { Toast(state: vm.state, vm: vm) }
        .focusable()
        .onKeyPress(.escape) {
            if editing { closeEditor() } else { leave() }
            return .handled
        }
        .onAppear { look("") }
        .onDisappear { lookup?.cancel() }
    }

    private var head: some View {
        VStack(alignment: .leading, spacing: 4) {
            words("Lyrics for " + track.title, size: Omp.TypeSize.heading, bold: true)
                .accessibilityAddTraits(.isHeader)
            words(dotted([track.artist, track.album, length(track.duration)]), size: Omp.TypeSize.secondary, color: Omp.t2)
        }
    }

    // -- the versions ---------------------------------------------------------

    @ViewBuilder
    private var choices: some View {
        HStack(spacing: 8) {
            OmpTextField(text: $query, placeholder: "Search by song, artist or words", height: 44) { search() }
                .accessibilityLabel("Search for lyrics")
            MButton("Search", height: 44) { search() }
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { actions }
            VStack(alignment: .leading, spacing: 8) { actions }
        }
        if looking {
            HStack(spacing: 8) {
                OmpSpinner(size: 14)
                words("Looking for lyrics\u{2026}", size: Omp.TypeSize.secondary, color: Omp.t2)
            }
        } else if !note.isEmpty {
            words(note, size: Omp.TypeSize.secondary, color: Omp.t2)
        }
        VStack(spacing: 8) {
            ForEach(found.indices, id: \.self) { i in
                row(i)
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        let now = vm.lyricsInUse(track)
        MButton("Write or paste", height: 44) { openEditor(nil) }
        if !now.lines.isEmpty {
            MButton("Edit these lyrics", height: 44) { openEditor(now) }
        }
        if now.own {
            MButton("Use automatic lyrics", enabled: !saving, height: 44) { askAutomatic(now) }
        }
    }

    @ViewBuilder
    private func row(_ i: Int) -> some View {
        if found.indices.contains(i) {
            let got = found[i]
            let used = LyricsLogic.inUse(got, vm.lyricsInUse(track))
            let shown = open == i
            VStack(alignment: .leading, spacing: 0) {
                Button { open = shown ? -1 : i } label: { summary(got, used: used, shown: shown) }
                    .buttonStyle(.plain)
                    .accessibilityHint(shown ? "Hides the words" : "Shows the words")
                if shown { opened(got, used: used) }
            }
            .background(Omp.row)
            .overlay(Rectangle().strokeBorder(used || shown ? Omp.themeAccent : Omp.line, lineWidth: 1))
        }
    }

    /** A version's row: whose words, from where, and what is worth knowing. */
    private func summary(_ got: SongLyrics, used: Bool, shown: Bool) -> some View {
        let name = dotted([got.title, got.artist]).ifEmpty(got.source)
        let kind = got.synced ? "Synced" : "Plain text"
        let about = dotted([got.source, kind, length(got.duration.rounded()), got.album])
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                words(name, size: Omp.TypeSize.body, bold: true)
                words(about, size: Omp.TypeSize.meta, color: Omp.t2)
                if used { mark("In use", color: Omp.soft, border: Omp.themeAccent) }
                if LyricsLogic.runsPast(got, track.lyricSong) { mark("Longer than the song", color: Omp.urgent, border: Omp.edge) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Icon(shown ? .chevronUp : .chevronDown, size: 14, color: Omp.t3)
        }
        .padding(12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    /** An opened version: what to do with it, then its words. */
    private func opened(_ got: SongLyrics, used: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                MButton("Use these lyrics", kind: .primary, enabled: !used && !saving, height: 44) {
                    keep(got, said: "Lyrics changed")
                }
                MButton("Edit first", height: 44) { openEditor(got) }
            }
            ForEach(got.lines.indices, id: \.self) { i in
                if !got.lines[i].text.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if got.synced {
                            OmpText(Omp.fmtTime(got.lines[i].t), size: Omp.TypeSize.meta, color: Omp.t3)
                                .frame(minWidth: 40, alignment: .trailing)
                        }
                        words(got.lines[i].text, size: Omp.TypeSize.body)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // -- writing --------------------------------------------------------------

    @ViewBuilder
    private var editor: some View {
        words("Start each line with its time, like [01:08.40], to make it follow the song. Without times it is plain text.",
              size: Omp.TypeSize.secondary, color: Omp.t2)
        TextEditor(text: $text)
            .font(Omp.font(Omp.TypeSize.body))
            .foregroundColor(Omp.foreground)
            .tint(Omp.themeAccent)
            .autocorrectionDisabled(true)
            .scrollContentBackground(.hidden)
            .padding(8)
            .frame(height: 280)
            .background(Omp.page)
            .overlay(Rectangle().strokeBorder(Omp.edge, lineWidth: 1))
            .accessibilityLabel("Lyrics")
        if !problem.isEmpty {
            words(problem, size: Omp.TypeSize.secondary, color: Omp.danger)
        }
        HStack(spacing: 8) {
            MButton("Save lyrics", kind: .primary, enabled: !saving, height: 44) { save() }
            MButton("Cancel", height: 44) { closeEditor() }
            if saving { OmpSpinner(size: 14) }
        }
    }

    // -- pieces ---------------------------------------------------------------

    private func dotted(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: " \u{B7} ")
    }

    private func length(_ seconds: Double) -> String {
        seconds > 0 ? Omp.fmtTime(seconds) : ""
    }

    /** Text that wraps and never crops. */
    private func words(_ line: String, size: CGFloat, color: Color = Omp.foreground, bold: Bool = false) -> some View {
        Text(line)
            .font(Omp.font(size, bold: bold))
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func mark(_ label: String, color: Color, border: Color) -> some View {
        OmpText(label, size: Omp.TypeSize.meta, color: color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .overlay(Rectangle().strokeBorder(border, lineWidth: 1))
    }

    // -- doing ----------------------------------------------------------------

    private func search() {
        look(query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func look(_ typed: String) {
        lookup?.cancel()
        open = -1
        found = []
        note = ""
        looking = true
        lookup = Task {
            let got = await vm.client.lyricsVersions(track, query: typed)
            if Task.isCancelled { return }
            looking = false
            found = got ?? []
            if got == nil {
                note = "The lyrics could not be looked up"
            } else if found.isEmpty {
                note = "Nothing found. Search with other words, or write the lyrics yourself."
            } else if found.count == 1 {
                note = "1 version. Open it to read it."
            } else {
                note = "\(found.count) versions, the likeliest first. Open one to read it."
            }
        }
    }

    private func openEditor(_ from: SongLyrics?) {
        before = from.map { LyricsLogic.editorText($0) } ?? ""
        text = before
        problem = ""
        editing = true
    }

    /** Asks first when what was written would be lost. */
    private func unlessUnsaved(_ go: @escaping () -> Void) {
        if editing && text != before {
            present(.confirm(message: "Leave without saving your lyrics?", confirm: "Discard", onConfirm: go))
        } else {
            go()
        }
    }

    private func leave() {
        unlessUnsaved { close() }
    }

    private func closeEditor() {
        unlessUnsaved { editing = false }
    }

    private func close() {
        if vm.lyricsPage?.lyricsKey == track.lyricsKey { vm.lyricsPage = nil }
    }

    private func save() {
        switch LyricsLogic.fromText(text) {
        case .failure(let why):
            problem = why.message
        case .success(let written):
            keep(written, said: "Lyrics saved")
        }
    }

    private func keep(_ got: SongLyrics, said: String) {
        saving = true
        problem = ""
        Task {
            let ok = await vm.useLyrics(got, for: track)
            saving = false
            if ok { done(said) } else { failed() }
        }
    }

    private func askAutomatic(_ now: SongLyrics) {
        let go: () -> Void = {
            saving = true
            Task {
                let ok = await vm.useAutomaticLyrics(for: track)
                saving = false
                if ok { done("Automatic lyrics are back") } else { failed() }
            }
        }
        if now.source == "You" {
            present(.confirm(message: "Your own lyrics for this song will be deleted.", confirm: "Delete them", onConfirm: go))
        } else {
            go()
        }
    }

    private func failed() {
        let why = "Your account could not be reached. Try again in a moment."
        if editing { problem = why } else { vm.showStatus(why, "error") }
    }

    /** Back to where the person was; to the lyrics when this is still the song playing. */
    private func done(_ said: String) {
        vm.showStatus(said, "ok")
        close()
        if vm.state.pages.isEmpty && vm.state.displayState().track?.lyricsKey == track.lyricsKey {
            vm.selectTab(Sync.viewLyrics)
        }
    }
}
