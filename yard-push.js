(() => {
  "use strict";
  const supported = "serviceWorker" in navigator && "PushManager" in window && "Notification" in window;
  const registration = supported ? navigator.serviceWorker.register("./yard-view-worker.js").catch(() => null) : Promise.resolve(null);
  async function subscription() {
    const worker = await registration;
    return worker ? worker.pushManager.getSubscription() : null;
  }
  async function settings(current, extra = {}) {
    const { data, error } = await window.YardAccountClient.rpc("manage_yard_push", {
      p_subscription: current?.toJSON() ?? null, ...extra
    });
    if (error) throw error;
    return data;
  }
  function applicationKey(key) {
    const base64 = key.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(key.length / 4) * 4, "=");
    return Uint8Array.from(atob(base64), value => value.charCodeAt(0));
  }
  function mount(anchor) {
    const section = document.createElement("section");
    section.className = "yard-account-notifications";
    section.innerHTML = '<h3>Notifications</h3><label><input type="checkbox" data-enable disabled> Enable notifications</label>' +
      '<div data-types hidden><label><input type="checkbox" data-chat> Team Chat</label>' +
      '<label><input type="checkbox" data-requests> Yard Requests</label></div><p role="status"></p>';
    anchor.after(section);
    const enable = section.querySelector("[data-enable]"), types = section.querySelector("[data-types]");
    const chat = section.querySelector("[data-chat]"), requests = section.querySelector("[data-requests]");
    const status = section.querySelector('[role="status"]');
    let state = null, busy = false, version = 0;
    function render() {
      enable.checked = Boolean(state?.enabled);
      enable.disabled = busy || !state?.publicKey;
      types.hidden = !state?.enabled;
      chat.disabled = busy || !state?.canChat;
      requests.disabled = busy || !state?.canRequests;
      chat.checked = Boolean(state?.chat && state?.canChat);
      requests.checked = Boolean(state?.requests && state?.canRequests);
    }
    async function refresh() {
      if (busy) return;
      if (!supported) {
        status.textContent = "On iPhone or iPad, add Yard View to your Home Screen and open it there to enable notifications.";
        return;
      }
      const token = ++version;
      try {
        if (!await registration) throw new Error("Worker unavailable");
        const current = await subscription();
        const record = await settings(current);
        if (token !== version || busy) return;
        state = { ...record, enabled: Boolean(current && Notification.permission === "granted" && record.enabled) };
        status.textContent = Notification.permission === "denied" ? "Allow notifications in your device settings." :
          !state.publicKey ? "Notification setup is temporarily unavailable." : "";
        render();
      } catch {
        if (token !== version) return;
        state = null;
        status.textContent = "Notifications are unavailable for this session.";
        render();
      }
    }
    enable.onchange = async () => {
      if (busy) return;
      const wanted = enable.checked;
      busy = true;version++;render();
      let current = null, created = false;
      try {
        if (wanted && await Notification.requestPermission() !== "granted") {
          status.textContent = "Allow notifications in your device settings.";
          return;
        }
        current = await subscription();
        if (!wanted) {
          if (current && !await current.unsubscribe()) throw new Error("Could not unsubscribe");
          state = { ...state, enabled: false };
          if (current) await settings(current, { p_remove: true }).catch(() => {});
          status.textContent = "Notifications are off on this device.";
          return;
        }
        if (!current) {
          const worker = await navigator.serviceWorker.ready;
          current = await worker.pushManager.subscribe({
            userVisibleOnly: true, applicationServerKey: applicationKey(state.publicKey)
          });
          created = true;
        }
        state = await settings(current, { p_chat: state.canChat, p_requests: state.canRequests });
        status.textContent = "Notifications are on for this device.";
      } catch {
        if (created) await current?.unsubscribe().catch(() => {});
        status.textContent = "Could not update notifications. Try again.";
      } finally { busy = false;render(); }
    };
    const changeTypes = async () => {
      if (busy || !state?.enabled) return;
      busy = true;version++;
      const nextChat = chat.checked, nextRequests = requests.checked;
      render();
      try {
        const current = await subscription();
        if (!current) throw new Error("No push subscription");
        state = await settings(current, { p_chat: nextChat, p_requests: nextRequests });
        status.textContent = "Notification preferences saved.";
      } catch { status.textContent = "Could not save notification preferences."; }
      finally { busy = false;render(); }
    };
    chat.onchange = requests.onchange = changeTypes;
    (document.getElementById("userEmail") || document.getElementById("userLabel"))
      ?.addEventListener("click", refresh);
    refresh();
  }
  window.YardPush = { mount };
})();