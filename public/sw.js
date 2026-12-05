/**
 * Service Worker Oficial para Terminal de Carnicería (PWA Offline-First Endurecido)
 *
 * Estrategia de Seguridad y Caché:
 * - Solo cachea recursos estáticos GET del mismo origen (same-origin) sin credenciales Authorization.
 * - Nunca cachea llamadas a Supabase, APIs externas ni respuestas con Cache-Control: no-store.
 * - Navegación SPA: fallback a index.html desde caché para arranque offline.
 */

const CACHE_NAME = "carniceria-pos-v3";
const APP_SHELL = [
  "/",
  "/index.html",
  "/manifest.json",
  "/icon.svg",
  "/theme-init.js",
];

// 1. Instalación: Cachear recursos base del shell
self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME).then((cache) => {
      return cache.addAll(APP_SHELL).catch((err) => {
        console.warn("[SW] Precaché parcial:", err);
      });
    }).then(() => self.skipWaiting())
  );
});

// 2. Activación: Purgar cachés antiguas y tomar control inmediato
self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys().then((keys) => {
      return Promise.all(
        keys.map((k) => {
          if (k !== CACHE_NAME) {
            return caches.delete(k);
          }
        })
      );
    }).then(() => self.clients.claim())
  );
});

function isCacheableResponse(response, req) {
  if (!response || response.status !== 200 || response.type !== "basic") {
    return false;
  }
  const cacheControl = (response.headers.get("Cache-Control") || "").toLowerCase();
  if (cacheControl.includes("no-store") || cacheControl.includes("private")) {
    return false;
  }
  // Evitar cache poisoning: si el rewrite SPA devuelve text/html para un chunk .js/.css/fuente, NUNCA cachear
  if (req) {
    const pathname = new URL(req.url).pathname.toLowerCase();
    const contentType = (response.headers.get("Content-Type") || "").toLowerCase();
    const isAsset = /\.(js|mjs|css|woff2?|ttf|svg|png|jpg|jpeg|webp|json|ico)$/.test(pathname);
    if (isAsset && contentType.includes("text/html")) {
      return false;
    }
  }
  return true;
}

// 3. Intercepción estricta (solo GET same-origin sin Authorization)
self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;
  if (req.headers.has("Authorization")) return;

  const url = new URL(req.url);

  // Nunca interceptar ni cachear peticiones cross-origin (Supabase u otras APIs)
  if (url.origin !== self.location.origin) {
    return;
  }

  // Peticiones de navegación SPA: red primero y refrescar /index.html cacheado
  if (req.mode === "navigate") {
    event.respondWith(
      fetch(req)
        .then((networkResponse) => {
          if (networkResponse && networkResponse.status === 200) {
            const ct = (networkResponse.headers.get("Content-Type") || "").toLowerCase();
            if (ct.includes("text/html")) {
              const copy = networkResponse.clone();
              caches.open(CACHE_NAME).then((cache) => cache.put("/index.html", copy));
            }
          }
          return networkResponse;
        })
        .catch(() => {
          return caches.match("/index.html").then((cached) => cached || caches.match("/"));
        })
    );
    return;
  }

  // Recursos estáticos del mismo origen
  event.respondWith(
    caches.match(req).then((cachedResponse) => {
      if (cachedResponse) {
        fetch(req)
          .then((networkResponse) => {
            if (isCacheableResponse(networkResponse, req)) {
              const copy = networkResponse.clone();
              caches.open(CACHE_NAME).then((cache) => cache.put(req, copy));
            }
          })
          .catch(() => {});
        return cachedResponse;
      }

      return fetch(req)
        .then((networkResponse) => {
          if (isCacheableResponse(networkResponse, req)) {
            const responseToCache = networkResponse.clone();
            caches.open(CACHE_NAME).then((cache) => cache.put(req, responseToCache));
          }
          return networkResponse;
        })
        .catch(() => new Response("", { status: 503, statusText: "Offline" }));
    })
  );
});
