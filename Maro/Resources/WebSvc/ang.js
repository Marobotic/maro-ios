// Jukebox reader for Anghami (source "ang"). Shared by every Jukebox app: the
// server hands this file out at GET /cache/websvc/ang.js and each app injects it
// into the signed-in play.anghami.com page (its own persistent profile). The
// contract is in plans/apple-music-anghami.md.
//
// Defines window.__jbsvc, every call async and returning plain JSON:
//   me()                -> {signedIn, name?, plan?}                       TODO: signed-in endpoint not known yet
//   playlists()         -> [{source:"ang", id, name, count, art, owner}]  TODO: "Likes" (__liked__) first; endpoint not known yet
//   tracks(playlistId)  -> [Track]   playlists, albums; "__liked__" is TODO
//   search(q, limit)    -> [Track]
//   resolve(url)        -> {kind:"song"|"playlist"|"album", name?, tracks:[Track]}
// Track: {source:"ang", id:"ang-<songId>", title, artist, album, duration (seconds, number),
//         art (~600px), isrc:"" (Anghami has none), url, videoId:""}
//
// Reads go to coussa.anghami.com/gateway.php from the page, with the page's own
// language and fingerprint cookies. Nothing returned, thrown or logged holds a
// cookie or a fingerprint value.
(function () {
  "use strict";
  var GATEWAY = "https://coussa.anghami.com/gateway.php";

  function cookie(name) {
    var parts = String(document.cookie || "").split(";");
    for (var i = 0; i < parts.length; i++) {
      var at = parts[i].indexOf("=");
      if (at > 0 && parts[i].slice(0, at).trim() === name) {
        try { return decodeURIComponent(parts[i].slice(at + 1).trim()); } catch (e) { return parts[i].slice(at + 1).trim(); }
      }
    }
    return "";
  }

  // The params the web player sends with every gateway call.
  function pageParams() {
    var lang = cookie("language") || cookie("userlanguageprod") || "en";
    var p = { lang: lang, language: lang, output: "jsonhp", web2: "true" };
    var fp = cookie("fingerprint");
    if (fp) p.fingerprint = fp;
    return p;
  }

  // One gateway call: type=GET<thing> plus its own params. The error names the
  // type and the status only (the URL carries the fingerprint).
  async function gateway(type, params) {
    var q = pageParams();
    q.type = type;
    for (var k in params) q[k] = params[k];
    var qs = Object.keys(q).map(function (k) { return encodeURIComponent(k) + "=" + encodeURIComponent(q[k]); }).join("&");
    var r = await fetch(GATEWAY + "?" + qs, { credentials: "include" });
    if (!r.ok) throw new Error("Anghami " + r.status + " for " + type);
    var j = await r.json();
    if (!j || j.status !== "ok") {
      var why = j && j.error && j.error.message ? String(j.error.message).slice(0, 120) : "not ok";
      throw new Error("Anghami " + type + ": " + why);
    }
    return j;
  }

  function art(id) {
    return id ? "https://artwork.anghcdn.co/?id=" + encodeURIComponent(String(id)) + "&size=600" : "";
  }

  function track(s) {
    var secs = Number(s.duration);
    return {
      source: "ang",
      id: "ang-" + String(s.id),
      title: String(s.title || ""),
      artist: String(s.artist || ""),
      album: String(s.album || ""),
      duration: Number.isFinite(secs) && secs > 0 ? Math.round(secs) : 0,
      art: art(s.coverArt || s.AlbumArt),
      isrc: "",
      url: "https://play.anghami.com/song/" + String(s.id),
      videoId: ""
    };
  }

  // A reply's own songs: the sections of type "song". The other sections
  // (videos, artists, "people also play") are not the list's songs.
  function songsOf(j, group) {
    var out = [];
    var secs = (j && j.sections) || [];
    for (var i = 0; i < secs.length; i++) {
      var s = secs[i];
      if (s.type !== "song" || (group && s.group !== group)) continue;
      var data = s.data || [];
      for (var k = 0; k < data.length; k++) if (data[k] && data[k].id) out.push(track(data[k]));
    }
    return out;
  }

  async function me() {
    // TODO(main agent): the signed-in profile endpoint and the cookie that marks a
    // sign-in are not known yet. Until then this says so instead of guessing.
    return { signedIn: false, todo: "Anghami sign-in endpoint not known yet" };
  }

  async function playlists() {
    // TODO(main agent): the signed-in user's playlists and the "Likes" list
    // (id "__liked__", first) need their gateway types. Nothing is guessed.
    return [];
  }

  async function tracks(playlistId) {
    var id = String(playlistId || "");
    if (id === "__liked__") {
      // TODO(main agent): the likes endpoint is not known yet.
      return [];
    }
    var j = await gateway("GETplaylistdata", { playlistid: id, buffered: "1" });
    return songsOf(j);
  }

  async function search(q, limit) {
    var want = Math.max(1, Math.min(Number(limit) || 20, 50));
    var j = await gateway("GETsearch", { query: String(q || "") });
    return songsOf(j, "songs").slice(0, want);
  }

  // A pasted play.anghami.com link: /song/<id>, /playlist/<id> or /album/<id>
  // (an optional language segment in front).
  async function resolve(url) {
    var u;
    try { u = new URL(String(url || "")); } catch (e) { throw new Error("not a link"); }
    if (!/(^|\.)anghami\.com$/.test(u.hostname)) throw new Error("not an Anghami link");
    var parts = u.pathname.split("/").filter(Boolean);
    var at = -1;
    for (var i = 0; i < parts.length; i++) if (/^(song|playlist|album)$/.test(parts[i])) { at = i; break; }
    var id = at >= 0 ? parts[at + 1] : "";
    if (!/^\d{1,20}$/.test(id || "")) throw new Error("unsupported Anghami link");
    var kind = parts[at];
    if (kind === "song") {
      var s = await gateway("GETsongdata", { songid: id });
      return { kind: "song", name: String(s.title || ""), tracks: s.id ? [track(s)] : [] };
    }
    if (kind === "playlist") {
      var p = await gateway("GETplaylistdata", { playlistid: id, buffered: "1" });
      return { kind: "playlist", name: String(p.name || p.PlaylistName || p.title || ""), tracks: songsOf(p) };
    }
    var a = await gateway("GETalbumdata", { albumid: id });
    return { kind: "album", name: String(a.name || a.title || ""), tracks: songsOf(a) };
  }

  window.__jbsvc = { service: "ang", me: me, playlists: playlists, tracks: tracks, search: search, resolve: resolve };
})();
