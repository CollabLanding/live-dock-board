// Board pages always load from the network so the app uses the current release.
self.addEventListener("fetch", event => {
  if (event.request.mode !== "navigate") return;
  event.respondWith(fetch(event.request).catch(() => new Response(
    '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Yard View offline</title><main><h1>Yard View is offline</h1><p>Reconnect to see the live board.</p><a href="./">Try again</a></main></html>',
    {status:503,headers:{"Content-Type":"text/html; charset=utf-8"}}
  )));
});

self.addEventListener("install", event => event.waitUntil(self.skipWaiting()));
self.addEventListener("activate", event => event.waitUntil(self.clients.claim()));
self.addEventListener("push", event => {
  let kind;
  try { kind = event.data?.json().kind; } catch { return; }
  if (kind !== "chat" && kind !== "requests") return;
  event.waitUntil(self.registration.showNotification("Yard View", {
    body: kind === "chat" ? "New Team Chat message" : "New yard request",
    icon: new URL("yard-view-192.png", self.registration.scope).href,
    tag: "yard-view-" + kind,
    renotify: true,
    data: { kind }
  }));
});
self.addEventListener("notificationclick", event => {
  event.notification.close();
  const kind = event.notification.data?.kind;
  if (kind !== "chat" && kind !== "requests") return;
  event.waitUntil((async () => {
    const target = new URL(self.registration.scope);
    const windows = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
    const yard = windows.find(client => {
      const url = new URL(client.url);
      return url.origin === target.origin &&
        [target.pathname, target.pathname + "index.html"].includes(url.pathname);
    });
    if (yard) {
      await yard.focus();
      yard.postMessage({ type: "yard-view-notification", kind });
    } else {
      target.searchParams.set("yardNotification", kind);
      await self.clients.openWindow(target.href);
    }
  })());
});
