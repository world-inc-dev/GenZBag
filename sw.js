const CACHE_NAME = 'genzbag-shell-v53';
const BASE_URL = new URL('./', self.location.href);
const SHELL_URLS = [
  BASE_URL.href,
  new URL('index.html', BASE_URL).href,
  new URL('manifest.webmanifest', BASE_URL).href,
  new URL('app-icon.svg?v=6', BASE_URL).href
];

self.addEventListener('install', event => {
  event.waitUntil(
    caches.open(CACHE_NAME)
      .then(cache => cache.addAll(SHELL_URLS))
      .then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', event => {
  event.waitUntil(
    caches.keys()
      .then(keys => Promise.all(keys.filter(key => key.startsWith('genzbag-shell-') && key !== CACHE_NAME).map(key => caches.delete(key))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', event => {
  const request = event.request;
  const url = new URL(request.url);
  if (request.method !== 'GET' || url.origin !== self.location.origin) return;

  const refresh = fetch(request, { cache: 'no-store' }).then(response => {
    if (response && response.ok) {
      return caches.open(CACHE_NAME)
        .then(cache => cache.put(request, response.clone()))
        .catch(error => {
          console.warn('[GenZBag] Cache write failed.', error);
        })
        .then(() => response);
    }
    return response;
  });
  event.waitUntil(refresh.then(() => undefined).catch(error => {
    console.warn('[GenZBag] Cache refresh failed.', error);
  }));
  event.respondWith(
    (async () => {
      const cached = await caches.match(request);
      if (cached) return cached;
      try {
        return await refresh;
      } catch {
        const cached = await caches.match(request);
        if (cached) return cached;
        if (request.mode === 'navigate') {
          return (await caches.match(BASE_URL.href)) || Response.error();
        }
        return Response.error();
      }
    })()
  );
});
