/* TWISEND service worker – network-first for static files, never touches live data. */
const CACHE = "twisend-static-v22";
// Customer files only. staff.html is intentionally not pre-cached (staff open it in the browser).
const PRECACHE = ["./", "./index.html", "./rider.webp", "./manifest.json", "./icon-192.png", "./icon-512.png", "./icon-maskable-192.png", "./icon-maskable-512.png", "./apple-touch-icon.png"];

self.addEventListener("install", function (e) {
  // cache.add each one separately so a missing icon never blocks installation
  e.waitUntil(
    caches.open(CACHE).then(function (c) {
      return Promise.all(PRECACHE.map(function (u) { return c.add(u).catch(function () {}); }));
    }).then(function () { return self.skipWaiting(); })
  );
});

self.addEventListener("activate", function (e) {
  e.waitUntil(
    caches.keys().then(function (keys) {
      return Promise.all(keys.filter(function (k) { return k !== CACHE; }).map(function (k) { return caches.delete(k); }));
    }).then(function () { return self.clients.claim(); })
  );
});

self.addEventListener("fetch", function (e) {
  var req = e.request;
  // 1. Anything that is not a GET (booking, status updates, OTP send/verify, RPC calls): browser handles it directly.
  if (req.method !== "GET") return;
  var url;
  try { url = new URL(req.url); } catch (_) { return; }
  // 2. Supabase, OTP server (railway.app) and every other outside host (maps, geocoding, routing): never cached.
  if (url.origin !== self.location.origin) return;
  if (/supabase\.(co|in)$|railway\.app$/.test(url.hostname)) return;
  if (url.protocol !== "http:" && url.protocol !== "https:") return;
  // Staff app files belong to the separate TWISEND Staffs app (staff-sw.js, cache "twisend-staffs-cache-v1"): never cache or serve them here.
  if (/\/(staff\.html|staff-sw\.js|staff-manifest\.json)$/.test(url.pathname)) return;

  // 3. Our own static files: network first, cache only as an offline fallback.
  e.respondWith(
    fetch(req).then(function (res) {
      if (res && res.status === 200 && res.type === "basic") {
        var copy = res.clone();
        caches.open(CACHE).then(function (c) { c.put(req, copy); });
      }
      return res;
    }).catch(function () {
      return caches.match(req, { ignoreSearch: true }).then(function (hit) {
        if (hit) return hit;
        if (req.mode === "navigate") return caches.match("./index.html");
        return Response.error();
      });
    })
  );
});
