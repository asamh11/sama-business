const CACHE_NAME = "sama-static-v2";
const scopePath = new URL(self.registration.scope).pathname;
const BASE_PATH = scopePath.endsWith("/") ? scopePath : `${scopePath}/`;
const assetUrl = (path) => {
  const normalized = String(path).split("/").filter(Boolean).join("/");
  return `${BASE_PATH}${normalized}`;
};
const STATIC_ASSETS = [assetUrl("offline.html"), assetUrl("icons/sama-icon.svg")];
const NEXT_STATIC_PREFIX = assetUrl("_next/static/");
const ICONS_PREFIX = assetUrl("icons/");

self.addEventListener("install", (event) => {
  event.waitUntil(caches.open(CACHE_NAME).then((cache) => cache.addAll(STATIC_ASSETS)));
  self.skipWaiting();
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys().then((keys) => Promise.all(
      keys.filter((key) => key.startsWith("sama-static-") && key !== CACHE_NAME)
        .map((key) => caches.delete(key))
    ))
  );
  self.clients.claim();
});

self.addEventListener("fetch", (event) => {
  const request = event.request;
  if (request.method !== "GET") return;
  const url = new URL(request.url);
  if (url.origin !== self.location.origin) return;

  // Never cache authenticated pages, API/RPC responses, user files, or financial data.
  if (request.mode === "navigate") {
    event.respondWith(fetch(request).catch(async () => {
      const cache = await caches.open(CACHE_NAME);
      return (await cache.match(assetUrl("offline.html"))) || Response.error();
    }));
    return;
  }

  if (url.pathname.startsWith(NEXT_STATIC_PREFIX) || url.pathname.startsWith(ICONS_PREFIX)) {
    event.respondWith((async () => {
      const cache = await caches.open(CACHE_NAME);
      const cached = await cache.match(request);
      const network = fetch(request).then((response) => {
        if (response.ok) cache.put(request, response.clone());
        return response;
      });
      return cached || network;
    })());
  }
});
