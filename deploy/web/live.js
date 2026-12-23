// A socket is only an invalidation signal. All photo data still comes from
// authenticated HTTP snapshots, including after a suspended tablet wakes up.
export function watchGallery(win, changed, expired) {
  if (!win.WebSocket || win.location.protocol !== "https:") return;
  let current, timer, stopped = false, delay = 1000;
  function disconnect() {
    win.clearTimeout(timer);
    const old = current;
    current = undefined;
    old?.close();
  }
  function stop() {
    stopped = true;
    disconnect();
  }
  function retry() {
    timer = win.setTimeout(connect, delay);
    delay = Math.min(delay * 2, 30000);
  }
  function connect() {
    if (stopped) return;
    disconnect();
    let socket;
    try {
      socket = current = new win.WebSocket("wss://" + win.location.host + "/ws?gallery=1");
    } catch {
      retry();
      return;
    }
    let greeted = false;
    socket.onmessage = event => {
      if (current !== socket) return;
      const { version } = JSON.parse(event.data);
      if (!version) return;
      delay = 1000;
      changed(version, !greeted);
      greeted = true;
    };
    socket.onclose = async event => {
      if (current !== socket) return;
      if (event.code === 1008) return expired();
      if (!greeted) {
        // The browser deliberately hides the HTTP status of failed upgrades.
        try {
          const response = await fetch("/api/session", { signal: AbortSignal.timeout(5000) });
          if (current !== socket) return;
          if ([401, 403].includes(response.status)) return expired();
        } catch { /* Also disconnected over HTTP. */ }
      }
      if (current === socket) retry();
    };
  }
  win.addEventListener("online", connect);
  win.addEventListener("offline", disconnect);
  win.document.addEventListener("visibilitychange", () => {
    if (!win.document.hidden) connect();
  });
  win.addEventListener("pagehide", stop);
  connect();
  return stop;
}
