// SHELL is supplied by webapp.py from the same allowlist as the static routes.
// Keep disposable bytes entirely separate from the durable edit queue.
const media = /^\/api\/photos\/[1-9][0-9]*\/(thumb|preview|portrait)$/;
const annotations = /^\/api\/people\/[1-9][0-9]*$/;
let connection;
function database() {
  return connection ??= new Promise((resolve, reject) => {
    const open = indexedDB.open("luma2-previews", 1);
    open.onupgradeneeded = () => {
      open.result.createObjectStore("bytes");
      open.result.createObjectStore("meta");
      const sizes = open.result.createObjectStore("sizes");
      sizes.createIndex("oldest", ["page", "time"]);
      sizes.createIndex("photos", "photos", { multiEntry: true });
    };
    open.onsuccess = () => resolve(open.result);
    open.onerror = () => reject(open.error);
  });
}

async function transaction(mode, run) {
  const db = await database();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(["bytes", "meta", "sizes"], mode);
    const request = run(tx.objectStore("bytes"), tx.objectStore("meta"), tx.objectStore("sizes"));
    tx.oncomplete = () => resolve(request?.result);
    tx.onabort = () => reject(tx.error);
  });
}

const MiB = 1048576;
const device = new URL(self.location.href).searchParams.get("device");
const ceiling = ({ phone: 512, tablet: 2048 }[device] || 5120) * MiB;

// Count catalog pages as well as images. Keep a size index so eviction never
// has to load image bodies or scan the entire cache. Reserve 8 MiB for edits.
async function storePreview(path, entry, before, current = () => true) {
  const catalog = entry && !media.test(path) ? decode(entry.body) : null;
  const photos = catalog?.items?.map(item => item.photo) ?? [];
  const folders = path === "/api/folders" && catalog ?
    { inventory: catalog.inventory, settled: catalog.settled, journal: catalog.journal } : undefined;
  let estimate;
  try { estimate = await navigator.storage?.estimate(); } catch { /* optional */ }
  await transaction("readwrite", (bytes, meta, sizes) => {
    if (generation !== before || !current()) return;
    const total = meta.get("total");
    const existing = sizes.get(path);
    existing.onsuccess = () => {
      // Two tabs may finish the same request out of order. Keep the latest
      // authenticated inventory and rating snapshot for a cold offline open.
      const previous = existing.result?.folders;
      if (folders && previous && (BigInt(previous.inventory) > BigInt(folders.inventory) ||
          previous.inventory === folders.inventory && (BigInt(previous.journal ?? 0) > BigInt(folders.journal ?? 0) ||
          Number(previous.settled) > Number(folders.settled)))) return;
      const used = total.result || 0;
      const quota = estimate?.quota;
      const free = quota - Math.max(0, (estimate?.usage || 0) - used) - 8 * MiB;
      const limit = Number.isFinite(free) ? Math.max(0, Math.min(ceiling, free)) : ceiling;
      meta.put(limit, "budget");
      let size = used - (existing.result?.size || 0);
      if (existing.result) {
        sizes.delete(path);
        bytes.delete(path);
      }
      const incoming = entry?.body.byteLength || 0;
      if (incoming && incoming <= limit) size += incoming;
      function finish() {
        if (incoming && incoming <= limit) {
          bytes.put(entry, path);
          sizes.put({ photos, folders, size: incoming, page: Number(!media.test(path)), time: Date.now() }, path);
        }
        meta.put(size, "total");
      }
      if (size <= limit) return finish();
      const oldest = sizes.index("oldest").openCursor();
      oldest.onsuccess = () => {
        const cursor = oldest.result;
        if (!cursor || size <= limit) return finish();
        size -= cursor.value.size;
        bytes.delete(cursor.primaryKey);
        cursor.delete();
        cursor.continue();
      };
    };
  });
}

async function snapshot(response) {
  const headers = [...response.headers].filter(([name]) =>
    !["content-encoding", "content-length", "transfer-encoding"].includes(name));
  return { body: await response.arrayBuffer(), headers };
}

function expiry(response) {
  // Never extend access beyond the server session or twelve hours locally.
  const limit = Number(response.headers.get("X-Luma-Expires")) * 1000;
  return Math.min(limit, Date.now() + 12 * 3600000);
}

// Keep the offline lease independent of the preview DB. A zero lease retains
// previews behind login. A missing lease requires a purge before re-entry,
// even when IndexedDB was unavailable during a requested clear.
const access = "luma2-offline-access";
let generation = 0, signingOut = 0;
let locked = false;

async function purge() {
  await transaction("readwrite", (bytes, meta, sizes) => {
    bytes.clear();
    meta.clear();
    sizes.clear();
  });
}

async function authorize(expires, before, shell) {
  if (before !== generation || signingOut) return;
  const cache = await caches.open(access);
  if (!await cache.match("/")) await purge();
  if (before !== generation) return;
  await transaction("readwrite", bytes => {
    for (const [path, entry] of shell) bytes.put(entry, path);
  });
  if (before !== generation) return;
  await cache.put("/", new Response(String(expires)));
  if (before === generation) locked = false;
}

async function lock(clear = false) {
  generation++;
  locked = true;
  try {
    const cache = await caches.open(access);
    if (clear) await cache.delete("/");
    else if (await cache.match("/")) await cache.put("/", new Response("0"));
  } catch {
    // Even updating a small marker may fail at the storage limit.
    try { await caches.delete(access); }
    catch { await self.registration.unregister(); }
  }
}

self.addEventListener("install", event => event.waitUntil((async () => {
  const before = generation;
  const shell = await Promise.all(["/", ...SHELL].map(async path => {
    const response = await fetch(path);
    if (!response.ok || path === "/" && !response.headers.has("X-Luma-Expires")) throw Error("login required");
    return [path, await snapshot(response), expiry(response)];
  }));
  await authorize(shell[0][2], before, shell);
  const previous = self.registration?.active?.scriptURL;
  if (previous && new URL(previous).searchParams.get("site") !== "2") await self.skipWaiting();
})()));

self.addEventListener("activate", event => event.waitUntil(self.clients.claim()));

self.addEventListener("message", event => {
  if (event.data === "luma2-session-expired") event.waitUntil(lock());
});

const decode = body => JSON.parse(new TextDecoder().decode(body));

// Update each affected page once, even for an entire filmstrip. A delayed
// receipt must not rewind a photo the tablet has since seen on another tab.
async function updatePages(edit, response, before) {
  const result = await response.json();
  if (edit?.edits) {
    for (const [index, change] of edit.edits.entries()) {
      const receipt = result.receipts?.[index];
      if (receipt?.journal) await updatePages(change, Response.json(receipt,
        { headers: { "X-Luma-Journal": receipt.journal } }), before);
    }
    return;
  }
  if (edit && (result.id !== edit.id || result.field !== edit.field ||
      !["accepted", "stale"].includes(result.status))) return;
  const journal = edit ? response.headers.get("X-Luma-Journal") : result.version.journal;
  const changes = edit ? new Map([[edit.photo, result]]) : new Map(result.items.map(item => [item.photo, item]));
  if (!changes.size) return;
  await transaction("readwrite", (bytes, meta, sizes) => {
    if (generation !== before) return;
    const total = meta.get("total");
    const index = sizes.index("photos");
    const pages = [...changes.keys()].map(photo => index.getAllKeys(photo));
    let delta = 0;
    pages.at(-1).onsuccess = () => {
      for (const path of new Set(pages.flatMap(page => page.result))) patch(path);
    };
    function patch(path) {
      const size = sizes.get(path);
      const read = bytes.get(path);
      read.onsuccess = () => {
        const entry = read.result;
        const catalog = decode(entry.body);
        let changed = false;
        for (const item of catalog.items) {
          const state = changes.get(item.photo);
          if (!state) continue;
          const known = entry.seen?.[item.photo] ?? catalog.version?.journal ?? "0";
          if (journal && (BigInt(known) > BigInt(journal) || edit && known === journal)) continue;
          if (state.field) (item.marks ??= {})[state.field] = state.mark;
          else item.rating = state.rating;
          if (state.marks) item.marks = state.marks;
          // A receipt only covers one field. The next full state at the
          // same version must still be able to refresh the other fields.
          if (journal) (entry.seen ??= {})[item.photo] = journal;
          changed = true;
        }
        if (!changed) return;
        entry.body = new TextEncoder().encode(JSON.stringify(catalog)).buffer;
        delta += entry.body.byteLength - size.result.size;
        sizes.put({ ...size.result, size: entry.body.byteLength }, path);
        bytes.put(entry, path);
        meta.put(total.result + delta, "total");
      };
    }
  });
}

async function updateAnnotation(path, submitted, before, edit = submitted) {
  await transaction("readwrite", (bytes, meta, sizes) => {
    if (generation !== before) return;
    const total = meta.get("total"), size = sizes.get(path), read = bytes.get(path);
    read.onsuccess = () => {
      const entry = read.result;
      if (!entry || !size.result) return;
      const page = decode(entry.body);
      if (edit.person && edit.person.frame !== page.frame) return;
      const list = edit.person ? page.people : page.profiles;
      const index = list.findIndex(row => row.id === edit.id);
      if (list[index]?.version !== submitted.base) return;
      const saved = { id: edit.id, version: edit.version, source: edit.source || "Web" };
      if (edit.person) saved.person = edit.person;
      else saved.profile = { cn: edit.profile.cn };
      if (index < 0) list.push(saved);
      else list[index] = saved;
      entry.body = new TextEncoder().encode(JSON.stringify(page)).buffer;
      meta.put(total.result + entry.body.byteLength - size.result.size, "total");
      sizes.put({ ...size.result, size: entry.body.byteLength }, path);
      bytes.put(entry, path);
    };
  });
}

async function cached(path, before) {
  if (locked) return;
  const lease = await (await caches.open(access)).match("/");
  if (!lease || !(Number(await lease.text()) > Date.now())) return;
  let entry = await transaction("readonly", bytes => bytes.get(path));
  if (!entry && media.test(path) && !path.endsWith("/portrait")) {
    const alternate = path.endsWith("/preview") ? path.replace(/preview$/, "thumb") : path.replace(/thumb$/, "preview");
    entry = await transaction("readonly", bytes => bytes.get(alternate));
  }
  if (!entry) return;
  if (path === "/api/photos" || path.startsWith("/api/photos?")) {
    const page = decode(entry.body);
    const available = new Set();
    await transaction("readonly", (_, meta, sizes) => {
      for (const item of page.items) {
        for (const kind of ["thumb", "preview"]) {
          const read = sizes.get("/api/photos/" + item.revision + "/" + kind);
          read.onsuccess = () => { if (read.result) available.add(item); };
        }
      }
    });
    page.items = page.items.filter(item => available.has(item));
    entry.body = JSON.stringify(page);
  }
  const budget = await transaction("readonly", (_, meta) => meta.get("budget"));
  if (generation !== before) return;
  const headers = new Headers(entry.headers);
  headers.set("X-Luma-Budget", String(budget ?? ceiling));
  return new Response(entry.body, { headers });
}

// Only track overlapping requests. A late 200 must not undo a newer 404,
// even if it was still reading the body or waiting for the quota estimate.
const pendingImages = new Map();
// One grid page, plus room for the viewer and its neighbors. When storage
// stalls, skip extra copies before cloning the body. Always process 404s.
const slots = { thumb: 72, preview: 4, portrait: 2 };
async function saveImage(path, kind, network, before) {
  const state = pendingImages.get(path) ?? { pending: 0, sent: 0, latest: 0 };
  pendingImages.set(path, state);
  state.pending++;
  const id = ++state.sent;
  let copying = false;
  try {
    const response = await network;
    if (before !== generation || id < state.latest || ![200, 404].includes(response.status)) return;
    if (response.status === 200) {
      if (!slots[kind]) return;
      slots[kind]--;
      copying = true;
    }
    state.latest = id;
    const entry = copying ? await snapshot(response.clone()) : null;
    await storePreview(path, entry, before, () => id === state.latest);
  } catch { /* A failed offline copy must not affect the online image. */ }
  finally {
    if (copying) slots[kind]++;
    if (--state.pending === 0) pendingImages.delete(path);
  }
}

async function serve(event, path) {
  const { request } = event;
  const before = generation;
  const root = path === "/";
  const preview = path.startsWith("/api/photos") || path === "/api/folders" || annotations.test(path);
  const edit = path === "/api/ratings" ? request.clone() : null;
  const manual = annotations.test(path) && request.method === "POST" ? request.clone() : null;
  let response, saving;
  try {
    const network = fetch(request);
    // Register synchronously. Clone before the page can consume the stream,
    // but let it display the image while the offline copy is still being saved.
    const image = media.exec(path);
    if (image) {
      saving = saveImage(path, image[1], network, before);
      event.waitUntil(saving);
    }
    response = await network;
  } catch (error) {
    const fallback = request.method === "GET" && await cached(path, before);
    if (!fallback) throw error;
    return fallback;
  }
  if ([401, 403].includes(response.status) || root && response.ok && !expiry(response)) {
    await lock();
  } else if (response.ok && manual) {
    try {
      const receipt = await response.clone().json();
      if (receipt.status === "accepted") {
        await updateAnnotation(path, await manual.json(), before, receipt.current);
      }
    } catch { /* A full read can refresh the preview later. */ }
  } else if (response.ok && (edit || path === "/api/photo-states")) {
    try { await updatePages(edit && await edit.json(), response.clone(), before); }
    catch { /* The server receipt remains authoritative. */ }
  } else if (response.status === 404 && preview) {
    await (saving ?? storePreview(path, null, before).catch(() => {}));
  } else if (!saving && response.status === 200 && request.method === "GET") {
    try {
      const entry = await snapshot(response.clone());
      if (annotations.test(path)) {
        // Only the verified frame and saved manual observations. Exclude
        // session-bound handles, contact details and private profile notes.
        const { frame, people, profiles, cos } = decode(entry.body);
        const names = profiles.map(({ id, version, source, profile }) =>
          ({ id, version, source, profile: { cn: profile.cn } }));
        entry.body = new TextEncoder().encode(JSON.stringify({ frame, people, profiles: names, cos })).buffer;
      }
      if (preview) await storePreview(path, entry, before);
      else if (root) await authorize(expiry(response), before, [[path, entry]]);
      else if (before === generation) await transaction("readwrite", bytes => bytes.put(entry, path));
    } catch { /* The network response is still usable when storage is full. */ }
  }
  return response;
}

self.addEventListener("fetch", event => {
  const { request } = event;
  const { origin, pathname, search } = new URL(request.url);
  if (origin !== self.location.origin) return;
  if (request.method !== "GET") {
    if (pathname === "/logout") {
      const clear = request.headers.get("X-Luma-Logout") === "clear";
      signingOut++;
      const revoked = lock(clear);
      const response = fetch(request);
      event.respondWith(Promise.all([response, revoked]).then(([result]) => result).finally(() => {
        // Ignore authenticated responses that started while revocation was in flight.
        generation++;
        signingOut--;
      }));
      event.waitUntil(clear ? revoked.then(purge).catch(() => {}) : revoked);
    } else if (pathname === "/api/password" || pathname === "/api/devices") {
      // Passwords, device inventory and pairing codes never enter offline storage.
      event.respondWith(fetch(request).then(async response => {
        if ([401, 403].includes(response.status) || pathname === "/api/password" && response.status === 204) await lock();
        return response;
      }));
    } else if (pathname === "/api/ratings" || pathname === "/api/photo-states" || annotations.test(pathname)) {
      event.respondWith(serve(event, pathname));
    }
    return;
  }
  if (pathname === "/api/photos" || !search && (
      pathname === "/api/folders" || annotations.test(pathname) || media.test(pathname) || pathname === "/" || SHELL.includes(pathname))) {
    event.respondWith(serve(event, pathname + search));
  } else if (pathname.startsWith("/api/") || pathname === "/") {
    event.respondWith(fetch(request).then(async response => {
      if ([401, 403].includes(response.status) || pathname === "/" && !expiry(response)) await lock();
      return response;
    }));
  }
});
