if ("serviceWorker" in navigator) {
  navigator.serviceWorker.register("./yard-view-worker.js").catch(error => {
    console.warn("Yard View service worker could not register.", error);
  });
}
