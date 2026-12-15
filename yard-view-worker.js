// Board pages always load from the network so the app uses the current release.
self.addEventListener("fetch", event => {
  if (event.request.mode !== "navigate") return;
  event.respondWith(fetch(event.request).catch(() => new Response(
    '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Yard View offline</title><main><h1>Yard View is offline</h1><p>Reconnect to see the live board.</p><a href="./">Try again</a></main></html>',
    {status:503,headers:{"Content-Type":"text/html; charset=utf-8"}}
  )));
});
