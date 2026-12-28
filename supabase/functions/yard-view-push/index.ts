import webpush from "npm:web-push@3.6.7";

const site = "https://collablanding.github.io/live-dock-board/";
const endpointHosts = /^(fcm\.googleapis\.com|([a-z0-9-]+\.)*push\.apple\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)+notify\.windows\.com)$/;

Deno.serve(async (request) => {
  const secret = request.headers.get("x-yard-push-secret");
  if (request.method !== "POST" || !secret || !/^[a-f0-9]{64}$/.test(secret)) {
    return new Response(null, { status: 401 });
  }
  const payload = await request.json().catch(() => null);
  if (!payload || !["initialize", "chat", "requests"].includes(payload.kind) ||
      (payload.kind !== "initialize" && !/^\d{1,19}$/.test(payload.eventId))) {
    return new Response(null, { status: 400 });
  }
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  async function dispatch(args: Record<string, unknown> = {}) {
    return fetch(Deno.env.get("SUPABASE_URL") + "/rest/v1/rpc/yard_push_dispatch", {
      method: "POST",
      headers: { apikey: serviceKey, Authorization: "Bearer " + serviceKey, "Content-Type": "application/json" },
      body: JSON.stringify({ p_secret: secret, p_kind: payload.kind, p_event_id: payload.eventId, ...args }),
    });
  }
  if (payload.kind === "initialize") {
    const keys = webpush.generateVAPIDKeys();
    const result = await dispatch({ p_public_key: keys.publicKey, p_private_key: keys.privateKey });
    if (!result.ok) return new Response(null, { status: 502 });
    return new Response(null, { status: (await result.json())?.ready ? 204 : 401 });
  }

  const response = await dispatch();
  if (!response.ok) return new Response(null, { status: 502 });
  const config = await response.json();
  if (!config) return new Response(null, { status: 401 });

  const subscriptions: webpush.PushSubscription[] = config.subscriptions;
  for (let start = 0; start < subscriptions.length; start += 20) {
    await Promise.all(subscriptions.slice(start, start + 20).map(async (subscription) => {
      try {
        const endpoint = new URL(subscription.endpoint);
        if (endpoint.protocol !== "https:" || endpoint.port || endpoint.username || endpoint.password ||
            !endpointHosts.test(endpoint.hostname)) return;
        await webpush.sendNotification(subscription, JSON.stringify({ kind: payload.kind }), {
          TTL: 300,
          timeout: 8000,
          vapidDetails: { subject: site, publicKey: config.publicKey, privateKey: config.privateKey },
        });
      } catch (error) {
        const status = (error as { statusCode?: number }).statusCode;
        if (status === 404 || status === 410) await dispatch({ p_endpoint: subscription.endpoint });
        else console.warn("Yard push failed", status ?? "network");
      }
    }));
  }
  return new Response(null, { status: 204 });
});