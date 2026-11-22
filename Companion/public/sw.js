'use strict';
// This allowlist is the entire cache surface. No API or user data is cached.
const CACHE = 'vaulty-shell-v1';
const SHELL = ['/', '/index.html', '/styles.css', '/app.js', '/manifest.webmanifest', '/icons/icon-192.png', '/icons/icon-512.png', '/icons/apple-touch-icon.png'];
self.addEventListener('install', event => {
  event.waitUntil(caches.open(CACHE).then(cache => cache.addAll(SHELL)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', event => {
  event.waitUntil(caches.keys().then(keys => Promise.all(keys.filter(key => key.startsWith('vaulty-shell-') && key !== CACHE).map(key => caches.delete(key)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  if (event.request.method !== 'GET' || url.origin !== self.location.origin || url.search || !SHELL.includes(url.pathname)) return;
  // Navigation responses are never written to cache: the shell was pre-cached
  // from the known static root at install. API responses bypass this handler.
  event.respondWith(fetch(event.request, { cache: 'no-store' }).catch(() => caches.match(url.pathname)).then(response => response || Response.error()));
});
self.addEventListener('push', event => {
  // Deliberately do not read event.data, including any text or URL in it.
  event.waitUntil(self.registration.showNotification('Momentum has a message', {
    body: 'Open Vaulty to read it.', icon: '/icons/icon-192.png',
    badge: '/icons/icon-192.png', tag: 'vaulty-momentum',
    data: null
  }));
});
self.addEventListener('notificationclick', event => {
  event.notification.close();
  const root = new URL('/', self.location.origin).href;
  event.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(async windows => {
    for (const client of windows) {
      if (new URL(client.url).origin === self.location.origin) {
        // Ignore notification payloads. Always land on the same-origin root.
        await client.navigate(root);
        return client.focus();
      }
    }
    return self.clients.openWindow(root);
  }));
});
