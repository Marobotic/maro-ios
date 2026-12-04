// Jukebox reader for Apple Music (source "am"). Shared by every Jukebox app:
// the server hands this file out at GET /cache/websvc/am.js and each app injects
// it into the signed-in music.apple.com page (its own persistent profile). The
// contract is in plans/apple-music-anghami.md.
//
// Defines window.__jbsvc, every call async and returning plain JSON:
//   me()                -> {signedIn, name?, plan?}
//   playlists()         -> [{source:"am", id, name, count, art, owner}], "Favorite Songs" first as id "__liked__"
//   tracks(playlistId)  -> [Track], every page ("__liked__" = Favorite Songs)
//   search(q, limit)    -> [Track]
//   resolve(url)        -> {kind:"song"|"playlist"|"album", name?, tracks:[Track]}
// Track: {source:"am", id:"am-<catalogId>" | "am-l-<libraryId, . -> _>", title, artist, album,
//         duration (seconds, number), art (~600px), isrc, url, videoId:""}
//
// Reads go to amp-api.music.apple.com from the page, with the page's own MusicKit
// tokens. The tokens stay inside this closure: nothing returned, thrown or logged
// ever holds one.
(function () {
  "use strict";
  var API = "https://amp-api.music.apple.com";
  var PAGE = 100;       // the API's page size for library lists
  var MAX_PAGES = 300;  // a hard stop, 30000 songs

  function kit() {
    var mk = window.MusicKit && window.MusicKit.getInstance && window.MusicKit.getInstance();
    return mk || null;
  }

  // MusicKit can still be loading right after the page opens: wait for it.
  async function ready() {
    for (var i = 0; i < 40; i++) {
      var mk = kit();
      if (mk && mk.developerToken) return mk;
      await new Promise(function (r) { setTimeout(r, 250); });
    }
    throw new Error("Apple Music web player is not ready");
  }

  function storefront(mk) {
    return String((mk && (mk.storefrontId || mk.storefrontCountryCode)) || "us").toLowerCase();
  }

  // One GET. `path` starts with /v1/. Retries a rate limit or a server hiccup
  // twice. Errors name the status and the path, never a header.
  async function get(path) {
    var mk = await ready();
    var headers = { Authorization: "Bearer " + mk.developerToken };
    if (mk.musicUserToken) headers["media-user-token"] = mk.musicUserToken;
    var last = 0;
    for (var attempt = 0; attempt < 3; attempt++) {
      var r = await fetch(API + path, { headers: headers });
      if (r.ok) return r.json();
      last = r.status;
      if (last !== 429 && last < 500) break;
      await new Promise(function (res) { setTimeout(res, 1200 * (attempt + 1)); });
    }
    throw new Error("Apple Music " + last + " for " + path.split("?")[0]);
  }

  // Every item of a list, page after page by offset (the API's own `next` link
  // drops include= and limit=, so it is not followed).
  async function all(path, params) {
    var out = [];
    var total = Infinity;
    for (var page = 0; page < MAX_PAGES && out.length < total; page++) {
      var j = await get(path + "?" + (params ? params + "&" : "") + "limit=" + PAGE + "&offset=" + out.length);
      var data = (j && j.data) || [];
      if (j && j.meta && typeof j.meta.total === "number") total = j.meta.total;
      for (var i = 0; i < data.length; i++) out.push(data[i]);
      if (data.length < PAGE && !(j && j.next)) break;
      if (!data.length) break;
    }
    return out;
  }

  function art(a, size) {
    var u = a && a.url;
    if (!u) return "";
    size = size || 600;
    return String(u).replace("{w}", size).replace("{h}", size).replace("{c}", "").replace("{f}", "jpg");
  }

  function secs(ms) {
    var n = Number(ms);
    return Number.isFinite(n) && n > 0 ? Math.round(n / 1000) : 0;
  }

  // A catalog song, or a library song with its catalog twin (include=catalog).
  function track(item, sf) {
    var at = item.attributes || {};
    var cat = item.relationships && item.relationships.catalog && item.relationships.catalog.data && item.relationships.catalog.data[0];
    var ca = (cat && cat.attributes) || {};
    var isLibrary = /^i\./.test(String(item.id)) || item.type === "library-songs";
    var catalogId = "";
    if (!isLibrary) catalogId = String(item.id);
    else if (cat && cat.id) catalogId = String(cat.id);
    else if (at.playParams && at.playParams.catalogId) catalogId = String(at.playParams.catalogId);
    var id = catalogId ? "am-" + catalogId : "am-l-" + String(item.id).replace(/\./g, "_");
    var songUrl = catalogId ? "https://music.apple.com/" + sf + "/song/" + catalogId : "";
    return {
      source: "am",
      id: id,
      title: String(at.name || ca.name || ""),
      artist: String(at.artistName || ca.artistName || ""),
      album: String(at.albumName || ca.albumName || ""),
      duration: secs(at.durationInMillis) || secs(ca.durationInMillis),
      art: art(at.artwork, 600) || art(ca.artwork, 600),
      isrc: String(ca.isrc || at.isrc || ""),
      url: songUrl || String(ca.url || at.url || ""),
      videoId: ""
    };
  }

  // The user's "Favorite Songs": the one library playlist so named, else the first nobody can
  // edit or delete (the name is localised). Exactly one list is "__liked__".
  function favorites(lists) {
    var byName = lists.filter(function (p) { return /^favou?rite songs$/i.test(String((p.attributes || {}).name || "")); })[0];
    if (byName) return byName;
    return lists.filter(function (p) {
      var a = p.attributes || {};
      return a.canEdit === false && a.canDelete === false && !a.hasCatalog;
    })[0] || null;
  }

  async function libraryPlaylists() {
    return all("/v1/me/library/playlists", "");
  }

  async function me() {
    var mk;
    try { mk = await ready(); } catch (e) { return { signedIn: false }; }
    if (!mk.musicUserToken || mk.isAuthorized === false) return { signedIn: false };
    var out = { signedIn: true };
    try {
      var j = await get("/v1/me/account?meta=subscription");
      var sub = j && j.meta && j.meta.subscription;
      if (sub) out.plan = sub.active ? "Apple Music" : "none";
    } catch (e) { /* signed in, plan unknown */ }
    return out;
  }

  async function playlists() {
    await ready();
    var lists = await libraryPlaylists();
    var fav = favorites(lists);
    var rows = [];
    var queue = lists.slice();
    // The count is the list's own total: one tiny read each, four at a time.
    async function worker() {
      for (;;) {
        var p = queue.shift();
        if (!p) return;
        var count = 0;
        try {
          var j = await get("/v1/me/library/playlists/" + encodeURIComponent(p.id) + "/tracks?limit=1");
          count = (j && j.meta && Number(j.meta.total)) || 0;
        } catch (e) { count = 0; }
        var isFav = p === fav;
        var a = p.attributes || {};
        rows.push({
          order: lists.indexOf(p),
          row: { source: "am", id: isFav ? "__liked__" : String(p.id), name: isFav ? "Favorite Songs" : String(a.name || ""),
                 count: count, art: art(a.artwork, 600), owner: "" }
        });
      }
    }
    await Promise.all([worker(), worker(), worker(), worker()]);
    rows.sort(function (x, y) {
      var lx = x.row.id === "__liked__" ? 0 : 1, ly = y.row.id === "__liked__" ? 0 : 1;
      return lx - ly || x.order - y.order;
    });
    return rows.map(function (x) { return x.row; });
  }

  async function tracks(playlistId) {
    var mk = await ready();
    var sf = storefront(mk);
    var id = String(playlistId || "");
    if (id === "__liked__") {
      var fav = favorites(await libraryPlaylists());
      if (!fav) return [];
      id = fav.id;
    }
    var items = await all("/v1/me/library/playlists/" + encodeURIComponent(id) + "/tracks", "include=catalog");
    return items.filter(function (x) { return !/music-videos$/.test(String(x.type)); })
      .map(function (x) { return track(x, sf); });
  }

  async function search(q, limit) {
    var mk = await ready();
    var sf = storefront(mk);
    var want = Math.max(1, Math.min(Number(limit) || 20, 50));
    var out = [];
    while (out.length < want) {
      var n = Math.min(25, want - out.length);
      var j = await get("/v1/catalog/" + sf + "/search?types=songs&term=" + encodeURIComponent(String(q || "")) + "&limit=" + n + "&offset=" + out.length);
      var data = (j && j.results && j.results.songs && j.results.songs.data) || [];
      for (var i = 0; i < data.length; i++) out.push(track(data[i], sf));
      if (data.length < n) break;
    }
    return out.slice(0, want);
  }

  // A pasted music.apple.com link: a song, an album (or a song inside one,
  // ?i=<songId>) or a catalog playlist.
  async function resolve(url) {
    var mk = await ready();
    var u;
    try { u = new URL(String(url || "")); } catch (e) { throw new Error("not a link"); }
    if (!/(^|\.)music\.apple\.com$/.test(u.hostname)) throw new Error("not an Apple Music link");
    var parts = u.pathname.split("/").filter(Boolean);
    var sf = /^[a-z]{2}$/i.test(parts[0] || "") ? parts.shift().toLowerCase() : storefront(mk);
    var kind = parts[0];
    var last = parts[parts.length - 1] || "";
    var song = u.searchParams.get("i") || (kind === "song" && /^\d+$/.test(last) ? last : "");
    if (song) {
      var s = await get("/v1/catalog/" + sf + "/songs/" + encodeURIComponent(song));
      var item = s && s.data && s.data[0];
      return { kind: "song", name: item && item.attributes ? String(item.attributes.name || "") : "", tracks: item ? [track(item, sf)] : [] };
    }
    if (kind === "album" && last) {
      var a = await get("/v1/catalog/" + sf + "/albums/" + encodeURIComponent(last));
      var al = a && a.data && a.data[0];
      var songs = await all("/v1/catalog/" + sf + "/albums/" + encodeURIComponent(last) + "/tracks", "");
      return { kind: "album", name: al && al.attributes ? String(al.attributes.name || "") : "",
               tracks: songs.filter(function (x) { return x.type === "songs"; }).map(function (x) { return track(x, sf); }) };
    }
    if (kind === "playlist" && last) {
      var p = await get("/v1/catalog/" + sf + "/playlists/" + encodeURIComponent(last));
      var pl = p && p.data && p.data[0];
      var all2 = await all("/v1/catalog/" + sf + "/playlists/" + encodeURIComponent(last) + "/tracks", "");
      return { kind: "playlist", name: pl && pl.attributes ? String(pl.attributes.name || "") : "",
               tracks: all2.filter(function (x) { return x.type === "songs"; }).map(function (x) { return track(x, sf); }) };
    }
    throw new Error("unsupported Apple Music link");
  }

  window.__jbsvc = { service: "am", me: me, playlists: playlists, tracks: tracks, search: search, resolve: resolve };
})();
