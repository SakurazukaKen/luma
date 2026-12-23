// Simulate service worker lifecycle and transport, including process restarts.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const { setImmediate: nextTurn } = require("node:timers/promises");
const { IDBFactory } = require("fake-indexeddb");
const origin = "https://127.0.0.1";
const gallery = "/api/photos?offset=0&limit=72";
const thumb = "/api/photos/1/thumb";
const preview = "/api/photos/1/preview";

async function browser({ device = "desktop", estimate = {} } = {}) {
  const indexedDB = new IDBFactory();
  const saved = new Map();
  const caches = {
    async open(name) {
      if (!saved.has(name)) saved.set(name, new Map());
      const bucket = saved.get(name);
      return {
        async put(path, response) { bucket.set(path, response.clone()); },
        async match(path) { return bucket.get(path)?.clone(); },
        async delete(path) { return bucket.delete(path); }
      };
    },
    async delete(name) { return saved.delete(name); }
  };
  const now = Math.floor(Date.now() / 1000);
  const item = { revision: "1", photo: "A", rating: { stars: 0, base: [] } };
  const server = {
    expires: now + 1800, online: true,
    respond(path) {
      if (!this.online) throw new TypeError("offline");
      if (!this.expires) return new Response("denied", { status: 401 });
      if (path === "/") return new Response("Gallery", { headers: { "X-Luma-Expires": this.expires } });
      if (path === gallery) return Response.json({ items: [item], online: true, count: 1 });
      return new Response(path);
    }
  };
  function restart(active) {
    const listeners = {};
    const self = {
      location: new URL(origin + "/offline.js?device=" + device + "&site=2"),
      registration: { active },
      skipWaiting: async () => { server.skipped = true; },
      navigator: { storage: { estimate: async () => typeof estimate === "function" ? estimate() : estimate } },
      addEventListener(type, fn) { listeners[type] = fn; },
      clients: { claim: async () => {}, matchAll: async () => [] }
    };
    const fetch = async request => server.respond(new URL(request.url || request, origin).pathname +
      new URL(request.url || request, origin).search);
    vm.runInNewContext(fs.readFileSync(__dirname + "/web/offline.js", "utf8"), {
      self, navigator: self.navigator, indexedDB, caches, fetch, Response, Request, URL, Headers, TextEncoder, TextDecoder,
      SHELL: ["/static/gallery.js", "/static/ratings.js", "/static/luma.css"]
    });
    function begin(type, request) {
      const pending = [];
      let result;
      listeners[type]({ request, waitUntil(job) { pending.push(job); }, respondWith(job) { result = job; } });
      return { response: result || (request && fetch(request)), done: Promise.all(pending) };
    }
    async function dispatch(type, request) {
      const event = begin(type, request);
      const response = await event.response;
      await event.done;
      return response;
    }
    server.start = path => begin("fetch", new Request(origin + path));
    server.request = (path, opts) => dispatch("fetch", new Request(origin + path, opts));
    return dispatch;
  }
  const dispatch = restart();
  await dispatch("install");
  await dispatch("activate");
  return Object.assign(server, { restart, indexedDB, saved });
}

test("the production worker leaves trial storage alone and a password change locks retained previews", async () => {
  const app = await browser();
  assert.ok(!(await app.indexedDB.databases()).some(db => db.name === "luma-previews"));
  assert.ok(!app.saved.has("luma-offline-access"));
  await app.request(thumb);
  const previous = app.respond;
  app.respond = path => path === "/api/password" ? new Response(null, { status: 204 }) : previous.call(app, path);
  await app.request("/api/password", { method: "POST" });
  app.online = false;
  app.restart();
  await assert.rejects(app.request(thumb));
  app.online = true;
  await app.request("/");
  app.online = false;
  assert.equal(await (await app.request(thumb)).text(), thumb);
});

test("offline date folders and previously visited dates follow the gallery access lease", async () => {
  const app = await browser();
  const normal = app.respond, date = gallery + "&day=261215";
  app.respond = path => path === "/api/folders" && app.online && app.expires ?
    Response.json({ inventory: "1", count: 1, folders: { "261215": 1 } }) : normal.call(app, path === date ? gallery : path);
  for (const path of ["/api/folders", date, thumb]) await app.request(path);
  app.online = false;
  app.restart();
  assert.deepEqual((await (await app.request("/api/folders")).json()).folders, { "261215": 1 });
  assert.equal((await (await app.request(date)).json()).items[0].photo, "A");
  await assert.rejects(app.request(gallery + "&day=251013"));
  app.online = true;
  app.expires = 0;
  await app.request("/api/session");
  app.online = false;
  await assert.rejects(app.request("/api/folders"));
});

test("a delayed folder snapshot cannot undo newer date progress after an offline restart", async () => {
  const app = await browser();
  const normal = app.respond, wait = Promise.withResolvers();
  const counts = { inventory: "7", settled: null, count: 20, folders: { "261215": 20 } };
  const latest = { ...counts, journal: "9007199254740993", rated: 7, ratedFolders: { "261215": 7 } };
  app.respond = () => wait.promise;
  const older = app.request("/api/folders");
  app.respond = () => Response.json(latest);
  await app.request("/api/folders");
  wait.resolve(Response.json({ ...counts, journal: "9007199254740992", rated: 6, ratedFolders: { "261215": 6 } }));
  await older;
  app.respond = normal;
  app.online = false;
  app.restart();
  assert.deepEqual(await (await app.request("/api/folders")).json(), latest);
});

test("device management always needs the network and a denied session locks cached previews", async () => {
  const app = await browser();
  await app.request(thumb);
  const previous = app.respond;
  app.respond = path => path === "/api/devices" && app.online && app.expires ?
    Response.json({ code: "one-time" }) : previous.call(app, path);
  const post = () => app.request("/api/devices", { method: "POST" });
  assert.equal((await (await post()).json()).code, "one-time");
  app.online = false;
  app.restart();
  await assert.rejects(post());
  await assert.rejects(app.request("/api/devices"));
  assert.equal((await app.request(thumb)).status, 200);
  app.online = true;
  app.expires = 0;
  assert.equal((await post()).status, 401);
  app.online = false;
  app.restart();
  await assert.rejects(app.request(thumb));
});

test("reopen the gallery offline with cached previews, never full size, session or unvisited media", async () => {
  const app = await browser();
  for (const path of [gallery, thumb, preview, "/api/photos/1/full", "/api/session"]) await app.request(path);
  app.online = false;
  app.restart();
  assert.equal(await (await app.request("/")).text(), "Gallery");
  assert.equal(await (await app.request("/static/gallery.js")).text(), "/static/gallery.js");
  assert.equal((await (await app.request(gallery)).json()).items[0].photo, "A");
  assert.equal(await (await app.request(thumb)).text(), thumb);
  assert.equal(await (await app.request(preview)).text(), preview);
  for (const path of ["/api/photos/2/thumb", "/api/photos/1/full", "/api/session"]) {
    await assert.rejects(app.request(path));
  }
});

test("offline annotation uses only the inspected frame and expires with gallery access", async () => {
  const app = await browser(), online = app.respond;
  const path = "/api/people/1", portrait = "/api/photos/1/portrait";
  app.respond = function (url) {
    if (url === path && this.online) return Response.json({
      frame: "A", people: [{ id: "subject", version: "observed", person: { look: "夜景" } }],
      profiles: [{ id: "model", profile: { cn: "艺名", notes: "private" } }], cos: [],
      comparison: { subject: "session-bound" }
    });
    return online.call(this, url);
  };
  await app.request(path);
  await app.request(portrait);
  app.respond = function (url) {
    if (url === path && this.online) return Response.json({ status: "accepted" });
    return online.call(this, url);
  };
  await app.request(path, { method: "POST", body: JSON.stringify({
    id: "subject", base: "observed", version: "saved", person: { frame: "A", look: "晚装" }
  }) });
  app.online = false;
  app.restart();
  const page = await (await app.request(path)).json();
  assert.equal(page.people[0].person.look, "晚装");
  assert.equal(page.profiles[0].profile.cn, "艺名");
  assert.ok(!page.profiles[0].profile.notes && !page.comparison);
  assert.equal(await (await app.request(portrait)).text(), portrait);
  await assert.rejects(app.request("/api/people/2"));
  app.online = true;
  await app.request("/logout", { method: "POST" });
  app.online = false;
  await assert.rejects(app.request(path));
  await assert.rejects(app.request(portrait));
});

test("an offline annotation cache reopens the reconciled value after a late upload", async () => {
  const app = await browser(), path = "/api/people/1";
  const observed = { id: "subject", version: "base", person: { frame: "A", look: "原始" } };
  app.respond = () => Response.json({ frame: "A", people: [observed], profiles: [], cos: [] });
  await app.request(path);
  const current = { ...observed, source: "Mac", version: "winner", base: "other",
    person: { frame: "A", look: "晚装" } };
  app.respond = () => Response.json({ status: "accepted", current });
  await app.request(path, { method: "POST", body: JSON.stringify({
    ...observed, version: "late", base: "base", person: { frame: "A", look: "旧装" }
  }) });
  app.respond = () => { throw new Error("offline"); };
  app.online = false;
  app.restart();
  const page = await (await app.request(path)).json();
  assert.equal(page.people[0].version, "winner");
  assert.equal(page.people[0].source, "Mac");
  assert.equal(page.people[0].person.look, "晚装");
});

test("session denial, login page, expiry and logout lock access even after worker restart", async () => {
  for (const reason of ["denied", "login", "expired", "logout"]) {
    const app = await browser();
    await app.request(thumb);
    if (reason === "denied") {
      app.expires = 0;
      assert.equal((await app.request(thumb)).status, 401);
    } else if (reason === "login") {
      const respond = app.respond;
      app.respond = () => new Response("登录");
      await app.request("/");
      app.respond = respond;
    } else if (reason === "expired") {
      app.expires = 1;
      await app.request("/");
    } else {
      await app.request("/logout", { method: "POST" });
    }
    app.online = false;
    app.restart();
    await assert.rejects(app.request(thumb), undefined, reason);
    await assert.rejects(app.request("/"), undefined, reason);
  }
});

test("the offline snapshot reports each device cap and pressure evicts old previews first", async () => {
  for (const [device, mib] of [["phone", 512], ["tablet", 2048], ["desktop", 5120]]) {
    const app = await browser({ device });
    await app.request(thumb);
    app.online = false;
    assert.equal(Number((await app.request(thumb)).headers.get("X-Luma-Budget")), mib * 1048576);
  }
  const second = "/api/photos/2/preview";
  const estimate = { quota: 100 * 1048576, usage: 0 };
  const app = await browser({ estimate });
  await app.request(thumb);
  // Only enough free space for the queue reserve and one preview.
  estimate.usage = estimate.quota - 8 * 1048576 - second.length + thumb.length;
  await app.request(second);
  app.online = false;
  await assert.rejects(app.request(thumb));
  assert.equal(await (await app.request(second)).text(), second);
  app.online = true;
  estimate.usage = estimate.quota;
  assert.equal(await (await app.request(thumb)).text(), thumb);
  app.online = false;
  await assert.rejects(app.request(thumb));
  await assert.rejects(app.request(second));
});

test("a cold offline page uses acknowledged stars and memberships and skips uncached frames", async () => {
  const app = await browser();
  const respond = app.respond.bind(app);
  app.respond = path => {
    if (path === gallery) return Response.json({ online: true, count: 2, items: [
      { photo: "A", revision: "1", rating: { stars: 0, base: [] } }, { photo: "B", revision: "2" }
    ] });
    return respond(path);
  };
  await app.request(gallery);
  await app.request(thumb);
  const rating = { stars: 4, base: ["r"] };
  const mark = { present: true, base: ["m"] };
  for (const result of [{ id: "r", rating }, { id: "m", field: "tag:海", mark }]) {
    app.respond = () => Response.json({ ...result, status: "accepted" });
    await app.request("/api/ratings", {
      method: "POST", body: JSON.stringify({ photo: "A", id: result.id, field: result.field })
    });
  }
  app.respond = respond;
  app.online = false;
  app.restart();
  const page = await (await app.request(gallery)).json();
  assert.deepEqual(page.items.map(i => i.photo), ["A"]);
  assert.deepEqual(page.items[0].rating, rating);
  assert.deepEqual(page.items[0].marks["tag:海"], mark);
  assert.equal(await (await app.request(preview)).text(), thumb);
});

test("a tablet that received a clear keeps its observed version offline despite a delayed Web receipt", async () => {
  const app = await browser();
  await app.request(gallery);
  await app.request(thumb);
  const respond = app.respond.bind(app);
  const rating = { stars: 0, base: ["clear"] };
  app.respond = path => path === "/api/photo-states" ? Response.json({
    version: { journal: "3", inventory: "1", online: true },
    items: [{ photo: "A", revision: "1", rating, marks: {} }]
  }) : Response.json({ id: "older", rating: { stars: 4, base: ["older"] }, status: "accepted" },
    { headers: { "X-Luma-Journal": "2" } });
  await app.request("/api/photo-states", { method: "POST", body: JSON.stringify(["1"]) });
  await app.request("/api/ratings", {
    method: "POST", body: JSON.stringify({ photo: "A", id: "older" })
  });
  app.respond = respond;
  app.online = false;
  app.restart();
  assert.deepEqual((await (await app.request(gallery)).json()).items[0].rating, rating);
});

test("a delayed rating snapshot cannot erase a saved choice from an offline page", async () => {
  const app = await browser();
  await app.request(gallery);
  await app.request(thumb);
  const respond = app.respond.bind(app);
  const rating = { stars: 5, base: ["saved"] };
  app.respond = path => path === "/api/photo-states" ? Response.json({
    version: { journal: "8", inventory: "1", online: true },
    items: [{ photo: "A", revision: "1", rating: { stars: 0, base: ["older"] }, marks: {} }]
  }) : Response.json({ id: "saved", rating, status: "accepted" }, { headers: { "X-Luma-Journal": "9" } });
  await app.request("/api/ratings", { method: "POST", body: JSON.stringify({ photo: "A", id: "saved" }) });
  await app.request("/api/photo-states", { method: "POST", body: JSON.stringify(["1"]) });
  app.respond = respond;
  app.online = false;
  app.restart();
  assert.deepEqual((await (await app.request(gallery)).json()).items[0].rating, rating);
});

test("only authenticated re-entry unlocks kept previews and clear removes them permanently", async () => {
  for (const preference of ["keep", "clear"]) {
    const app = await browser();
    await app.request(thumb);
    await app.request("/logout", { method: "POST", headers: { "X-Luma-Logout": preference } });
    app.online = false;
    await assert.rejects(app.request(thumb));
    app.online = true;
    await app.request("/");
    app.online = false;
    if (preference === "keep") assert.equal(await (await app.request(thumb)).text(), thumb);
    else await assert.rejects(app.request(thumb));
  }
});

test("a rejected session probe also locks private offline data", async () => {
  const app = await browser();
  await app.request(thumb);
  app.expires = 0;
  await app.request("/api/session");
  app.online = false;
  await assert.rejects(app.request(thumb));
});

test("broken preview storage never prevents server logout or revives a stale offline session", async t => {
  for (const choice of ["keep", "clear"]) {
    const app = await browser();
    await app.request(thumb);
    app.restart();
    const unavailable = t.mock.method(app.indexedDB, "open", () => { throw Error("storage disabled"); });
    const normal = app.respond;
    app.respond = path => {
      if (path !== "/logout") return normal.call(app, path);
      app.expires = 0;
      return new Response(null, { status: 204 });
    };
    const response = await app.request("/logout", { method: "POST", headers: { "X-Luma-Logout": choice } });
    assert.equal(response.status, 204);
    assert.equal(app.expires, 0);
    unavailable.mock.restore();
    app.restart();
    app.online = false;
    await assert.rejects(app.request(thumb));
    await assert.rejects(app.request("/"));
    app.online = true;
    app.expires = Math.floor(Date.now() / 1000) + 1800;
    await app.request("/");
    app.online = false;
    if (choice === "keep") assert.equal(await (await app.request(thumb)).text(), thumb);
    else await assert.rejects(app.request(thumb));
  }
});

test("a concurrent page load cannot renew the offline session during logout", async () => {
  const app = await browser();
  const respond = app.respond.bind(app);
  const pending = Promise.withResolvers();
  app.respond = path => path === "/logout" ? pending.promise : respond(path);
  const logout = app.request("/logout", { method: "POST" });
  assert.equal((await app.request("/")).status, 200);
  pending.resolve(new Response(null, { status: 204 }));
  await logout;
  app.online = false;
  app.restart();
  await assert.rejects(app.request("/"));
});

async function pauseOfflineCopy(path) {
  const entered = Promise.withResolvers(), budget = Promise.withResolvers();
  let first = true;
  const app = await browser({ estimate: () => {
    if (!first) return {};
    first = false;
    entered.resolve();
    return budget.promise;
  } });
  const event = app.start(path);
  await entered.promise;
  return { app, event, resume: async () => { budget.resolve({}); await event.done; } };
}

test("a thumbnail reaches the page while the worker stays alive to finish the offline copy", async () => {
  const { app, event, resume } = await pauseOfflineCopy(thumb);
  let finished = false;
  event.done.then(() => { finished = true; });
  const delivered = await Promise.race([
    event.response.then(response => response.text()),
    nextTurn("blocked on storage")
  ]);
  assert.equal(delivered, thumb);
  assert.equal(finished, false, "worker lifetime ended early");
  await resume();
  app.online = false;
  app.restart();
  assert.equal(await (await app.request(thumb)).text(), thumb);
});

test("a late offline write cannot restore a preview after a newer 404", async () => {
  const { app, event, resume } = await pauseOfflineCopy(preview);
  assert.equal(await (await event.response).text(), preview);
  const normal = app.respond;
  app.respond = () => new Response(null, { status: 404 });
  assert.equal((await app.request(preview)).status, 404);
  app.respond = normal;
  await resume();
  app.online = false;
  app.restart();
  await assert.rejects(app.request(preview));
});

test("a stalled offline cache holds a bounded grid and separate previews without blocking scrolling", async () => {
  const budget = Promise.withResolvers(), jobs = [];
  const app = await browser({ estimate: () => budget.promise });
  async function burst(kind, count) {
    let waiting = 0;
    await Promise.all(Array.from({ length: count }, async (_, i) => {
      const path = "/api/photos/" + (i + 1) + "/" + kind;
      const event = app.start(path);
      waiting++;
      jobs.push(event.done.then(() => waiting--));
      assert.equal(await (await event.response).text(), path);
    }));
    await nextTurn();
    return waiting;
  }
  try {
    assert.equal(await burst("thumb", 144), 72);
    assert.equal(await burst("preview", 12), 4);
  } finally {
    budget.resolve({});
    await Promise.all(jobs);
  }
  const next = "/api/photos/145/thumb";
  await app.request(next);
  app.online = false;
  app.restart();
  for (const path of [thumb, preview, next]) assert.equal(await (await app.request(path)).text(), path);
});

test("a preview starts streaming before the last byte and survives a failed IndexedDB write", async t => {
  const app = await browser();
  app.restart();
  const unavailable = t.mock.method(app.indexedDB, "open", () => { throw Error("storage disabled"); });
  const normal = app.respond;
  let stream;
  app.respond = () => new Response(new ReadableStream({
    start(controller) {
      stream = controller;
      stream.enqueue(new Uint8Array([42]));
    }
  }));
  const event = app.start(preview);
  const first = await Promise.race([
    event.response.then(response => response.body.getReader().read()),
    nextTurn("blocked on the last byte")
  ]);
  stream.close();
  await event.done;
  assert.deepEqual(first, { done: false, value: new Uint8Array([42]) });
  assert.equal(unavailable.mock.callCount(), 1);
  unavailable.mock.restore();
  app.respond = normal;
  app.online = false;
  app.restart();
  await assert.rejects(app.request(preview));
});

test("an old offline copy cannot cross a clear or a revoked session, even after login", async () => {
  for (const action of ["clear", "revoke"]) {
    const { app, event, resume } = await pauseOfflineCopy(preview);
    assert.equal(await (await event.response).text(), preview);
    if (action === "clear") {
      await app.request("/logout", { method: "POST", headers: { "X-Luma-Logout": "clear" } });
    } else {
      const expires = app.expires;
      app.expires = 0;
      assert.equal((await app.request("/api/session")).status, 401);
      app.expires = expires;
    }
    await app.request("/");
    await resume();
    app.online = false;
    app.restart();
    await assert.rejects(app.request(preview), undefined, action);
  }
});

test("a production update waits for open tabs while the active worker still serves new online scripts", async () => {
  const app = await browser();
  const current = app.request, script = "/static/gallery.js";
  const update = app.restart({ scriptURL: origin + "/offline.js?device=desktop&site=2" });
  await update("install");
  assert.ok(!app.skipped);
  const normal = app.respond;
  app.respond = () => new Response("new gallery");
  assert.equal(await (await current(script)).text(), "new gallery");
  app.respond = normal;
  await update("activate");
  app.online = false;
  assert.equal(await (await app.request(script)).text(), "new gallery");
});
