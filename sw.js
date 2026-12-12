/* OLLOOS · service worker
   Notifiche push e click sull'avviso. Nessuna cache: l'app resta sempre
   aggiornata e non introduce pagine offline "fantasma". Il listener fetch
   è intenzionalmente vuoto (nessun respondWith) e serve solo a mantenere
   il service worker installabile come PWA. */
'use strict';

self.addEventListener('fetch', function () {
  /* Nessuna intercettazione: ogni richiesta va in rete come prima. */
});

self.addEventListener('install', function (event) {
  event.waitUntil(self.skipWaiting());
});

self.addEventListener('activate', function (event) {
  event.waitUntil(self.clients.claim());
});

self.addEventListener('push', function (event) {
  var data = {};
  try { data = event.data ? event.data.json() : {}; } catch (e) {
    try { data = { body: event.data ? event.data.text() : '' }; } catch (_) {}
  }
  var title = data.title || 'OLLOOS';
  var body = data.body || 'Hai una nuova notifica.';
  var url = data.url || '/';
  var tag = data.kind ? ('olloos-' + data.kind) : 'olloos-notify';
  event.waitUntil(
    self.registration.showNotification(title, {
      body: body,
      tag: tag,
      renotify: true,
      silent: false,
      data: { url: url }
    })
  );
});

self.addEventListener('notificationclick', function (event) {
  event.notification.close();
  var target = (event.notification.data && event.notification.data.url) || '/';
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(function (list) {
      for (var i = 0; i < list.length; i++) {
        var c = list[i];
        if ('focus' in c) {
          try { c.navigate(target); } catch (e) {}
          return c.focus();
        }
      }
      if (self.clients.openWindow) return self.clients.openWindow(target);
    })
  );
});
