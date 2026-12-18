// Form Studio's service worker (docs/plans/ipad/04-web-client.md §5). Design data is never cached: /api, /file and
// /healthz go to the network and nothing else. The page's own files are cache-first, keyed by the engine's version from
// /healthz, so a new build on the engine is picked up on the next launch; offline, the cached shell opens and says the
// engine is not answering (the page's own words for it).
const PREFIX = 'form-shell:';
let current = undefined;                       // the engine's version, once read; null when it cannot be

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil((async () => {
  await self.clients.claim();
  current = await version();
  const keep = name();
  for (const k of await caches.keys()) if (k.startsWith(PREFIX) && k !== keep) await caches.delete(k);
})()));

async function version() {
  try { const r = await fetch('/healthz', { cache: 'no-store' }); return (await r.json()).version || null; }
  catch { return null; }
}
const name = () => PREFIX + (current || 'unknown');
const key = req => new URL(req.url).pathname === '/pair' ? '/pair.html' : req;

self.addEventListener('fetch', e => {
  const req = e.request, url = new URL(req.url);
  if (url.origin !== location.origin || req.method !== 'GET') return;         // only our own reads
  if (/^\/(api|file|healthz|pair)(\/|$)/.test(url.pathname)) return;          // design data and pairing: the network only
  e.respondWith((async () => {
    if (current === undefined) current = await version();
    const cache = await caches.open(name());
    const hit = await cache.match(key(req));
    if (hit) return hit;
    const res = await fetch(req);
    if (res.ok && !res.headers.get('Set-Cookie')) await cache.put(key(req), res.clone());
    return res;
  })().catch(async () => {
    if (req.mode === 'navigate') {                                           // offline: the shell, never a browser error page
      const hit = await (await caches.open(name())).match('/');
      if (hit) return hit;
    }
    return Response.error();
  }));
});
