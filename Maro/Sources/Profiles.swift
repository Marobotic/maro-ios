import CoreGraphics
import Foundation
import UIKit

/**
 * Profiles (plans/profiles.md, jukebox-server/profiles.js): this account's own
 * name and picture, and anyone's profile page. Pages are full pages over the
 * app, one on top of the other (a friend's page from yours, a playlist from
 * theirs); Back or Esc goes down one. A "profile.updated" relay message
 * changes the person's name and picture in place everywhere they show.
 */

/** One of the playlists a profile shows: `key` is "<source>:<id>". */
struct ProfilePlaylist: Identifiable, Equatable {
    var key = ""
    var source = ""
    var listId = ""
    var name = ""
    var art = ""
    var count = 0
    var id: String { key }

    static func from(_ o: JSON) -> ProfilePlaylist {
        ProfilePlaylist(key: o.str("key"), source: o.str("source"), listId: o.str("id"), name: o.str("name"),
                        art: o.str("art"), count: o.int("count"))
    }

    /** The library's row for it, so the library's cover draws it. */
    var row: LibraryRow { LibraryRow(source: source, count: count, name: name, id: listId, art: art) }
}

/**
 * A profile as GET /profile (your own) or GET /profile/<id> (anyone's) has
 * it. `friends`, `liked` and `playlists` are nil when the server sends null:
 * listen together off, or the person hides them. Nothing shows in their place.
 */
struct Profile: Equatable {
    var person = Person()
    var you = false
    /** "you", "friend", "requested", "incoming" or "none". */
    var relation = "none"
    var nickname = ""
    var friends: Int?
    var liked: Int?
    var playlists: [ProfilePlaylist]?
    /** What they play now, as in /friends; nil when not shared with this account. */
    var listening: Friend?
    var showPlaylists = false
    var showLiked = true

    static func from(_ o: JSON, me: String = "") -> Profile {
        let person = Person.from(o)
        let you = o.bool("you") || (!me.isEmpty && person.id == me) || o["email"] != nil
        var p = Profile(person: person, you: you, relation: you ? "you" : o.str("relation", "none"))
        p.nickname = o.str("nickname")
        p.friends = Self.count(o["friends"])
        p.liked = Self.count(o["liked"])
        p.playlists = (o["playlists"] as? [Any]).map { $0.compactMap { $0 as? JSON }.map(ProfilePlaylist.from) }
        if let l = o.obj("listening") {
            var f = Friend.from(["listening": l])
            f.person = person
            p.listening = f
        }
        p.showPlaylists = o.bool("show_playlists")
        p.showLiked = o.bool("show_liked", true)
        return p
    }

    /** A number, or nil for null or a missing key. */
    private static func count(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return n.intValue
    }

    /** "12 friends · 340 liked", leaving out what is hidden. */
    var countsLine: String {
        var parts: [String] = []
        if let friends { parts.append("\(friends) \(friends == 1 ? "friend" : "friends")") }
        if let liked { parts.append("\(liked) liked") }
        return parts.joined(separator: " \u{B7} ")
    }
}

/** One of their playlists, opened with its songs. */
struct ProfileList: Equatable {
    var ownerId: String
    var ownerName = ""
    var card: ProfilePlaylist
    var tracks: [Track] = []
    var loading = true
    var error = ""
}

/** The pages over the app, bottom first. */
enum ProfileRoute: Equatable, Hashable {
    /** Someone's profile by their id; this account's own id is its own page. */
    case person(String)
    case edit
    case crop
    case playlist(owner: String, key: String)
}

/**
 * The square crop over a picture, as the server wants it (plans/profiles.md,
 * "Picture and crop"). The picture is drawn behind a `box`-wide square,
 * filling it at zoom 1 (its shorter side the box's width) and moved by
 * `offset`, the picture's centre from the box's centre in points.
 */
enum CropMath {
    static let maxZoom: CGFloat = 8

    /** The picture's drawn size at this zoom. */
    static func drawn(_ image: CGSize, box: CGFloat, zoom: CGFloat) -> CGSize {
        let short = max(min(image.width, image.height), 1)
        let s = box / short * zoom
        return CGSize(width: image.width * s, height: image.height * s)
    }

    /** The offset kept so the picture always covers the whole box. */
    static func clamp(_ offset: CGSize, image: CGSize, box: CGFloat, zoom: CGFloat) -> CGSize {
        let d = drawn(image, box: box, zoom: zoom)
        let mx = max(0, (d.width - box) / 2), my = max(0, (d.height - box) / 2)
        return CGSize(width: min(max(offset.width, -mx), mx), height: min(max(offset.height, -my), my))
    }

    /** x of the width, y of the height, size of the shorter side: each 0...1 (size at least 0.02). */
    static func fractions(_ offset: CGSize, image: CGSize, box: CGFloat, zoom: CGFloat) -> (x: Double, y: Double, size: Double) {
        let z = min(max(zoom, 1), maxZoom)
        let o = clamp(offset, image: image, box: box, zoom: z)
        let d = drawn(image, box: box, zoom: z)
        let x = ((d.width - box) / 2 - o.width) / max(d.width, 1)
        let y = ((d.height - box) / 2 - o.height) / max(d.height, 1)
        let unit = { (v: CGFloat) in Double(min(max(v, 0), 1)) }
        return (unit(x), unit(y), max(0.02, unit(1 / z)))
    }
}

/** A picked photo made ready to send: its rotation applied, at most 2048 px, re-encoded as JPEG. */
enum PicturePrep {
    static let maxSide: CGFloat = 2048

    /** Upright pixels: what the crop page shows and what the fractions are of. */
    static func upright(_ image: UIImage) -> UIImage {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        let k = min(1, maxSide / max(w, h, 1))
        let size = CGSize(width: (w * k).rounded(), height: (h * k).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        // Drawing a UIImage applies its EXIF orientation.
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    static func jpeg(_ image: UIImage) -> Data? { image.jpegData(compressionQuality: 0.9) }
}

@MainActor
final class Profiles: ObservableObject {
    @Published private(set) var stack: [ProfileRoute] = []
    /** This account's own profile: the top bar's picture and the own page. */
    @Published private(set) var me: Profile?
    /** Profiles read this session, by id. */
    @Published private(set) var pages: [String: Profile] = [:]
    @Published private(set) var loading: Set<String> = []
    @Published private(set) var failed: [String: String] = [:]
    @Published private(set) var list: ProfileList?
    /** The picked photo, upright, for the crop page. */
    @Published private(set) var cropSource: UIImage?
    @Published private(set) var saving = false
    @Published private(set) var uploading = false
    /** The edit page's username problem ("username taken"). */
    @Published var usernameError = ""
    /** The edit page's fields as typed: kept while the crop page is open over it. */
    @Published var draftNickname = ""
    @Published var draftUsername = ""

    weak var vm: MaroViewModel?
    weak var together: Together?
    private let client: MaroClient

    init(client: MaroClient) {
        self.client = client
    }

    var myId: String { together?.me ?? "" }
    var isOpen: Bool { !stack.isEmpty }

    private func esc(_ s: String) -> String { MaroClient.escape(s) }
    private func say(_ msg: String, _ kind: String = "ok") { vm?.showStatus(msg, kind) }

    /** The profile drawn for an id: this account's own from `me`. */
    func profile(_ id: String) -> Profile? { id == myId ? (me ?? pages[id]) : pages[id] }

    // -- the pages -------------------------------------------------------------

    /** Open someone's profile page ("" or this account's id: your own). */
    func open(_ id: String) {
        let target = id.isEmpty ? myId : id
        guard !target.isEmpty, client.session != nil else { return }
        if stack.last == .person(target) { return }
        stack.append(.person(target))
        Task { await load(target) }
    }

    func openMine() { open(myId) }

    func openEdit() {
        usernameError = ""
        draftNickname = me?.nickname ?? ""
        draftUsername = me?.person.username ?? ""
        stack.append(.edit)
    }

    /** A photo picked: upright, then the crop page. */
    func pick(_ data: Data) {
        guard let raw = UIImage(data: data) else { return say("That file isn't a picture this phone can read", "error") }
        cropSource = PicturePrep.upright(raw)
        stack.append(.crop)
    }

    func openList(owner: String, ownerName: String, _ card: ProfilePlaylist) {
        list = ProfileList(ownerId: owner, ownerName: ownerName, card: card)
        stack.append(.playlist(owner: owner, key: card.key))
        Task { await loadList(owner: owner, card) }
    }

    /** Back one page. */
    func back() {
        guard let top = stack.popLast() else { return }
        if top == .crop { cropSource = nil }
        if case .playlist = top { list = nil }
        if top == .edit { usernameError = "" }
    }

    func closeAll() {
        stack = []
        cropSource = nil
        list = nil
    }

    /** Signed out: nothing kept. */
    func reset() {
        closeAll()
        me = nil
        pages = [:]
        failed = [:]
    }

    // -- reading -----------------------------------------------------------------

    /** This account's own profile (at sign-in, for the top bar's picture). */
    func loadMe() async {
        let out = await client.social("GET", "/profile")
        guard out.bool("ok"), let o = out.obj("profile") else { return }
        setMine(o)
    }

    func load(_ id: String) async {
        loading.insert(id)
        failed[id] = nil
        let mine = id == myId
        let out = await client.social("GET", mine ? "/profile" : "/profile/" + esc(id))
        loading.remove(id)
        guard out.bool("ok"), let o = out.obj("profile") else {
            failed[id] = out.str("error").ifEmpty("Could not read this profile")
            return
        }
        if mine { setMine(o) } else { pages[id] = Profile.from(o, me: myId) }
    }

    private func setMine(_ o: JSON) {
        var p = Profile.from(o, me: myId)
        p.you = true
        p.relation = "you"
        me = p
        if !p.person.id.isEmpty { pages[p.person.id] = p }
    }

    private func loadList(owner: String, _ card: ProfilePlaylist) async {
        let out = await client.social("GET", "/profile/\(esc(owner))/playlists/\(esc(card.key))")
        guard list?.card.key == card.key, list?.ownerId == owner else { return }
        if out.bool("ok"), let pl = out.obj("playlist") {
            let tracks = (pl.arr("tracks") ?? []).compactMap { $0 as? JSON }.map { Track.from($0) }.filter { !$0.id.isEmpty }
            list?.tracks = tracks
            list?.card = ProfilePlaylist.from(pl)
            if let owner = out.obj("owner") { list?.ownerName = Person.from(owner).name }
        } else {
            list?.error = out.str("error").ifEmpty("Could not open this playlist")
        }
        list?.loading = false
    }

    // -- your own: name, username, picture, privacy ---------------------------------

    /** Save the edit page: only what changed goes. True when saved. */
    func save(nickname: String, username: String) async -> Bool {
        guard let me else { return false }
        var body: JSON = [:]
        let nick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if nick != me.nickname { body["nickname"] = nick }
        if user != me.person.username { body["username"] = user }
        usernameError = ""
        if body.isEmpty { return true }
        saving = true
        let out = await client.social("PATCH", "/profile", body: body)
        saving = false
        if !out.bool("ok") {
            let error = out.str("error")
            if out.int("status") == 409 || error.contains("username") {
                usernameError = error.ifEmpty("username taken")
            } else {
                say(error.ifEmpty("Could not save your profile"), "error")
            }
            return false
        }
        if let o = out.obj("profile") { setMine(o) }
        if let p = self.me?.person { together?.updatePerson(p) }
        say("Profile saved")
        return true
    }

    /** One of the two privacy choices: shown at once, put back if refused. */
    func setShow(_ key: String, _ on: Bool) {
        guard var p = me else { return }
        let before = p
        if key == "show_playlists" { p.showPlaylists = on } else { p.showLiked = on }
        me = p
        Task {
            let out = await client.social("PATCH", "/profile", body: [key: on])
            if out.bool("ok"), let o = out.obj("profile") {
                setMine(o)
            } else {
                me = before
                say(out.str("error").ifEmpty("Could not save that"), "error")
            }
        }
    }

    /** Send the picked photo with its crop; back to the edit page when it's taken. */
    func upload(offset: CGSize, box: CGFloat, zoom: CGFloat) async {
        guard let image = cropSource, !uploading else { return }
        guard let data = PicturePrep.jpeg(image) else { return say("Could not read that picture", "error") }
        let crop = CropMath.fractions(offset, image: image.size, box: box, zoom: zoom)
        uploading = true
        let out = await client.putProfilePicture(data, contentType: "image/jpeg", crop: crop)
        uploading = false
        guard out.bool("ok") else { return say(out.str("error").ifEmpty("Could not set the picture"), "error") }
        if let o = out.obj("profile") { setMine(o) }
        if let p = me?.person { together?.updatePerson(p) }
        if stack.last == .crop { back() }
        say("Picture updated")
    }

    func removePicture() async {
        uploading = true
        let out = await client.social("DELETE", "/profile/picture")
        uploading = false
        guard out.bool("ok") else { return say(out.str("error").ifEmpty("Could not remove the picture"), "error") }
        if let o = out.obj("profile") { setMine(o) }
        if let p = me?.person { together?.updatePerson(p) }
        say("Picture removed")
    }

    // -- someone else's: the friend buttons -----------------------------------------

    /** Add friend, Accept, Decline, take back a request, Unfriend: the /friends calls, then the page read again. */
    func relate(_ action: String, _ p: Profile) async {
        guard let together else { return }
        switch action {
        case "request": await together.request(FoundPerson(person: p.person, relation: p.relation))
        case "accept": await together.accept(p.person)
        case "decline": await together.decline(p.person)
        case "remove": await together.remove(p.person)
        default: return
        }
        await load(p.person.id)
    }

    func join(_ p: Profile) async {
        guard let together, let f = p.listening else { return }
        await together.joinFriend(f)
        await load(p.person.id)
    }

    // -- live --------------------------------------------------------------------

    /** profile.updated: their name and picture changed, in place. */
    func updated(_ person: Person) {
        guard !person.id.isEmpty else { return }
        if var p = pages[person.id] {
            p.person.name = person.name
            p.person.username = person.username
            p.person.avatar = person.avatar
            pages[person.id] = p
        }
        if person.id == myId, var m = me {
            m.person.name = person.name
            m.person.username = person.username
            m.person.avatar = person.avatar
            me = m
        }
        if list?.ownerId == person.id { list?.ownerName = person.name }
    }
}
