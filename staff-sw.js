/* TWISEND Staffs service worker.
   Registered ONLY from staff.html with scope "./staff.html", so it never controls index.html.
   Its cache name is separate from the customer site cache ("twisend-static-*"), which it never touches. */
const CACHE = "twisend-staffs-cache-v1";
const PRECACHE = ["./staff.html", "./staff-manifest.json", "./icon-192.png", "./icon-512.png", "./icon-maskable-192.png", "./icon-maskable-512.png", "./apple-touch-icon.png"];
const OWN = /\/(staff\.html|staff-manifest\.json|icon-192\.png|icon-512\.png|icon-maskable-192\.png|icon-maskable-512\.png|apple-touch-icon\.png)$/;

self.addEventListener("install", function (e) {
  e.waitUntil(
    caches.open(CACHE).then(function (c) {
      return Promise.all(PRECACHE.map(function (u) { return c.add(u).catch(function () {}); }));
    }).then(function () { return self.skipWaiting(); })
  );
});

self.addEventListener("activate", function (e) {
  e.waitUntil(
    caches.keys().then(function (keys) {
      // only ever delete OLD staff caches; never the customer caches
      return Promise.all(keys.filter(function (k) { return k.indexOf("twisend-staffs-") === 0 && k !== CACHE; }).map(function (k) { return caches.delete(k); }));
    }).then(function () { return self.clients.claim(); })
  );
});

self.addEventListener("fetch", function (e) {
  var req = e.request;
  if (req.method !== "GET") return;                                   // status updates, assignments, uploads: straight to the network
  var url;
  try { url = new URL(req.url); } catch (_) { return; }
  if (url.origin !== self.location.origin) return;                    // Supabase (supabase.co), OTP (railway.app), maps, etc.: never cached
  if (!OWN.test(url.pathname)) return;                                // anything that is not a staff file passes through untouched (e.g. index.html)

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
        if (req.mode === "navigate") return caches.match("./staff.html");
        return Response.error();
      });
    })
  );
});
