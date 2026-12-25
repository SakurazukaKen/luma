// Synthetic DOM. No browser, image decoder, host trust or network access required.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const retiredProfile = "semantic/Siglip2-787800c8-sRGB2560-v1";
const gemmaProfile = "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1";
const { Window } = require("happy-dom");
const { setImmediate: tick } = require("node:timers/promises");

test("browse the same NAS contact sheet and filmstrip, inspect and zoom on demand", async () => {
  const window = new Window({
    url: "https://127.0.0.1/",
    settings: { navigation: { disableMainFrameNavigation: true }, disableJavaScriptFileLoading: true, handleDisabledFileLoadingAsSuccess: true }
  });
  global.document = window.document;
  window.WebSocket = undefined;
  document.write(fs.readFileSync(__dirname + "/web/index.html", "utf8"));
  const items = ["A.JPG", "<i>B</i>.JPG", "C.JPG"].map((name, i) => ({
    name, revision: String(i + 1), rating: { stars: 0, base: [] }, files: [{ path: name, size: 1024 }]
  }));
  global.fetch = async url => Response.json(url.endsWith("/info") ?
    { camera: "Test Camera", lens: "Prime", focal: "71/2", equivalent: "50", shutter: "1/60",
      aperture: "14/5", iso: "400" } : { count: 3, items, online: true });
  const get = s => document.querySelector(s);
  const key = key => document.dispatchEvent(new window.KeyboardEvent("keydown", { key }));
  require("./web/gallery.js");
  await tick();
  assert.equal(document.querySelectorAll("#frames button").length, 3);
  const second = get("#frames button:nth-child(2)");
  assert.match(second.textContent, /<i>B/);
  assert.equal(second.querySelector("i"), null);
  second.click();
  assert.equal(get("#frames").getAttribute("aria-label"), "胶片带");
  assert.match(get("#frames button:nth-child(2) img").src, /2\/thumb$/);
  assert.match(get("#stage img").src, /2\/preview$/);
  const visible = () => get("#stage img:not([hidden])");
  const loaded = () => visible().dispatchEvent(new window.Event("load"));
  loaded();
  assert.match(get("#stage img[hidden]").src, /3\/preview$/);
  key("ArrowRight");
  assert.match(visible().src, /3\/preview$/);
  key("ArrowLeft");
  loaded();
  assert.match(get("#stage img[hidden]").src, /1\/preview$/);
  key("i");
  await tick();
  assert.match(get("#details").textContent, /Test Camera/);
  assert.match(get("#details").textContent, /EXIF.*镜头Prime.*实际焦距35.5 mm.*35 mm 等效焦距50 mm.*光圈ƒ\/2.8.*快门1\/60 s.*ISO400/);
  key("z");
  assert.match(get("#stage img").src, /2\/full$/);
  key("ArrowLeft");
  assert.match(get("#stage img").src, /1\/preview$/);
  visible().dispatchEvent(new window.Event("error"));
  get("#stage button").click();
  assert.match(visible().src, /1\/preview$/);
  key("g");
  assert.equal(get("#viewer").hidden, true);
  assert.equal(get("#frames").hidden, false);
  await window.happyDOM.close();
});

const { IDBFactory } = require("fake-indexeddb");
async function openGallery(t, send, storage = new IDBFactory(), catalog, configure) {
  const window = new Window({
    url: "https://127.0.0.1/",
    settings: { navigation: { disableMainFrameNavigation: true }, disableJavaScriptFileLoading: true, handleDisabledFileLoadingAsSuccess: true }
  });
  t.after(() => window.happyDOM.close());
  global.document = window.document;
  window.WebSocket = undefined;
  global.indexedDB = storage;
  document.write(fs.readFileSync(__dirname + "/web/index.html", "utf8"));
  const items = catalog ?? ["A.JPG", "B.JPG", "C.JPG"].map((name, i) => ({
    name, revision: String(i + 1), files: [], photo: Buffer.alloc(32, i).toString("base64"),
    rating: { stars: 0, base: [] }
  }));
  global.fetch = async (url, options) => {
    if (url === "/api/ratings") return send(JSON.parse(options.body));
    const params = new URL(url, "https://127.0.0.1/").searchParams;
    const start = Number(params.get("offset"));
    return Response.json({ count: items.length, items: items.slice(start, start + 72), online: true });
  };
  const get = s => document.querySelector(s);
  const key = (key, modifiers = {}) => document.dispatchEvent(
    new window.KeyboardEvent("keydown", { key, ...modifiers }));
  configure?.(window);
  await import("./web/gallery.js?" + crypto.randomUUID());
  await until(() => get("#frames button"));
  return { get, key, window, items };
}

async function until(ready) {
  for (let i = 0; i < 100; i++) {
    if (ready()) return;
    await tick();
  }
  assert.fail("等待页面更新超时");
}

test("rapid touch swipes show the selected thumbnail until its own preview arrives", async t => {
  const { window, get, key } = await openGallery(t);
  const drawn = new WeakMap();
  t.mock.method(window.HTMLCanvasElement.prototype, "getContext", function () {
    return { drawImage: source => drawn.set(this, source.getAttribute("src")) };
  });
  const thumbnails = [...document.querySelectorAll("#frames img")];
  const decode = thumb => Object.defineProperties(thumb, {
    complete: { value: true }, naturalWidth: { value: 480 }, naturalHeight: { value: 320 }
  });
  decode(thumbnails[1]);
  const stage = get("#stage");
  key("e");
  const first = get("#stage img");
  first.dispatchEvent(new window.Event("load"));
  const next = get("#stage img[hidden]");
  stroke(stage, 300, 120, -140);
  assert.ok(get("#stage img") === next);
  assert.equal(drawn.get(get("#stage canvas")), "/api/photos/2/thumb");
  stroke(stage, 300, 120, -140);
  decode(thumbnails[0]).dispatchEvent(new window.Event("load"));
  assert.ok(!get("#stage canvas"));
  decode(thumbnails[2]).dispatchEvent(new window.Event("load"));
  next.dispatchEvent(new window.Event("load"));
  assert.equal(get("#frames [aria-current]").title, "C.JPG");
  assert.equal(drawn.get(get("#stage canvas")), "/api/photos/3/thumb");
  get("#stage img").dispatchEvent(new window.Event("load"));
  assert.ok(!get("#stage canvas"));
  assert.equal(get("#stage img").alt, "C.JPG");
});

test("reversing a swipe can show the last loaded preview without another network round trip", async t => {
  const { get, key, window } = await openGallery(t);
  key("e");
  const first = get("#stage img");
  Object.defineProperties(first, {
    complete: { value: true }, naturalWidth: { value: 2560 }, naturalHeight: { value: 1707 }
  });
  first.dispatchEvent(new window.Event("load"));
  const ahead = get("#stage img[hidden]");
  Object.defineProperty(ahead, "complete", { value: false });
  key("ArrowRight");
  assert.ok(get("#stage img") === ahead);
  key("ArrowLeft");
  assert.equal(get("#stage img").naturalWidth, 2560);
  assert.equal(get("#stage img").alt, "A.JPG");
  assert.ok(!get("#stage span"));
  assert.ok(!ahead.hasAttribute("src"));
  ahead.dispatchEvent(new window.Event("error"));
  assert.ok(!get("#stage button"));
});

test("a page-edge prefetch cannot compete with a reversal or reattach after returning", async t => {
  const { get, key, window, items, version } = await progressGallery(t);
  const requests = [];
  global.fetch = (url, { signal }) => {
    assert.match(url, /^\/api\/photos\?offset=72&limit=1/);
    const reply = Promise.withResolvers();
    requests.push({ signal, reply });
    return reply.promise;
  };
  get("#frames button:last-child").click();
  const last = get("#stage img");
  Object.defineProperties(last, { complete: { value: true }, naturalWidth: { value: 2560 } });
  last.dispatchEvent(new window.Event("load"));
  key("ArrowLeft");
  const cancelled = requests[0].signal?.aborted;
  key("ArrowRight");
  for (const { reply } of requests) reply.resolve(Response.json({ items: [items[72]], version }));
  await tick();
  assert.equal(document.querySelectorAll("#stage img[hidden]").length, 1);
  assert.match(get("#stage img[hidden]").src, /\/73\/preview$/);
  assert.ok(cancelled);
});

test("flipping a photo leaves unchanged filmstrip scores alone, including an offline rating", async t => {
  const { window, get, key } = await openGallery(t, () => { throw new TypeError("offline"); });
  key("e");
  key("4");
  const score = get("#frames small");
  await until(() => get("#sync").textContent.includes("离线"));
  assert.equal(score.textContent, "★★★★");
  const changes = new window.MutationObserver(() => {});
  changes.observe(score, { subtree: true, childList: true, characterData: true });
  key("ArrowRight");
  assert.equal(changes.takeRecords().length, 0);
  changes.disconnect();
  assert.equal(get("#frames [aria-current] small").textContent, "");
  assert.equal(score.textContent, "★★★★");
});

async function openFolders(t, send) {
  const items = ["A.JPG", "B.JPG", "C.JPG", "D.JPG"].map((name, i) => ({
    name, revision: String(i + 1), files: [], photo: Buffer.alloc(32, i).toString("base64"),
    rating: { stars: 0, base: [] }
  }));
  const groups = { "261215": items.slice(0, 2), "251013 秋": items.slice(2, 3), "随拍": items.slice(3) };
  const version = { journal: "0", inventory: "4", online: true };
  const sockets = [];
  const app = await openGallery(t, send, undefined, items, window => {
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url === "/api/folders") return Response.json({ inventory: version.inventory, count: items.length,
        folders: Object.fromEntries(Object.entries(groups).map(([name, rows]) => [name, rows.length])) });
      if (!url.startsWith("/api/photos?")) return normal(url, options);
      const day = new URL(url, "https://127.0.0.1/").searchParams.get("day");
      const selected = day ? groups[day] : items;
      return Response.json({ online: true, version, count: selected.length, items: selected });
    };
    window.WebSocket = class {
      constructor() { sockets.push(this); }
      close() {}
    };
  });
  t.after(() => app.window.dispatchEvent(new app.window.Event("pagehide")));
  return { ...app, groups, notify(settled) {
    if (settled) version.settled = settled;
    else version.inventory = String(Number(version.inventory) + 1);
    sockets[0].onmessage({ data: JSON.stringify({ version }) });
  } };
}

async function progressGallery(t, send, storage, cached) {
  const items = Array.from({ length: 103 }, (_, i) => ({
    name: i + ".JPG", revision: String(i + 1), photo: Buffer.alloc(32, i).toString("base64"),
    files: [{ path: (i === 102 ? "251013 秋/" : "261215/") + i + ".JPG" }],
    rating: i >= 94 && i < 102 ? { stars: 2, base: [crypto.randomUUID()] } : { stars: 0, base: [] }
  }));
  items[0].files.push({ path: "261215/子目录/0.JPG" }, { path: "251013 秋/0.JPG" });
  const version = { journal: "8", inventory: "105", settled: null, online: true };
  const progress = { count: 103, rated: 8, folders: { "261215": 102, "251013 秋": 2 },
    ratedFolders: { "261215": 8, "251013 秋": 0 } };
  let socket;
  const app = await openGallery(t, send, storage, items, window => {
    window.WebSocket = class {
      constructor() { socket = this; }
      close() {}
    };
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url === "/api/folders") {
        const result = Response.json(cached || { ...version, ...progress }, cached && { headers: { "X-Luma-Budget": "1" } });
        cached = undefined;
        return result;
      }
      if (url === "/api/photo-states") {
        const keys = JSON.parse(options.body);
        return Response.json({ version, items: items.filter(item => keys.includes(item.revision)) });
      }
      if (!url.startsWith("/api/photos?")) return normal(url, options);
      const params = new URL(url, "https://127.0.0.1/").searchParams;
      const offset = Number(params.get("offset")), day = params.get("day");
      const rows = day === "261215" ? items.slice(0, 102) : day ? [items[0], items[102]] : items;
      return Response.json({ online: true, version, count: rows.length, items: rows.slice(offset, offset + 72) },
        cached && { headers: { "X-Luma-Budget": "1" } });
    };
  });
  t.after(() => app.window.dispatchEvent(new app.window.Event("pagehide")));
  await until(() => app.get('button[title="261215"]'));
  return { ...app, progress, version, notify(journal) {
    version.journal = journal;
    socket.onmessage({ data: JSON.stringify({ version }) });
  } };
}

test("date progress covers the entire folder even when browsing only unrated photos on one page", async t => {
  const { get } = await progressGallery(t);
  get('button[title="261215"]').click();
  await until(() => get('button[title="261215"][aria-current]'));
  get("#next").click();
  await until(() => get("#frames").children.length === 30);
  get("#unrated").click();
  await until(() => get("#frames").children.length === 22);
  assert.equal(get('button[title="261215"] small').textContent, "8/102");
  assert.equal(get('button[title="251013 秋"] small').textContent, "0/2");
  assert.equal(get("#all-folders small").textContent, "8/103");
});

test("reconnecting replaces a legacy cached total even when the cached page journal is up to date", async t => {
  const { get, notify } = await progressGallery(t, undefined, undefined, {
    inventory: "105", count: 103, folders: { "261215": 102, "251013 秋": 2 }
  });
  const day = get('button[title="261215"] small');
  assert.equal(day.textContent, "102");
  notify("8");
  await until(() => day.textContent === "8/102");
});

test("journal-only notifications refresh dates for off-page scores and clears without moving the viewer", async t => {
  const { get, items, progress, notify } = await progressGallery(t);
  get("#frames button").click();
  const image = get("#stage img");
  const day = get('button[title="261215"] small');
  items[100].rating = { stars: 0, base: [crypto.randomUUID()] };
  progress.rated = progress.ratedFolders["261215"] = 7;
  notify("9");
  await until(() => day.textContent === "7/102");
  assert.equal(get("#all-folders small").textContent, "7/103");
  items[102].rating = { stars: 5, base: [crypto.randomUUID()] };
  progress.rated = 8;
  progress.ratedFolders["251013 秋"] = 1;
  notify("10");
  await until(() => get('button[title="251013 秋"] small').textContent === "1/2");
  assert.equal(day.textContent, "7/102");
  assert.equal(get("#stage img"), image);
});

test("offline rating, rerating, clear and undo update each date once before delivery", async t => {
  const storage = new IDBFactory();
  const offline = async () => { throw new TypeError("offline"); };
  const { get, key, window } = await progressGallery(t, offline, storage);
  const values = () => ["#all-folders", 'button[title="261215"]', 'button[title="251013 秋"]']
    .map(selector => get(selector + " small").textContent);
  key("1");
  key("ArrowRight");
  await until(() => get("#sync").textContent.includes("待同步 · 1"));
  assert.equal(get("#frames [aria-current]").title, "1.JPG");
  assert.deepEqual(values(), ["9/103", "9/102", "1/2"]);
  key("ArrowLeft");
  key("5");
  await until(() => get("#sync").textContent.includes("待同步 · 2"));
  assert.deepEqual(values(), ["9/103", "9/102", "1/2"]);
  key("0");
  await until(() => get("#sync").textContent.includes("待同步 · 3"));
  assert.deepEqual(values(), ["8/103", "8/102", "0/2"]);
  get("#undo").click();
  await until(() => get("#sync").textContent.includes("待同步 · 4"));
  assert.deepEqual(values(), ["9/103", "9/102", "1/2"]);
  get("#next").click();
  await until(() => get("#frames").children.length === 31);
  key("2");
  await until(() => get("#sync").textContent.includes("待同步 · 5"));
  assert.deepEqual(values(), ["10/103", "10/102", "1/2"]);
  await window.happyDOM.close();
  const reopened = await progressGallery(t, offline, storage);
  assert.equal(reopened.get("#all-folders small").textContent, "10/103");
  assert.equal(reopened.get('button[title="261215"] small').textContent, "10/102");
});

test("a newer cached date tally already includes a pending rating from an older offline page", async t => {
  const storage = new IDBFactory();
  const offline = async () => { throw new TypeError("offline"); };
  const app = await progressGallery(t, offline, storage);
  app.key("4");
  await until(() => app.get("#sync").textContent.includes("待同步 · 1"));
  await app.window.happyDOM.close();
  const { get } = await progressGallery(t, offline, storage, {
    ...app.version, ...app.progress, journal: "9", rated: 9,
    ratedFolders: { "261215": 9, "251013 秋": 1 }
  });
  assert.equal(get("#all-folders small").textContent, "9/103");
  assert.equal(get('button[title="261215"] small').textContent, "9/102");
  assert.equal(get('button[title="251013 秋"] small').textContent, "1/2");
});

test("a rating receipt keeps progress after paging away and a delayed receipt cannot rewind a live clear", async t => {
  const hold = Promise.withResolvers();
  let sent, deliveries = 0;
  const { get, key, items, progress, version, notify } = await progressGallery(t, async edit => {
    const journal = String(9 + deliveries++);
    const rating = { stars: edit.stars, base: [edit.id] };
    if (journal === "9") {
      version.journal = journal;
      items[0].rating = rating;
      progress.rated = progress.ratedFolders["261215"] = 9;
      progress.ratedFolders["251013 秋"] = 1;
    } else {
      sent = true;
      await hold.promise;
    }
    return Response.json({ id: edit.id, status: "accepted", rating }, { headers: { "X-Luma-Journal": journal } });
  });
  const total = get("#all-folders small");
  key("1");
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.equal(total.textContent, "9/103");
  key("5");
  await until(() => sent);
  get("#next").click();
  await until(() => get("#frames").children.length === 31);
  items[0].rating = { stars: 0, base: [crypto.randomUUID()] };
  progress.rated = progress.ratedFolders["261215"] = 8;
  progress.ratedFolders["251013 秋"] = 0;
  notify("11");
  await until(() => total.textContent === "8/103");
  hold.resolve();
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.equal(total.textContent, "8/103");
  assert.equal(get('button[title="251013 秋"] small').textContent, "0/2");
});

test("a live score already counted by the server is not added twice while awaiting its off-page receipt", async t => {
  const hold = Promise.withResolvers();
  let sent;
  const { get, key, items, progress, notify } = await progressGallery(t, async edit => {
    sent = edit;
    await hold.promise;
    return Response.json({ id: edit.id, status: "accepted", rating: items[0].rating },
      { headers: { "X-Luma-Journal": "9" } });
  });
  key("4");
  await until(() => sent);
  get("#next").click();
  await until(() => get("#frames").children.length === 31);
  items[0].rating = { stars: 4, base: [sent.id] };
  items[102].rating = { stars: 5, base: [crypto.randomUUID()] };
  progress.rated = 10;
  progress.ratedFolders["261215"] = 9;
  progress.ratedFolders["251013 秋"] = 2;
  notify("10");
  await until(() => get("#frames").textContent.includes("102.JPG★★★★★"));
  assert.equal(get("#all-folders small").textContent, "10/103");
  assert.equal(get('button[title="251013 秋"] small').textContent, "2/2");
  hold.resolve();
  await until(() => get("#sync").textContent.includes("已保存"));
});

test("archive folders show the actual dates under each year and keep their original filter keys", async t => {
  const {get, groups, items, notify} = await openFolders(t);
  assert.match(get("#order").textContent, /拍摄日/);
  groups["2026-11-08"] = [items[2]];
  groups["20261221 夜场"] = [items[3]];
  notify();
  await until(() => get('button[title="2026-11-08"]'));
  const year = get("#folder-list details");
  assert.equal(year.querySelector("summary").textContent,"2026");
  assert.deepEqual([...year.querySelectorAll("button span")].map(node=>node.textContent),
    ["12 月 21 日 夜场","12 月 15 日","11 月 08 日"]);
  get('button[title="2026-11-08"]').click();
  await until(() => get("#frames").textContent === "C.JPG");
});

test("the date sidebar opens a year or folder in place and keeps grid and single-photo browsing", async t => {
  const { get, key } = await openFolders(t);
  await until(() => get('[aria-label="日期文件夹"] button[title="261215"]'));
  const sidebar = get('[aria-label="日期文件夹"]');
  const row = name => sidebar.querySelector('button[title="' + name + '"]');
  const all = sidebar.querySelector('[aria-current="true"]');
  assert.match(all.textContent, /全部照片\s*4/);
  assert.deepEqual([...sidebar.querySelectorAll("summary")].map(node => node.textContent), ["2026", "2025", "其他"]);
  assert.match(row("261215").textContent, /12 月 15 日\s*2/);
  row("251013 秋").click();
  await until(() => get("#frames").textContent === "C.JPG");
  assert.equal(row("251013 秋").getAttribute("aria-current"), "true");
  assert.equal(get("#viewer").hidden, true);
  key("e");
  row("261215").click();
  await until(() => get("#stage img")?.src.endsWith("/1/preview"));
  key("ArrowRight");
  assert.ok(get("#stage img").src.endsWith("/2/preview"));
  all.click();
  await until(() => get("#frames").children.length === 4);
  assert.equal(all.getAttribute("aria-current"), "true");
  assert.equal(get("#viewer").hidden, false);
});

test("an older cached gallery and folder response keep totals without inventing zero scores", async t => {
  const { get } = await openGallery(t, undefined, undefined, undefined, () => {
    document.getElementById("show-folders").remove();
    document.getElementById("folder-count-label").remove();
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url === "/api/folders") return Response.json({ inventory: "3", count: 3, folders: { "261215": 3 } });
      const result = await (await normal(url, options)).json();
      return Response.json({ ...result, version: { inventory: "3", journal: "1", online: true } });
    };
  });
  await until(() => get('button[title="261215"]'));
  assert.equal(get('button[title="261215"] small').textContent, "3");
  assert.equal(get("#all-folders small").textContent, "3");
});

test("a rating during readback follows that photo while the next preview opens immediately", async t => {
  const catalog = ["A.JPG", "B.JPG"].map((name, i) => ({
    name, revision: String(i + 1), pending: true, files: [], marks: {}, rating: { stars: null, base: [] }
  }));
  const photo = Buffer.alloc(32, 4).toString("base64");
  const replies = {}, edits = [];
  const { get, key } = await openGallery(t, edit => {
    edits.push(edit);
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } });
  }, undefined, catalog, () => {
    const normal = global.fetch;
    global.fetch = (url, options) => {
      if (!url.endsWith("/identify")) return normal(url, options);
      return new Promise(resolve => { replies[url] = state => resolve(Response.json(state)); });
    };
  });
  get("#frames button").click();
  assert.ok(get("#stage img").src.endsWith("/1/preview"));
  assert.doesNotMatch(get("#frames").textContent, /冲突/);
  key("4");
  key("ArrowRight");
  assert.ok(get("#stage img").src.endsWith("/2/preview"));
  await until(() => replies["/api/photos/1/identify"]);
  assert.equal(edits.length, 0);
  replies["/api/photos/1/identify"]({ photo, revision: "3", marks: {}, rating: { stars: 0, base: [] } });
  await until(() => get("#frames button").textContent.includes("★★★★"));
  await until(() => edits.length);
  assert.deepEqual(edits.map(e => [e.photo, e.stars]), [[photo, 4]]);
  assert.ok(get("#stage img").src.endsWith("/2/preview"));
  assert.equal(get("#frames button:nth-child(2)").textContent.includes("★"), false);
  key("ArrowLeft");
  await until(() => get("#sync").textContent.includes("已保存"));
});

function deferredGallery(t) {
  const storage = new IDBFactory(), edits = [], reply = Promise.withResolvers();
  const catalog = [
    { name: "A.JPG", revision: "1", pending: true, files: [], rating: { stars: null, base: [] } },
    { name: "B.JPG", revision: "2", photo: "B", files: [], rating: { stars: 0, base: [] } }
  ];
  const open = (read = reply.promise) => openGallery(t, edit => {
    edits.push(edit);
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars ?? 0, base: [edit.id] } });
  }, storage, catalog, () => {
    const normal = global.fetch;
    global.fetch = (url, options) => url === "/api/photos/1/identify" ? read : normal(url, options);
  });
  const identify = () => reply.resolve(Response.json({ photo: "A", revision: "3", rating: { stars: 0, base: [] } }));
  return { open, edits, identify, catalog };
}

test("a deferred rating survives reopening while an identified photo saves immediately", async t => {
  const { open, edits, identify } = deferredGallery(t);
  const first = await open(new Promise(() => {}));
  first.key("4");
  first.key("ArrowRight");
  first.key("5");
  await until(() => edits.length && first.get("#sync").textContent.includes("待同步 · 1"));
  assert.deepEqual(edits.map(e => [e.photo, e.stars]), [["B", 5]]);
  assert.equal(first.get("#frames button").textContent, "A.JPG★★★★");
  assert.equal(first.get("#frames [aria-current]").textContent, "B.JPG★★★★★");
  await first.window.happyDOM.close();
  identify();
  const next = await open();
  await until(() => next.get("#sync").textContent.includes("已保存"));
  assert.deepEqual(edits.map(e => [e.photo, e.stars, e.base]), [["B", 5, []], ["A", 4, []]]);
});

test("rapid deferred edits can be undone before and after readback without sending an unknown photo", async t => {
  const { open, identify, edits } = deferredGallery(t);
  const { key, get } = await open();
  key("4");
  key("5");
  await until(() => get("#frames button").textContent === "A.JPG★★★★★");
  get("#undo").click();
  await until(() => get("#frames button").textContent === "A.JPG★★★★");
  assert.deepEqual(edits, []);
  identify();
  await until(() => get("#sync").textContent.includes("已保存"));
  get("#undo").click();
  await until(() => edits.length === 2 && get("#sync").textContent.includes("已保存"));
  assert.deepEqual(edits.map(e => [e.photo, e.stars, e.undoOf, e.base]),
    [["A", 4, undefined, []], ["A", undefined, edits[0].id, [edits[0].id]]]);
  assert.equal(get("#frames button").textContent, "A.JPG");
});

test("reopening a scanner-confirmed deferred rating requires review of an existing score", async t => {
  const { open, catalog, edits } = deferredGallery(t);
  const first = await open();
  first.key("4");
  await until(() => first.get("#sync").textContent.includes("待同步 · 1"));
  await first.window.happyDOM.close();
  catalog[0] = { name: "A.JPG", observation: "1", revision: "3", photo: "A", files: [],
    rating: { stars: 3, base: ["old"] } };
  const next = await open();
  await until(() => next.get("#batch-conflicts").textContent.includes("已有评分"));
  assert.equal(next.get("#frames button").textContent, "A.JPG★★★");
  assert.deepEqual(edits, []);
  assert.equal(next.get("#undo").disabled, true);
});

test("another tab cannot revive a cancelled deferred rating with a late identification", async t => {
  const { RatingQueue } = require("./web/ratings.js");
  const { open, identify, edits } = deferredGallery(t);
  const { key, get } = await open();
  key("4");
  await until(() => get("#sync").textContent.includes("待同步 · 1"));
  const other = new RatingQueue(() => {});
  await other.open();
  await other.discard(await other.read());
  identify();
  await until(() => !get("#sync").textContent.includes("待同步"));
  assert.equal(get("#frames button").textContent, "A.JPG");
  assert.deepEqual(edits, []);
});

test("two rapid choices made during readback keep their order and observed versions", async t => {
  const { open, identify, edits } = deferredGallery(t);
  const { key, get } = await open();
  identify();
  key("4");
  key("5");
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.deepEqual(edits.map(e => [e.photo, e.stars, e.base]), [["A", 4, []], ["A", 5, [edits[0].id]]]);
  assert.equal(get("#frames button").textContent, "A.JPG★★★★★");
});

test("distinct pending revisions keep selection and position across a scan", async t => {
  const { get, groups, notify } = await openFolders(t);
  await until(() => get('button[title="261215"]'));
  const rows = groups["261215"];
  for (const item of rows) {
    delete item.photo;
    Object.assign(item, { pending: true, rating: { stars: null, base: [] } });
  }
  get('button[title="261215"]').click();
  await until(() => get("#frames").children.length === 2);
  get("#pick").click();
  get("#frames button:nth-child(2)").click();
  assert.equal(get("#selected-count").textContent, "已选 2 张");
  get("#cancel-selection").click();
  get("#frames button:nth-child(2)").click();
  const original = get("#stage img");
  assert.ok(original.src.endsWith("/2/preview"));
  rows.unshift({ name: "C.JPG", revision: "9", pending: true, files: [], rating: { stars: null, base: [] } });
  notify();
  await until(() => get("#frames").children.length === 3);
  assert.equal(get("#stage img"), original);
  assert.equal(get("#position").textContent, "3 / 3");
});

test("a scanner-confirmed observation keeps the same preview and selection", async t => {
  const { get, groups, notify } = await openFolders(t);
  await until(() => get('button[title="261215"]'));
  const rows = groups["261215"];
  const confirmed = { ...rows[1], observation: "2", revision: "9" };
  rows[1] = { name: "B.JPG", revision: "2", pending: true, files: [], rating: { stars: null, base: [] } };
  get('button[title="261215"]').click();
  await until(() => get("#frames").children.length === 2);
  get("#frames button:nth-child(2)").click();
  const original = get("#stage img");
  rows[1] = confirmed;
  rows.unshift({ name: "C.JPG", revision: "10", pending: true, files: [], rating: { stars: null, base: [] } });
  notify();
  await until(() => get("#frames").children.length === 3);
  assert.equal(get("#position").textContent, "3 / 3");
  assert.equal(get("#stage img"), original);
});

test("the date sidebar updates when the first observation settles without another scan", async t => {
  const { get, groups, items, notify } = await openFolders(t);
  await until(() => get('button[title="261215"]'));
  const pending = { name: "E.JPG", revision: "5", pending: true, files: [], rating: { stars: null, base: [] } };
  groups["261216"] = [pending];
  items.push(pending);
  notify("123.45");
  await until(() => get('button[title="261216"]'));
  assert.equal(get("#frames").children.length, 5);
});

test("the date sidebar adds newly verified folders without losing focus, folds or the current photo", async t => {
  const { get, groups, items, notify } = await openFolders(t);
  await until(() => get('button[title="261215"]'));
  get('button[title="261215"]').click();
  await until(() => get("#frames").children.length === 2);
  get("#frames button:nth-child(2)").click();
  const date = get('button[title="261215"]'), year = get('button[title="251013 秋"]').closest("details");
  year.open = false;
  date.focus();
  groups["261215"].push(items[2]);
  groups["261216"] = [items[3]];
  notify();
  await until(() => get('button[title="261216"]'));
  assert.equal(document.activeElement, date);
  assert.equal(get('button[title="251013 秋"]').closest("details").open, false);
  assert.match(date.textContent, /12 月 15 日\s*3/);
  assert.equal(date.getAttribute("aria-current"), "true");
  assert.ok(get("#stage img").src.endsWith("/2/preview"));
});

test("the date sidebar keeps strict search active, saves its day and restores a saved day", async t => {
  const { get, groups, items } = await openFolders(t);
  await until(() => get('button[title="261215"]'));
  const normal = global.fetch;
  let saved;
  global.fetch = async (url, options) => {
    if (url === "/api/search") {
      const { day, conditions } = JSON.parse(options.body);
      const rows = (day ? groups[day] : items).filter(item => item.name.includes(conditions.include[0].filename._0));
      return Response.json({ online: true, count: rows.length, items: rows });
    }
    if (url === "/api/views") {
      if (!options.body) return Response.json({ views: saved ? [saved] : [] });
      saved = JSON.parse(options.body);
      return Response.json({ id: saved.id });
    }
    if (url.includes("&view=")) {
      const params = new URL(url, "https://127.0.0.1/").searchParams;
      const day = params.get("day") ?? saved.day;
      const rows = (day ? groups[day] : items).filter(item => item.name.includes("A"));
      return Response.json({ online: true, count: rows.length, items: rows });
    }
    return normal(url, options);
  };
  get("#filter").click();
  get("#add-condition").click();
  get("#conditions select").value = "filename";
  get("#conditions select").onchange();
  get("#conditions input").value = "A";
  get("#apply-search").click();
  await until(() => get("#frames").textContent === "A.JPG");
  get('button[title="251013 秋"]').click();
  await until(() => get("#frames").children.length === 0);
  get('button[title="261215"]').click();
  await until(() => get("#frames").textContent === "A.JPG");
  get("#views").click();
  await tick();
  get("#view-name").value = "有日期";
  get("#save-album").click();
  await until(() => get("#view-status").textContent.includes("有日期"));
  assert.equal(saved.day, "261215");
  get('button[title="251013 秋"]').click();
  await until(() => get("#frames").children.length === 0);
  get("#views").click();
  await until(() => get("#saved-list button"));
  get("#saved-list button").click();
  await until(() => get("#frames").textContent === "A.JPG");
  assert.equal(get('button[title="261215"]').getAttribute("aria-current"), "true");
});

test("the date sidebar respects multi-select and comparison, and undo returns to the rated date", async t => {
  const { get, key } = await openFolders(t, edit => Response.json({ id: edit.id, status: "accepted",
    rating: { stars: edit.undoOf ? 0 : edit.stars, base: [edit.id] } }));
  await until(() => get('button[title="261215"]'));
  const date = get('button[title="261215"]'), other = get('button[title="251013 秋"]');
  date.click();
  await until(() => get("#frames").children.length === 2);
  get("#pick").click();
  assert.equal(other.disabled, true);
  get("#cancel-selection").click();
  get("#frames button").click();
  get("#compare").click();
  assert.equal(other.disabled, true);
  get("#compare").click();
  key("4");
  await until(() => get("#sync").textContent.includes("已保存"));
  other.click();
  await until(() => get("#frames").textContent === "C.JPG");
  get("#undo").click();
  await until(() => get("#frames").textContent === "A.JPGB.JPG" && get("#sync").textContent.includes("已保存"));
  assert.equal(date.getAttribute("aria-current"), "true");
  assert.equal(get("#viewer").hidden, false);
});

async function liveGallery(t, send, catalog) {
  const sockets = [];
  let version = { journal: "0", inventory: "3", online: true };
  const app = await openGallery(t, send, undefined, catalog, window => {
    window.WebSocket = class {
      constructor(url) {
        assert.equal(String(url), "wss://127.0.0.1/ws?gallery=1");
        sockets.push(this);
      }
      notify(fields, hello = false) {
        version = { ...version, ...fields };
        this.onmessage({ data: JSON.stringify({ version, ...(hello && { username: "admin" }) }) });
      }
      close(code = 1000) { this.onclose?.({ code }); }
    };
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url === "/api/ratings") return normal(url, options);
      if (url === "/api/photo-states") {
        const keys = JSON.parse(options.body);
        const items = app.items.filter(item => keys.includes(item.revision))
          .map(({ revision, photo, rating, marks = {} }) => ({ revision, photo, rating, marks }));
        return Response.json({ version, items });
      }
      return Response.json({ ...await (await normal(url, options)).json(), version });
    };
  });
  t.after(() => app.window.dispatchEvent(new app.window.Event("pagehide")));
  assert.ok(sockets.length, "已打开的图库需要订阅评分变化");
  sockets[0].notify({}, true);
  return { ...app, sockets, version: () => version };
}

test("live stars and clear preserve an enlarged photo and a tag draft, then use the new versions", async t => {
  let saved;
  const { get, key, items, sockets } = await liveGallery(t, edit => {
    saved = edit;
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } });
  });
  get("#frames button:nth-child(2)").click();
  key("z");
  get("#organize").click();
  const input = get("#mark-name");
  input.value = "蓝";
  input.focus();
  const image = get("#stage img");
  items[1].rating = { stars: 4, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "1" });
  await until(() => get("#frames [aria-current]").textContent === "B.JPG★★★★");
  items[1].rating = { stars: 0, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "2" });
  await until(() => get("#clear").getAttribute("aria-pressed") === "true");
  assert.equal(get("#stage img") === image, true);
  assert.equal(get("#zoom").getAttribute("aria-pressed"), "true");
  assert.equal(input.value, "蓝");
  assert.equal(document.activeElement === input, true);
  get('[aria-label="2 星"]').click();
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.deepEqual(saved.base, items[1].rating.base);
  assert.equal(saved.photo, items[1].photo);
});

test("a resumed tablet catches up missed changes and stops showing photos after session revocation", async t => {
  const { get, items, sockets, window } = await liveGallery(t);
  sockets[0].close(1006);
  items[1].rating = { stars: 3, base: [crypto.randomUUID()] };
  window.dispatchEvent(new window.Event("online"));
  await until(() => sockets.length === 2);
  sockets[1].notify({ journal: "3" }, true);
  await until(() => get("#frames").textContent.includes("B.JPG★★★"));
  sockets[1].close(1008);
  await until(() => document.body.hidden);
  window.dispatchEvent(new window.Event("online"));
  await tick();
  assert.equal(sockets.length, 2);
  assert.equal(get("#clear").disabled, true);
});

test("an expired session during rating keeps the unacknowledged operation for the next login", async t => {
  const storage = new IDBFactory();
  let original;
  const first = await openGallery(t, edit => {
    original = edit;
    return new Response(null, { status: 401 });
  }, storage);
  first.key("4");
  await until(() => document.body.hidden);
  await first.window.happyDOM.close();
  let accepted;
  const next = await openGallery(t, edit => {
    accepted = edit;
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: 4, base: [edit.id] } });
  }, storage);
  await until(() => next.get("#sync").textContent.includes("已保存"));
  assert.deepEqual(accepted, original);
});

test("a delayed receipt never hides a newer conflict or replaces a pending choice", async t => {
  const reply = Promise.withResolvers();
  let sent;
  const { get, items, sockets, key } = await liveGallery(t, async edit => {
    sent = edit;
    await reply.promise;
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } },
      { headers: { "X-Luma-Journal": "9007199254740992" } });
  });
  key("3");
  await until(() => sent);
  items[0].rating = { stars: null, base: [sent.id, crypto.randomUUID()] };
  items[1].rating = { stars: 4, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "9007199254740993" });
  await until(() => get("#frames").textContent.includes("B.JPG★★★★"));
  assert.match(get("#sync").textContent, /待同步/);
  assert.equal(get("#frames button").textContent, "A.JPG★★★");
  reply.resolve();
  await until(() => get("#sync").textContent.includes("冲突"));
  assert.equal(get("#clear").disabled, true);
  assert.equal(get("#undo").disabled, false);
});

test("a delayed live snapshot cannot rewind a newer Web save or cross into a new scope", async t => {
  const { get, items, sockets, key, window } = await liveGallery(t, edit => {
    items[0].rating = { stars: edit.stars, base: [edit.id] };
    return Response.json({ id: edit.id, status: "accepted", rating: items[0].rating },
      { headers: { "X-Luma-Journal": "2" } });
  });
  const normal = global.fetch;
  const wait = Promise.withResolvers();
  let captured;
  global.fetch = async (url, options) => {
    const response = await normal(url, options);
    if (url === "/api/photo-states") {
      captured = true;
      await wait.promise;
    }
    return response;
  };
  items[0].rating = { stars: 2, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "1" });
  await until(() => captured);
  key("5");
  await until(() => get("#sync").textContent.includes("已保存"));
  wait.resolve();
  await tick();
  assert.equal(get("#frames button").textContent, "A.JPG★★★★★");

  const second = Promise.withResolvers();
  captured = false;
  global.fetch = async (url, options) => {
    if (url.includes("collection=")) return Response.json({ online: true, version: {
      journal: "4", inventory: "3", online: true }, count: 1,
      items: [{ ...items[1], marks: { favorite: { present: true, base: [crypto.randomUUID()] } },
        rating: { stars: 1, base: [crypto.randomUUID()] } }] });
    const response = await normal(url, options);
    captured = true;
    await second.promise;
    return response;
  };
  sockets[0].notify({ journal: "3" });
  await until(() => captured);
  const scope = get("#collection");
  scope.append(Object.assign(document.createElement("option"), { value: "favorite", textContent: "收藏" }));
  scope.value = "favorite";
  scope.dispatchEvent(new window.Event("change"));
  await until(() => get("#frames").textContent === "B.JPG♥ ★");
  second.resolve();
  await tick();
  assert.equal(get("#frames").textContent, "B.JPG♥ ★");
});

test("unrated live updates retain the current zoom and restore a newly cleared photo", async t => {
  const { get, items, sockets, key } = await liveGallery(t);
  get("#unrated").click();
  get("#frames button:nth-child(2)").click();
  key("z");
  const image = get("#stage img");
  items[0].rating = { stars: 1, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "1" });
  await until(() => document.querySelectorAll("#frames button").length === 2);
  assert.equal(get("#frames [aria-current]").textContent, "B.JPG");
  assert.equal(get("#stage img") === image, true);
  items[0].rating = { stars: 0, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "2" });
  await until(() => document.querySelectorAll("#frames button").length === 3);
  assert.equal(get("#stage img") === image, true);
  items[1].rating = { stars: null, base: [crypto.randomUUID(), crypto.randomUUID()] };
  sockets[0].notify({ journal: "3" });
  await until(() => get("#stage img")?.alt === "C.JPG");
  assert.doesNotMatch(get("#frames").textContent, /B.JPG/);
});

test("a live strict search gains and loses matches while comparison stays locked", async t => {
  const { get, items, sockets, version } = await liveGallery(t);
  const normal = global.fetch;
  global.fetch = async (url, options) => {
    if (url !== "/api/search") return normal(url, options);
    const { strictOnly, conditions } = JSON.parse(options.body);
    assert.equal(strictOnly, true);
    assert.deepEqual(conditions.include, [{ stars: { _0: 4 } }]);
    const hits = items.filter(item => item.rating.stars >= 4);
    return Response.json({ online: true, version: version(), count: hits.length, items: hits });
  };
  items[0].rating = { stars: 5, base: [crypto.randomUUID()] };
  items[1].rating = { stars: 4, base: [crypto.randomUUID()] };
  get("#description").value = "四星以上";
  get("#search").click();
  get("#search").click();
  await until(() => get("#total").textContent === "2 组");
  get("#frames button").click();
  get("#compare").click();
  get("#zoom").click();
  const [reference, current] = [...document.querySelectorAll("#comparison img")];
  items[2].rating = { stars: 5, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "1" });
  await until(() => get("#total").textContent === "3 组");
  assert.equal(get("#comparison img") === reference, true);
  assert.equal(get("#comparison div:nth-child(2) img") === current, true);
  assert.equal(get("#zoom").getAttribute("aria-pressed"), "true");
  items[1].rating = { stars: 0, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "2" });
  await until(() => get("#total").textContent === "2 组");
  assert.equal(get("#comparison img") === reference, true);
  assert.equal(get("#comparison div:nth-child(2) img").alt, "C.JPG");
});

test("a scene-only search follows remote changes to manual tags, including entry from an empty result", async t => {
  const { get, items, sockets, version } = await liveGallery(t);
  const normal = global.fetch;
  let hits = [];
  global.fetch = async (url, options) => {
    if (url !== "/api/search") return normal(url, options);
    return Response.json({ online: true, version: version(), count: hits.length, items: hits });
  };
  get("#description").value = "机位仰拍、背景花朵";
  get("#search").click();
  get("#search").click();
  await until(() => get("#total").textContent === "0 组");
  const present = { present: true, base: [crypto.randomUUID()] };
  hits = [{ ...items[0], marks: { "tag:机位：仰拍": present, "tag:背景：花朵": present } }];
  sockets[0].notify({ journal: "1" });
  await until(() => get("#frames button")?.textContent === "A.JPG");
  hits = [];
  sockets[0].notify({ journal: "2" });
  await until(() => !get("#frames button"));
});

test("a remote pose edit refreshes strict membership from empty without replaying draft terms", async t => {
  const { get, items, sockets, version } = await liveGallery(t);
  const normal = global.fetch;
  let hits = [];
  global.fetch = async (url, options) => {
    if (url !== "/api/search") return normal(url, options);
    const query = JSON.parse(options.body);
    assert.equal(query.strictOnly, true);
    assert.deepEqual(query.conditions.include, [{ pose: { _0: "持剑" } }]);
    return Response.json({ online: true, version: version(), count: hits.length, items: hits });
  };
  get("#description").value = "姿势持剑";
  get("#search").click();
  get("#search").click();
  await until(() => get("#total").textContent === "0 组");
  get("#conditions input").value = "坐姿";
  hits = [items[0]];
  sockets[0].notify({ people: "1" });
  await until(() => get("#frames button")?.textContent === "A.JPG");
  hits = [];
  sockets[0].notify({ people: "2" });
  await until(() => !get("#frames button"));
  assert.equal(get("#conditions input").value, "坐姿");
});

test("an unresolved star does not hide a confirmed OR scene and an offline edit immediately blocks a negative", async t => {
  const { get, items } = await openGallery(t, () => { throw new TypeError("offline"); });
  const present = { present: true, base: [crypto.randomUUID()] };
  const item = { ...items[0], rating: { stars: null, base: [crypto.randomUUID(), crypto.randomUUID()] },
    marks: { "tag:机位：仰拍": present, "tag:背景：月亮": present } };
  const normal = global.fetch;
  global.fetch = async (url, options) => url === "/api/search" ?
    Response.json({ items: [item], count: 1, online: true }) : normal(url, options);
  get("#description").value = "五星或机位仰拍、排除背景花朵";
  get("#search").click();
  get("#search").click();
  await until(() => get("#total").textContent === "1 组");
  assert.match(get("#frames").textContent, /A.JPG/);
  get("#organize").click();
  get("#mark-name").value = "背景：花朵";
  get("#mark-add").click();
  await until(() => !get("#frames button"));
  get("#undo").click();
  await until(() => get("#frames button")?.textContent.includes("A.JPG"));
});

test("a live semantic page updates only its visible revisions without resubmitting the query", async t => {
  const { get, items, sockets, version, key } = await liveGallery(t, edit =>
    Response.json({ id: edit.id, status: "accepted", rating: { stars: 0, base: [edit.id] } }));
  const normal = global.fetch, searches = [];
  global.fetch = async (url, options) => {
    if (url !== "/api/search") return normal(url, options);
    searches.push(JSON.parse(options.body));
    return Response.json({ version: version(), items: [items[0], items[1]], count: 2,
      online: true, profile: gemmaProfile, coverage: 2, eligible: 2 });
  };
  items[0].rating = { stars: 4, base: [crypto.randomUUID()] };
  items[1].rating = { stars: 4, base: [crypto.randomUUID()] };
  get("#description").value = "四星以上、逆光";
  get("#search").click();
  get("#search").click();
  await until(() => get("#total").textContent === "2 组");
  items[0].rating = { stars: 5, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "1" });
  await until(() => get("#frames button")?.textContent === "A.JPG★★★★★");
  key("0");
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.equal(get("#frames").textContent, "B.JPG★★★★");
  assert.deepEqual(searches.map(row => row.query), ["逆光"]);
});

test("a newly scanned group arriving with a live score is added without changing a batch selection", async t => {
  const { get, items, sockets, version } = await liveGallery(t);
  const normal = global.fetch;
  global.fetch = async (url, options) => {
    const reply = await normal(url, options);
    return Response.json({ ...await reply.json(), version: { ...version(), inventory: "4" } });
  };
  get("#select-page").click();
  items[0].rating = { stars: 4, base: [crypto.randomUUID()] };
  items.unshift({ name: "D.JPG", revision: "4", files: [], rating: { stars: 0, base: [] },
    photo: Buffer.alloc(32, 4).toString("base64") });
  sockets[0].notify({ journal: "1" });
  await until(() => get("#frames").textContent.includes("A.JPG★★★★"));
  sockets[0].notify({ inventory: "4" });
  await until(() => get("#total").textContent === "4 组");
  assert.equal(get("#selected-count").textContent, "已选 3 张");
  assert.equal(get("#frames button").getAttribute("aria-pressed"), "false");
  assert.equal(get("#frames button:nth-child(2)").getAttribute("aria-pressed"), "true");
});

test("a scan that adds the next page enables navigation without replacing the current contact sheet", async t => {
  const catalog = Array.from({ length: 72 }, (_, i) => ({
    name: i + ".JPG", revision: String(i + 1), photo: String(i), files: [], rating: { stars: 0, base: [] }
  }));
  const { get, sockets } = await liveGallery(t, undefined, catalog);
  const frame = get("#frames button");
  assert.equal(get("#next").disabled, true);
  catalog.push({ ...catalog[0], name: "new.JPG", revision: "73", photo: "new" });
  sockets[0].notify({ inventory: "73" });
  await until(() => get("#total").textContent === "73 组");
  assert.equal(get("#next").disabled, false);
  assert.equal(get("#frames button") === frame, true);
  get("#next").click();
  await until(() => get("#frames button")?.textContent === "new.JPG");
});

test("reconnecting fills the missing thumbnails from a cached page even without a newer journal entry", async t => {
  const { get, items, sockets, version, window } = await liveGallery(t);
  const normal = global.fetch;
  window.dispatchEvent(new window.Event("offline"));
  global.fetch = async () => Response.json({ items: [items[0]], online: true, version: version(), count: 3 },
    { headers: { "X-Luma-Budget": "1024" } });
  get("#collection").dispatchEvent(new window.Event("change"));
  await until(() => document.querySelectorAll("#frames button").length === 1);
  global.fetch = normal;
  window.dispatchEvent(new window.Event("online"));
  sockets[1].notify({}, true);
  await until(() => document.querySelectorAll("#frames button").length === 3);
  assert.doesNotMatch(get("#sync").textContent, /离线/);
});

test("a pending choice remains in its strict view until a conflicting receipt arrives", async t => {
  const reply = Promise.withResolvers();
  let sent;
  const { get, items, sockets, version, key } = await liveGallery(t, async edit => {
    sent = edit;
    await reply.promise;
    return Response.json({ id: edit.id, status: "accepted", rating: {
      stars: null, base: [edit.id, ...items[0].rating.base] } }, { headers: { "X-Luma-Journal": "2" } });
  });
  const normal = global.fetch;
  global.fetch = async (url, options) => {
    if (url !== "/api/search") return normal(url, options);
    const hits = items.filter(item => item.rating.stars >= 4);
    return Response.json({ online: true, version: version(), count: hits.length, items: hits });
  };
  items[0].rating = { stars: 4, base: [crypto.randomUUID()] };
  get("#description").value = "四星以上";
  get("#search").click();
  get("#search").click();
  await until(() => get("#total").textContent === "1 组");
  key("5");
  await until(() => sent);
  items[0].rating = { stars: 0, base: [crypto.randomUUID()] };
  items[1].rating = { stars: 4, base: [crypto.randomUUID()] };
  sockets[0].notify({ journal: "1" });
  await until(() => get("#frames").textContent.includes("B.JPG★★★★"));
  assert.match(get("#frames").textContent, /A.JPG★★★★★/);
  assert.match(get("#sync").textContent, /待同步/);
  reply.resolve();
  await until(() => get("#sync").textContent.includes("冲突"));
  assert.equal(get("#frames").textContent, "B.JPG★★★★");
});

test("rating remains pending until acknowledged, then touch can clear", async t => {
  const { promise, resolve } = Promise.withResolvers();
  const { get, key } = await openGallery(t, async edit => {
    if (edit.stars) await promise;
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } });
  });
  key("4");
  assert.doesNotMatch(get("#frames button").textContent, /★/);
  await until(() => get("#sync").textContent.includes("待同步"));
  assert.match(get("#frames button").textContent, /★★★★/);
  assert.doesNotMatch(get("#sync").textContent, /已保存/);
  resolve();
  await until(() => get("#sync").textContent.includes("已保存"));
  get("#clear").click();
  await until(() => !get("#frames button").textContent.includes("★") &&
    get("#sync").textContent.includes("已保存"));
});

test("waiting for auto advance across pages leaves the visible filmstrip editable", async t => {
  const catalog = Array.from({ length: 73 }, (_, i) => ({
    name: i + ".JPG", revision: String(i + 1), photo: String(i), files: [], rating: { stars: 0, base: [] }
  }));
  const reply = Promise.withResolvers(), edits = [];
  let loading = false;
  const { get, key } = await openGallery(t, edit => {
    edits.push(edit);
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } });
  }, undefined, catalog, () => {
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url.startsWith("/api/photos?offset=72")) {
        loading = true;
        await reply.promise;
      }
      return normal(url, options);
    };
  });
  get("#frames button:last-child").click();
  key("a");
  key("4");
  await until(() => loading);
  get("#frames button").click();
  key("a");
  key("5");
  await until(() => edits.length === 2 && get("#sync").textContent.includes("已保存"));
  reply.resolve();
  await tick();
  assert.deepEqual(edits.map(e => [e.photo, e.stars]), [["71", 4], ["0", 5]]);
  assert.equal(get("#stage img").alt, "0.JPG");
});

test("switching photos immediately after a tap keeps the queued rating on the photo seen at tap time", async t => {
  const edits = [];
  const { get, items } = await openGallery(t, edit => {
    edits.push(edit);
    throw new TypeError("offline");
  });
  get("#frames button").click();
  get("#advance").click();
  get('[aria-label="4 星"]').click();
  get("#frames button:nth-child(2)").click();
  await until(() => get("#sync").textContent.includes("离线"));
  assert.equal(edits[0].photo, items[0].photo);
  assert.equal(get("#frames button").textContent, "A.JPG★★★★");
  assert.equal(get("#frames [aria-current]").textContent, "B.JPG");
  assert.equal(get("#stage img").alt, "B.JPG");
  assert.match(get("#sync").textContent, /待同步 · 1/);
  get("#undo").click();
  await until(() => get("#stage img").alt === "A.JPG");
  assert.equal(get("#frames button").textContent, "A.JPG");
});

test("removing a rated photo from the unrated list does not reset the next photo's zoom", async t => {
  const { get, key } = await openGallery(t, () => { throw new TypeError("offline"); });
  get("#unrated").click();
  get("#frames button").click();
  key("4");
  key("ArrowRight");
  key("z");
  const image = get("#stage img");
  await until(() => get("#sync").textContent.includes("离线"));
  assert.equal(get("#frames [aria-current]").textContent, "B.JPG");
  assert.equal(get("#frames").textContent, "B.JPGC.JPG");
  assert.equal(get("#stage img") === image, true);
  assert.equal(get("#zoom").getAttribute("aria-pressed"), "true");
});

test("a failed collection switch keeps the displayed scope, zoom and pending choice until retry", async t => {
  let available = false;
  const { get, window } = await openGallery(t, () => { throw new TypeError("offline"); }, undefined, undefined, () => {
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url === "/api/ratings") return normal(url, options);
      const result = await (await normal(url, options)).json();
      result.collections = ["favorite"];
      result.items[1].marks = { favorite: { present: true, base: [crypto.randomUUID()] } };
      if (url.includes("collection=favorite")) {
        if (!available) throw new TypeError("offline");
        result.items = [result.items[1]];
        result.count = 1;
      }
      return Response.json(result);
    };
  });
  get("#frames button").click();
  get("#zoom").click();
  const image = get("#stage img");
  const scope = get("#collection");
  get('[aria-label="4 星"]').click();
  scope.value = "favorite";
  scope.dispatchEvent(new window.Event("change"));
  await until(() => get("#message button") && get("#sync").textContent.includes("离线"));
  assert.equal(scope.value, "");
  assert.equal(get("#stage img") === image, true);
  assert.equal(get("#frames [aria-current]").textContent, "A.JPG★★★★");
  assert.match(get("#sync").textContent, /待同步 · 1/);
  available = true;
  get("#message button").click();
  await until(() => get("#stage img")?.alt === "B.JPG");
  assert.equal(scope.value, "favorite");
  assert.match(get("#sync").textContent, /待同步 · 1/);
  get("#undo").click();
  await until(() => get("#stage img")?.alt === "A.JPG");
  assert.equal(scope.value, "");
  assert.equal(get("#frames button").textContent, "A.JPG");
});

test("a failed second page while seeking unrated favorites leaves the original scope active", async t => {
  const favorite = { present: true, base: [crypto.randomUUID()] };
  const first = { name: "A.JPG", revision: "1", photo: Buffer.alloc(32).toString("base64"), files: [],
    rating: { stars: 0, base: [] }, marks: { favorite } };
  const { get, window } = await openGallery(t, undefined, undefined, [first]);
  const rated = Array.from({ length: 72 }, (_, i) => ({ ...first, revision: String(i + 2),
    name: i + ".JPG", photo: Buffer.alloc(32, i + 1).toString("base64"),
    rating: { stars: 4, base: [crypto.randomUUID()] } }));
  global.fetch = async url => {
    if (url.includes("offset=72")) throw new TypeError("offline");
    return Response.json({ online: true, items: rated, count: 73, collections: ["favorite"] });
  };
  get("#unrated").click();
  const scope = get("#collection");
  scope.value = "favorite";
  scope.dispatchEvent(new window.Event("change"));
  await until(() => get("#message button"));
  get("#frames button").click();
  assert.equal(scope.value, "");
  assert.equal(get("#stage img").alt, "A.JPG");
});

test("a delayed collection page cannot rewind a rating confirmed during the switch", async t => {
  const release = Promise.withResolvers();
  const view = { id: crypto.randomUUID(), name: "三星以上", order: "descending",
    scope: "all", filter: 3, search: { any: false, include: [], exclude: [] } };
  const item = { name: "A.JPG", revision: "1", photo: Buffer.alloc(32).toString("base64"), files: [],
    rating: { stars: 3, base: [crypto.randomUUID()] },
    marks: { favorite: { present: true, base: [crypto.randomUUID()] } } };
  let journal = "1";
  const { get, key, window } = await openGallery(t, edit => {
    item.rating = { stars: edit.stars, base: [edit.id] };
    journal = "2";
    return Response.json({ id: edit.id, status: "accepted", rating: item.rating },
      { headers: { "X-Luma-Journal": journal } });
  }, undefined, [item]);
  const normal = global.fetch;
  global.fetch = async (url, options) => {
    if (url === "/api/ratings") return normal(url, options);
    if (url === "/api/views") return Response.json({ views: [view] });
    const reply = Response.json({ online: true, version: { online: true, journal, inventory: "1" },
      items: [item], count: 1, collections: ["favorite"] });
    if (url.includes("collection=favorite")) await release.promise;
    return reply;
  };
  get("#views").click();
  await until(() => get("#saved-list button"));
  get("#saved-list button").click();
  await until(() => get("#view-status").textContent.includes(view.name));
  const scope = get("#collection");
  scope.value = "favorite";
  scope.dispatchEvent(new window.Event("change"));
  key("4");
  await until(() => get("#sync").textContent === "已保存");
  release.resolve();
  await until(() => scope.value === "favorite");
  assert.equal(get("#frames [aria-current]").textContent, "A.JPG♥ ★★★★");
  assert.equal(get('[aria-label="4 星"]').getAttribute("aria-pressed"), "true");
});

test("auto advance, unrated selection and successive undo return to the actual photo", async t => {
  const { get, key } = await openGallery(t, async edit => Response.json({
    id: edit.id, status: "accepted", rating: { stars: edit.stars ?? 0, base: [edit.id] }
  }));
  key("e");
  key("a");
  key("5");
  const visible = () => get("#stage img:not([hidden])")?.alt;
  await until(() => visible() === "B.JPG");
  get("#unrated").click();
  assert.equal(document.querySelectorAll("#frames button").length, 2);
  get('[aria-label="2 星"]').click();
  await until(() => visible() === "C.JPG");
  assert.equal(document.querySelectorAll("#frames button").length, 1);
  key("z", { metaKey: true });
  await until(() => visible() === "B.JPG");
  get("#undo").click();
  await until(() => visible() === "A.JPG" && get("#sync").textContent.includes("已保存"));
  assert.equal(document.querySelectorAll("#frames button").length, 3);
  key("ArrowDown");
  assert.equal(visible(), "B.JPG");
  key("ArrowUp");
  assert.equal(visible(), "A.JPG");
  key("0");
  await until(() => visible() === "B.JPG" && get("#sync").textContent.includes("已保存"));
});

test("a paired gallery saves before batching and replays original times after reopening", async t => {
  const storage = new IDBFactory(), library = crypto.randomUUID();
  const calls = [];
  function paired() {
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url === "/api/ratings") {
        calls.push(JSON.parse(options.body));
        throw new TypeError("offline");
      }
      const result = await normal(url, options);
      result.headers.set("X-Luma-Library", library);
      result.headers.set("X-Luma-Time", String(Date.now() + 30000));
      return result;
    };
  }
  const a = await openGallery(t, undefined, storage, undefined, paired);
  const before = Date.now();
  a.key("3");
  a.key("5");
  await until(() => a.get("#sync").textContent.includes("待同步 · 2"));
  const after = Date.now();
  assert.equal(calls.length, 0);
  await new Promise(resolve => setTimeout(resolve, 2150));
  assert.equal(calls.length, 1);
  assert.equal(calls[0].edits.length, 2);
  for (const edit of calls[0].edits) {
    assert.equal(edit.library, library);
    assert.ok(edit.at >= before && edit.at <= after && Math.abs(edit.offset - 30000) < 1000);
    assert.ok(edit.device && edit.device === calls[0].edits[0].device);
  }
  await a.window.happyDOM.close();
  await openGallery(t, undefined, storage, undefined, paired);
  await until(() => calls.length === 2);
  assert.deepEqual(calls[1], calls[0]);
});

test("a different library on the same origin never receives a previous offline edit", async t => {
  const storage = new IDBFactory(), calls = [];
  async function open() {
    const library = crypto.randomUUID();
    return openGallery(t, edit => { calls.push(edit); throw Error("offline"); }, storage, undefined, () => {
      const normal = global.fetch;
      global.fetch = async (...args) => {
        const result = await normal(...args);
        result.headers.set("X-Luma-Library", library);
        result.headers.set("X-Luma-Time", String(Date.now()));
        return result;
      };
    });
  }
  const a = await open();
  a.key("3");
  await until(() => a.get("#sync").textContent.includes("待同步 · 1"));
  await a.window.happyDOM.close();
  const b = await open();
  b.get("#resend").click();
  await tick();
  assert.equal(calls.length, 0);
  assert.doesNotMatch(b.get("#frames button").textContent, /★/);
  assert.match(b.get("#sync").textContent, /图库/);
});

test("after a lost response reopening replays the original change and reports a conflict", async t => {
  const storage = new IDBFactory();
  let first;
  const a = await openGallery(t, async edit => {
    first = edit;
    throw new TypeError("Network error");
  }, storage);
  a.key("3");
  await until(() => a.get("#sync").textContent.includes("离线"));
  await a.window.happyDOM.close();
  let replay;
  const b = await openGallery(t, async edit => {
    replay = edit;
    return Response.json({ id: edit.id, status: "accepted",
      rating: { stars: null, base: [edit.id, crypto.randomUUID()] } });
  }, storage);
  await until(() => b.get("#sync").textContent.includes("冲突"));
  assert.deepEqual(replay, first);
  assert.match(b.get("#frames button").textContent, /冲突/);
  assert.equal(b.get("#clear").disabled, true);
});

test("an unreachable photo cannot block unrelated ratings", async t => {
  const { key, get, items } = await openGallery(t, async edit => {
    if (edit.photo === items[0].photo) return new Response("", { status: 404 });
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } });
  });
  key("2");
  await until(() => get("#sync").textContent.includes("失败"));
  key("ArrowRight");
  key("5");
  await until(() => get("#sync").textContent.includes("失败") &&
    get("#sync").textContent.includes("1") && get("#frames button:nth-child(2)").textContent.includes("★★★★★"));
  assert.equal(get("#resend").hidden, false);
});

test("no rating or auto advance when durable storage is unavailable", async t => {
  const { get, key } = await openGallery(t, () => assert.fail("意外提交"), null);
  assert.match(get("#sync").textContent, /队列写入失败/);
  assert.equal(get("#clear").disabled, true);
  key("a");
  key("4");
  await tick();
  assert.match(get("#frames button[aria-current]").textContent, /^A.JPG$/);
});

test("unrated list skips excluded copies and already-rated pages, undo crosses the boundary", async t => {
  const pages = Array.from({ length: 145 }, (_, i) => ({
    files: [], name: i + ".JPG", revision: String(i + 1), excluded: i === 1,
    photo: Buffer.alloc(32, i).toString("base64"),
    rating: { stars: i === 0 || i === 1 || i === 144 ? 0 : 2, base: [] }
  }));
  const { get, key } = await openGallery(t, () => {
    throw new TypeError("Lost response");
  }, new IDBFactory(), pages);
  key("e");
  get("#unrated").click();
  assert.equal(document.querySelectorAll("#frames button").length, 1);
  key("3");
  await until(() => get("#stage img")?.alt === "144.JPG");
  key("z", { ctrlKey: true });
  await until(() => get("#stage img")?.alt === "0.JPG");
});

test("organize a photo offline, then replay without changing the rating or other memberships", async t => {
  const storage = new IDBFactory();
  const photo = Buffer.alloc(32).toString("base64");
  const catalog = [{
    name: "海边.jpg", revision: "1", files: [], photo,
    rating: { stars: 4, base: [crypto.randomUUID()] },
    marks: { "album:参考": { present: true, base: [crypto.randomUUID()] } }
  }];
  const a = await openGallery(t, () => { throw new TypeError("offline"); }, storage, catalog);
  a.get("#organize").click();
  a.get("#favorite").click();
  await until(() => a.get("#sync").textContent.includes("离线"));
  a.get("#mark-name").value = "清晨";
  a.get("#mark-add").click();
  await until(() => a.get("#memberships").textContent.includes("清晨"));
  a.get("#mark-kind").value = "album:";
  a.get("#mark-name").value = "外拍";
  a.get("#mark-add").click();
  await until(() => a.get("#memberships").textContent.includes("外拍"));
  assert.match(a.get("#frames button").textContent, /★★★★/);
  await until(() => a.get("#sync").textContent.includes("离线") && a.get("#sync").textContent.includes("3"));
  await a.window.happyDOM.close();

  const log = [];
  const b = await openGallery(t, edit => {
    log.push(edit);
    return Response.json({ id: edit.id, status: "accepted", field: edit.field,
      mark: { present: edit.present, base: [edit.id] } });
  }, storage, catalog);
  await until(() => b.get("#sync").textContent.includes("已保存"));
  assert.deepEqual(log.map(e => e.field).sort(), ["album:外拍", "favorite", "tag:清晨"]);
  assert.equal(b.get("#favorite").getAttribute("aria-pressed"), "true");
  assert.match(b.get("#memberships").textContent, /参考/);
  b.get("#favorite").click();
  await until(() => log.length === 4 && b.get("#sync").textContent.includes("已保存"));
  assert.equal(log.at(-1).present, false);
  assert.deepEqual(log.at(-1).base, [log.find(e => e.field === "favorite").id]);
  assert.match(b.get("#frames button").textContent, /★★★★/);
});

test("photo info changes pitch offline as one undoable step, separate from image tilt", async t => {
  const up = "tag:机位：仰拍", down = "tag:机位：俯拍", base = [crypto.randomUUID()];
  const catalog = [{
    name: "月夜.jpg", revision: "1", files: [], photo: Buffer.alloc(32, 5).toString("base64"),
    rating: { stars: 4, base: [crypto.randomUUID()] },
    marks: { [up]: { present: true, base }, "tag:机位：远景": { present: true, base: [crypto.randomUUID()] } }
  }];
  const store = new IDBFactory();
  const { get, key, window } = await openGallery(t, () => { throw new TypeError("offline"); }, store, catalog);
  get("#frames button").click();
  key("i");
  const pitch = name => get('#details [aria-label="相机俯仰"] [aria-label="' + name + '"]');
  assert.match(get("#details").textContent, /人工标注.*照片身份.*画面倾斜.*Mac/);
  assert.equal(pitch("仰拍").getAttribute("aria-pressed"), "true");
  pitch("俯拍").click();
  await until(() => get("#sync").textContent.includes("待同步 · 2"));
  assert.equal(pitch("俯拍").getAttribute("aria-pressed"), "true");
  assert.doesNotMatch(get("#memberships").textContent, /仰拍/);
  get("#undo").click();
  await until(() => get("#sync").textContent.includes("待同步 · 4"));
  assert.equal(pitch("仰拍").getAttribute("aria-pressed"), "true");
  pitch("未知").click();
  await until(() => get("#sync").textContent.includes("待同步 · 5"));
  assert.equal(pitch("未知").getAttribute("aria-pressed"), "true");
  assert.match(get("#memberships").textContent, /远景/);
  assert.match(get("#frames button").textContent, /★★★★/);
  await window.happyDOM.close();

  const log = [];
  const next = await openGallery(t, edit => {
    log.push(edit);
    const present = edit.undoOf ? edit.field === up : edit.present;
    return Response.json({ id: edit.id, status: "accepted", field: edit.field, mark: { present, base: [edit.id] } });
  }, store, catalog);
  await until(() => next.get("#sync").textContent.includes("已保存"));
  assert.deepEqual(log.map(row => row.field).sort(), [up, up, up, down, down].sort());
  const changes = log.filter(row => row.field === up);
  assert.deepEqual(changes[0].base, base);
  assert.equal(changes[1].undoOf, changes[0].id);
  assert.deepEqual(changes[2].base, [changes[1].id]);
  assert.doesNotMatch(next.get("#memberships").textContent, /俯拍|仰拍/);
});

test("photo info adds several backgrounds offline, validates a custom name and clears only those tags", async t => {
  const { get, key, window } = await openGallery(t, () => { throw new TypeError("offline"); });
  get("#frames button").click();
  key("i");
  const background = name => get('#details [aria-label="背景元素"] [aria-label="' + name + '"]');
  assert.ok(background("枫叶"));
  for (const name of ["枫叶", "月亮", "花朵"]) background(name).click();
  const input = get('#details [aria-label="自定义背景"]');
  const add = get('#details [aria-label="添加背景"]');
  input.value = "花".repeat(78);
  add.click();
  assert.match(get("#details").textContent, /77/);
  input.value = " <b>星云<\/b> ";
  input.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter" }));
  await until(() => get("#sync").textContent.includes("待同步 · 4"));
  assert.equal(get("#details b"), null);
  assert.match(get("#collection").textContent, /背景：<b>星云<\/b>/);
  assert.ok(["枫叶", "月亮", "花朵"].every(name => background(name).getAttribute("aria-pressed") === "true"));
  background("枫叶").click();
  await until(() => get("#sync").textContent.includes("待同步 · 5"));
  assert.doesNotMatch(get("#memberships").textContent, /枫叶/);
  get('#details [aria-label="清空背景"]').click();
  await until(() => get("#sync").textContent.includes("待同步 · 8"));
  assert.doesNotMatch(get("#memberships").textContent, /背景/);
  assert.match(get("#details").textContent, /背景元素.*未知/);
  get("#undo").click();
  await until(() => get("#sync").textContent.includes("待同步 · 11"));
  assert.match(get("#memberships").textContent, /背景：月亮/);
  assert.match(get("#memberships").textContent, /背景：花朵/);
  assert.match(get("#memberships").textContent, /背景：<b>星云<\/b>/);
  get('#details [aria-label="移除背景 <b>星云</b>"]').click();
  await until(() => get("#sync").textContent.includes("待同步 · 12"));
  assert.doesNotMatch(get("#memberships").textContent, /星云/);
  key("ArrowRight");
  assert.equal(background("月亮").getAttribute("aria-pressed"), "false");
  key("ArrowLeft");
  assert.equal(background("月亮").getAttribute("aria-pressed"), "true");
});

test("photo info keeps the draft and leaves contested tags for review during live sync", async t => {
  const mark = () => ({ present: true, base: [crypto.randomUUID()] });
  const disputed = { present: null, base: [crypto.randomUUID(), crypto.randomUUID()] };
  const { get, key, items, sockets } = await liveGallery(t);
  get("#frames button").click();
  key("i");
  const input = get('#details [aria-label="自定义背景"]');
  input.value = "竹林";
  input.focus();
  items[0].marks = { "tag:机位：平拍": mark(), "tag:机位：俯拍": mark() };
  sockets[0].notify({ journal: "1" });
  await until(() => get("#memberships").textContent.includes("平拍"));
  assert.match(get("#details").textContent, /俯拍.*平拍.*重新选择/);
  assert.equal(get('#details [aria-label="相机俯仰"] [aria-pressed="true"]'), null);
  items[0].marks = { "tag:机位：平拍": mark(), "tag:机位：俯拍": disputed, "tag:背景：月亮": disputed };
  sockets[0].notify({ journal: "2" });
  await until(() => get("#memberships").textContent.includes("冲突"));
  assert.match(get("#details").textContent, /冲突.*整理/);
  assert.equal(get('#details [aria-label="相机俯仰"] [aria-pressed="true"]'), null);
  assert.equal(get('#details [aria-label="未知"]').disabled, true);
  assert.equal(get('#details [aria-label="月亮"]').disabled, true);
  assert.equal(get('#details [aria-label="花朵"]').disabled, false);
  assert.equal(input.value, "竹林");
  assert.equal(document.activeElement, input);
  input.value = "月亮";
  get('#details [aria-label="添加背景"]').click();
  assert.equal(input.value, "月亮", "先解决冲突，再提交自定义背景");
  items[0].marks = { "tag:机位：平拍": mark(), "tag:背景：月亮": mark() };
  sockets[0].notify({ journal: "3" });
  await until(() => !get("#memberships").textContent.includes("冲突"));
  assert.equal(get('#details [aria-label="平拍"]').getAttribute("aria-pressed"), "true");
  assert.equal(get('#details [aria-label="月亮"]').disabled, false);
  assert.equal(document.activeElement, input);
});

test("photo info preserves a custom background while retrying unavailable EXIF, and clears the draft on navigation", async t => {
  const { get, key } = await openGallery(t);
  const fetchGallery = global.fetch;
  let online = false;
  global.fetch = async (url, options) => {
    if (!url.endsWith("/info")) return fetchGallery(url, options);
    if (!online) throw new TypeError("offline");
    return Response.json({ focal: "85" });
  };
  get("#frames button").click();
  key("i");
  await until(() => get("#details dl button"));
  const draft = () => get('#details [aria-label="自定义背景"]');
  draft().value = "纸灯笼";
  online = true;
  get("#details dl button").click();
  await until(() => get("#details").textContent.includes("85 mm"));
  assert.match(get("#details").textContent, /35 mm 等效焦距—/);
  assert.equal(draft().value, "纸灯笼");
  key("ArrowRight");
  assert.equal(draft().value, "");
});

test("undo of an album membership keeps the rating and uses only that album's version", async t => {
  const log = [];
  const { get, key } = await openGallery(t, edit => {
    log.push(edit);
    const state = edit.field ? { field: edit.field, mark: { present: !edit.undoOf, base: [edit.id] } }
      : { rating: { stars: edit.stars, base: [edit.id] } };
    return Response.json({ id: edit.id, status: "accepted", ...state });
  });
  key("4");
  await until(() => log.length === 1 && get("#sync").textContent.includes("已保存"));
  get("#organize").click();
  get("#mark-kind").value = "album:";
  get("#mark-name").value = "样片";
  get("#mark-add").click();
  await until(() => log.length === 2 && get("#sync").textContent.includes("已保存"));
  get("#undo").click();
  await until(() => log.length === 3 && get("#sync").textContent.includes("已保存"));
  assert.equal(log[2].undoOf, log[1].id);
  assert.deepEqual(log[2].base, [log[1].id]);
  assert.equal(log[2].field, "album:样片");
  assert.doesNotMatch(get("#memberships").textContent, /样片/);
  assert.match(get("#frames button").textContent, /★★★★/);
});

test("the production gallery never sends or discards the trial site's pending ratings or preferences", async t => {
  const storage = new IDBFactory();
  const old = await new Promise(resolve => {
    const open = storage.open("luma-ratings", 1);
    open.onupgradeneeded = () => open.result.createObjectStore("edits", { keyPath: "seq", autoIncrement: true });
    open.onsuccess = () => resolve(open.result);
  });
  const edit = { id: crypto.randomUUID(), photo: Buffer.alloc(32).toString("base64"), stars: 5, base: [] };
  await new Promise(resolve => {
    const tx = old.transaction("edits", "readwrite");
    tx.objectStore("edits").add({ edit, stars: 5 });
    tx.oncomplete = resolve;
  });
  const delivered = [];
  const { get, key, window } = await openGallery(t, value => {
    delivered.push(value);
    return Response.json({ id: value.id, status: "accepted", rating: { stars: value.stars, base: [value.id] } });
  }, storage, undefined, win => win.localStorage.setItem("luma.hand", "true"));
  assert.equal(get("#hand").getAttribute("aria-pressed"), "false");
  key("2");
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.deepEqual(delivered.map(row => row.stars), [2]);
  get("#logout").click();
  await until(() => !get("#leave").disabled);
  get("#clear-local").click();
  global.fetch = async () => new Response(null, { status: 204 });
  get("#leave").click();
  await until(() => !get("#leave").disabled);
  assert.equal(window.localStorage.getItem("luma.hand"), "true");
  const request = old.transaction("edits").objectStore("edits").getAll();
  await new Promise(resolve => { request.onsuccess = resolve; });
  assert.deepEqual(request.result.map(row => row.edit), [edit]);
  old.close();
});

test("gallery chooses a phone, iPad or desktop budget and identifies offline results", async t => {
  for (const [userAgent, maxTouchPoints, device] of [
    ["iPhone", 5, "phone"], ["Android Mobile", 5, "phone"],
    ["Macintosh", 5, "tablet"], ["iPad", 5, "tablet"], ["Macintosh", 0, "desktop"]
  ]) {
    let url;
    const { get } = await openGallery(t, null, undefined, undefined, window => {
      Object.defineProperties(window.navigator, {
        userAgent: { value: userAgent }, maxTouchPoints: { value: maxTouchPoints },
        serviceWorker: { value: {
          register: async path => { url = path; },
          controller: {}, ready: Promise.resolve()
        } }
      });
      const getPage = global.fetch;
      global.fetch = async (...args) => {
        const result = await getPage(...args);
        result.headers.set("X-Luma-Budget", "41943040");
        return result;
      };
    });
    assert.equal(url, "/offline.js?device=" + device + "&site=2");
    assert.match(get("#sync").textContent, /离线/);
  }
});

test("the first gallery request waits until the trial worker has handed over", async t => {
  let disallowed = false;
  await openGallery(t, null, undefined, undefined, window => {
    const worker = new window.EventTarget();
    const old = "https://127.0.0.1/offline.js?device=desktop";
    worker.controller = { scriptURL: old };
    worker.ready = Promise.resolve();
    worker.register = async path => {
      setImmediate(() => {
        worker.controller = { scriptURL: new URL(path, old).href };
        worker.dispatchEvent(new window.Event("controllerchange"));
      });
    };
    Object.defineProperty(window.navigator, "serviceWorker", { value: worker });
    const normal = global.fetch;
    global.fetch = (...args) => {
      disallowed ||= worker.controller.scriptURL === old;
      return normal(...args);
    };
  });
  assert.equal(disallowed, false);
});

const accessRow = { id: "f39826e9-c7c3-4686-bd26-f52fa3e5bd34", name: "<i>工作站</i>",
  role: "worker", state: "active", last_seen: "2026-09-08T10:11:12.123456Z" };
const accessList = { challenge: "n".repeat(43), canInvite: true, devices: [accessRow] };

test("device settings tolerate the previous offline shell during an update", async t => {
  const { get } = await openGallery(t, null, undefined, undefined, () => {
    document.querySelector("#device-access").remove();
  });
  get("#settings").click();
  get("#password-open").click();
  assert.equal(get("#password-form").hidden, false);
  get("#settings-close").click();
  assert.equal(get("#frames button").title, "A.JPG");
});

test("device settings load on demand and keep existing authorizations visible before setup", async t => {
  const requests = [];
  const { get, key } = await openGallery(t, null, undefined, undefined, () => {
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url !== "/api/devices") return normal(url, options);
      requests.push([options.method, options.cache, options.headers["X-Luma-Site"], JSON.parse(options.body)]);
      return Response.json({ ...accessList, canInvite: false, devices: [accessRow,
        { ...accessRow, id: crypto.randomUUID(), role: "mac", name: "出差", state: "revoked" }] });
    };
  });
  get("#settings").click();
  assert.deepEqual(requests, []);
  get("#device-access summary").click();
  await until(() => get("#device-list button"));
  assert.deepEqual(requests, [["POST", "no-store", "2", { action: "list" }]]);
  assert.match(get("#device-list").textContent, /<i>工作站<\/i>.*计算节点.*已授权.*最后活动.*2026.*出差.*Mac.*已撤销/s);
  assert.equal(get("#device-list i"), null);
  assert.equal(document.querySelectorAll("#device-list button").length, 1);
  assert.equal(get("#device-mac").disabled, true);
  assert.equal(get("#device-worker").disabled, true);
  assert.match(get("#device-access").textContent, /devices\.py publish/);
  assert.equal(get("dialog[open]"), null);
  key("ArrowRight");
  assert.equal(get("#frames [aria-current]").title, "B.JPG");
  get("#settings-close").click();
  assert.equal(get("#device-list").textContent, "");
});

test("device settings require a fresh password, show only the requested code and erase it on expiry", async t => {
  const { get } = await openGallery(t);
  const attempts = [];
  let role = "mac";
  const invitation = () => "luma1." + role + "." + "f".repeat(64) + "." + "K".repeat(43);
  global.fetch = async (url, options) => {
    assert.equal(url, "/api/devices");
    assert.equal(options.method, "POST");
    assert.equal(options.cache, "no-store");
    const fields = JSON.parse(options.body);
    if (fields.action === "list") return Response.json(accessList);
    attempts.push(fields);
    if (fields.current !== "春") return Response.json({ error: "current" }, { status: 400 });
    return Response.json({ code: invitation(), expiresIn: 600 });
  };
  get("#settings").click();
  get("#device-access summary").click();
  await until(() => !get("#device-mac").disabled);
  get("#device-mac").click();
  const password = get('#device-form input[type="password"]');
  assert.ok(password && document.activeElement === password);
  assert.equal(password.value, "");
  assert.match(get("#device-intent").textContent, /Mac/);
  assert.equal(attempts.length, 0);
  password.value = "错";
  get("#device-confirm").click();
  await until(() => get("#device-message").textContent.includes("密码"));
  assert.equal(password.value, "");
  assert.equal(get("#device-code").textContent, "");
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  try {
    password.value = "春";
    get("#device-confirm").click();
    await until(() => get("#device-code").textContent);
    assert.equal(password.value, "");
    assert.deepEqual(attempts[1], { action: "invite", role: "mac", current: "春", challenge: accessList.challenge });
    assert.equal(get("#device-code").textContent, invitation());
    assert.match(get("#device-ticket").textContent, /10 分钟/);
    t.mock.timers.tick(600000);
  } finally {
    t.mock.timers.reset();
  }
  assert.ok(!document.body.textContent.includes(invitation()));
  get("#device-refresh").click();
  await until(() => !get("#device-worker").disabled);
  role = "worker";
  get("#device-worker").click();
  assert.equal(password.value, "");
  password.value = "春";
  get("#device-confirm").click();
  await until(() => get("#device-code").textContent);
  assert.equal(attempts[2].role, role);
  assert.equal(get("#device-code").textContent, invitation());
  get("#device-done").click();
  assert.ok(!document.body.textContent.includes(invitation()));
  assert.equal(get("dialog[open]"), null);
});

test("device settings revoke the chosen device inline and refresh its status", async t => {
  const { get } = await openGallery(t);
  const changes = [];
  global.fetch = async (_, options) => {
    const fields = JSON.parse(options.body);
    if (fields.action === "list") return Response.json({ ...accessList,
      devices: [{ ...accessRow, state: changes.length ? "revoked" : "active" }] });
    changes.push(fields);
    return Response.json({ revoked: true });
  };
  get("#settings").click();
  get("#device-access summary").click();
  await until(() => get("#device-list button"));
  get("#device-list button").click();
  assert.match(get("#device-intent").textContent, /撤销.*<i>工作站<\/i>.*a3e5bd34/);
  assert.equal(get("#device-intent i"), null);
  get("#device-current").value = "春";
  get("#device-cancel").click();
  assert.equal(get("#device-current").value, "");
  assert.equal(changes.length, 0);
  get("#device-list button").click();
  get("#device-current").value = "春";
  get("#device-confirm").click();
  await until(() => get("#device-list").textContent.includes("已撤销"));
  assert.deepEqual(changes, [{ action: "revoke", current: "春", id: accessRow.id, challenge: accessList.challenge }]);
  assert.equal(get("#device-list button"), null);
  assert.equal(get("dialog[open]"), null);
});

test("device settings discard late responses and clear secrets on disconnect or when the page is hidden", async t => {
  const { get, window } = await openGallery(t);
  const invitation = "luma1.mac." + "3".repeat(64) + "." + "a".repeat(43);
  const issued = () => Response.json({ code: invitation, expiresIn: 600 });
  const copies = [];
  Object.defineProperty(window.navigator, "clipboard", { value: { writeText: async value => copies.push(value) } });
  let finish;
  global.fetch = async (_, options) => {
    if (JSON.parse(options.body).action === "list") return Response.json(accessList);
    return finish ? issued() : new Promise(resolve => { finish = resolve; });
  };
  async function request() {
    get("#device-access summary").click();
    await until(() => !get("#device-mac").disabled);
    get("#device-mac").click();
    get("#device-current").value = "短";
    get("#device-confirm").click();
  }
  get("#settings").click();
  await request();
  get("#settings-close").click();
  finish(issued());
  await tick();
  assert.equal(get("#device-code").textContent, "");
  get("#settings").click();
  await request();
  await until(() => get("#device-code").textContent);
  assert.equal(copies.length, 0);
  get("#device-copy").click();
  try {
    assert.deepEqual(copies, [invitation]);
    window.dispatchEvent(new window.Event("offline"));
    assert.equal(get("#device-code").textContent, "");
    assert.equal(get("#device-list").textContent, "");
    window.dispatchEvent(new window.Event("online"));
    await request();
    await until(() => get("#device-code").textContent);
    window.dispatchEvent(new window.Event("pagehide"));
    assert.equal(get("#device-code").textContent, "");
    assert.equal(get("#device-current").value, "");
  } finally {
    get("#settings-close").click();
  }
});

test("change the password in settings and replay a pending rating only after signing in again", async t => {
  const storage = new IDBFactory();
  let pending;
  const { window, get, key } = await openGallery(t, edit => {
    pending = edit;
    throw new TypeError("offline");
  }, storage);
  key("4");
  await until(() => get("#sync").textContent.includes("离线"));
  get("#settings").click();
  assert.equal(get("#settings-panel").hidden, false);
  assert.match(get("#settings-panel").textContent, /修改密码/);
  get("#password-open").click();
  assert.equal(get("#password-form").hidden, false);
  assert.equal(get("dialog[open]"), null);
  const fields = [...get("#password-form").querySelectorAll('input[type="password"]')];
  assert.deepEqual(fields.map(field => field.getAttribute("autocomplete")), ["current-password", "new-password", "new-password"]);
  const [current, next, confirm] = fields;
  current.value = "old password for test";
  next.value = "7";
  confirm.value = "8";
  const requests = [];
  global.fetch = async (url, options) => {
    requests.push([url, options.method, JSON.parse(options.body)]);
    return new Response(null, { status: 204 });
  };
  get("#password-save").click();
  await until(() => get("#password-error").textContent.includes("不一致"));
  assert.equal(requests.length, 0);
  confirm.value = next.value;
  get("#password-save").click();
  await until(() => document.body.hidden);
  assert.deepEqual(requests, [["/api/password", "POST", { current: "old password for test", new: "7" }]]);
  assert.ok(fields.every(field => !field.value));
  await window.happyDOM.close();
  let replay;
  const reopened = await openGallery(t, edit => {
    replay = edit;
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } });
  }, storage);
  await until(() => reopened.get("#sync").textContent.includes("已保存"));
  assert.deepEqual(replay, pending);
});

test("password errors stay inline and leaving settings erases every password field", async t => {
  const { get } = await openGallery(t);
  get("#settings").click();
  get("#password-open").click();
  const fields = [...get("#password-form").querySelectorAll('input[type="password"]')];
  const [current, next, confirm] = fields;
  current.value = "wrong";
  next.value = confirm.value = "replacement password";
  global.fetch = async () => Response.json({ error: "current" }, { status: 400 });
  get("#password-save").click();
  await until(() => get("#password-error").textContent.includes("当前密码"));
  assert.equal(current.value, "");
  current.value = "second";
  global.fetch = async () => new Response(null, { status: 429 });
  get("#password-save").click();
  await until(() => get("#password-error").textContent.includes("一分钟"));
  assert.equal(document.body.hidden, false);
  get("#settings-close").click();
  get("#settings").click();
  assert.equal(get("#password-form").hidden, true);
  assert.ok(fields.every(field => !field.value));
});

test("logout waits for edits, preserves pending work on failure and retries before leaving", async t => {
  let online = false;
  const app = await openGallery(t, edit => {
    if (!online) throw new TypeError("offline");
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } });
  });
  const { get, key } = app;
  const previous = global.fetch;
  const exits = [];
  global.fetch = (url, opts) => {
    if (url !== "/logout") return previous(url, opts);
    exits.push(opts.headers["X-Luma-Logout"]);
    return new Response(null, { status: 204 });
  };
  key("4");
  get("#logout").click();
  await until(() => get("#exit-count").textContent.includes("1"));
  assert.match(get("#exit").textContent, /清除站点数据/);
  assert.equal(get("#discard").checked, false);
  key("2");
  get("#leave").click();
  await until(() => get("#exit-error").textContent.includes("待同步"));
  assert.deepEqual(exits, []);
  assert.match(get("#frames button").textContent, /★★★★/);
  online = true;
  get("#leave").click();
  await until(() => exits.length);
  assert.deepEqual(exits, ["keep"]);
  assert.match(get("#sync").textContent, /已保存/);
});

test("quota exhausted on acknowledgement protects pending edits and stops both stars and tags", async t => {
  const { IDBObjectStore } = require("fake-indexeddb");
  t.mock.method(IDBObjectStore.prototype, "delete", function() {
    throw new DOMException("storage full", "QuotaExceededError");
  });
  const { get, key } = await openGallery(t, edit => Response.json({
    id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] }
  }));
  key("2");
  await until(() => get("#sync").textContent.includes("失败"));
  assert.equal(get("#favorite").disabled, true);
  assert.equal(get("#clear").disabled, true);
  assert.equal(get("#resend").hidden, false);
  assert.match(get("#sync").textContent, /1/);
});

test("a version conflict which cannot be replayed is identifiable and needs explicit discard", async t => {
  const storage = new IDBFactory();
  const app = await openGallery(t, () => new Response(null, { status: 409 }), storage);
  app.key("4");
  await until(() => app.get("#sync").textContent.includes("冲突"));
  app.get("#logout").click();
  await until(() => app.get("#exit-count").textContent.includes("1"));
  app.get("#discard").click();
  app.get("#clear-local").click();
  const exits = [];
  global.fetch = async (url, opts) => {
    exits.push([url, opts.headers["X-Luma-Logout"]]);
    return new Response(null, { status: 204 });
  };
  app.get("#leave").click();
  await until(() => !app.get("#leave").disabled);
  assert.deepEqual(exits, [["/logout", "clear"]]);
  await app.window.happyDOM.close();
  const reopened = await openGallery(t, () => assert.fail("discarded edit"), storage);
  assert.doesNotMatch(reopened.get("#frames button").textContent, /★/);
});

test("a failed queue append stops edits before optimistic changes or advancement", async t => {
  const { IDBObjectStore } = require("fake-indexeddb");
  const { get, key } = await openGallery(t, () => assert.fail("unexpected delivery"));
  t.mock.method(IDBObjectStore.prototype, "add", () => { throw new DOMException("", "QuotaExceededError"); });
  key("a");
  key("3");
  await until(() => get("#sync").textContent.includes("失败"));
  assert.equal(get("#clear").disabled, true);
  assert.equal(get("#favorite").disabled, true);
  assert.equal(get("#frames button[aria-current]").textContent, "A.JPG");
});

test("a second tab cannot discard a later edit it did not offer to discard", async t => {
  const storage = new IDBFactory();
  const fail = () => { throw new TypeError("offline"); };
  const a = await openGallery(t, fail, storage);
  a.key("2");
  await until(() => a.get("#sync").textContent.includes("离线"));
  const b = await openGallery(t, fail, storage);
  await until(() => b.get("#sync").textContent.includes("离线"));
  b.get("#logout").click();
  await until(() => b.get("#exit-count").textContent.includes("1"));
  b.get("#discard").click();
  global.document = a.window.document;
  a.key("3");
  await until(() => a.get("#sync").textContent.includes("2"));
  global.document = b.window.document;
  b.get("#leave").click();
  await until(() => b.get("#exit-error").textContent.includes("待同步"));
  assert.equal(b.get("#discard").checked, false);
  assert.match(b.get("#exit-count").textContent, /2/);
});

function pointer(target, type, x, y, pointerId = 1) {
  target.dispatchEvent(new document.defaultView.PointerEvent("pointer" + type, {
    bubbles: true, pointerType: "touch", pointerId, clientX: x, clientY: y
  }));
}

function stroke(stage, x, y, dx = 0, dy = 0) {
  pointer(stage, "down", x, y);
  pointer(stage, "move", x + dx, y + dy);
  pointer(stage, "up", x + dx, y + dy);
}

async function thumbnailViewer(t, { ready = true, height = 400 } = {}) {
  const catalog = Array.from("ABCDE", (name, i) => ({
    name, revision: String(i + 1), photo: name, files: [], rating: { stars: 0, base: [] }
  }));
  const { window, get, key } = await openGallery(t, undefined, undefined, catalog);
  const stage = get("#stage");
  Object.defineProperties(stage, { clientWidth: { value: height * 1.5 }, clientHeight: { value: height } });
  const drawn = new WeakMap();
  t.mock.method(window.HTMLCanvasElement.prototype, "getContext", function () {
    return { drawImage: source => drawn.set(this, source.getAttribute("src")) };
  });
  function decodeThumbnails() {
    for (const image of document.querySelectorAll("#frames img")) {
      Object.defineProperties(image, {
        complete: { value: true }, naturalWidth: { value: 480 }, naturalHeight: { value: 320 }
      });
      image.dispatchEvent(new window.Event("load"));
    }
  }
  if (ready) decodeThumbnails();
  const animations = [];
  t.mock.method(window.Element.prototype, "animate", function (frames, { duration }) {
    const animation = { target: this, frames, duration, cancel() { this.cancelled = true; } };
    animations.push(animation);
    return animation;
  });
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  return { window, get, stage, drawn, animations, decodeThumbnails };
}

test("trackpad drags a thumbnail and the next frame together before the preview loads", async t => {
  const { stage, drawn, get } = await thumbnailViewer(t);
  const current = get("#stage .thumbnail canvas");
  assert.equal(drawn.get(current), "/api/photos/1/thumb");
  wheel(stage, { timeStamp: 100, deltaX: 32 });
  assert.equal(current.style.transform, "translateX(-32px)");
  const next = get("#stage > canvas");
  assert.equal(drawn.get(next), "/api/photos/2/thumb");
  assert.equal(next.style.transform, "translateX(598px)");
});

test("a single trackpad flick animates thumbnails that become ready just before release", async t => {
  const { stage, get, drawn, animations, decodeThumbnails } = await thumbnailViewer(t, { ready: false });
  wheel(stage, { timeStamp: 100, deltaY: 80 });
  assert.ok(!get("#stage canvas"));
  t.mock.timers.tick(84);
  decodeThumbnails();
  assert.equal(get("#frames [aria-current]").title, "A");
  t.mock.timers.tick(1);
  assert.equal(get("#frames [aria-current]").title, "B");
  const layers = animations.filter(a => a.duration === 210 && a.frames.transform);
  assert.deepEqual(layers.map(a => drawn.get(a.target)), ["/api/photos/1/thumb", "/api/photos/2/thumb"]);
  assert.deepEqual(layers[1].frames.transform, ["translateY(350px)", "translateY(0px)"]);
});

test("four trackpad turns keep using the selected thumbnail while earlier previews decode", async t => {
  const { stage, drawn, get, animations, window } = await thumbnailViewer(t);
  const pending = [];
  let current = get("#stage .thumbnail canvas");
  for (let i = 1; i <= 4; i++) {
    wheel(stage, { timeStamp: i * 100, deltaY: 80 });
    assert.equal(current.style.transform, "translateY(-80px)", "turn " + i);
    const next = get("#stage > canvas");
    assert.equal(drawn.get(next), "/api/photos/" + (i + 1) + "/thumb");
    t.mock.timers.tick(85);
    const preview = get("#stage > img:not([hidden])");
    const decode = Promise.withResolvers();
    preview.decode = () => decode.promise;
    pending.push(decode);
    assert.equal(preview.alt, "ABCDE"[i]);
    const motion = animations.find(a => a.target === current && a.duration === 210 && a.onfinish);
    assert.deepEqual(motion.frames.transform, ["translateY(-80px)", "translateY(-430px)"]);
    motion.onfinish();
    current = next;
  }
  for (const previous of pending.slice(0, -1)) previous.resolve();
  await tick();
  assert.ok(stage.contains(current));
  assert.ok(!animations.some(a => a.duration === 85));
  const selected = get("#stage > img");
  selected.dispatchEvent(new window.Event("load"));
  pending.at(-1).resolve();
  await tick();
  const fade = animations.find(a => a.duration === 85);
  assert.ok(fade.target.contains(current));
  fade.onfinish();
  assert.ok(!get("#stage canvas") && get("#stage > img") === selected);
});

test("reduced motion skips both thumbnail drag and release without waiting for a preview", async t => {
  const { stage, get, drawn, animations, window } = await thumbnailViewer(t);
  t.mock.method(window, "matchMedia", query => ({ matches: query.includes("prefers-reduced-motion") }));
  wheel(stage, { timeStamp: 100, deltaY: 80 });
  assert.equal(get("#stage canvas").style.transform, "");
  t.mock.timers.tick(85);
  assert.equal(drawn.get(get("#stage canvas")), "/api/photos/2/thumb");
  assert.equal(animations.length, 0);
});

test("reversing an unfinished trackpad turn continues from the visible frame", async t => {
  const { stage, get, animations } = await thumbnailViewer(t, { height: 872 });
  wheel(stage, { timeStamp: 100, deltaY: 268 });
  const second = get("#stage > canvas");
  t.mock.timers.tick(85);
  // 30 ms into the 902 px turn, the incoming frame is still 454 px below center.
  second.getBoundingClientRect = () => ({ top: 514 });
  get("#stage .slide").getBoundingClientRect = () => ({ top: 60 });
  wheel(stage, { timeStamp: 215, deltaY: -268 });
  assert.equal(second.style.transform, "translateY(722px)");
  const first = get("#stage > canvas");
  assert.equal(first.style.transform, "translateY(-180px)");
  wheel(stage, { timeStamp: 225, deltaY: -10 });
  assert.equal(second.style.transform, "translateY(732px)");
  t.mock.timers.tick(85);
  assert.equal(get("#frames [aria-current]").title, "A");
  const motion = animations.find(a => a.target === second && a.onfinish);
  assert.deepEqual(motion.frames.transform, ["translateY(732px)", "translateY(902px)"]);
});

test("a tiny first delta leaves the turn running until the reversal locks its axis", async t => {
  const { stage, get, animations } = await thumbnailViewer(t);
  wheel(stage, { timeStamp: 100, deltaX: 90 });
  const second = get("#stage > canvas");
  t.mock.timers.tick(85);
  const motion = animations.find(a => a.target === second && a.frames.transform);
  let reads = 0;
  second.getBoundingClientRect = () => {
    reads++;
    return { left: 180 };
  };
  wheel(stage, { timeStamp: 215, deltaX: -3 });
  assert.ok(!motion.cancelled);
  assert.equal(reads, 0);
  wheel(stage, { timeStamp: 225, deltaX: -5 });
  assert.equal(second.style.transform, "translateX(188px)");
  wheel(stage, { timeStamp: 235, deltaX: -15 });
  assert.equal(second.style.transform, "translateX(203px)");
  assert.equal(reads, 1);
});

test("the visible offset does not turn a short reversal into another selection", async t => {
  const { stage, get, window, animations } = await thumbnailViewer(t);
  wheel(stage, { timeStamp: 100, deltaX: 80 });
  const second = get("#stage > canvas");
  t.mock.timers.tick(85);
  const preview = get("#stage > img");
  Object.defineProperties(preview, {
    complete: { value: true }, naturalWidth: { value: 2400 }, naturalHeight: { value: 1600 }
  });
  preview.dispatchEvent(new window.Event("load"));
  second.getBoundingClientRect = () => ({ left: 190 });
  wheel(stage, { timeStamp: 215, deltaX: -10 });
  assert.equal(preview.style.transform, "translateX(200px)");
  t.mock.timers.tick(85);
  assert.equal(get("#frames [aria-current]").title, "B");
  const rebound = animations.find(a => a.target === preview && a.onfinish);
  assert.equal(rebound.duration, 160);
  assert.deepEqual(rebound.frames.transform, ["translateX(200px)", "translateX(0px)"]);
});

test("interrupting a turn and reversing at the edge preserves the selected thumbnail", async t => {
  const { stage, get, window, drawn, animations } = await thumbnailViewer(t);
  wheel(stage, { timeStamp: 100, deltaX: 80 });
  const second = get("#stage > canvas");
  t.mock.timers.tick(85);
  // A decoded frame can still have its load event queued behind the turn.
  get("#frames [aria-current] img").dispatchEvent(new window.Event("load"));
  assert.equal([...stage.querySelectorAll("canvas")].filter(c => drawn.get(c) === "/api/photos/2/thumb").length, 1);
  wheel(stage, { timeStamp: 200, deltaX: -90 });
  assert.equal(second.style.transform, "translateX(90px)");
  assert.equal(drawn.get(get("#stage > canvas")), "/api/photos/1/thumb");
  t.mock.timers.tick(85);
  const first = get("#stage .slide canvas:last-child");
  wheel(stage, { timeStamp: 300, deltaX: 20 });
  wheel(stage, { timeStamp: 310, deltaX: -120 });
  assert.equal(first.style.transform, "translateX(18px)");
  t.mock.timers.tick(85);
  const rebound = animations.find(a => a.target === first && a.duration === 160 && a.onfinish);
  await rebound.onfinish();
  assert.equal(get("#frames [aria-current]").title, "A");
  assert.ok(!get("#stage .slide") && get("#stage .thumbnail canvas") === first);
  assert.equal(first.style.transform, "");
  assert.equal(first.style.opacity, "");
});

for (const arrival of ["drag", "rebound"]) {
  test(`a preview arriving during thumbnail ${arrival} waits for the rebound before fading in`, async t => {
    const { stage, get, window, animations } = await thumbnailViewer(t);
    const current = get("#stage .thumbnail canvas");
    const preview = get("#stage > img");
    const load = () => {
      Object.defineProperties(preview, {
        complete: { value: true }, naturalWidth: { value: 2400 }, naturalHeight: { value: 1600 }
      });
      preview.decode = async () => {};
      preview.dispatchEvent(new window.Event("load"));
      assert.ok(stage.contains(current));
    };
    wheel(stage, { timeStamp: 100, deltaX: 28 });
    if (arrival === "drag") load();
    t.mock.timers.tick(85);
    if (arrival === "rebound") load();
    const rebound = animations.find(a => a.target === current && a.duration === 160 && a.onfinish);
    assert.deepEqual(rebound.frames.transform, ["translateX(-28px)", "translateX(0px)"]);
    assert.ok(!animations.some(a => a.duration === 85));
    await rebound.onfinish();
    const fade = animations.find(a => a.duration === 85);
    assert.ok(fade.target.contains(current));
    assert.deepEqual(fade.frames.opacity, [1, 0]);
    fade.onfinish();
    assert.ok(!get("#stage canvas") && stage.contains(preview));
    assert.equal(preview.style.transform, "");
  });
}

function wheel(target, init) {
  const event = new document.defaultView.WheelEvent("wheel", { bubbles: true, cancelable: true, ...init });
  // happy-dom omits mouse coordinates and modifier keys from WheelEvent.
  for (const [key, value] of Object.entries(init)) Object.defineProperty(event, key, { value });
  target.dispatchEvent(event);
  return event.defaultPrevented;
}

test("trackpad scroll moves one photo per flick, ignoring jitter and momentum without rating", async t => {
  const edits = [];
  const { get, key } = await openGallery(t, edit => edits.push(edit));
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const stage = get("#stage");
  const current = () => get("#stage img").alt;
  const scroll = (timeStamp, deltaY, deltaX = 0) => wheel(stage, { timeStamp, deltaX, deltaY });
  scroll(0, 3);
  scroll(10, -2);
  assert.equal(current(), "A.JPG");
  for (let i = 1; i <= 5; i++) scroll(i * 20, 12);
  assert.equal(current(), "A.JPG"); // The rating target stays put until release.
  t.mock.timers.tick(85);
  assert.equal(current(), "B.JPG");
  for (let i = 1; i <= 20; i++) scroll(100 + i * 25, 90 / i);
  t.mock.timers.tick(200);
  assert.equal(current(), "B.JPG");
  scroll(1000, -2, 70);
  t.mock.timers.tick(85);
  assert.equal(current(), "C.JPG");
  scroll(1400, 5, -60);
  t.mock.timers.tick(85);
  assert.equal(current(), "B.JPG");
  wheel(stage, { timeStamp: 1800, deltaY: -3, deltaMode: 1 });
  t.mock.timers.tick(85);
  assert.equal(current(), "A.JPG");
  assert.equal(wheel(stage, { timeStamp: 2200, deltaY: 80, metaKey: true }), false);
  assert.equal(current(), "A.JPG");
  await tick();
  assert.deepEqual(edits, []);
});

test("trackpad settles during a long decelerating tail without letting it turn a second page", async t => {
  const { get, key } = await openGallery(t);
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const stage = get("#stage");
  const current = () => get("#frames [aria-current]").title;
  let timeStamp = 0;
  function scroll(deltaY, isMomentum = false) {
    timeStamp += 16;
    wheel(stage, { timeStamp, deltaY, isMomentum });
  }
  for (const dy of [8, 22, 42, 34, 28, 21, 16]) scroll(dy);
  assert.equal(current(), "B.JPG");
  for (const dy of [14, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1]) scroll(dy);
  t.mock.timers.tick(200);
  assert.equal(current(), "B.JPG");
  timeStamp += 500;
  scroll(-9);
  scroll(-80, true);
  t.mock.timers.tick(200);
  assert.equal(current(), "B.JPG");
  scroll(-60);
  t.mock.timers.tick(85);
  assert.equal(current(), "A.JPG");
});

for (const interval of [16, 50]) {
  test(`trackpad settles during a rounded momentum tail at ${interval} ms intervals`, async t => {
    const { get, key } = await openGallery(t);
    key("e");
    t.mock.timers.enable({ apis: ["setTimeout"] });
    const stage = get("#stage");
    let timeStamp = 0;
    function scroll(deltaY) {
      t.mock.timers.tick(interval);
      timeStamp += interval;
      wheel(stage, { timeStamp, deltaY });
    }
    for (const dy of [9, 18, 23, 17, 17, 14, 14, 11, 11, 8]) scroll(dy);
    assert.equal(get("#frames [aria-current]").title, "B.JPG");
    for (const dy of [8, 5, 5, 3, 3, 2, 2, 1, 1, 1, 1, 1, 1]) scroll(dy);
    t.mock.timers.tick(200);
    assert.equal(get("#frames [aria-current]").title, "B.JPG");
  });
}

test("trackpad turns once for each of five quick wheel strokes", async t => {
  const { get, key } = await progressGallery(t);
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const selected = [];
  let last = 0;
  for (const timeStamp of [0, 118, 233, 350, 465]) {
    t.mock.timers.tick(timeStamp - last);
    wheel(get("#stage"), { timeStamp, deltaY: 154 });
    selected.push(get("#frames [aria-current]").title);
    last = timeStamp;
  }
  t.mock.timers.tick(85);
  selected.push(get("#frames [aria-current]").title);
  assert.deepEqual(selected, ["0.JPG", "1.JPG", "2.JPG", "3.JPG", "4.JPG", "5.JPG"]);
});

test("trackpad preserves turns when the next wheel event beats a delayed idle timer", async t => {
  const { get, key } = await openGallery(t);
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const selected = [];
  for (const [timeStamp, deltaX] of [[0, 154], [85, 154], [181, -154], [300, 154], [411, -154]]) {
    wheel(get("#stage"), { timeStamp, deltaX });
    selected.push(get("#frames [aria-current]").title);
  }
  t.mock.timers.tick(85);
  selected.push(get("#frames [aria-current]").title);
  assert.deepEqual(selected, ["A.JPG", "B.JPG", "C.JPG", "B.JPG", "C.JPG", "B.JPG"]);
});

async function trackpad(t) {
  const { get, key } = await openGallery(t);
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let timeStamp = 0;
  const current = () => get("#frames [aria-current]").title;
  return {
    scroll(deltas, interval = 16) {
      for (const deltaY of deltas) {
        t.mock.timers.tick(interval);
        timeStamp += interval;
        wheel(get("#stage img"), { timeStamp, deltaY });
      }
      return current();
    },
    release() {
      t.mock.timers.tick(85);
      return current();
    }
  };
}

test("trackpad accumulates a slow drag after a quick turn until the user lets go", async t => {
  const { scroll, release } = await trackpad(t);
  scroll([80]);
  scroll([3], 110);
  assert.equal(scroll(Array(19).fill(3)), "B.JPG");
  assert.equal(release(), "C.JPG");
});

test("trackpad accepts a fresh flick while the previous one is still coasting", async t => {
  const { scroll, release } = await trackpad(t);
  const flick = [8, 22, 42, 34, 28, 21, 16];
  assert.equal(scroll([...flick, 10, 5, 2, 1]), "B.JPG");
  assert.equal(scroll(flick), "C.JPG");
  scroll([-12, -12, -12, -12, -12]);
  assert.equal(release(), "B.JPG");
});

test("trackpad settles through two seconds of tiny residual motion", async t => {
  const { scroll, release } = await trackpad(t);
  scroll([8, 22, 42, 12]);
  assert.equal(scroll(Array(8).fill(1)), "B.JPG");
  assert.equal(scroll(Array(125).fill(1)), "B.JPG");
  scroll([1, 3, 6, 10, 15, 22]);
  assert.equal(release(), "C.JPG");
});

test("trackpad ignores a coalesced event in a slowing tail", async t => {
  const { scroll, release } = await trackpad(t);
  assert.equal(scroll([20, 18, 16, 14, 12, 11]), "B.JPG");
  scroll([22], 32);
  scroll([10, 9, 8, 7]);
  assert.equal(release(), "B.JPG");
});

test("trackpad crosses the loaded page boundary once and stops at the end of the gallery", async t => {
  const catalog = Array.from({ length: 73 }, (_, i) => ({
    files: [], name: i + ".JPG", revision: String(i + 1), photo: Buffer.alloc(32, i).toString("base64"),
    rating: { stars: 0, base: [] }
  }));
  const { get } = await openGallery(t, null, new IDBFactory(), catalog);
  get("#frames button:last-child").click();
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const scroll = (timeStamp, deltaY) => {
    wheel(get("#stage"), { timeStamp, deltaY });
    t.mock.timers.tick(85);
  };
  assert.equal(get("#stage img").alt, "71.JPG");
  scroll(100, 90);
  await until(() => get("#stage img").alt === "72.JPG");
  scroll(500, 90);
  assert.equal(get("#stage img").alt, "72.JPG");
  scroll(900, -90);
  await until(() => get("#stage img").alt === "71.JPG");
});

test("trackpad cannot select a different neighbor if a live update removes the one being previewed", async t => {
  const { get, key, items, notify } = await openFolders(t);
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  wheel(get("#stage"), { timeStamp: 100, deltaY: 75 });
  items.splice(1, 1);
  notify();
  await until(() => get("#frames").children.length === 3);
  t.mock.timers.tick(100);
  assert.equal(get("#stage img").alt, "A.JPG");
});

test("trackpad locks the initial axis, allows reversal and accepts a short fast flick", async t => {
  const { get, key } = await openGallery(t);
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const stage = get("#stage");
  const scroll = (timeStamp, deltaX, deltaY) => wheel(stage, { timeStamp, deltaX, deltaY });
  const release = () => {
    t.mock.timers.tick(85);
    return get("#frames [aria-current]").title;
  };
  scroll(100, 7, 1);
  scroll(140, 2, 90);
  assert.equal(release(), "A.JPG");
  scroll(500, 0, 51);
  assert.equal(release(), "A.JPG");
  scroll(900, 0, 52);
  assert.equal(release(), "B.JPG");
  scroll(1300, 72, 0);
  scroll(1320, -68, 0);
  assert.equal(release(), "B.JPG");
  scroll(1700, 0, -7);
  scroll(1710, 1, -11);
  assert.equal(release(), "A.JPG");
});

function gesture(target, phase, scale) {
  const event = new document.defaultView.Event("gesture" + phase, { bubbles: true, cancelable: true });
  Object.assign(event, { scale, clientX: 240, clientY: 150 });
  target.dispatchEvent(event);
  return event.defaultPrevented;
}

test("WebKit trackpad gestures use cumulative scale once, preserve the focal point and return to fit", async t => {
  const { get, key } = await openGallery(t);
  key("e");
  const stage = get("#stage");
  const image = get("#stage img");
  Object.defineProperties(stage, { clientWidth: { value: 400 }, clientHeight: { value: 300 } });
  stage.getBoundingClientRect = () => ({ left: 0, top: 0, width: 400, height: 300 });
  assert.ok(gesture(stage, "start", 1));
  gesture(stage, "change", 1.5);
  wheel(stage, { deltaY: -80, ctrlKey: true, clientX: 240, clientY: 150 });
  gesture(stage, "change", 2);
  assert.ok(gesture(stage, "end", 2));
  assert.equal(image.style.transform, "translate(-40px, 0px) scale(2)");
  assert.equal(get("#zoom").textContent, "适应");
  gesture(stage, "start", 1);
  gesture(stage, "change", 0.5);
  gesture(stage, "end", 0.5);
  assert.equal(image.style.transform, "");
  assert.equal(get("#zoom").textContent, "原大");
  assert.equal(gesture(get("#description"), "start", 1), false);
});

test("pinching, navigating by keyboard or leaving single view cancels a pending trackpad turn", async t => {
  const { get, key } = await openGallery(t);
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const stage = get("#stage");
  const current = () => get("#frames [aria-current]").title;
  const start = timeStamp => wheel(stage, { timeStamp, deltaY: 75 });
  start(100);
  gesture(stage, "start", 1);
  t.mock.timers.tick(100);
  assert.equal(current(), "A.JPG");
  gesture(stage, "end", 1);
  start(500);
  wheel(stage, { timeStamp: 520, deltaY: -65, ctrlKey: true, clientX: 210, clientY: 150 });
  t.mock.timers.tick(100);
  assert.equal(current(), "A.JPG");
  assert.equal(get("#zoom").textContent, "适应");
  key("z");
  start(900);
  key("ArrowRight");
  t.mock.timers.tick(100);
  assert.equal(current(), "B.JPG");
  start(1300);
  key("g");
  t.mock.timers.tick(100);
  assert.equal(current(), "B.JPG");
  assert.ok(get("#viewer").hidden);
});

test("trackpad pan inertia cannot turn a photo just after returning to fit", async t => {
  const { get, key } = await openGallery(t);
  key("e");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const stage = get("#stage");
  wheel(stage, { timeStamp: 100, deltaY: -85, ctrlKey: true });
  wheel(stage, { timeStamp: 300, deltaY: 115 });
  key("z");
  wheel(stage, { timeStamp: 330, deltaY: 76 });
  t.mock.timers.tick(100);
  assert.equal(get("#stage img").alt, "A.JPG");
  wheel(stage, { timeStamp: 650, deltaY: 76 });
  t.mock.timers.tick(100);
  assert.equal(get("#stage img").alt, "B.JPG");
});

test("touchscreen pinches stay with the existing pointer and native grid controls on WebKit", async t => {
  const { get, key, window } = await openGallery(t);
  for (const target of [get("#frames"), get("#stage")]) {
    if (target.id === "stage") key("e");
    target.dispatchEvent(new window.TouchEvent("touchstart", { touches: [{}, {}] }));
    assert.equal(gesture(target, "start", 1), false);
    gesture(target, "change", 2);
    gesture(target, "end", 2);
    target.dispatchEvent(new window.TouchEvent("touchend"));
    assert.equal(gesture(target, "start", 1), true);
    gesture(target, "end", 1);
  }
  assert.equal(get("#zoom").textContent, "原大");
});

test("swipe within the viewer navigates, opens photo information or returns to grid without editing", async t => {
  const changes = [];
  const { get, key } = await openGallery(t, edit => changes.push(edit));
  key("e");
  const stage = get("#stage");
  stroke(stage, 200, 200, -100);
  assert.equal(get("#stage img").alt, "B.JPG");
  stroke(stage, 200, 200, 100);
  assert.equal(get("#stage img").alt, "A.JPG");
  stroke(stage, 200, 200, 0, -100);
  assert.equal(get("#details").hidden, false);
  get('#details [aria-label="收起照片信息"]').click();
  assert.equal(get("#details").hidden, true);
  stroke(stage, 200, 200, 0, 100);
  assert.equal(get("#viewer").hidden, true);
  await tick();
  assert.deepEqual(changes, []);
});

test("a single tap hides and restores the chrome, double tap magnifies around the subject and drag pans", async t => {
  const { get, key } = await openGallery(t);
  key("e");
  const stage = get("#stage");
  const tap = () => stroke(stage, 240, 180);
  tap();
  await new Promise(resolve => setTimeout(resolve, 340));
  assert.ok(get("footer").hidden && get("nav").hidden && get("#frames").hidden);
  tap();
  await new Promise(resolve => setTimeout(resolve, 340));
  assert.ok(!get("footer").hidden && !get("nav").hidden && !get("#frames").hidden);
  tap();
  tap();
  assert.equal(get("#zoom").getAttribute("aria-pressed"), "true");
  stroke(stage, 220, 100, -135);
  assert.equal(get("#stage img").alt, "A.JPG");
  tap();
  tap();
  stroke(stage, 220, 100, -135);
  assert.equal(get("#stage img").alt, "B.JPG");
  assert.ok(!get("footer").hidden);
});

test("pinch and one-finger continuation never leak into paging, even when returning to fit", async t => {
  const { get, key } = await openGallery(t);
  key("e");
  const stage = get("#stage");
  pointer(stage, "down", 130, 100);
  pointer(stage, "down", 190, 100, 2);
  pointer(stage, "move", 270, 100, 2);
  assert.equal(get("#zoom").getAttribute("aria-pressed"), "true");
  pointer(stage, "up", 270, 100, 2);
  pointer(stage, "move", 30, 100);
  pointer(stage, "up", 30, 100);
  stroke(stage, 250, 110, -120);
  assert.equal(get("#stage img").alt, "A.JPG");
  pointer(stage, "down", 30, 100);
  pointer(stage, "down", 270, 100, 2);
  pointer(stage, "move", 60, 100, 2);
  pointer(stage, "up", 30, 100);
  pointer(stage, "up", 30, 100, 2);
  assert.equal(get("#zoom").getAttribute("aria-pressed"), "false");
  assert.equal(get("#stage img").alt, "A.JPG");
  key("z");
  stroke(stage, 250, 110, -120);
  assert.equal(get("#stage img").alt, "A.JPG");
});

test("long press marks a photo once, review is limited to the chosen photos and never edits them", async t => {
  const changes = [];
  const { get, key } = await openGallery(t, edit => changes.push(edit));
  const first = get("#frames button");
  pointer(first, "down", 30, 30);
  await new Promise(resolve => setTimeout(resolve, 600));
  pointer(first, "up", 30, 30);
  first.click(); // compatibility click following pointerup
  assert.equal(get("#viewer").hidden, true);
  assert.equal(first.getAttribute("aria-pressed"), "true");
  get("#frames button:nth-child(3)").click();
  assert.match(get("#selected-count").textContent, /2/);
  get("#review").click();
  assert.equal(get("#stage img").alt, "A.JPG");
  key("ArrowRight");
  assert.equal(get("#stage img").alt, "C.JPG");
  key("4");
  key("g");
  get("#cancel-selection").click();
  await tick();
  assert.equal(document.querySelectorAll("#frames button").length, 3);
  assert.equal(get("#selection").hidden, true);
  assert.deepEqual(changes, []);
});

test("phone hand, theme and tablet panel controls retain the current photo on rotation", async t => {
  const { get, key, window } = await openGallery(t);
  key("e");
  key("ArrowRight");
  get("#hand").click();
  get("#theme").click();
  assert.equal(get("#hand").getAttribute("aria-pressed"), "true");
  assert.equal(get("#theme").getAttribute("aria-pressed"), "true");
  get("#info").click();
  get("#film").click();
  get("#sidebar").click();
  window.dispatchEvent(new window.Event("resize"));
  assert.equal(get("#frames").hidden, true);
  assert.equal(get("header").hidden, true);
  assert.equal(get("#details").hidden, false);
  assert.equal(get("#stage img").alt, "B.JPG");
  key("i");
  assert.equal(get("#details").hidden, true);
  get("#sidebar").click();
  assert.equal(get("header").hidden, false);
});

test("holding the preview opens organize without changing marks or hiding the controls", async t => {
  const changes = [];
  const { get, key } = await openGallery(t, edit => changes.push(edit));
  key("e");
  const stage = get("#stage");
  pointer(stage, "down", 100, 100);
  await new Promise(resolve => setTimeout(resolve, 600));
  pointer(stage, "up", 100, 100);
  await new Promise(resolve => setTimeout(resolve, 340));
  assert.equal(get("#organizer").hidden, false);
  assert.equal(get("footer").hidden, false);
  assert.deepEqual(changes, []);
});

test("unavailable storage still allows explicitly signing out without erasing unverifiable work", async t => {
  const { get } = await openGallery(t, null, null);
  const exits = [];
  global.fetch = async (url, opts) => {
    exits.push([url, opts.headers["X-Luma-Logout"]]);
    return new Response(null, { status: 204 });
  };
  get("#logout").click();
  await until(() => get("#exit-error").textContent.includes("无法核对"));
  assert.equal(get("#clear-local").disabled, true);
  assert.equal(get("#leave").disabled, true);
  get("#skip-check").click();
  get("#leave").click();
  await until(() => exits.length);
  assert.deepEqual(exits, [["/logout", "keep"]]);
});

test("the batch preview remains in the gallery and a changed selection invalidates its targets", async t => {
  const sent = [];
  const { get, window } = await openGallery(t, edit => sent.push(edit));
  get("#pick").click();
  get("#frames button:nth-child(2)").click();
  get("#batch").click();
  assert.ok(!get("dialog[open]"));
  get("#batch-stars").value = "3";
  get("#batch-stars").dispatchEvent(new window.Event("input"));
  assert.match(get("#batch-count").textContent, /修改 2 张/);
  get("#analysis").click();
  get("#analysis-close").click();
  assert.ok(!get("#batch-dialog").hidden && !get("#batch-apply").disabled);
  get("#frames button").click();
  assert.ok(get("#batch-dialog").hidden);
  get("#batch-apply").click();
  await tick();
  assert.deepEqual(sent, []);
  get("#batch").click();
  assert.doesNotMatch(get("#batch-rows").textContent, /A.JPG/);
  assert.match(get("#batch-rows").textContent, /B.JPG/);
});

test("batch preview follows the filtered page, excludes exceptions and restores only unchanged fields", async t => {
  const edits = [];
  const catalog = ["A", "B", "C", "D"].map((name, i) => ({
    name, revision: String(i + 1), files: [], photo: Buffer.alloc(32, i).toString("base64"),
    rating: { stars: i === 3 ? 3 : 0, base: [] },
    marks: { "tag:旧": { present: true, base: [crypto.randomUUID()] }, favorite: { present: true, base: [] } }
  }));
  const { get, window } = await openGallery(t, edit => {
    edits.push(edit);
    const stale = edit.undoOf && edit.photo === catalog[0].photo && !edit.field;
    const state = { base: [stale ? crypto.randomUUID() : edit.id] };
    const present = edit.undoOf ? edit.field === "tag:旧" : edit.present;
    return Response.json({ id: edit.id, status: stale ? "stale" : "accepted",
      ...(edit.field ? { field: edit.field, mark: { ...state, present } }
        : { rating: { ...state, stars: stale ? 5 : edit.stars ?? 0 } }) });
  }, undefined, catalog);
  get("#unrated").click();
  get("#select-page").click();
  get("#batch").click();
  function input(id, value) {
    get(id).value = value;
    get(id).dispatchEvent(new window.Event("input", { bubbles: true }));
  }
  input("#batch-stars", "4");
  input("#batch-mode", "append");
  input("#batch-tags", "新");
  const preview = () => get("#batch-rows").textContent;
  assert.match(preview(), /0 → 4.*＋新/);
  assert.doesNotMatch(preview(), /−旧|D/);
  input("#batch-mode", "remove");
  input("#batch-tags", "旧");
  assert.match(preview(), /−旧/);
  input("#batch-mode", "replace");
  input("#batch-tags", "新");
  assert.match(preview(), /−旧/);
  assert.match(preview(), /＋新/);
  get("#batch-rows label:nth-child(3) input").click();
  assert.match(get("#batch-count").textContent, /修改 2 张.*跳过 1 张/);
  assert.equal(edits.length, 0);
  get("#batch-apply").click();
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.equal(edits.length, 6);
  assert.equal(new Set(edits.map(e => e.batch)).size, 1);
  assert.ok(edits.every(e => e.batch && e.field !== "favorite" && [catalog[0].photo, catalog[1].photo].includes(e.photo)));
  assert.equal(document.querySelectorAll("#frames button").length, 1);
  get("#undo").click();
  await until(() => edits.length === 12 && get("#sync").textContent.includes("冲突"));
  assert.match(get("#batch-conflicts").textContent, /A · 评分/);
  assert.equal(document.querySelectorAll("#frames button").length, 2);
  get("#unrated").click();
  assert.match(get("#frames button").textContent, /★★★★★/);
  assert.equal(new Set(edits.map(e => e.batch)).size, 1);
});

test("photo to mannequin never enqueues system recognition or opens a saved skeleton", async t => {
  const {get,key} = await openGallery(t);
  const calls = [];
  const report = {state:"ok",profile:"pose/test",policy:"7",eligible:1,missing:1,completed:0};
  global.fetch = async (url,options) => {
    calls.push([url,JSON.parse(options.body || "{}")]);
    return Response.json(report);
  };
  key("e");
  get("#white").click();
  await until(() => !get("#white-refresh").disabled);
  assert.match(get("#white-status").textContent,/SAM.*失败.*Windows/);
  assert.ok(!get("#white-enqueue") && get("#white-enqueue3d").hidden);
  Object.assign(report,{missing:0,completed:1,hasPoseResult:true});
  key("ArrowRight");
  await until(() => !get("#white-refresh").disabled);
  assert.match(get("#white-status").textContent,/SAM.*失败/);
  assert.ok(get("#white-preview").hidden && !get("#white-open"));
  assert.deepEqual(calls,["1","2"].map(id=>["/api/analysis",{action:"status",module:"pose",revisions:[id]}]));
});

test("a semantic response or stale pose report can never offer to enqueue a different photo", async t => {
  const { get, key } = await openGallery(t);
  const old = Promise.withResolvers(), requests = [];
  global.fetch = async (url, options) => {
    assert.equal(url, "/api/analysis");
    requests.push(JSON.parse(options.body));
    if (requests.length === 1) await old.promise;
    return Response.json({ state: "ok", profile: JSON.parse(options.body).revisions[0] === "1" ?
      "pose/v1" : "semantic/v1", policy: "1", eligible: 1, missing: 1, completed: 0 });
  };
  key("e");
  get("#white").click();
  key("ArrowRight");
  await until(() => get("#white-status").textContent.includes("版本不匹配"));
  old.resolve();
  await tick();
  assert.ok(!get("#white-enqueue"));
  get("#white-enqueue3d").click();
  assert.deepEqual(requests.map(r => r.action), ["status", "status"]);
  get("#white-tasks").click();
  await until(() => get("#analysis-status").textContent.includes("版本不匹配"));
  assert.ok(!get("#analysis-manual").hidden && get("#analysis-rated").hidden);
  assert.equal(get("#analysis-scope").value,"current");
  assert.equal(get("#analysis-module").value, "pose");
  assert.deepEqual(requests.at(-1).revisions, ["2"]);
  key("Escape");
  await until(() => get("#white-status").textContent.includes("版本不匹配"));
  assert.ok(!get("#white-panel").hidden);
  global.fetch = async () => new Response(null, { status: 401 });
  get("#white-refresh").click();
  await until(() => document.body.hidden);
});

async function photoGallery(t, menu = [{ choice:"1".repeat(64), number:1 }]) {
  const app = await openGallery(t);
  const { window, key, get } = app;
  const requests = [], pixels = [], closed = [], tabs = [];
  const binding = "a".repeat(64);
  const {projection,data} = require("./pose-style-fixture.cjs").stylePair();
  projection.surfaceCached = true;
  const poseProfile = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4";
  global.PoseModel = require("./web/pose-model.js");
  t.after(() => { delete global.PoseModel; });
  window.open = (...args) => { tabs.push(args); };
  window.createImageBitmap = async () => ({ width:data.width, height:data.height, close() { closed.push(this); } });
  window.ImageData = class { constructor(data) { this.data = data; } };
  window.HTMLCanvasElement.prototype.getBoundingClientRect = () => ({ width:128, height:172 });
  window.HTMLCanvasElement.prototype.getContext = () => ({
    drawImage() {}, putImageData({data}) { pixels.push(data.some(value => value > 0)); }
  });
  global.fetch = async (url, options) => {
    const body = options.body && JSON.parse(options.body);
    requests.push({ url, body, options });
    if (url === "/api/analysis") return Response.json({ state:"ok", eligible:1, completed:1, profile:"pose/v1",pose3d:{state:"completed",online:false} });
    if (url.startsWith("/api/people/")) return Response.json({ people:[], cos:[], detected:menu,poseProfile });
    if (url === "/api/pose-surface" && body.cachedOnly) return Response.json(data);
    if (url !== "/api/pose-comparison") throw Error("unexpected request");
    if (!body.choice) return new Response(null, {status:204});
    const form = new FormData();
    form.append("projection", JSON.stringify(projection));
    form.append("photo", new Blob(["sample"], {type:"image/jpeg"}), "frame.jpg");
    return new Response(form, { headers:{ "X-Luma-Binding":binding } });
  };
  key("e");
  t.after(() => window.dispatchEvent(new window.Event("pagehide")));
  return {...app, requests, pixels, closed, tabs, binding, projection, open: () => get("#white").click()};
}

async function windowsPhoto(t) {
  const app = await photoGallery(t);
  const { window } = app;
  const calls = [], timers = new Map();
  const report = { state:"ok", profile:"pose/v1", policy:"7", eligible:1, missing:0,
    completed:1, pose3d:{state:"available", online:true} };
  const serve = global.fetch;
  global.fetch = async (url, options) => {
    if (url.startsWith("/api/people/") && report.pose3d?.state === "completed") {
      const page = await (await serve(url, options)).json();
      return Response.json({...page, poseProfile:"pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4"});
    }
    if (url !== "/api/analysis") return serve(url, options);
    assert.equal(options.method, "POST");
    calls.push(JSON.parse(options.body));
    return Response.json(report);
  };
  window.confirm = () => assert.fail("Windows analysis uses inline confirmation");
  const set = window.setTimeout.bind(window), clear = window.clearTimeout.bind(window);
  window.setTimeout = (callback, delay, ...args) => {
    if (![1200, 2000, 4000, 12000].includes(delay)) return set(callback, delay, ...args);
    const fire = () => {
      if (timers.get(delay) === fire) timers.delete(delay);
      return callback(...args);
    };
    assert.ok(!timers.has(delay), "at most one timer for each interval");
    timers.set(delay, fire);
    return fire;
  };
  window.clearTimeout = id => {
    for (const [delay, callback] of timers) if (callback === id) return timers.delete(delay);
    clear(id);
  };
  return { ...app, calls, report, timers };
}

test("SAM can wait for a Mac or Windows worker after one confirmed photo even when all workers are offline", async t => {
  const {open,get,calls,report,timers,pixels}=await windowsPhoto(t);
  const route = dispatchReport([{revision:"1",state:"missing"}],{dispatchProfile:samProfile});
  for (const node of route.dispatchNodes) node.online=false;
  Object.assign(report, route, {missing:1,completed:0,pose3d:undefined});
  open();
  await until(()=>!get("#white-refresh").disabled);
  assert.ok(!get("#white-enqueue3d").hidden);
  assert.match(get("#white-status").textContent,/节点.*排队/);
  assert.equal(get("#white-target").value,"");
  assert.ok([...get("#white-target").options].slice(1).every(option=>option.disabled));
  get("#white-enqueue3d").click();
  assert.match(get("#white-3d-scope").textContent,/当前照片.*自动.*Mac.*Windows.*整张原片.*同框/);
  Object.assign(report,{missing:0,queued3d:true,pose3d:{state:"waiting",online:false}});
  route.tasks[0].state="waiting";
  get("#white-submit3d").click();
  await until(()=>timers.has(12000));
  assert.deepEqual(calls[1],{action:"start3d",module:"pose",revisions:["1"],profile:"pose/v1",policy:"7",target:null});
  assert.match(get("#white-status").textContent,/排队.*自动.*节点/);
  route.dispatchNodes[0].online=true;
  report.pose3d={state:"active",online:true};
  Object.assign(route.tasks[0],{state:"active",device:macNode,transferred:1024,inputBytes:4096});
  timers.get(12000)();
  await until(()=>timers.has(1200));
  assert.match(get("#white-status").textContent,/书房 Mac.*1.0 KiB.*4.0 KiB.*自动/);
  report.pose3d.state=route.tasks[0].state="completed";
  timers.get(1200)();
  await until(()=>pixels.length);
  assert.match(get("#white-3d-status").textContent,/已完成.*书房 Mac.*自动/);
  assert.ok(get("#white-target").closest("[hidden]"));
  assert.deepEqual(calls.map(c=>c.action),["status","start3d","status","status"]);
});

test("a first Windows photo needs one inline confirmation without a preliminary Mac task", async t => {
  const { open, get, calls, report, timers, pixels } = await windowsPhoto(t);
  Object.assign(report, { missing:1, completed:0, pose3d:undefined, canStart3d:true });
  open();
  await until(() => !get("#white-refresh").disabled);
  const start = get("#white-enqueue3d"), submit = get("#white-submit3d");
  assert.ok(!start.hidden && !get("#white-enqueue"));
  assert.match(get("#white-status").textContent, /Windows/);
  start.click();
  get("#white-cancel3d").click();
  submit.click();
  assert.deepEqual(calls.map(c => c.action), ["status"]);
  start.click();
  assert.match(get("#white-3d-scope").textContent, /仅分析当前照片.*Windows/);
  Object.assign(report, { missing:0, canStart3d:undefined, waiting:1, pose3d:{state:"waiting", online:true} });
  submit.click();
  submit.click();
  await until(() => timers.has(1200));
  assert.deepEqual(calls[1], { action:"start3d", module:"pose", profile:"pose/v1", policy:"7", revisions:["1"] });
  Object.assign(report, { waiting:0, completed:1, pose3d:{state:"completed", online:true} });
  timers.get(1200)();
  await until(() => pixels.length);
  assert.deepEqual(calls.map(c => c.action), ["status", "start3d", "status"]);
});

test("Windows analysis confirms only this photo inline and never opens a legacy preview while waiting", async t => {
  const { open, get, calls, report, timers, pixels, closed, tabs } = await windowsPhoto(t);
  open();
  await until(() => !get("#white-enqueue3d").hidden);
  const single = { action:"status", module:"pose", revisions:["1"] };
  assert.ok(!timers.has(2000));
  assert.deepEqual(calls, [single]);
  const start = get("#white-enqueue3d"), confirm = get("#white-confirm3d"), submit = get("#white-submit3d");
  assert.ok(!start.hidden && confirm.hidden && !get("#white-enqueue"));
  submit.click();
  start.click();
  assert.ok(!confirm.hidden && start.hidden);
  assert.match(confirm.textContent, /仅分析当前照片.*获准的 Windows 节点/);
  const notice = "仅有一位可选人物时，自动生成并保存该人物的 SAM 网格。必要时会再次发送整张原片，包含同框其他人。多位可选时先选人。";
  assert.ok(confirm.textContent.includes(notice));
  assert.ok(submit.getAttribute("aria-describedby").split(" ").some(id => get("#" + id).textContent.includes(notice)));
  assert.equal(confirm.querySelector('input[type="checkbox"]'), null);
  get("#white-cancel3d").click();
  submit.click();
  assert.equal(calls.length, 1);
  start.click();
  report.pose3d = { state:"waiting", online:false };
  submit.click();
  submit.click();
  await until(() => timers.has(12000));
  assert.deepEqual(calls, [single, { ...single, action:"enqueue3d", profile:"pose/v1", policy:"7" }]);
  assert.ok(confirm.hidden && start.hidden && get("#white-preview").hidden);
  assert.match(get("#white-status").textContent, /排队.*等待 Windows 节点上线/);
  report.pose3d = { state:"active", online:true };
  timers.get(12000)();
  await until(() => timers.has(1200));
  assert.match(get("#white-status").textContent, /正在分析/);
  assert.ok(!timers.has(2000));
  assert.equal(closed.length, 0);
  assert.equal(pixels.length, 0);
  report.pose3d.state = "completed";
  timers.get(1200)();
  await until(() => pixels.length === 1);
  assert.equal(closed.length, 0);
  assert.match(get("#white-3d-status").textContent, /已完成/);
  assert.deepEqual(calls.slice(2), [single, single]);
  assert.deepEqual(tabs, []);
  assert.ok(!get("#frames").hidden && !get("#stars").hidden && !get("dialog[open]"));
});

test("online Windows progress backs off on the same photo and stops on pause", async t => {
  const { open, window, get, key, report, timers, calls } = await windowsPhoto(t);
  Object.assign(report, { completed:0, waiting:1, pose3d:{state:"waiting", online:true} });
  let now = 0;
  t.mock.method(window.performance, "now", () => now);
  open();
  await until(() => timers.has(1200));
  now += 12000;
  report.pose3d.state = "active";
  timers.get(1200)();
  await until(() => timers.has(1200));
  assert.match(get("#white-status").textContent, /正在分析/);
  now += 13000;
  timers.get(1200)();
  await until(() => timers.has(4000));
  report.pose3d.state = "waiting";
  timers.get(4000)();
  await until(() => timers.has(12000));
  const late = timers.get(12000);
  key("ArrowRight");
  await until(() => timers.has(1200));
  late();
  assert.deepEqual(calls.map(r => r.revisions), [["1"], ["1"], ["1"], ["1"], ["2"]]);
  assert.deepEqual([...timers.keys()], [1200]);
  report.schedule = {paused:true};
  timers.get(1200)();
  await until(() => get("#white-status").textContent.includes("暂停"));
  assert.equal(timers.size, 0);
});

async function startWindows(app, state="active") {
  const {open,get,pixels,report,timers} = app;
  open();
  await until(() => !get("#white-enqueue3d").hidden);
  get("#white-enqueue3d").click();
  report.pose3d.state = state;
  get("#white-submit3d").click();
  await until(() => timers.has(1200));
  return app;
}

test("hiding the inspector stops the Windows queue and reopening cannot reload an earlier pose", async t => {
  const { get, timers, calls, pixels, closed } = await startWindows(await windowsPhoto(t));
  assert.deepEqual([...timers.keys()].sort(), [1200]);
  const late = timers.get(1200);
  t.mock.timers.enable({ apis:["setTimeout"] });
  stroke(get("#stage"), 240, 180);
  t.mock.timers.tick(280);
  assert.ok(get("#white-panel").hidden);
  assert.equal(timers.size, 0);
  assert.equal(closed.length, 0);
  late();
  assert.equal(calls.length, 2);
  stroke(get("#stage"), 240, 180);
  t.mock.timers.tick(280);
  await until(() => timers.has(1200));
  assert.equal(calls.length, 3);
  assert.equal(pixels.length, 0);
  assert.ok(get("#white-preview").hidden);
  assert.deepEqual([...timers.keys()], [1200]);
});

test("checking the same Windows state keeps progress steady and never overlaps requests", async t => {
  const { open, get, window, report, timers, calls } = await windowsPhoto(t);
  Object.assign(report, { completed:0, waiting:1, pose3d:{state:"waiting", online:true} });
  open();
  await until(() => timers.has(1200));
  const changes = [], observer = new window.MutationObserver(records => changes.push(...records));
  observer.observe(get("#white-panel"), {childList:true, subtree:true, attributes:true});
  const send = global.fetch, reply = Promise.withResolvers();
  global.fetch = async (...args) => {
    const result = send(...args);
    await reply.promise;
    return result;
  };
  timers.get(1200)();
  assert.equal(timers.size, 0);
  assert.match(get("#white-status").textContent, /已排队/);
  assert.ok(!get("#white-refresh").disabled);
  reply.resolve();
  await until(() => timers.has(1200));
  assert.equal(calls.length, 2);
  assert.equal(changes.length + observer.takeRecords().length, 0);
  observer.disconnect();
});

test("only a completed SAM result may draw even if older poses are available", async t => {
  const { open, key, get, report, pixels, calls, timers, requests } = await windowsPhoto(t);
  Object.assign(report, { completed:0, waiting:1, hasPoseResult:true, pose3d:undefined });
  open();
  await until(() => get("#white-status").textContent.includes("失败"));
  assert.equal(pixels.length,0);
  assert.ok(get("#white-enqueue3d").hidden && !timers.has(12000));
  Object.assign(report, { hasPoseResult:undefined, pose3d:{state:"completed",online:false} });
  key("ArrowRight");
  await until(() => pixels.length === 1);
  assert.deepEqual(requests.filter(r => r.url.startsWith("/api/people/")).map(r => r.url),
    ["/api/people/2?pose=1"]);
  assert.ok(calls.every(r => r.action === "status"));
  assert.ok(!timers.has(12000) && get("#white-enqueue3d").hidden);
});

test("a failed Windows job keeps the old comparison hidden and only offers an explicit retry", async t => {
  const { get, report, calls, timers, requests, closed, tabs } = await startWindows(await windowsPhoto(t));
  const before = requests.length;
  report.pose3d.state = "failed";
  timers.get(1200)();
  await until(() => !get("#white-enqueue3d").hidden);
  assert.match(get("#white-status").textContent, /三维分析失败/);
  assert.equal(get("#white-3d-status").textContent, "");
  assert.ok(get("#white-preview").hidden && get("#white-controls").hidden && !get("#white-open"));
  assert.equal(closed.length, 0);
  assert.equal(timers.size, 0);
  assert.ok(!get("#white-choices button") && !get("#white-enqueue"));
  get("#white-submit3d").click();
  await tick();
  assert.deepEqual(tabs, []);
  assert.equal(requests.length, before);
  assert.deepEqual(calls.map(c => c.action), ["status", "enqueue3d", "status"]);
});

for (const state of ["waiting", "active", "held"]) {
  test("a fresh page cannot reopen an older comparison while Windows is "+state, async t => {
    const {open,get,key,requests,report} = await windowsPhoto(t);
    report.pose3d.state = state;
    open();
    await until(() => !get("#white-refresh").disabled);
    assert.deepEqual(requests, []);
    assert.ok(get("#white-preview").hidden && !get("#white-open") && !get("#white-choices button"));
    key("ArrowRight");
    await until(() => get("#white-name").textContent === "B.JPG" && !get("#white-refresh").disabled);
    assert.deepEqual(requests, []);
    assert.match(get("#white-status").textContent, /排队|正在分析|暂停/);
  });
}

test("a Windows retry waits for its own result even when a prior pose was saved", async t => {
  const { open, get, report, calls, timers, requests } = await windowsPhoto(t);
  report.pose3d.state = "failed";
  open();
  await until(() => !get("#white-enqueue3d").hidden);
  get("#white-enqueue3d").click();
  report.pose3d.state = "waiting";
  get("#white-submit3d").click();
  await until(() => timers.has(1200));
  report.pose3d.state = "active";
  timers.get(1200)();
  await until(() => timers.has(1200));
  assert.deepEqual(calls.map(c => c.action), ["status", "enqueue3d", "status"]);
  assert.deepEqual(requests.map(r => r.url), []);
  assert.match(get("#white-status").textContent, /正在分析/);
  assert.ok(get("#white-preview").hidden && !get("#white-choices button") && !get("#white-open"));
  get("#white-refresh").click();
  await until(() => timers.has(1200));
  assert.deepEqual(requests.map(r => r.url), []);
  get("#white-close").click();
  open();
  await until(() => timers.has(1200));
  assert.deepEqual(requests.map(r => r.url), []);
});

test("a failed 3D job retries only on request and the first result appears automatically", async t => {
  const { open, get, report, calls, timers, pixels } = await windowsPhoto(t);
  report.completed = 0;
  report.pose3d.state = "failed";
  open();
  await until(() => !get("#white-enqueue3d").hidden);
  assert.match(get("#white-enqueue3d").textContent, /重试三维分析/);
  assert.match(get("#white-status").textContent, /失败/);
  get("#white-enqueue3d").click();
  report.pose3d.state = "active";
  get("#white-submit3d").click();
  await until(() => timers.has(1200));
  assert.equal(pixels.length, 0);
  assert.match(get("#white-status").textContent, /正在分析/);
  report.pose3d.state = "completed";
  timers.get(1200)();
  await until(() => pixels.length);
  assert.deepEqual(calls.map(r => r.action), ["status", "enqueue3d", "status"]);
  assert.ok(!get("#white-preview").hidden);
});

test("a changed binding after Windows completion drops old pixels without a second job", async t => {
  const {get,open,report,timers,pixels,closed,calls} = await windowsPhoto(t);
  report.pose3d.state = "completed";
  open();
  await until(()=>pixels.length);
  const send = global.fetch;
  global.fetch = (url,options) => url === "/api/pose-comparison" ?
    new Response(null,{status:409}) : send(url,options);
  await timers.get(2000)();
  assert.equal(closed.length,1);
  assert.ok(get("#white-preview").hidden && !get("#white-choices button") && !timers.size);
  assert.match(get("#white-status").textContent,/授权/);
  assert.deepEqual(calls.map(c=>c.action),["status"]);
  report.pose3d.state = "failed";
  get("#white-refresh").click();
  await until(()=>!get("#white-enqueue3d").hidden);
  assert.deepEqual(calls.map(c=>c.action),["status","status"]);
});

test("stale, offline, paused or unapproved reports never enable Windows submission", async t => {
  const { open, get, report, calls, key, window } = await windowsPhoto(t);
  report.completed = 0;
  open();
  const start = get("#white-enqueue3d"), confirm = get("#white-confirm3d"), submit = get("#white-submit3d");
  await until(() => !start.hidden);
  start.click();
  key("ArrowRight");
  submit.click();
  await until(() => !start.hidden);
  assert.deepEqual(calls.map(r => r.revisions), [["1"], ["2"]]);
  assert.ok(confirm.hidden);
  start.click();
  const good = { ...report };
  for (const invalid of [
    { state:"stale" }, { state:"offline" }, { eligible:0 }, { profile:"semantic/test" }, { policy:undefined },
    { missing:1 }, { held:1 }, { schedule:{paused:true} }, { pose3d:{state:"held",online:true} },
    { pose3d:{state:"available",online:false} }, { pose3d:{state:"failed",online:false} }
  ]) {
    Object.assign(report, good, { held:0, schedule:{} }, invalid);
    get("#white-refresh").click();
    await until(() => !get("#white-refresh").disabled);
    assert.ok(start.hidden && confirm.hidden);
    start.click();
    submit.click();
    if (invalid.schedule || invalid.pose3d?.state === "held") assert.match(get("#white-status").textContent, /暂停/);
    if (invalid.pose3d?.state === "failed") assert.match(get("#white-status").textContent, /离线/);
  }
  Object.assign(report, good);
  get("#white-refresh").click();
  await until(() => !start.hidden);
  start.click();
  window.dispatchEvent(new window.Event("offline"));
  submit.click();
  assert.ok(start.hidden && confirm.hidden);
  assert.ok(calls.every(r => r.action === "status"));
});

test("an offline Windows node never starts a Mac task or polls unrelated jobs", async t => {
  const {open,get,report,calls,pixels,timers} = await windowsPhoto(t);
  report.completed = 0;
  report.waiting = 1;
  report.pose3d.online = false;
  open();
  await until(()=>!get("#white-refresh").disabled);
  assert.match(get("#white-status").textContent,/失败.*Windows/);
  assert.ok(!timers.size && get("#white-enqueue3d").hidden);
  report.pose3d.online = true;
  get("#white-refresh").click();
  await until(()=>!get("#white-enqueue3d").hidden);
  get("#white-enqueue3d").click();
  assert.ok(!get("#white-confirm3d").hidden);
  get("#white-cancel3d").click();
  assert.equal(pixels.length,0);
  assert.deepEqual(calls.map(r=>r.action),["status","status"]);
});

test("an expired confirmation rechecks status and an in-flight reply cannot replace a different photo", async t => {
  const { open, get, report, calls, pixels, key, timers } = await windowsPhoto(t);
  const start = get("#white-enqueue3d"), submit = get("#white-submit3d");
  open();
  await until(() => !start.hidden);
  start.click();
  const now = Date.now();
  t.mock.method(Date, "now", () => now + 61000);
  report.policy = "8";
  submit.click();
  await until(() => !start.hidden);
  assert.deepEqual(calls.map(r => r.action), ["status", "status"]);
  const send = global.fetch, reply = Promise.withResolvers();
  let signal;
  global.fetch = async (url, options) => {
    if (url === "/api/analysis" && JSON.parse(options.body).action === "enqueue3d") {
      signal = options.signal;
      const response = send(url, options);
      await reply.promise;
      return response;
    }
    return send(url, options);
  };
  start.click();
  report.pose3d.state = "active";
  submit.click();
  submit.click();
  assert.deepEqual(calls[2], {action:"enqueue3d", module:"pose", revisions:["1"], profile:"pose/v1", policy:"8"});
  report.pose3d.state = "available";
  key("ArrowRight");
  await until(() => !start.hidden);
  assert.equal(pixels.length,0);
  assert.ok(signal.aborted);
  reply.resolve();
  await tick();
  assert.equal(get("#white-name").textContent, "B.JPG");
  assert.equal(calls.length, 4);
  assert.ok(!timers.has(1200) && !start.hidden && get("#white-confirm3d").hidden);
});

// Exercise the classic scripts served by both Web layouts, without the editor
// or a preloaded renderer. The single-file site has no route for the mesh.
async function coldPhotoGallery(t, bundled) {
  const vm = require("node:vm");
  const read = name => fs.readFileSync(__dirname + "/web/" + name, "utf8");
  const hooks = bundled && require("node:module").registerHooks({
    resolve(name, context, next) {
      return next(["./analysis.js", "./compare.js"].includes(name) ? name + "?bundled" : name, context);
    },
    load(url, context, next) {
      if (!url.endsWith("/compare.js?bundled")) return next(url, context);
      const source = read("compare.js").replace("const bundledMannequin = false;", "const bundledMannequin = true;");
      return { format:"module", source, shortCircuit:true };
    }
  });
  const app = await photoGallery(t).finally(() => { if (hooks) hooks.deregister(); });
  delete global.PoseModel;
  t.after(() => { delete global.PoseFemale; });
  const mesh = read("pose-female.js");
  const scripts = new Map([["/static/pose-model.js", (bundled ? mesh + "\n" : "") + read("pose-model.js")]]);
  if (!bundled) scripts.set("/static/pose-female.js", mesh);
  const context = vm.createContext({atob, structuredClone, AbortController});
  const paths = [];
  document.head.append = script => {
    const path = new URL(script.src).pathname;
    paths.push(path);
    if (!scripts.has(path)) return script.dispatchEvent(new app.window.Event("error"));
    vm.runInContext(scripts.get(path), context);
    global.PoseFemale = vm.runInContext("PoseFemale", context);
    global.PoseModel = vm.runInContext("typeof PoseModel === 'undefined' ? undefined : PoseModel", context);
    script.dispatchEvent(new app.window.Event("load"));
  };
  return {...app, paths, scripts};
}

test("photo comparison draws on a cold single-file site without requesting a separate mesh", async t => {
  const {open, pixels, paths, requests, get} = await coldPhotoGallery(t, true);
  open();
  await until(() => pixels.length || requests.length >= 3 && !get("#white-choices button"));
  assert.deepEqual(paths, ["/static/pose-model.js"], get("#white-status").textContent);
  assert.deepEqual(pixels, [true]);
});

test("a failed renderer download reports a model error and retries with the loaded mesh", async t => {
  const {open, pixels, paths, scripts, get} = await coldPhotoGallery(t, false);
  const model = "/static/pose-model.js", source = scripts.get(model);
  scripts.delete(model);
  open();
  await until(() => paths.length && !get("#white-choices button"));
  assert.match(get("#white-status").textContent, /白模.*加载失败/);
  assert.ok(get("#white-preview").hidden && !get("#white-refresh").disabled);
  scripts.set(model, source);
  get("#white-refresh").click();
  await until(() => pixels.length);
  assert.deepEqual(paths, ["/static/pose-female.js", model, model]);
  assert.deepEqual(pixels, [true]);
});

test("one verified pose is drawn in the gallery without opening a tab or writing", async t => {
  const { open, get, requests, pixels, tabs, closed, binding } = await photoGallery(t);
  open();
  await until(() => pixels.length);
  assert.deepEqual(pixels, [true]);
  assert.ok(!get("#white-preview").hidden && !get("#frames").hidden && !get("#stars").hidden);
  assert.deepEqual(tabs, []);
  assert.deepEqual(requests.map(({url, body}) => [url,body]), [
    ["/api/analysis", {action:"status",module:"pose",revisions:["1"]}],
    ["/api/people/1?pose=1", undefined],
    ["/api/pose-comparison", {revision:"1",choice:"1".repeat(64)}],
    ["/api/pose-comparison", {revision:"1",binding}],
    ["/api/pose-surface", {revision:"1",binding,choice:"1".repeat(64),cachedOnly:true}],
    ["/api/pose-comparison", {revision:"1",binding}]
  ]);
  for (const { options } of requests.slice(2)) {
    assert.equal(options.method, "POST");
    assert.equal(options.cache, "no-store");
    assert.equal(options.redirect, "error");
  }
  get("#white-overlay").click();
  assert.equal(get("#white-preview").dataset.mode, "overlay");
  assert.equal(requests.length, 6);
  get("#white-close").click();
  assert.ok(get("#white-preview").hidden);
  assert.equal(closed.length, 1);
  for (const canvas of document.querySelectorAll("#white-preview canvas")) assert.equal(canvas.width, 0);
});

test("switching culling modes never leaves a second photo comparison behind", async t => {
  const { open, get, pixels, closed, key } = await photoGallery(t);
  open();
  await until(() => pixels.length);
  get("#compare").click();
  assert.ok(get("#white-preview").hidden && get("#white-panel").hidden);
  assert.equal(closed.length, 1);
  assert.ok(!get("#comparison").hidden);
  open();
  await until(() => pixels.length === 2);
  assert.ok(get("#comparison").hidden && !get("#white-preview").hidden);
  key("g");
  assert.equal(closed.length, 2);
  assert.ok(get("#white-preview").hidden && !get("#zoom").disabled);
});

test("a horizontal swipe on the comparison still culls the filmstrip and clears old pixels", async t => {
  const { open, get, window, closed, pixels } = await photoGallery(t);
  open();
  await until(() => pixels.length);
  for (const [type, clientX] of [["pointerdown",144], ["pointermove",76], ["pointerup",32]]) {
    get("#white-photo").dispatchEvent(new window.PointerEvent(type, {
      bubbles:true, pointerId:1, button:0, clientX, clientY:50, pointerType:"touch"
    }));
  }
  assert.equal(get("#white-name").textContent, "B.JPG");
  assert.equal(closed.length, 1);
  assert.ok(get("#white-preview").hidden);
  await until(() => pixels.length === 2);
  assert.ok(!get("#white-preview").hidden);
});

test("late decoding cannot replace the next photo, and offline releases its verified source", async t => {
  const { open, get, window, pixels, closed, key, requests } = await photoGallery(t);
  const decode = window.createImageBitmap;
  const pending = Promise.withResolvers();
  let first = true;
  window.createImageBitmap = async () => {
    if (first) {
      first = false;
      await pending.promise;
    }
    return decode();
  };
  open();
  await until(() => !first);
  key("ArrowRight");
  await until(() => pixels.length === 1);
  pending.resolve();
  await until(() => closed.length === 1);
  assert.deepEqual(requests.filter(r => r.body?.binding).map(r => r.body.revision), ["2","2","2"]);
  assert.equal(get("#white-name").textContent, "B.JPG");
  window.dispatchEvent(new window.Event("offline"));
  assert.equal(closed.length, 2);
  assert.ok(get("#white-preview").hidden && !get("#white-open") && !get("#white-choices button"));
});

test("a failed permission heartbeat removes the display, menu and mesh controls", async t => {
  const { open, get, window, pixels, closed } = await photoGallery(t);
  const set = window.setTimeout.bind(window);
  let poll;
  window.setTimeout = (callback, delay, ...rest) => delay === 2000 ? (poll = callback) : set(callback, delay, ...rest);
  open();
  await until(() => pixels.length);
  global.fetch = async () => new Response(null, {status:409});
  await poll();
  assert.equal(closed.length, 1);
  assert.equal(get("#white-figure").width,0);
  assert.ok(get("#white-controls").hidden && get("#white-preview").hidden && !get("#white-choices button"));
  assert.match(get("#white-status").textContent, /授权/);
});

test("a comparison timeout releases the photo without reporting revoked access", async t => {
  const {open, get, window, pixels, closed} = await photoGallery(t);
  const set = window.setTimeout.bind(window);
  let poll, expire;
  window.setTimeout = (callback, delay, ...args) => {
    if (delay === 2000) return poll = callback;
    if (delay === 3000) return expire = callback;
    return set(callback, delay, ...args);
  };
  open();
  await until(() => pixels.length);
  const reply = Promise.withResolvers();
  global.fetch = () => reply.promise;
  const pending = poll();
  expire();
  reply.resolve(new Response(null, {status:204}));
  await pending;
  assert.match(get("#white-status").textContent, /超时/);
  assert.ok(get("#white-preview").hidden && !get("#white-choices button"));
  assert.equal(closed.length, 1);
});

test("one unfit subject cannot block another verified subject or substitute a demo", async t => {
  const menu = [1,2].map(number => ({number, choice:String(number).repeat(64)}));
  const { open, get, projection, closed, pixels, tabs } = await photoGallery(t, menu);
  const known = projection.guide;
  delete projection.guide;
  open();
  await until(()=>get("#white-choices button"));
  get("#white-choices button").click();
  await until(() => closed.length);
  assert.ok(get("#white-preview").hidden);
  assert.deepEqual(pixels, []);
  assert.match(get("#white-status").textContent, /三维引导/);
  projection.guide = known;
  get("#white-choices button:nth-child(2)").click();
  await until(() => pixels.length);
  assert.equal(closed.length, 1);
  assert.deepEqual(tabs, []);
});

test("a mismatched frame or expired binding never reaches the gallery renderer", async t => {
  const { open, get, projection, closed, pixels } = await photoGallery(t);
  projection.height++;
  open();
  await until(() => closed.length);
  assert.ok(get("#white-preview").hidden && !get("#white-choices button"));
  projection.height--;
  const send = global.fetch;
  global.fetch = async (url, options) => {
    if (url === "/api/pose-comparison" && !JSON.parse(options.body).choice) return new Response(null,{status:401});
    return send(url,options);
  };
  get("#white-refresh").click();
  await until(() => document.body.hidden);
  assert.ok(get("#white-preview").hidden && !get("#white-choices button"));
  assert.equal(closed.length, 2);
  assert.deepEqual(pixels, []);
});

test("an abandoned verification timeout cannot dismiss the next person's comparison", async t => {
  const menu = [1,2].map(number => ({number, choice:String(number).repeat(64)}));
  const { open, get, window, pixels, closed } = await photoGallery(t, menu);
  const set = window.setTimeout.bind(window);
  const deadlines = new Set();
  window.setTimeout = (f, delay, ...args) => {
    if (delay !== 3000) return set(f,delay,...args);
    deadlines.add(f);
    return f;
  };
  const clear = window.clearTimeout.bind(window);
  window.clearTimeout = id => { if (!deadlines.delete(id)) clear(id); };
  const send = global.fetch, first = Promise.withResolvers();
  let held = false;
  global.fetch = async (url, options) => {
    if (url === "/api/pose-comparison" && !JSON.parse(options.body).choice && !held) {
      held = true;
      await first.promise;
    }
    return send(url, options);
  };
  open();
  await until(()=>get("#white-choices button"));
  get("#white-choices button").click();
  await until(() => held);
  get("#white-choices button:nth-child(2)").click();
  assert.equal(deadlines.size, 0);
  await until(() => pixels.length);
  assert.equal(closed.length, 1);
  first.resolve();
  await tick();
  assert.equal(pixels.length, 1);
  assert.ok(!get("#white-preview").hidden);
});

test("hiding the gallery releases the SAM canvas and cannot reopen an editor", async t => {
  const {open,get,window,pixels,closed,tabs} = await photoGallery(t);
  open();
  await until(()=>pixels.length);
  Object.defineProperty(document,"hidden",{value:true,configurable:true});
  document.dispatchEvent(new window.Event("visibilitychange"));
  assert.equal(closed.length,1);
  assert.equal(get("#white-figure").width,0);
  assert.ok(get("#white-preview").hidden && !get("#white-choices button") && !get("#white-open"));
  assert.deepEqual(tabs,[]);
});

test("a SAM subject switch keeps this frame's binding and never forwards an unverified name", async t => {
  const {get,key,open,items,pixels,closed,requests,binding,tabs} = await photoGallery(t);
  const registered = "1".repeat(64), detected = "2".repeat(64);
  const results = {frame:items[0].photo,comparison:{left:registered},
    people:[{id:"left",person:{role:"primary",cos:{character:"hero"}}}],
    cos:[{id:"hero",type:"角色",name:"澄月"}],poseProfile:"pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4",
    detected:[{choice:registered,number:1},{choice:detected,number:2}]};
  const send = global.fetch;
  global.fetch = async (url,options)=>url.startsWith("/api/people/") ?
    Response.json(url.includes("/2?") ? {...results,detected:[]} : results) : send(url,options);
  open();
  await until(()=>get("#white-choices button"));
  assert.match(get("#white-choices button").textContent,/澄月/);
  assert.doesNotMatch(get("#white-choices button:nth-child(2)").textContent,/澄月/);
  get("#white-choices button").click();
  await until(()=>pixels.length);
  get("#white-choices button:nth-child(2)").click();
  assert.equal(closed.length,1);
  await until(()=>pixels.length===2);
  assert.equal(get("#white-choices button:nth-child(2)").getAttribute("aria-pressed"),"true");
  assert.deepEqual(requests.filter(r=>r.url==="/api/pose-comparison"&&r.body.choice).at(-1).body,
    {revision:"1",choice:detected,binding});
  assert.deepEqual(tabs,[]);
  key("ArrowRight");
  await until(()=>get("#white-status").textContent.includes("未检出"));
  assert.ok(!get("#white-choices button"));
  assert.equal(closed.length,2);
});

test("opening a saved person uses only a new matching SAM choice and never passes unsaved edits to another window", async t => {
  const frame = Buffer.alloc(32).toString("base64");
  const photo = { name: "private.jpg", revision: "1", photo: frame, files: [], rating: { stars: 0, base: [] } };
  const { get, window } = await openGallery(t, undefined, undefined, [photo]);
  const cos = ["春", "冬", "冬", "未确认"].map((name, i) => ({ type: "角色", id: "c" + i, name }));
  const people = ["c0", "c1", ""].map((character, i) => ({ id: String(i), version: "version-"+i, person: {
    role: "primary", box: [i / 3, 0, (i + 1) / 3, 1], look: "私人妆造", cos: { character },
    proposal: { cos: { character: "c3" } }
  } }));
  const comparison = { 0: "a".repeat(64), 1: "b".repeat(64), 2: "c".repeat(64) };
  const gallery = global.fetch;
  global.fetch = async (url, options) => url === "/api/people/1" ?
    Response.json({ frame, people, profiles: [], cos, comparison }) : gallery(url, options);

  get("#frames button").click();
  get("#people").click();
  await until(() => get("#people-canvas img"));
  get("#people-canvas img").dispatchEvent(new window.Event("load"));
  get("#people-list button").click();
  const character = get("#person-character");
  assert.equal(character.value, "c0");
  character.value = "c3";
  character.dispatchEvent(new window.Event("input", { bubbles: true }));
  character.dispatchEvent(new window.Event("change", { bubbles: true }));
  assert.equal(character.value, "c3");
  assert.match(get("#people-status").textContent, /草稿/);

  const sent = [], tabs = [];
  window.open = (...args) => tabs.push(args);
  const menu = [{number:1,choice:"3".repeat(64)},{number:2,choice:"4".repeat(64)}];
  const selected = {frame,people,cos,detected:menu,comparison:{0:menu[1].choice,1:menu[0].choice},
    poseProfile:"pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4"};
  global.fetch = async (url,options) => {
    const data = options?.body && JSON.parse(options.body);
    sent.push([url,data]);
    if (url==="/api/analysis") return Response.json({state:"ok",profile:"pose/v1",eligible:1,policy:"1",
      pose3d:{state:"completed",online:false}});
    if (url==="/api/people/1?pose=1") return Response.json(selected);
    if (url==="/api/pose-comparison") return new Response(null,{status:data.choice?422:204,
      headers:{"X-Luma-Binding":"a".repeat(64)}});
    throw Error("unexpected read");
  };
  get("#person-compare").click();
  await until(()=>get("#white-panel") && !get("#white-panel").hidden && get("#white-choices button"));
  assert.deepEqual(tabs,[]);
  assert.equal(get("#white-choices button:nth-child(2)").getAttribute("aria-pressed"),"true");
  assert.match(get("#white-choices").textContent,/春/);
  assert.doesNotMatch(get("#white-choices").textContent,/冬|未确认|私人妆造/);
  assert.deepEqual(sent.find(([,r])=>r?.choice)?.[1],{revision:"1",choice:menu[1].choice});
  assert.doesNotMatch(JSON.stringify(sent),/冬|未确认|私人妆造|private|c0/);
  get("#white-close").click();
});

test("the annotation inspector edits one person's colors and separate whole-photo tags without a second window", async t => {
  const { get, key, items, window } = await openGallery(t);
  const gallery = global.fetch;
  global.fetch = async (url, options) => url.startsWith("/api/people/") ? Response.json({
    frame: items[0].photo, profiles: [], cos: [], people: [{ id: "S", version: "V", source: "Mac",
      person: { role: "primary", box: [.2,.1,.8,.9], model: "", colors: { iris: ["金"] } } }]
  }) : gallery(url, options);
  key("e");
  get("#people").click();
  await until(() => get("#people-canvas img"));
  get("#people-canvas img").dispatchEvent(new window.Event("load"));
  get('[aria-label="选择瞳色"]').click();
  get('#color-palette [aria-label="蓝"]').click();
  assert.equal(get("#person-iris").value, "金、蓝");
  assert.equal(get("#person-hair").value, "");
  assert.ok(get('#people-panel [aria-label="背景元素"]'));
  const custom = () => get('[aria-label="自定义背景"]');
  custom().value = "秋日";
  get("#edit-region").click();
  assert.ok(!get("#region-editor").hidden && !get("#frames").hidden);
  get("#edit-region").click();
  assert.ok(get("#region-editor").hidden);
  key("ArrowRight");
  assert.equal(custom().value, "");
  key("ArrowLeft");
  assert.equal(custom().value, "秋日");
  key("i");
  assert.ok(get('#details [aria-label="自定义背景"]'));
  assert.equal(custom().value, "秋日");
  get("#people").click();
  key("g");
  assert.ok(get("#inspector").hidden);
  get("#people").click();
  assert.ok(!get("#viewer").hidden && !get("#people-panel").hidden);
});

test("save an inspected person's offline correction and replay it after restarting", async t => {
  const storage = new IDBFactory(), library = crypto.randomUUID();
  const frame = Buffer.alloc(32).toString("base64"), id = crypto.randomUUID().toUpperCase();
  const version = crypto.randomUUID().toUpperCase(), sent = [];
  function paired() {
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url === "/api/people/1") {
        if (options.body) {
          sent.push(JSON.parse(options.body));
          return Response.json({ status: "accepted" });
        }
        return Response.json({ frame, profiles: [], cos: [], people: [{ id, version, source: "Mac",
          person: { frame, role: "primary", box: [0,0,1,1], model: "", look: "旧妆造", session: "" } }] });
      }
      const response = await normal(url, options);
      response.headers.set("X-Luma-Library", library);
      response.headers.set("X-Luma-Time", String(Date.now()));
      return response;
    };
  }
  const a = await openGallery(t, undefined, storage, undefined, paired);
  a.key("e");
  a.get("#people").click();
  await until(() => a.get("#people-canvas img"));
  a.get("#people-canvas img").dispatchEvent(new a.window.Event("load"));
  a.window.dispatchEvent(new a.window.Event("offline"));
  a.get("#person-look").value = "夜景";
  a.get("#person-save").click();
  await until(() => a.get("#sync").textContent.includes("待同步 · 1"));
  assert.equal(sent.length, 0);
  await a.window.happyDOM.close();
  const b = await openGallery(t, undefined, storage, undefined, paired);
  await until(() => sent.length && b.get("#sync").textContent.includes("已保存"));
  assert.equal(sent[0].person.look, "夜景");
  assert.equal(sent[0].base, version);
  assert.equal(sent[0].library, library);
  assert.ok(sent[0].device && sent[0].at);
});

test("a late Web upload reveals the newer Mac annotation in the open editor", async t => {
  const library = crypto.randomUUID(), frame = Buffer.alloc(32).toString("base64");
  const observed = { id: "S", version: "base", source: "Mac",
    person: { frame, role: "primary", box: [0,0,1,1], model: "", look: "原始", session: "" } };
  const sent = [];
  function paired() {
    const normal = global.fetch;
    global.fetch = async (url, options) => {
      if (url === "/api/people/1") {
        if (!options.body) return Response.json({ frame, profiles: [], cos: [], people: [observed] });
        sent.push(JSON.parse(options.body));
        return Response.json({ status: "accepted", current: { ...observed, version: "winner",
          person: { ...observed.person, look: "Mac 后改" } } });
      }
      const response = await normal(url, options);
      response.headers.set("X-Luma-Library", library);
      response.headers.set("X-Luma-Time", String(Date.now()));
      return response;
    };
  }
  const { get, key, window } = await openGallery(t, undefined, new IDBFactory(), undefined, paired);
  key("e");
  get("#people").click();
  await until(() => get("#people-canvas img"));
  get("#people-canvas img").dispatchEvent(new window.Event("load"));
  get("#person-look").value = "旧装";
  get("#person-save").click();
  await until(() => get("#sync").textContent.includes("待同步 · 1"));
  window.dispatchEvent(new window.Event("online"));
  await until(() => sent.length && get("#sync").textContent.includes("已保存"));
  assert.equal(get("#person-look").value, "Mac 后改");
});

test("person and profile drafts stay with their photo and person while rating and navigating", async t => {
  const { get, key, items, window } = await openGallery(t, edit => Response.json({
    id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] }
  }));
  const pages = items.map(({ photo: frame }, i) => ({
    frame, profiles: [], cos: [], people: ["primary", "secondary"].map((role, index) => ({
      id: crypto.randomUUID(), version: crypto.randomUUID(), source: "Mac",
      person: { frame, role, model: "", box: [index / 2, 0, (index + 1) / 2, 1], look: "妆造" + i }
    }))
  }));
  const gallery = global.fetch;
  const changes = [];
  global.fetch = async (url, options) => {
    if (!url.startsWith("/api/people/")) return gallery(url, options);
    const page = pages[Number(url.split("/").pop()) - 1];
    if (options.body) {
      const edit = JSON.parse(options.body);
      changes.push(edit);
      page.people[0] = edit;
      return Response.json({ status: "accepted" });
    }
    return Response.json(page);
  };
  async function portrait(revision) {
    await until(() => get('#people-canvas img[src$="/' + revision + '/portrait"]'));
    get("#people-canvas img").dispatchEvent(new window.Event("load"));
  }
  window.confirm = () => assert.fail("changing photos or people should preserve drafts silently");
  key("e");
  get("#people").click();
  await portrait("1");
  assert.ok(!get("dialog[open]"));
  assert.equal(get("#person-role").value, "primary");
  get("#person-hair").value = "粉";
  get("#person-look").value = "晚装";
  get("#profile-cn").value = "待建";
  get("#people-list button:nth-child(2)").click();
  assert.equal(get("#person-hair").value, "");
  assert.equal(get("#profile-cn").value, "");
  get("#person-iris").value = "金";
  get("#person-iris").dispatchEvent(new window.Event("input", { bubbles: true }));
  assert.match(get("#people-status").textContent, /草稿/);
  get("#analysis").click();
  get("#analysis-close").click();
  await portrait("1");
  assert.equal(get("#person-iris").value, "金");
  assert.equal(get("#person-role").value, "secondary");
  key("ArrowRight");
  await portrait("2");
  assert.equal(get("#person-look").value, "妆造1");
  assert.equal(get("#person-iris").value, "");
  key("4");
  await until(() => get("#sync").textContent.includes("已保存"));
  key("ArrowLeft");
  await portrait("1");
  get("#people-list button").click();
  assert.equal(get("#person-look").value, "晚装");
  assert.equal(get("#profile-cn").value, "待建");
  assert.equal(get("#person-hair").value, "粉");
  assert.equal(get("#person-iris").value, "");
  const original = pages[0].people[0];
  get("#person-save").click();
  await until(() => changes.length && !get("#people-editor").disabled);
  assert.equal(changes[0].id, original.id);
  assert.equal(changes[0].base, original.version);
  assert.equal(changes[0].person.frame, items[0].photo);
  get("#people-list button:nth-child(2)").click();
  assert.equal(get("#person-iris").value, "金");
  const leaving = new window.Event("beforeunload", { cancelable: true });
  window.dispatchEvent(leaving);
  assert.ok(leaving.defaultPrevented);
  get("#logout").click();
  await until(() => !get("#leave").disabled);
  assert.match(get("#exit-count").textContent, /草稿/);
  get("#cancel-exit").click();
});

test("a late person receipt cannot update the next frame or cause an old draft to be re-submitted", async t => {
  const { get, key, items, window } = await openGallery(t);
  const receipt = Promise.withResolvers();
  const sent = [];
  const pages = items.map(({ photo: frame }, index) => ({
    frame, profiles: [], cos: [], people: [{ id: crypto.randomUUID(), version: crypto.randomUUID(), source: "Web",
      person: { frame, role: "primary", model: "", box: [0, 0, 1, 1], look: "旧" + index } }]
  }));
  global.fetch = async (url, options) => {
    const page = pages[Number(url.split("/").pop()) - 1];
    if (options.body) {
      const edit = JSON.parse(options.body);
      sent.push(edit);
      await receipt.promise;
      page.people[0] = edit;
      return Response.json({ status: "accepted" });
    }
    return Response.json(page);
  };
  async function portrait(revision) {
    await until(() => get('#people-canvas img[src$="/' + revision + '/portrait"]'));
    get("#people-canvas img").dispatchEvent(new window.Event("load"));
  }
  key("e");
  get("#people").click();
  await portrait("1");
  get("#person-look").value = "新";
  get("#person-save").click();
  await until(() => sent.length === 1);
  key("ArrowRight");
  await portrait("2");
  get("#person-look").value = "春日";
  receipt.resolve();
  await tick();
  assert.equal(get("#person-look").value, "春日");
  key("ArrowLeft");
  await portrait("1");
  assert.equal(get("#person-look").value, "新");
  assert.doesNotMatch(get("#people-status").textContent, /草稿/);
  assert.equal(sent.length, 1);
  pages[1].people[0].version = crypto.randomUUID();
  key("ArrowRight");
  await portrait("2");
  assert.match(get("#people-status").textContent, /草稿/);
  get("#person-save").click();
  await tick();
  assert.equal(sent.length, 1);
});

test("draw a second person, bind a model and update one region by its own version", async t => {
  const { get, window, items } = await openGallery(t);
  const id = crypto.randomUUID().toUpperCase();
  const model = { id, profile: { cn: "蓝", aliases: "兰", notes: "", homepage: "" }, source: "Web" };
  const frame = items[0].photo;
  const first = { id: crypto.randomUUID(), version: crypto.randomUUID(), source: "Mac",
    person: { frame, box: [0, 0, .3, 1], model: "", role: "background", session: "", look: "", representative: false } };
  const people = [first];
  global.fetch = async (url, options) => {
    assert.match(url, /^\/api\/people\/1/);
    if (options?.body) {
      const edit = JSON.parse(options.body);
      const i = people.findIndex(p => p.id === edit.id);
      if (i >= 0) assert.equal(edit.base, people[i].version);
      people[i < 0 ? people.length : i] = { ...edit, source: "Web" };
      return Response.json({ status: "accepted" });
    }
    return Response.json({ frame, people, profiles: [model], records: [], cos: [
      { id: "w", type: "作品", name: "海" }, { id: "c", type: "角色", name: "鱼", links: ["w"], aliases: ["Fish"] },
      { id: "s", type: "服装", name: "银", links: ["c"], style: "私设" }
    ] });
  };
  get("#organize").click();
  get("#people").click();
  await until(() => get("#people-canvas img"));
  const canvas = get("#people-canvas");
  canvas.querySelector("img").dispatchEvent(new window.Event("load"));
  canvas.getBoundingClientRect = () => ({ left: 10, top: 10, width: 100, height: 100 });
  canvas.setPointerCapture = () => {};
  for (const [type, clientX, clientY] of [["pointerdown", 50, 20], ["pointerup", 90, 100]]) {
    canvas.dispatchEvent(new window.PointerEvent(type, { clientX, clientY, pointerId: 1 }));
  }
  get("#person-model").value = id;
  get("#person-model").dispatchEvent(new window.Event("change"));
  get("#person-look").value = "银色";
  get("#proposal-work").value = "w";
  assert.match(get("#person-character").textContent, /Fish/);
  get("#person-character").value = "c";
  get("#person-costume").value = "s";
  get("#person-save").click();
  await until(() => people.length === 2 && !get("#people-editor").disabled);
  assert.deepEqual(people[1].person.box, [.4, .1, .8, .9]);
  assert.equal(people[1].person.model, id);
  assert.equal(people[1].person.look, "银色");
  assert.equal(people[1].person.proposal.cos.work, "w");
  assert.equal(people[1].person.cos.work, "");
  get("#person-role").value = "ignored";
  get("#person-save").click();
  await until(() => people[1].person.role === "ignored" && !get("#people-editor").disabled);
  assert.deepEqual(people[1].person.cos, { work: "", character: "c", costume: "s" });
  get("#people-list button").click();
  assert.equal(get("#person-character").value, "");
  assert.equal(get("#person-costume").value, "");
  get("#people-list button:nth-child(2)").click();
  assert.equal(get("#person-character").value, "c");
  get("#person-character").value = "";
  get("#person-costume").value = "";
  get("#person-save").click();
  await until(() => people[1].person.cos.costume === "" && !get("#people-editor").disabled);
  assert.deepEqual(people[1].person.cos, { work: "", character: "", costume: "" });
  assert.deepEqual(people[0], first);
});

test("save and clear multi-color observations on the selected person and withdraw them on a redraw", async t => {
  const { get, window, items } = await openGallery(t);
  const uid = () => crypto.randomUUID().toUpperCase();
  const frame = items[0].photo;
  const people = [0, .6].map(x => ({ id: uid(), version: uid(), source: "Mac",
    person: { frame, box: [x, 0, x + .4, 1], model: "", role: "primary", session: "", look: "", representative: false }
  }));
  const [left, right] = people;
  left.person.pose = { subject: left.id, tags: ["扶帽"] };
  right.person.colors = { subject: right.id, hair: ["绿"], clothing: ["白"], iris: [] };
  global.fetch = async (url, options) => {
    if (options?.body) {
      const edit = JSON.parse(options.body);
      assert.equal(edit.id, left.id);
      assert.equal(edit.base, people[0].version);
      people[0] = { ...edit, source: "Web" };
      return Response.json({ status: "accepted" });
    }
    return Response.json({ frame, people, profiles: [], records: [], cos: [] });
  };
  get("#organize").click();
  get("#people").click();
  await until(() => get("#people-canvas img"));
  const canvas = get("#people-canvas");
  canvas.querySelector("img").dispatchEvent(new window.Event("load"));
  const save = async () => {
    const previous = people[0];
    get("#person-save").click();
    await until(() => people[0] !== previous && !get("#people-editor").disabled);
  };
  assert.equal(get("#person-colors").hidden, true);
  get("#people-list button").click();
  get("#person-hair").value = " 银色、粉 ";
  get("#person-clothing").value = "黑,白";
  get("#person-iris").value = "金，金色";
  get("#person-save").click();
  assert.match(get("#people-status").textContent, /瞳色/);
  assert.equal(people[0], left);
  get("#person-iris").value = "金，蓝";
  window.confirm = () => false;
  get("#people-list button:nth-child(2)").click();
  assert.equal(get("#person-hair").value, "绿");
  get("#people-close").click();
  assert.ok(get("#people-panel").hidden);
  get("#people").click();
  await until(() => get("#people-canvas img"));
  get("#people-canvas img").dispatchEvent(new window.Event("load"));
  get("#people-list button").click();
  assert.equal(get("#person-hair").value, " 银色、粉 ");
  assert.equal(get("#person-iris").value, "金，蓝");
  await save();
  assert.deepEqual(people[0].person.colors, { subject: left.id, hair: ["银色", "粉"], clothing: ["黑", "白"], iris: ["金", "蓝"] });
  assert.deepEqual(people[0].person.pose, left.person.pose);
  get("#people-list button:nth-child(2)").click();
  assert.equal(get("#person-hair").value, "绿");
  assert.equal(get("#person-iris").value, "");
  get("#people-list button").click();
  assert.equal(get("#person-iris").value, "金、蓝");
  get("#person-iris").value = "";
  const role = get("#person-role");
  role.value = "background";
  role.dispatchEvent(new window.Event("change"));
  assert.equal(role.value, "primary", "cancelling the role change retains the draft");
  await save();
  assert.deepEqual(people[0].person.colors.iris, []);
  get("#clear-person-colors").click();
  assert.deepEqual(people[0].person.colors.hair, ["银色", "粉"], "clear is a draft until saved");
  await save();
  assert.deepEqual(people[0].person.colors, { subject: left.id });
  get("#person-hair").value = "红";
  await save();
  canvas.getBoundingClientRect = () => ({ left: 0, top: 0, width: 100, height: 100 });
  canvas.setPointerCapture = () => {};
  for (const [type, x] of [["pointerdown", 5], ["pointerup", 40]]) {
    canvas.dispatchEvent(new window.PointerEvent(type, { clientX: x, clientY: x, pointerId: 1 }));
  }
  assert.equal(get("#person-colors").hidden, true);
  assert.match(get("#person-colors-note").textContent, /撤回/);
  await save();
  assert.deepEqual(people[0].person.colors, { subject: left.id });
  assert.equal(get("#person-hair").value, "");
  get("#person-hair").value = "粉";
  window.confirm = () => true;
  get("#people-list button:nth-child(2)").click();
  assert.equal(get("#person-hair").value, "绿");
  assert.deepEqual(people[0].person.colors, { subject: left.id });
  assert.equal(people[1], right);
});

test("review, correct, reject and withdraw pose tags on the saved person only", async t => {
  const { get, window, items } = await openGallery(t);
  const uid = () => crypto.randomUUID().toUpperCase();
  const frame = items[0].photo;
  const people = [0, .6].map(x => ({ id: uid(), version: uid(), source: "Mac",
    person: { frame, box: [x, 0, x + .4, 1], model: "", role: "primary", session: "", look: "", representative: false }
  }));
  const [left, right] = people;
  left.person.pose = { subject: left.id, tags: ["坐姿", "扶帽"] };
  global.fetch = async (url, options) => {
    if (options?.body) {
      const edit = JSON.parse(options.body);
      assert.equal(edit.id, left.id);
      assert.equal(edit.base, people[0].version);
      people[0] = { ...edit, source: "Web" };
      return Response.json({ status: "accepted" });
    }
    return Response.json({ frame, people, profiles: [], records: [], cos: [] });
  };
  get("#organize").click();
  get("#people").click();
  await until(() => get("#people-canvas img"));
  const canvas = get("#people-canvas");
  canvas.querySelector("img").dispatchEvent(new window.Event("load"));
  const save = async () => {
    const previous = people[0];
    get("#person-save").click();
    await until(() => people[0] !== previous && !get("#people-editor").disabled);
  };
  assert.equal(get("#person-pose").hidden, true);
  get("#people-list button").click();
  const tags = get("#person-pose-tags"), action = get("#person-pose-action");
  assert.equal(tags.value, "坐姿、扶帽");
  get("#people-list button:nth-child(2)").click();
  assert.equal(tags.value, "");
  get("#people-list button").click();
  get("#person-look").value = "春季";
  get("#person-role").value = "secondary";
  await save();
  assert.deepEqual(people[0].person.pose, left.person.pose);
  tags.value = " 站姿， 举手 ";
  tags.dispatchEvent(new window.Event("input"));
  await save();
  assert.deepEqual(people[0].person.pose.tags, ["站姿", "举手"]);
  action.value = "reject";
  await save();
  assert.deepEqual(people[0].person.pose.tags, []);
  assert.equal(action.value, "reject");
  action.value = "withdraw";
  await save();
  assert.deepEqual(people[0].person.pose, { subject: left.id });
  tags.value = "持剑";
  tags.dispatchEvent(new window.Event("input"));
  await save();
  assert.deepEqual(people[0].person.pose.tags, ["持剑"]);
  canvas.getBoundingClientRect = () => ({ left: 0, top: 0, width: 100, height: 100 });
  canvas.setPointerCapture = () => {};
  for (const [type, x] of [["pointerdown", 5], ["pointerup", 40]]) {
    canvas.dispatchEvent(new window.PointerEvent(type, { clientX: x, clientY: x, pointerId: 1 }));
  }
  assert.equal(get("#person-pose").hidden, true);
  await save();
  assert.deepEqual(people[0].person.pose, { subject: left.id });
  assert.equal(tags.value, "");
  assert.equal(people[1], right);
});

test("batch undo cannot mask an already observed newer version while offline", async t => {
  let offline = false;
  const { get, window, items } = await openGallery(t, edit => {
    if (offline) throw new TypeError("Offline");
    const newer = edit.photo === items[0].photo;
    return Response.json({ id: edit.id, status: "accepted",
      rating: { stars: newer ? 5 : edit.stars, base: [newer ? crypto.randomUUID() : edit.id] } });
  });
  get("#select-page").click();
  get("#batch").click();
  get("#batch-stars").value = "3";
  get("#batch-stars").dispatchEvent(new window.Event("input"));
  get("#batch-apply").click();
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.match(get("#frames button").textContent, /★★★★★/);
  offline = true;
  get("#undo").click();
  await until(() => get("#sync").textContent.includes("离线"));
  assert.match(get("#frames button").textContent, /★★★★★/);
  assert.doesNotMatch(get("#frames button:nth-child(2)").textContent, /★/);
  assert.match(get("#batch-conflicts").textContent, /A.JPG · 评分/);
});

test("saving a position from the inspector follows the current photo without clearing the album name draft", async t => {
  const { get, key, items } = await openGallery(t);
  const gallery = global.fetch;
  let saved;
  global.fetch = async (url, options) => {
    if (url !== "/api/views") return gallery(url, options);
    if (!options?.body) return Response.json({ views: [] });
    saved = JSON.parse(options.body);
    return Response.json({ id: saved.id });
  };
  key("e");
  get("#views").click();
  assert.ok(!get("dialog[open]"));
  get("#view-name").value = "外拍";
  key("ArrowRight");
  assert.equal(get("#view-name").value, "外拍");
  get("#save-position").click();
  await until(() => get("#view-status").textContent.includes("续选"));
  assert.equal(saved.photo, items[1].photo);
});

test("save smart conditions, resume a portable identity on its page and explain a missing match", async t => {
  const { get, key, items } = await openGallery(t);
  const saved = [];
  let reason = null;
  global.fetch = async (url, options) => {
    if (url === "/api/views") {
      if (!options?.body) return Response.json({ views: saved });
      const view = JSON.parse(options.body);
      saved.unshift(view);
      return Response.json({ id: view.id });
    }
    const params = new URL(url, "https://127.0.0.1/").searchParams;
    const focus = params.has("focus");
    return Response.json({ online: true, count: 74, items: [items[1], items[0]], offset: 72,
      position: focus && !reason ? 1 : null, reason });
  };
  get("#theme").click();
  get("#views").click();
  await until(() => !get("#view-dialog").hidden);
  get("#view-text").value = "山";
  get("#view-order").value = "ascending";
  get("#view-name").value = "山野";
  get("#save-album").click();
  await until(() => saved.length && get("#view-dialog").hidden);
  assert.equal(saved[0].name, "山野");
  assert.equal(saved[0].search.include[0].text._0, "山");
  assert.equal(saved[0].order, "ascending");
  assert.equal(saved[0].photo, undefined);
  get("#frames button:nth-child(2)").click();
  get("#views").click();
  get("#save-position").click();
  await until(() => saved.length === 2 && get("#view-dialog").hidden);
  assert.equal(saved[0].photo, items[0].photo);
  assert.equal(saved[0].theme, undefined);
  key("ArrowLeft");
  get("#views").click();
  await until(() => get("#saved-list button"));
  get("#saved-list button").click();
  await until(() => get("#position").textContent === "74 / 74");
  assert.equal(get("#theme").getAttribute("aria-pressed"), "true");
  assert.match(get("#stage img").src, /1\/preview$/);
  reason = "filtered";
  get("#views").click();
  await until(() => get("#saved-list button"));
  get("#saved-list button").click();
  await until(() => get("#view-status").textContent.includes("不再符合"));
});

function compared() {
  return [...document.querySelectorAll("#comparison img")].map(image => image.alt);
}

test("lock one reference, skip it while reviewing candidates and unlock at the current photo", async t => {
  const edits = [];
  const { get, key } = await openGallery(t, edit => edits.push(edit));
  get("#frames button:nth-child(2)").click();
  assert.ok(get("#compare"));
  get("#compare").click();
  assert.deepEqual(compared(), ["B.JPG", "C.JPG"]);
  key("ArrowLeft");
  assert.deepEqual(compared(), ["B.JPG", "A.JPG"]);
  get('#frames button[title="C.JPG"]').click();
  assert.deepEqual(compared(), ["B.JPG", "C.JPG"]);
  get("#compare").click();
  assert.deepEqual(compared(), []);
  assert.equal(get("#stage img").alt, "C.JPG");
  key("ArrowLeft");
  assert.equal(get("#stage img").alt, "B.JPG");
  await tick();
  assert.deepEqual(edits, []);
});

test("full resolution applies to each pane and follows the candidate, independent retries and fit", async t => {
  const { get, key, window } = await openGallery(t);
  key("e");
  get("#compare").click();
  const paths = () => [...document.querySelectorAll("#comparison img")].map(image => new URL(image.src).pathname);
  assert.deepEqual(paths(), ["/api/photos/1/preview", "/api/photos/2/preview"]);
  key("z");
  assert.deepEqual(paths(), ["/api/photos/1/full", "/api/photos/2/full"]);
  key("ArrowRight");
  assert.deepEqual(paths(), ["/api/photos/1/full", "/api/photos/3/full"]);
  get("#comparison div:nth-child(2) img").dispatchEvent(new window.Event("error"));
  assert.match(get("#comparison").textContent, /原大.*重试/);
  get("#comparison button").click();
  assert.deepEqual(paths(), ["/api/photos/1/full", "/api/photos/3/full"]);
  key("z");
  assert.deepEqual(paths(), ["/api/photos/1/preview", "/api/photos/3/preview"]);
});

// happy-dom has no layout engine or image decoder. Supply only these browser measurements.
function sizeComparison(window) {
  for (const image of document.querySelectorAll("#comparison img")) {
    const view = image.parentNode;
    Object.defineProperties(view, { clientWidth: { value: 400 }, clientHeight: { value: 300 } });
    Object.defineProperties(image, { naturalWidth: { value: 4000 }, naturalHeight: { value: 3000 } });
    view.getBoundingClientRect = () => ({ left: 0, top: 0, width: 400, height: 300 });
    image.dispatchEvent(new window.Event("load"));
  }
}

test("double tap and pinch align the same detail, independent pan corrects framing, full retains it", async t => {
  const { get, key, window } = await openGallery(t);
  key("e");
  get("#compare").click();
  sizeComparison(window);
  const [a, b] = get("#comparison").children;
  const transforms = () => [...document.querySelectorAll("#comparison img")].map(img => img.style.transform);
  stroke(a, 300, 150);
  stroke(a, 300, 150);
  assert.deepEqual(transforms(), Array(2).fill("translate(-100px, 0px) scale(2)"));
  stroke(b, 200, 150, 80);
  assert.deepEqual(transforms(), Array(2).fill("translate(-20px, 0px) scale(2)"));
  assert.deepEqual(compared(), ["A.JPG", "B.JPG"]);
  get("#link-pan").click();
  stroke(b, 200, 150, -60);
  assert.deepEqual(transforms(), ["translate(-20px, 0px) scale(2)", "translate(-80px, 0px) scale(2)"]);
  get("#link-pan").click();
  key("z");
  sizeComparison(window);
  assert.deepEqual(transforms(), ["translate(-100px, 0px) scale(1)", "translate(-400px, 0px) scale(1)"]);
  pointer(a, "down", 150, 150);
  pointer(a, "down", 250, 150, 2);
  pointer(a, "move", 350, 150, 2);
  pointer(a, "up", 350, 150, 2);
  pointer(a, "up", 150, 150);
  assert.deepEqual(transforms(), ["translate(-150px, 0px) scale(2)", "translate(-750px, 0px) scale(2)"]);
});

test("large screen links four originals and leaves only the active candidate as a rating target", async t => {
  const catalog = Array.from("ABCDE", (name, i) => ({
    name, revision: String(i + 1), photo: name, files: [], rating: { stars: 0, base: [] }
  }));
  const writes = [];
  const { get, key, window } = await openGallery(t, async edit => {
    writes.push(edit.photo);
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } });
  }, undefined, catalog);
  key("e");
  get("#compare").click();
  assert.ok(get("#multi") && !get("#multi").hidden);
  get("#multi").click();
  assert.deepEqual(compared(), ["A", "B", "C", "D"]);
  key("z");
  sizeComparison(window);
  const pane = get("#comparison").lastElementChild;
  stroke(pane, 200, 150, 120, -40);
  for (const img of document.querySelectorAll("#comparison img")) {
    assert.match(img.src, /\/full$/);
    assert.equal(img.style.transform, "translate(120px, -40px) scale(1)");
  }
  key("ArrowRight");
  assert.deepEqual(compared(), ["A", "C", "D", "E"]);
  key("5");
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.deepEqual(writes, ["C"]);
  key("g");
  assert.equal(get("#viewer").hidden, true);
  assert.equal(document.querySelectorAll("#frames button").length, 5);
  assert.equal(get("#frames [aria-current]").title, "C");
});

test("the lock survives a page boundary, grid restores every frame, and selection limits comparisons", async t => {
  const catalog = Array.from({ length: 74 }, (_, i) => ({
    name: "P" + i, revision: String(i + 1), photo: "P" + i, files: [], rating: { stars: 0, base: [] }
  }));
  const { get, key } = await openGallery(t, undefined, undefined, catalog);
  get("#frames button:nth-child(71)").click();
  get("#compare").click();
  assert.deepEqual(compared(), ["P70", "P71"]);
  key("ArrowRight");
  await until(() => compared()[1] === "P72");
  assert.equal(compared()[0], "P70");
  key("ArrowLeft");
  await until(() => compared()[1] === "P71");
  key("g");
  assert.equal(document.querySelectorAll("#frames button").length, 72);
  const first = get("#frames button");
  pointer(first, "down", 40, 40);
  await new Promise(resolve => setTimeout(resolve, 560));
  pointer(first, "up", 40, 40);
  first.click(); // compatibility click following pointerup
  get("#frames button:nth-child(5)").click();
  get("#review").click();
  get("#compare").click();
  key("ArrowRight");
  assert.deepEqual(compared(), ["P0", "P4"]);
  get("#cancel-selection").click();
  assert.deepEqual(compared(), []);
  assert.equal(document.querySelectorAll("#frames button").length, 72);
});

test("locking a lone final frame finds the previous candidate and never pages onto the reference", async t => {
  const catalog = Array.from({ length: 73 }, (_, i) => ({
    name: "P" + i, revision: String(i + 1), photo: "P" + i, files: [], rating: { stars: 0, base: [] }
  }));
  const { get, key } = await openGallery(t, undefined, undefined, catalog);
  get("#next").click();
  await until(() => get("#frames button").title === "P72");
  key("e");
  get("#compare").click();
  await until(() => compared().length === 2);
  assert.deepEqual(compared(), ["P72", "P71"]);
  key("ArrowRight");
  await tick();
  assert.deepEqual(compared(), ["P72", "P71"]);
  get("#compare").click();
  key("ArrowRight");
  await until(() => get("#stage img").alt === "P72");
});

test("desktop wheel zoom follows the pointer in all panes and a new candidate inherits the framing", async t => {
  const { get, key, window } = await openGallery(t);
  key("e");
  get("#compare").click();
  sizeComparison(window);
  const wheel = new window.WheelEvent("wheel", { deltaY: -100 });
  // happy-dom's WheelEvent does not yet implement MouseEvent coordinates.
  Object.defineProperties(wheel, { clientX: { value: 240 }, clientY: { value: 150 } });
  get("#comparison div").dispatchEvent(wheel);
  const detail = get("#comparison img").style.transform;
  assert.match(detail, /translate\(-\d+px, 0px\) scale\(1\.\d+\)/);
  const second = get("#comparison div:nth-child(2)");
  assert.equal(second.querySelector("img").style.transform, detail);
  key("ArrowRight");
  const current = get("#comparison div:nth-child(2)");
  const image = current.querySelector("img");
  Object.defineProperties(current, { clientWidth: { value: 400 }, clientHeight: { value: 300 } });
  Object.defineProperties(image, { naturalWidth: { value: 2000 }, naturalHeight: { value: 1500 } });
  image.dispatchEvent(new window.Event("load"));
  assert.equal(image.style.transform, detail);
});

test("a late receipt in a saved date view preserves the next enlarged photo and tag draft", async t => {
  const reply = Promise.withResolvers();
  const { get, key } = await openGallery(t, async edit => {
    await reply.promise;
    return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] } });
  });
  const view = { id: crypto.randomUUID(), name: "当天", day: "261215", order: "descending",
    scope: "all", filter: 0, search: { any: false, include: [], exclude: [] } };
  const normal = global.fetch;
  let pages = 0;
  global.fetch = (url, options) => {
    if (url === "/api/views") return Response.json({ views: [view] });
    if (url.startsWith("/api/photos?")) pages++;
    return normal(url, options);
  };
  get("#views").click();
  await until(() => get("#saved-list button"));
  get("#saved-list button").click();
  await until(() => get("#view-status").textContent.includes("当天"));
  key("e");
  key("4");
  await until(() => get("#sync").textContent.includes("待同步"));
  key("ArrowRight");
  key("z");
  const image = get("#stage img");
  get("#organize").click();
  const draft = get("#mark-name");
  draft.value = "蓝";
  reply.resolve();
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.equal(pages, 1);
  assert.equal(get("#stage img") === image, true);
  assert.equal(get("#zoom").getAttribute("aria-pressed"), "true");
  assert.equal(draft.value, "蓝");
  assert.equal(document.activeElement === draft, true);
});

test("undo returns to the original scope after opening a smart album", async t => {
  const { get, key, items } = await openGallery(t);
  const view = { id: crypto.randomUUID(), name: "仅 B", order: "descending",
    scope: "all", filter: 0, search: { any: false, include: [], exclude: [] } };
  global.fetch = async (url, options) => {
    if (url === "/api/views") return Response.json({ views: [view] });
    if (url === "/api/ratings") {
      const edit = JSON.parse(options.body);
      return Response.json({ id: edit.id, status: "accepted", rating: { stars: edit.stars || 0, base: [edit.id] } });
    }
    const photos = url.includes("&view=") ? [items[1]] : items;
    return Response.json({ online: true, count: photos.length, items: photos });
  };
  get("#frames button").click();
  key("3");
  await until(() => get("#sync").textContent.includes("已保存"));
  get("#views").click();
  await until(() => get("#saved-list button"));
  get("#saved-list button").click();
  await until(() => get("#stage img").alt === "B.JPG");
  get("#undo").click();
  await until(() => get("#stage img").alt === "A.JPG");
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.equal(get("#view-status").textContent, "");
});

test("Gemma is the only profile for descriptions, similar photos and missing coverage", async t => {
  const {get,window,items} = await openGallery(t);
  const send = global.fetch, searches = [];
  global.fetch = async (url,options) => {
    if (url!=="/api/search") return send(url,options);
    const request = JSON.parse(options.body);
    searches.push(request);
    return Response.json({items:[items[1]],count:1,coverage:1,eligible:3,online:true,
      ...(request.profile===gemmaProfile && {profile:gemmaProfile})});
  };
  get("#filter").click();
  assert.ok(!get("#semantic-model"));
  assert.ok(!get("#quick-model"));
  assert.ok(!get("#analysis-module option[value=semantic]"));
  assert.deepEqual(searches,[]);
  get("#description").value = "云海";
  get("#search").click();
  await until(()=>get("#coverage").textContent.includes("1/3"));
  assert.equal(searches[0].query,"云海");
  assert.match(get("#coverage").textContent,/Gemma 2.*覆盖 1\/3.*未分析 2/);
  get("#description").value = "";
  get("#similar").click();
  await until(()=>searches.length===2 && get("#coverage").textContent);
  assert.equal(searches[1].reference,items[1].revision);
  get("#gaps").click();
  await until(()=>searches.length===3 && get("#coverage").textContent);
  assert.ok(searches[2].pending);
  assert.ok(searches.every(r=>r.profile===gemmaProfile));
});

for (const [module,profile] of [["gemma",undefined],["gemma",retiredProfile],["gemma",gemmaProfile.replace("-v1", "-v2")]]) {
  test("ranked search refuses a stale or incompatible response · "+module+" "+profile, async t => {
    const {get,window,items} = await openGallery(t);
    const searches = [];
    global.fetch = async (url,options) => {
      searches.push(JSON.parse(options.body));
      return Response.json({items:[items[1]],count:1,coverage:1,eligible:3,profile,online:true});
    };
    get("#description").value = "云海";
    get("#search").click();
    await until(()=>get("#message button") || get("#frames button"));
    assert.match(get("#message").textContent,/模型.*不匹配/);
    assert.equal(get("#coverage").textContent,"");
    assert.ok(!get("#frames button"));
    assert.equal(searches.length,1);
  });
}

test("semantic queries stay in the POST body, display gaps, and clear back to the library", async t => {
  const { get, items } = await openGallery(t);
  const normal = global.fetch;
  const sent = [];
  global.fetch = async (url, options) => {
    if (url !== "/api/search") return normal(url, options);
    assert.equal(options.method, "POST");
    sent.push(JSON.parse(options.body));
    return Response.json({ items: [items[1]], count: 1, coverage: 1, eligible: 3, online: true, profile: gemmaProfile });
  };
  get("#description").value = "红色画面";
  get("#search").click();
  await until(() => /覆盖 1\/3/.test(get("#coverage").textContent));
  assert.equal(sent[0].query, "红色画面");
  assert.match(get("#frames button").textContent, /B.JPG/);
  get("#gaps").click();
  await until(() => sent[1]?.pending === true);
  get("#reset-search").click();
  await until(() => document.querySelectorAll("#frames button").length === 3);
  assert.equal(get("#description").value, "");
});

test("edit parsed strict conditions before ranking and reuse them in a smart album", async t => {
  const { get, items } = await openGallery(t);
  const sent = [], saved = [];
  global.fetch = async (url, options) => {
    if (url === "/api/views") {
      if (!options.body) return Response.json({ views: [] });
      saved.push(JSON.parse(options.body));
      return Response.json({ id: saved.at(-1).id });
    }
    if (url === "/api/search") sent.push(JSON.parse(options.body));
    return Response.json({ items: [items[1]], count: 1, coverage: 1, eligible: 2, online: true });
  };
  get("#description").value = "2024年2月、四星以上、35至85mm、设备 Sony A7、排除路径 花絮、逆光仰拍";
  get("#search").click();
  assert.equal(get("#description").value, "逆光仰拍");
  const upper = get("#conditions div:nth-child(3) input[aria-label=上限]");
  assert.equal(upper.value, "85");
  upper.value = "70";
  get("#search").click();
  await until(() => sent.length);
  assert.equal(sent[0].query, "逆光仰拍");
  const expected = { any: false, include: [
    { day: { _0: "2024-02-01", _1: "2024-02-29" } }, { stars: { _0: 4 } },
    { focalLength: { _0: 35, _1: 70 } }, { camera: { _0: "Sony A7" } }
  ], exclude: [{ path: { _0: "花絮" } }] };
  assert.deepEqual(sent[0].conditions, expected);
  get("#views").click();
  get("#view-name").value = "外拍";
  get("#save-album").click();
  await until(() => saved.length);
  assert.deepEqual(saved[0].search, expected);
});

test("use the current revision as a reference, keeping strict filters", async t => {
  const { get, items } = await openGallery(t);
  const requests = [];
  global.fetch = async (url, options) => {
    requests.push(JSON.parse(options.body));
    return Response.json({ items: [items[1]], count: 1, coverage: 1, eligible: 2, online: true });
  };
  get("#description").value = "未评分，排除文件名 A";
  get("#search").click();
  get("#similar").click();
  await until(() => requests.length);
  assert.equal(requests[0].reference, items[0].revision);
  assert.deepEqual(requests[0].conditions, {
    any: false, exclude: [{ filename: { _0: "A" } }], include: [{ stars: { _0: 0, _1: 0 } }]
  });
});

test("Web never sends a pasted local file path", async t => {
  const { get, window } = await openGallery(t);
  const requests = [];
  global.fetch = async url => { requests.push(url); return Response.json({}); };
  const paste = new window.Event("paste", { cancelable: true });
  paste.clipboardData = { files: [], getData: () => "file:///private/excluded.png" };
  get("#description").dispatchEvent(paste);
  await tick();
  assert.match(get("#condition-note").textContent, /截图/);
  assert.deepEqual(requests, []);
});

test("invalid dates and mixed boolean groups cannot silently widen a strict search", async t => {
  const { get } = await openGallery(t);
  for (const input of ["2023年2月29日", "四星以上且设备 Sony 或 设备 Leica", "五星、排除"]) {
    get("#description").value = input;
    get("#search").click();
    assert.equal(get("#description").value, input);
    assert.equal(get("#conditions div"), null);
    assert.ok(get("#condition-note").textContent);
  }
});

test("the task inspector lets the photographer keep selecting and rating, then returns to photo info", async t => {
  const { get, key, items } = await openGallery(t, edit => Response.json({
    id: edit.id, status: "accepted", rating: { stars: edit.stars, base: [edit.id] }
  }));
  const gallery = global.fetch;
  global.fetch = async (url, options) => url === "/api/analysis" ?
    Response.json({ state: "disabled" }) : gallery(url, options);
  key("e");
  key("i");
  get("#analysis").click();
  await until(() => get("#analysis-rated-status").textContent.includes("未启用"));
  assert.ok(!get("dialog[open]"));
  assert.ok(get("#details").hidden);
  assert.ok(!get("#analysis-dialog").hidden);
  key("ArrowRight");
  key("4");
  await until(() => get("#sync").textContent.includes("已保存"));
  assert.equal(get("#frames [aria-current] small").textContent, "★★★★");
  assert.equal(get("#stage img").alt, items[1].name);
  assert.ok(!get("#frames").hidden && !get("footer").hidden);
  key("Escape");
  assert.ok(get("#analysis-dialog").hidden);
  assert.ok(!get("#details").hidden);
  assert.equal(get("#details h3").textContent, items[1].name);
});

test("a metadata-only NAS reports incomplete transfers, progress and retries without enabling analysis", async t => {
  const { get } = await openGallery(t);
  const ingest = { state: "scanning", checked: 16, interval: 90, lastSuccess: 1700000000,
    enqueue: "uninitialized",
    ready: 10, settling: 3, transferring: 2 };
  global.fetch = async () => Response.json({ state: "disabled", ingest });
  get("#analysis").click();
  get("#analysis-manage").click();
  await until(() => get("#analysis-status").textContent.includes("未启用"));
  const dialog = () => get("#analysis-dialog").textContent;
  assert.match(dialog(), /已检查 16 组/);
  assert.doesNotMatch(dialog(), /Large|SigLIP/);
  assert.match(dialog(), /上次成功.*就绪 10.*等待稳定 3.*传输中 2/);
  assert.ok(get("#analysis-controls").disabled);
  ingest.state = "offline";
  ingest.nextCheck = 1700000090;
  get("#analysis-refresh").click();
  await until(() => dialog().includes("重试时间"));
  assert.match(dialog(), /核对挂载/);
  assert.ok(dialog().includes(new Date(ingest.nextCheck * 1000).toLocaleString()));
  assert.doesNotMatch(dialog(), /已检查 16 组/);
});

test("the task inspector reports a scoped failure and retries only the visible page", async t => {
  const { get } = await openGallery(t, () => {});
  const calls = [];
  global.fetch = async (path, options) => {
    assert.equal(path, "/api/analysis");
    const input = JSON.parse(options.body);
    calls.push(input);
    if (input.action === "storage") return Response.json({ preview: 42, thumb: 100, backupBytes: null });
    return Response.json({ state: "ok", profile: gemmaProfile, total: 3, completed: 1,
      active: 0, held: 0, waiting: input.action === "retry" ? 2 : 1, samples: 1, secondsPerFrame: 2,
      focused: 0, vectorBytes: 4096, failed: [], failures: input.action === "retry" ? {} : { decode: 1 },
      nodes: [{ name: "机房 <b>", id: "123", backend: "cuda", extensions: ["jpg"], seen: 1,
                online: true, compatible: true, pressure: "game" },
              { name: "休眠", id: "456", backend: "mac", online: false, compatible: true, seen: 1 },
              { name: "旧版", id: "789", online: true, compatible: false, seen: 1 }],
      disk: 28,
      schedule: { mode: "balanced", start: 0, end: 0, node: null, paused: true, reason: "disk" } });
  };
  get("#analysis").click();
  get("#analysis-manage").click();
  await until(() => get("#analysis-dialog").textContent.includes("解码"));
  assert.match(get("#analysis-dialog").textContent, /机房 <b>/);
  assert.match(get("#analysis").textContent, /失败 1/);
  assert.match(get("#analysis-status").textContent, /暂停领取/);
  assert.match(get("#analysis-nodes").textContent, /在线.*全屏游戏/);
  assert.match(get("#analysis-nodes").textContent, /休眠.*离线/);
  assert.match(get("#analysis-nodes").textContent, /旧版.*不兼容/);
  assert.deepEqual(Array.from(get("#analysis-node").options, o => o.value), ["", "123"]);
  get("#analysis-scope").value = "page";
  get("#analysis-scope").dispatchEvent(new document.defaultView.Event("change"));
  await until(() => calls.some(c => c.action === "status" && c.revisions?.length === 3));
  await until(() => !get("#analysis-controls").disabled);
  get("#analysis-retry").click();
  await until(() => calls.some(c => c.action === "retry"));
  assert.deepEqual(calls.find(c => c.action === "retry").revisions, ["1","2","3"]);
  await until(() => !get("#analysis-dialog").textContent.includes("解码"));
});

test("edit pitch, multiple exact backgrounds and one subject together before running a strict search", async t => {
  const { get, items } = await openGallery(t);
  const sent = [];
  global.fetch = async (url, options) => {
    if (url === "/api/search") sent.push(JSON.parse(options.body));
    return Response.json({ items: [items[0]], count: 1, online: true });
  };
  get("#description").value = "机位：平拍、背景枫叶、背景月亮、模特甲、发色深蓝、服装颜色白、瞳色金、排除背景花朵";
  get("#search").click();
  assert.equal(get("#description").value, "");
  assert.equal(sent.length, 0);
  const pitch = get('#conditions select[aria-label="机位"]');
  assert.equal(pitch.value, "平拍");
  pitch.value = "仰拍";
  get("#conditions div:nth-child(2) input").value = "古塔";
  get("#search").click();
  await until(() => sent.length);
  assert.equal(sent[0].strictOnly, true);
  assert.deepEqual(sent[0].conditions, { include: [
    { pitch: { _0: "仰拍" } }, { background: { _0: "古塔" } }, { background: { _0: "月亮" } },
    { model: { _0: "甲" } }, { hair: { _0: "深蓝" } }, { clothing: { _0: "白" } }, { iris: { _0: "金" } },
  ], exclude: [{ background: { _0: "花朵" } }], any: false });
  get("#reset-search").click();
  assert.equal(get("#conditions div"), null);
});

test("a strict search keeps single view and lets the photographer remove one applied condition", async t => {
  const { get, items, key } = await openGallery(t);
  const requests = [];
  global.fetch = async (url, options) => {
    assert.equal(url, "/api/search");
    requests.push(JSON.parse(options.body));
    return Response.json({ online: true, count: 3, items });
  };
  key("e");
  key("ArrowRight");
  get("#description").value = "发色银、瞳色蓝";
  get("#search").click();
  assert.ok(!get("#semantic").hidden && !get("dialog[open]"));
  get("#search-save").click();
  assert.ok(!get("#semantic").hidden);
  assert.match(get("#condition-note").textContent, /先应用/);
  get("#search").click();
  await until(() => !get("#applied-search").hidden);
  assert.equal(get("#stage img").alt, "B.JPG");
  get('#applied-rules [aria-label="移除瞳色蓝"]').click();
  await until(() => requests.length === 2 && !get("#applied-search").hidden);
  assert.deepEqual(requests[1].conditions.include, [{ hair: { _0: "银" } }]);
  assert.equal(get("#stage img").alt, "B.JPG");
  assert.match(get("#applied-search").textContent, /同一人.*发色银/s);
  assert.doesNotMatch(get("#applied-search").textContent, /瞳色蓝/);
});

test("the applied scene summary changes only after the new rules are accepted", async t => {
  const { get, items } = await openGallery(t);
  const present = { present: true, base: [crypto.randomUUID()] };
  const item = { ...items[0], rating: { stars: 4, base: [crypto.randomUUID()] },
    marks: { "tag:机位：仰拍": present, "tag:背景：枫叶": present, "tag:背景：月亮": present } };
  global.fetch = async () => Response.json({ items: [item], count: 1, online: true });
  get("#description").value = "四星以上、85mm、机位仰拍、背景枫叶、背景月亮、模特甲、发色深蓝、服装颜色白、瞳色金、排除背景花朵";
  get("#search").click();
  assert.equal(get("#applied-search").hidden, true);
  get("#search").click();
  await until(() => !get("#applied-search").hidden);
  const summary = get("#applied-search").textContent;
  assert.match(summary, /全部.*4 星以上.*85 mm.*机位仰拍.*背景枫叶.*背景月亮/s);
  assert.match(summary, /同一人.*模特甲.*发色深蓝.*服装颜色白.*瞳色金.*排除.*背景花朵/s);
  get("#conditions div:nth-child(4) input").value = "晚霞";
  get("#any").click();
  assert.equal(get("#applied-search").textContent, summary);
  get("#search").click();
  await until(() => get("#applied-search").textContent.includes("任一"));
  assert.match(get("#applied-search").textContent, /背景晚霞/);
  assert.doesNotMatch(get("#applied-search").textContent, /同一人/);
  get("#reset-search").click();
  await until(() => get("#applied-search").hidden);
});

test("custom background names keep their exact width and internal conjunctions", async t => {
  const { get } = await openGallery(t);
  get("#description").value = "背景：Ａ座与花园或背景Ｂ座，排除背景：Ｃ座、逆光仰拍";
  get("#search").click();
  assert.equal(get("#description").value, "逆光仰拍");
  assert.equal(get("#any").checked, true);
  const names = [...document.querySelectorAll("#conditions div")].map(row => row.querySelector("input").value);
  assert.deepEqual(names, ["Ａ座与花园", "Ｂ座", "Ｃ座"]);
  get("#reset-search").click();
  get("#description").value = "机位仰拍或背景Ａ座与花园";
  get("#search").click();
  assert.equal(get("#conditions div:nth-child(2) input").value, "Ａ座与花园");
  get("#reset-search").click();
  get("#description").value = "机位仰拍并且背景枫叶并且背景月亮";
  get("#search").click();
  assert.equal(get("#description").value, "");
  assert.equal(document.querySelectorAll("#conditions div").length, 3);
});

test("invalid scene fields are never sent as a description or dropped from a strict search", async t => {
  const { get } = await openGallery(t);
  let requests = 0;
  global.fetch = async () => { requests++; throw Error(); };
  for (const text of ["机位", "机位：", "机位侧拍", "背景：", "背景" + "叶".repeat(78), "背景/tmp/private"]) {
    get("#description").value = text;
    get("#search").click();
    assert.equal(get("#description").value, text);
    assert.equal(get("#conditions div"), null);
    assert.match(get("#condition-note").textContent, /机位|背景/);
  }
  get("#description").value = "背景月亮";
  get("#search").click();
  get("#conditions input").value = "叶".repeat(78);
  get("#search").click();
  assert.match(get("#condition-note").textContent, /背景/);
  assert.equal(requests, 0);
});

test("the same subject needs every edited pose and color, even with human candidates", async t => {
  const { get, items } = await openGallery(t);
  const sent = [];
  global.fetch = async (url, options) => {
    if (url === "/api/search") sent.push(JSON.parse(options.body));
    return Response.json({ items: [items[0]], count: 1, online: true });
  };
  get("#description").value = "角色甘雨、姿势持剑、动作：举左手、发色蓝、排除姿势坐姿";
  get("#search").click();
  assert.equal(get("#description").value, "");
  const pose = get("#conditions div:nth-child(3) input");
  assert.equal(pose.value, "举左手");
  pose.value = "举右手";
  get("#candidates").click();
  get("#search").click();
  await until(() => sent.length && !get("#applied-search").hidden);
  assert.equal(sent[0].strictOnly, true);
  assert.deepEqual(sent[0].conditions, { include: [
    { character: { _0: "甘雨" } }, { pose: { _0: "持剑" } }, { pose: { _0: "举右手" } }, { hair: { _0: "蓝" } }
  ], exclude: [{ pose: { _0: "坐姿" } }], any: false, candidates: true });
  assert.match(get("#applied-search").textContent, /同一人.*角色甘雨.*姿势持剑.*姿势举右手.*发色蓝.*排除.*姿势坐姿/s);
});

test("a live pose search clears candidate attribution when another device confirms the character", async t => {
  const { get, items, sockets, version } = await liveGallery(t);
  global.fetch = async () => {
    const item = { ...items[0] };
    if (!version().people) item.evidence = ["人工候选 · Web · 角色 甘雨"];
    return Response.json({ items: [item], count: 1, online: true, version: version() });
  };
  get("#description").value = "角色甘雨、姿势持剑";
  get("#search").click();
  get("#candidates").click();
  get("#search").click();
  await until(() => get("#frames button")?.title.includes("人工候选"));
  sockets[0].notify({ people: "1" });
  await until(() => get("#frames button")?.title === "A.JPG");
  assert.equal(get("#frames button span").textContent, "A.JPG");
});

test("a uniquely named character makes a short action editable without treating light as strict", async t => {
  const { get, items } = await openGallery(t);
  const sent = [];
  global.fetch = async (url, options) => {
    if (url === "/api/people/characters") return Response.json({ characters: [["鱼", "甘雨", "小蓝"], ["鸟", "小蓝"]] });
    if (url === "/api/search") sent.push(JSON.parse(options.body));
    return Response.json({ items: [items[0]], count: 1, online: true });
  };
  get("#description").value = "四星以上、85mm、逆光仰拍、持剑的甘雨";
  get("#search").click();
  await until(() => document.querySelectorAll("#conditions div").length > 0);
  assert.equal(get("#description").value, "逆光");
  assert.equal(get('#conditions select[aria-label="机位"]').value, "仰拍");
  assert.equal(get("#conditions div:nth-child(4) input").value, "持剑");
  assert.equal(get("#conditions div:nth-child(5) input").value, "甘雨");
  assert.equal(sent.length, 0);
  get("#search").click();
  await until(() => sent.length);
  assert.equal(sent[0].query, "逆光");
  assert.deepEqual(sent[0].conditions, { any: false, include: [
    { stars: { _0: 4 } }, { focalLength: { _0: 85, _1: 85 } }, { pitch: { _0: "仰拍" } },
    { pose: { _0: "持剑" } }, { character: { _0: "甘雨" } }
  ], exclude: [] });
  for (const [phrase, remainder, count] of [
    ["侧光俯拍、扶帽的鸟", "侧光", 4],
    ["逆光仰拍、持剑的少女", "逆光仰拍、持剑的少女", 1],
    ["逆光仰拍、持剑的小蓝", "逆光仰拍、持剑的小蓝", 1],
    ["逆光仰拍、远处的甘雨", "逆光仰拍、远处的甘雨", 1],
    ["雨幕中持剑的甘雨在奔跑", "雨幕中持剑的甘雨在奔跑", 1]
  ]) {
    get("#reset-search").click();
    get("#description").value = "四星以上、" + phrase;
    get("#search").click();
    await until(() => document.querySelectorAll("#conditions div").length > 0);
    assert.equal(get("#description").value, remainder);
    assert.equal(document.querySelectorAll("#conditions div").length, count);
  }
});

test("pose filters keep exact tag names and reject malformed parsed and edited tags", async t => {
  const { get } = await openGallery(t);
  const sent = [];
  global.fetch = async (url, options) => { sent.push(url); throw Error(); };
  for (const text of ["姿势", "动作：", "姿势：/Users/private", "排除动作" + "举".repeat(41)]) {
    get("#description").value = text;
    get("#search").click();
    assert.equal(document.querySelectorAll("#conditions div").length, 0);
    assert.match(get("#condition-note").textContent, /姿势/);
  }
  get("#description").value = "动作：Ａ与Ｂ或姿势举手、排除姿势坐姿";
  get("#search").click();
  assert.equal(get("#any").checked, true);
  assert.deepEqual([...document.querySelectorAll("#conditions div")].map(row => row.querySelector("input").value),
    ["Ａ与Ｂ", "举手", "坐姿"]);
  for (const tag of ["", "举左手，举右手", "站姿、持剑", "持剑".repeat(21), "../private"]) {
    get("#conditions input").value = tag;
    get("#search").click();
    assert.match(get("#condition-note").textContent, /姿势/);
  }
  assert.deepEqual(sent, []);
});

test("keep appearance colors separate from a costume in editable person filters", async t => {
  const { get, items } = await openGallery(t);
  const sent = [];
  global.fetch = async (_, options) => {
    sent.push(JSON.parse(options.body));
    return Response.json({ items: [items[0]], count: 1, online: true });
  };
  get("#description").value = "模特乙、服装银、发色银、服装颜色白、瞳色金、排除衣色黑";
  get("#search").click();
  const fields = [...document.querySelectorAll("#conditions select")].map(option => option.value);
  assert.deepEqual(fields, ["model", "costume", "hair", "clothing", "iris", "clothing"]);
  get("#conditions div:nth-child(5) input").value = "蓝";
  get("#search").click();
  await until(() => sent.length);
  assert.deepEqual(sent[0].conditions, { include: [
    { model: { _0: "乙" } }, { costume: { _0: "银" } }, { hair: { _0: "银" } },
    { clothing: { _0: "白" } }, { iris: { _0: "蓝" } }
  ], exclude: [{ clothing: { _0: "黑" } }], any: false });
});

test("edit aliases, opt into tentative person matches and read the source on the hit", async t => {
  const { get, items } = await openGallery(t);
  const sent = [];
  global.fetch = async (url, options) => {
    sent.push(JSON.parse(options.body));
    return Response.json({ items: [{ ...items[0], evidence: ["人工候选 · Web · 服装 羽"] }], count: 1, online: true });
  };
  get("#description").value = "模特乙、服装银";
  get("#search").click();
  assert.equal(get("#conditions select").value, "model");
  assert.equal(get("#candidates").checked, false);
  get("#conditions div:nth-child(2) input").value = "羽";
  get("#candidates").click();
  get("#search").click();
  await until(() => /人工候选 · Web · 服装 羽/.test(get("#frames button")?.textContent || ""));
  assert.deepEqual(sent[0].conditions, { include: [{ model: { _0: "乙" } }, { costume: { _0: "羽" } }],
    exclude: [], any: false, candidates: true });
});

test("review one failed NAS frame and retry its revision, then refresh the original scope", async t => {
  const { get } = await openGallery(t);
  const calls = [];
  let retried = false;
  global.fetch = async (_, options) => {
    const request = JSON.parse(options.body);
    if (request.action === "rated") return Response.json({state:"disabled"});
    calls.push(request);
    if (request.action === "retry") retried = true;
    const failed = { revision: "21", location: "合照/<b>.jpg", frame: "abc", reason: "digest" };
    return Response.json({ state: "ok", profile: gemmaProfile, total: 3, completed: 1,
      active: 0, held: 0, waiting: retried ? 2 : 1, samples: 0, focused: 0, vectorBytes: 4096,
      failed: retried ? [] : [failed], failures: retried ? {} : { digest: 1 }, nodes: [],
      schedule: { mode: "balanced", start: 0, end: 0, node: null, paused: false } });
  };
  get("#analysis").click();
  get("#analysis-manage").click();
  await until(() => get("#analysis-dialog").textContent.includes("摘要不符"));
  assert.match(get("#analysis-dialog").textContent, /合照\/<b>\.jpg/);
  assert.equal(get("#analysis-dialog b"), null);
  get("#analysis-failed button").click();
  await until(() => get("#analysis-failed img"));
  assert.match(get("#analysis-failed img").src, /\/21\/preview$/);
  get("#analysis-failed button:last-of-type").click();
  await until(() => calls.length === 3);
  assert.deepEqual(calls[1], { module: "gemma", action: "retry", revisions: ["21"], profile: gemmaProfile });
  assert.equal(calls[2].folder, ".");
  await until(() => !get("#analysis-dialog").textContent.includes("合照/"));
});

test("tap each face on the fitted pair to compare different positions at original resolution", async t => {
  const { get, key, window } = await openGallery(t);
  key("e");
  get("#compare").click();
  sizeComparison(window);
  const [a, b] = get("#comparison").children;
  get("#place-face").click();
  stroke(a, 100, 90);
  stroke(b, 300, 120);
  sizeComparison(window);
  assert.match(a.querySelector("img").src, /1\/full$/);
  assert.match(b.querySelector("img").src, /2\/full$/);
  assert.equal(a.querySelector("img").style.transform, "translate(1000px, 600px) scale(1)");
  assert.equal(b.querySelector("img").style.transform, "translate(-1000px, 300px) scale(1)");
  get("#place-eyes").click();
  stroke(a, 200, 100);
  stroke(b, 200, 100);
  assert.equal(a.querySelector("img").style.transform, "translate(2000px, 1300px) scale(2)");
  get("#place-face").click();
  assert.equal(a.querySelector("img").style.transform, "translate(1000px, 600px) scale(1)");
  assert.equal(b.querySelector("img").style.transform, "translate(-1000px, 300px) scale(1)");
});

test("switch manually paired people, re-center their eyes and discard marks on a new revision", async t => {
  const { get, key, window } = await openGallery(t);
  key("e");
  get("#compare").click();
  sizeComparison(window);
  const [a, b] = get("#comparison").children;
  get("#place-eyes").click();
  stroke(a, 100, 90);
  stroke(b, 300, 120);
  sizeComparison(window);
  const positions = () => [...document.querySelectorAll("#comparison img")].map(img => img.style.transform);
  assert.deepEqual(positions(), ["translate(2000px, 1200px) scale(2)", "translate(-2000px, 600px) scale(2)"]);
  const choose = value => {
    get("#compare-person").value = value;
    get("#compare-person").dispatchEvent(new window.Event("change"));
  };
  choose("new");
  sizeComparison(window);
  assert.deepEqual(positions(), Array(2).fill("translate(0px, 0px) scale(1)"));
  get("#place-face").click();
  stroke(a, 300, 150);
  stroke(b, 100, 150);
  sizeComparison(window);
  assert.deepEqual(positions(), ["translate(-1000px, 0px) scale(1)", "translate(1000px, 0px) scale(1)"]);
  choose("1");
  assert.deepEqual(positions(), ["translate(2000px, 1200px) scale(2)", "translate(-2000px, 600px) scale(2)"]);
  key("ArrowRight");
  sizeComparison(window);
  assert.deepEqual(positions(), ["translate(2000px, 1200px) scale(2)", "translate(0px, 0px) scale(2)"]);
});

test("parsed unrated condition hides pending stars and undo returns to the same photo after refresh", async t => {
  const { get, key, items } = await openGallery(t);
  const pending = Promise.withResolvers();
  global.fetch = async (url, options) => {
    if (url === "/api/ratings") {
      const edit = JSON.parse(options.body);
      await pending.promise;
      const item = items.find(i => i.photo === edit.photo);
      item.rating = { stars: edit.stars ?? 0, base: [edit.id] };
      return Response.json({ id: edit.id, status: "accepted", rating: item.rating });
    }
    const rows = items.filter(i => !i.rating.stars);
    return Response.json({ items: rows, count: rows.length, online: true });
  };
  get("#description").value = "未评分";
  get("#search").click();
  get("#search").click();
  await until(() => get("#frames button"));
  key("e");
  key("5");
  const visible = () => get("#stage img:not([hidden])")?.alt;
  await until(() => visible() === "B.JPG");
  key("z");
  const enlarged = get("#stage img");
  pending.resolve();
  await until(() => get("#total").textContent === "2 组");
  assert.equal(get("#stage img") === enlarged, true);
  assert.equal(get("#zoom").getAttribute("aria-pressed"), "true");
  get("#undo").click();
  await until(() => visible() === "A.JPG" && get("#total").textContent === "3 组");
});

test("unrated strict page refills its final slot without skipping the first item of the next page", async t => {
  const catalog = Array.from({length: 78}, (_, i) => ({
    name: "photo" + i, revision: String(i + 1), files: [], photo: String(i), rating: { stars: 0, base: [] }
  }));
  const { get, key } = await openGallery(t, undefined, undefined, catalog);
  global.fetch = async (url, options) => {
    const data = JSON.parse(options.body);
    if (url === "/api/ratings") {
      const item = catalog.find(i => i.photo === data.photo);
      item.rating = { stars: data.stars, base: [data.id] };
      return Response.json({ id: data.id, status: "accepted", rating: item.rating });
    }
    const rows = catalog.filter(i => !i.rating.stars);
    return Response.json({ items: rows.slice(data.offset,data.offset+72), count: rows.length, online: true });
  };
  get("#description").value = "未评分";
  get("#search").click();
  get("#search").click();
  await until(() => get("#frames button"));
  get("#frames button:last-child").click();
  key("5");
  await until(() => get("#total").textContent === "77 组");
  assert.equal(get("#stage img:not([hidden])")?.alt, "photo72");
});

test("choosing a different enlarged frame supersedes a pending last-slot refill", async t => {
  const catalog = Array.from({ length: 73 }, (_, i) => ({
    name: "photo" + i, revision: String(i + 1), files: [], photo: String(i), rating: { stars: 0, base: [] }
  }));
  const { get, key } = await openGallery(t, undefined, undefined, catalog);
  const reply = Promise.withResolvers();
  global.fetch = async (url, options) => {
    const data = JSON.parse(options.body);
    if (url === "/api/ratings") {
      await reply.promise;
      const item = catalog.find(i => i.photo === data.photo);
      item.rating = { stars: data.stars, base: [data.id] };
      return Response.json({ id: data.id, status: "accepted", rating: item.rating });
    }
    const rows = catalog.filter(i => !i.rating.stars);
    return Response.json({ items: rows.slice(data.offset, data.offset + 72), count: rows.length, online: true });
  };
  get("#description").value = "未评分";
  get("#search").click();
  get("#search").click();
  await tick();
  get("#frames button:last-child").click();
  key("5");
  await until(() => get("#frames").children.length === 71);
  get("#frames button").click();
  key("z");
  const enlarged = get("#stage img");
  reply.resolve();
  await until(() => get("#total").textContent === "72 组");
  assert.equal(get("#stage img") === enlarged, true);
  assert.equal(get("#stage img").alt, "photo0");
});

test("a gaming GPU keeps its preference while another node shows input progress", async t => {
  const { get } = await openGallery(t);
  global.fetch = async () => Response.json({ state: "ok", profile: gemmaProfile, total: 1, completed: 0,
    active: 1, held: 0, waiting: 0, samples: 0, focused: 0, vectorBytes: 0, failed: [], failures: {},
    nodes: [{ name: "GPU", id: "123", online: true, compatible: true, pressure: "game", active: 0, completed: 0 },
            { name: "Mac", id: "456", online: true, compatible: true, active: 1, completed: 0,
              transferred: 2097152, inputBytes: 3145728 }],
    schedule: { mode: "balanced", start: 0, end: 0, node: "123", paused: false } });
  get("#analysis").click();
  get("#analysis-manage").click();
  await until(() => get("#analysis-node").value === "123");
  assert.match(get("#analysis-nodes").textContent, /Mac.*2\.0 MiB \/ 3\.0 MiB/);
  assert.match(get("#analysis-status").textContent, /GPU.*暂时自动调度/);
});

test("pause and sample retain the preferred node across loss of heartbeat until explicitly cleared", async t => {
  const { get } = await openGallery(t);
  let online = true;
  const calls = [];
  global.fetch = async (_, options) => {
    const data = JSON.parse(options.body);
    if (data.action === "configure") calls.push(data);
    return Response.json({ state: "ok", profile: gemmaProfile, total: 0, completed: 0,
      active: 0, held: 0, waiting: 0, samples: 0, focused: 0, vectorBytes: 0, failed: [], failures: {},
      nodes: [{ name: "Mac", id: "123", online, compatible: true }],
      schedule: { mode: data.mode || "balanced", start: 0, end: 0, node: "123" } });
  };
  get("#analysis").click();
  get("#analysis-manage").click();
  await until(() => get("#analysis-node").value === "123");
  online = false;
  get("#analysis-mode").value = "paused";
  get("#analysis-save").click();
  await until(() => calls.length && !get("#analysis-controls").disabled);
  assert.equal(calls[0].mode, "paused");
  assert.ok(!("node" in calls[0]));
  assert.match(get("#analysis-status").textContent, /暂时自动调度/);
  get("#analysis-sample").click();
  await until(() => calls.length === 2 && !get("#analysis-controls").disabled);
  assert.equal(calls[1].sample, 20);
  assert.ok(!("node" in calls[1]));
  get("#analysis-node").value = "";
  get("#analysis-save").click();
  await until(() => calls.length === 3);
  assert.equal(calls[2].node, null);
});

function analysisStatus(fields = {}) {
  return { state: "ok", profile: gemmaProfile, policy: "4", total: 1, completed: 1, active: 0,
    held: 0, waiting: 0, samples: 0, focused: 0, vectorBytes: 4096, failed: [], failures: {}, nodes: [],
    schedule: { mode: "paused", start: 0, end: 0, paused: true, reason: "manual" }, ...fields };
}

const macNode = "10000000-0000-4000-8000-000000000001";
const winNode = "20000000-0000-4000-8000-000000000002";
const samProfile = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4";
const faceProfile = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2";
function ratedStatus(fields = {}) {
  const mac = {id:macNode,name:"选片 <Mac>",online:true,pressure:"editing",active:0,compatible:true};
  const pc = {id:winNode,name:"工作站",online:true,pressure:"",active:1,compatible:true};
  return {state:"ok",policy:"7.3",paused:false,rated:8,modules:[
    {module:"pose",enabled:true,total:7,completed:3,waiting:1,active:1,held:1,failed:1,workers:[mac,pc]},
    {module:"gemma",enabled:true,total:7,completed:2,waiting:5,active:0,held:0,failed:0,
      workers:[{...mac,pressure:"manual"},{...pc,online:false,active:0,pressure:null}]},
    {module:"face",enabled:true,total:7,completed:7,waiting:0,active:0,held:0,failed:0,workers:[]}
  ],...fields};
}
test("the task overview counts rated photos once and separates model progress and actual workers", async t => {
  const {get} = await openGallery(t);
  const calls = [];
  global.fetch = async (url,options) => {
    assert.equal(url,"/api/analysis");
    calls.push(JSON.parse(options.body));
    return Response.json(ratedStatus());
  };
  get("#analysis").click();
  await tick();
  assert.deepEqual(calls,[{action:"rated"}]);
  assert.equal(get("#analysis-count").textContent,"8");
  assert.ok(get("#analysis-module").closest("[hidden]"));
  const rows = [...document.querySelectorAll("#analysis-modules > li")];
  assert.equal(rows.length,3);
  assert.match(rows[0].textContent,/SAM 白模.*完成 3 \/ 7.*等待 1.*处理中 1.*失败 1.*搁置 1/);
  assert.equal(rows[0].querySelector("progress").max,7);
  assert.equal(rows[0].querySelector("progress").value,3);
  assert.match(rows[0].textContent,/工作站.*处理中 1/);
  assert.match(rows[0].textContent,/选片 <Mac>.*忙碌.*选片中/);
  assert.equal(rows[0].querySelector("mac"),null);
  assert.match(rows[1].textContent,/Gemma 2 · 560.*完成 2 \/ 7.*手动暂停.*工作站.*离线/);
  assert.match(rows[2].textContent,/人脸识别.*完成 7 \/ 7/);
  assert.match(get("#analysis-rated").textContent,/候选.*不自动/);
  assert.doesNotMatch(get("#analysis-rated").textContent,/Large/);
});

test("background tasks summarize queues, group workers and join page details by revision without submitting work", async t => {
  const {get} = await openGallery(t);
  const calls = [];
  global.fetch = async (url,options) => {
    assert.equal(url,"/api/analysis");
    const data = JSON.parse(options.body);
    calls.push(data);
    if (data.action === "rated") return Response.json(ratedStatus());
    const profile = {pose:samProfile,gemma:gemmaProfile,face:faceProfile}[data.module];
    if (!data.revisions) return Response.json(analysisStatus({profile,failures:{read:1},
      failed:[{location:"相册/测试",reason:"read"}]}));
    const tasks = data.revisions.map((revision,i)=>({revision,state:i ? "waiting" : "completed"})).reverse();
    return Response.json(analysisStatus({profile,dispatchProfile:profile,dispatchNodes:[],tasks,eligible:3}));
  };
  get("#analysis").click();
  await until(()=>get("#analysis-totals strong"));
  assert.match(get("#analysis-totals").textContent,/1运行6等待1暂停1待处理12完成/);
  get("#analysis-workers").click();
  assert.equal(document.querySelectorAll("#analysis-focus article").length,2);
  assert.match(get("#analysis-focus").textContent,/选片 <Mac>.*选片中/);
  get("#analysis-issues").click();
  await until(()=>get("#analysis-focus").textContent.includes("读取失败"));
  get("#analysis-matrix").click();
  await until(()=>get("#analysis-focus table"));
  const rows = [...document.querySelectorAll("#analysis-focus tbody tr")];
  assert.equal(rows.length,3);
  assert.equal(rows[0].textContent,"A.JPG已完成已完成已完成");
  assert.match(rows[1].textContent,/B.JPG等待领取/);
  assert.ok(calls.every(call=>["rated","status"].includes(call.action)));
  get("#analysis-auto").click();
  assert.ok(get("#analysis-focus").hidden && !get("#analysis-queues").hidden);
});

test("rated results distinguish missing meshes from unfinished work without guessing face misses", async t => {
  const {get} = await openGallery(t);
  const report = ratedStatus();
  report.modules[0].outputs = 0;
  report.modules[2].outputs = 5;
  global.fetch = async () => Response.json(report);
  get("#analysis").click();
  await tick();
  const rows = [...document.querySelectorAll("#analysis-modules > li")];
  assert.match(rows[0].textContent,/处理完成 3 \/ 7.*有网格 0 张 · 未生成 3 张/);
  assert.match(rows[2].textContent,/处理完成 7 \/ 7.*已有人脸结果 5 张/);
  assert.doesNotMatch(rows[2].textContent,/未检出/);
  report.modules[0].outputs = 4;
  delete report.modules[2].outputs;
  get("#analysis-refresh").click();
  await tick();
  assert.doesNotMatch(get("#analysis-modules").textContent,/网格|未生成|已有人脸结果/);
});

test("early dispatch snapshots a single waiting module or all without resuming paused jobs", async t => {
  const {get} = await openGallery(t);
  const changes = [];
  global.fetch = async (_,options) => {
    const body = JSON.parse(options.body);
    if (body.action === "rated") return Response.json(ratedStatus({selectionWait:95}));
    changes.push(body);
    return Response.json({state:"ok",changed:1});
  };
  get("#analysis").click();
  await tick();
  get("#analysis-modules button").click();
  await tick();
  get("#analysis-early").click();
  await tick();
  assert.deepEqual(changes,[{action:"early",module:"pose"},{action:"early",module:"all"}]);
  assert.match(get("#analysis-rated-status").textContent,/提前执行.*1/);
});

test("independent Gemma backfill pause leaves the rated and manual queues available", async t => {
  const {get} = await openGallery(t);
  const calls = [];
  global.fetch = async (_, options) => {
    calls.push(JSON.parse(options.body));
    return Response.json(ratedStatus({backfillPaused:calls.length === 2,policy:"7."+calls.length}));
  };
  get("#analysis").click();
  await tick();
  const button = get("#analysis-backfill");
  assert.equal(button.textContent,"暂停全库语义补齐");
  button.click();
  await tick();
  assert.equal(button.textContent,"继续全库语义补齐");
  assert.equal(get("#analysis-pause").textContent,"暂停全部");
  button.click();
  await tick();
  assert.deepEqual(calls.slice(1), [{action:"rated",policy:"7.1",backfillPaused:true},
                                   {action:"rated",policy:"7.2",backfillPaused:false}]);
});

test("pausing all jobs is one click and continuing uses the confirmed policy without resubmitting work", async t => {
  const {get,window} = await openGallery(t);
  const calls = [], receipt = Promise.withResolvers();
  window.confirm = () => assert.fail("pause and resume must not ask twice");
  global.fetch = async (_,options) => {
    const data = JSON.parse(options.body);
    calls.push(data);
    if (data.paused === true) return receipt.promise;
    return Response.json(ratedStatus({policy:calls.length > 1 ? "7.5" : "7.3"}));
  };
  get("#analysis").click();
  await tick();
  const toggle = get("#analysis-pause");
  assert.equal(toggle.textContent,"暂停全部");
  toggle.click();
  toggle.click();
  get("#analysis-refresh").click();
  assert.ok(toggle.disabled);
  assert.deepEqual(calls,[{action:"rated"},{action:"rated",paused:true,policy:"7.3"}]);
  receipt.resolve(Response.json(ratedStatus({paused:true,policy:"7.4"})));
  await until(()=>!toggle.disabled);
  assert.equal(toggle.textContent,"继续全部");
  assert.match(get("#analysis-rated").textContent,/已暂停.*当前.*完成.*不重跑/s);
  assert.match(get("#analysis-modules").textContent,/工作站.*处理中 1/);
  assert.match(get("#task-count").textContent,/暂停/);
  toggle.click();
  await until(()=>!toggle.disabled);
  assert.deepEqual(calls.slice(2),[{action:"rated",policy:"7.4",paused:false}]);
  assert.equal(toggle.textContent,"暂停全部");
  assert.doesNotMatch(get("#task-count").textContent,/暂停/);
});

test("a stale global pause refreshes once and never overwrites a concurrent choice", async t => {
  const {get} = await openGallery(t);
  const calls = [];
  global.fetch = async (_,options) => {
    const data = JSON.parse(options.body);
    calls.push(data);
    return Response.json("paused" in data ? {state:"stale"} :
      ratedStatus(calls.length===1 ? {} : {policy:"7.5",paused:true}));
  };
  get("#analysis").click();
  await tick();
  const button = get("#analysis-pause");
  button.click();
  await tick();
  assert.deepEqual(calls,[{action:"rated"},{action:"rated",paused:true,policy:"7.3"},{action:"rated"}]);
  assert.match(get("#analysis-rated-status").textContent,/变化.*未.*修改/);
  assert.equal(button.textContent,"继续全部");
  assert.ok(!button.disabled);
});

test("disabled, unavailable or unverifiable automatic jobs cannot reuse a prior pause policy", async t => {
  const {get} = await openGallery(t);
  const calls = [];
  let reply = ratedStatus();
  global.fetch = async (_,options) => {
    calls.push(JSON.parse(options.body));
    if (reply === null) throw new TypeError();
    return Response.json(reply);
  };
  get("#analysis").click();
  await tick();
  const button = get("#analysis-pause");
  assert.ok(!button.disabled);
  for (const [response,hint] of [
    [{state:"offline"},/离线/], [{state:"disabled"},/未启用/], [{state:"invalid"},/核对/],
    [ratedStatus({policy:""}),/核对/], [ratedStatus({modules:[]}),/核对/],
    [ratedStatus({rated:-1}),/核对/], [null,/刷新/]
  ]) {
    reply=response;
    get("#analysis-refresh").click();
    await tick();
    assert.match(get("#analysis-rated-status").textContent,hint);
    assert.ok(button.disabled && get("#analysis-summary").hidden);
    assert.equal(get("#task-count").textContent,"");
    button.click();
  }
  reply=ratedStatus({rated:0,modules:ratedStatus().modules.map(row=>({module:row.module,
    enabled:row.module!=="face",total:0,completed:0,active:0,held:0,failed:0,waiting:0,workers:[]}))});
  get("#analysis-refresh").click();
  await tick();
  assert.ok(calls.every(c=>!("paused" in c)));
  assert.match(get("#analysis-modules").textContent,/人脸识别未启用/);
  assert.equal(get("#analysis-count").textContent,"0");
  assert.ok(!button.disabled);
});

test("the rated overview polls only while visible and a slow poll cannot undo a pause", async t => {
  const {get,window} = await openGallery(t);
  const timers = new Map(), calls = [];
  const original = window.setTimeout.bind(window), clear = window.clearTimeout.bind(window);
  window.setTimeout = (fn,ms,...args)=>{
    if (ms < 3000 || !ms) return original(fn,ms,...args);
    timers.set(fn,()=>{timers.delete(fn);fn(...args);});
    return fn;
  };
  window.clearTimeout = id=>{ if (!timers.delete(id)) clear(id); };
  const slow=Promise.withResolvers();
  global.fetch = async (_,options)=>{
    calls.push(options);
    if (calls.length===2) return slow.promise;
    return Response.json(ratedStatus(calls.length===3 ? {paused:true,policy:"7.4"} : {}));
  };
  get("#analysis").click();
  await tick();
  assert.equal(timers.size,1);
  [...timers.values()][0]();
  assert.equal(timers.size,0);
  get("#analysis-pause").click();
  await tick();
  assert.ok(calls[1].signal.aborted);
  slow.resolve(Response.json(ratedStatus()));
  await tick();
  assert.equal(get("#analysis-pause").textContent,"继续全部");
  assert.equal(timers.size,1);
  const hide = hidden=>{
    Object.defineProperty(document,"hidden",{value:hidden,configurable:true});
    document.dispatchEvent(new window.Event("visibilitychange"));
  };
  hide(true);
  assert.equal(timers.size,0);
  assert.ok(get("#analysis-pause").disabled);
  hide(false);
  await tick();
  assert.equal(get("#analysis-pause").textContent,"暂停全部");
  assert.equal(calls.length,4);
  get("#analysis-close").click();
  assert.equal(timers.size,0);
  hide(true);
  hide(false);
  await tick();
  assert.equal(calls.length,4);
});

test("losing the network invalidates a pending global change until an online read succeeds", async t => {
  const {get,window} = await openGallery(t);
  const change = Promise.withResolvers(), calls=[];
  global.fetch = async (_,options)=>{
    const data = JSON.parse(options.body);
    calls.push(data);
    return "paused" in data ? change.promise : Response.json(ratedStatus());
  };
  get("#analysis").click();
  await tick();
  get("#analysis-pause").click();
  window.dispatchEvent(new window.Event("offline"));
  change.resolve(Response.json(ratedStatus({paused:true,policy:"7.4"})));
  await tick();
  assert.match(get("#analysis-rated-status").textContent,/离线/);
  assert.ok(get("#analysis-summary").hidden && get("#analysis-pause").disabled);
  get("#analysis-refresh").click();
  assert.equal(calls.length,2);
  window.dispatchEvent(new window.Event("online"));
  await tick();
  assert.deepEqual(calls.slice(2),[{action:"rated"}]);
  assert.ok(!get("#analysis-pause").disabled);
  assert.equal(get("#analysis-pause").textContent,"暂停全部");
});

test("manual management starts on an enabled model and a slow status never traps the user there", async t => {
  const {get}=await openGallery(t);
  const manual=Promise.withResolvers(), calls=[];
  global.fetch=async (_,options)=>{
    const body=JSON.parse(options.body);
    calls.push(body);
    const status=ratedStatus();
    status.modules[0]={module:"pose",enabled:false,total:0,waiting:0,active:0,completed:0,held:0,failed:0,workers:[]};
    return body.action==="rated" ? Response.json(status) : manual.promise;
  };
  get("#analysis").click();
  await tick();
  get("#analysis-manage").click();
  assert.deepEqual(calls.at(-1),{action:"status",module:"gemma",folder:"."});
  get("#analysis-auto").click();
  manual.resolve(Response.json(analysisStatus({profile:gemmaProfile})));
  await tick();
  assert.deepEqual(calls.slice(2),[{action:"rated"}]);
  assert.ok(get("#analysis-manual").hidden && !get("#analysis-summary").hidden);
  assert.ok(get("#analysis-report").hidden);
});

function dispatchReport(tasks, fields={}) {
  return {
    dispatchProfile:gemmaProfile,
    dispatchNodes:[
      {id:macNode,name:"书房 Mac",backend:"mac",online:true,compatible:true,surface:true,pressure:"",extensions:["jpg","png"]},
      {id:winNode,name:"工作站",backend:"cuda",online:true,compatible:true,surface:true,pressure:"",extensions:["jpg","png"]}
    ],
    tasks:tasks.map(task=>({target:null,device:null,transferred:0,inputBytes:0,...task})),
    ...fields
  };
}

test("manual face dispatch uses the exact model and an inline original-transfer notice, never a search model", async t => {
  const {get,window} = await openGallery(t);
  const sent=[];
  let profile=faceProfile;
  global.fetch = async (_,options)=>{
    const data=JSON.parse(options.body);
    if (data.action==="rated") return Response.json(ratedStatus());
    if (data.module!=="face") return Response.json({state:"disabled"});
    if (data.action==="dispatch") sent.push(data);
    const row = dispatchReport([{revision:"1",state:sent.length?"waiting":"missing"}],{dispatchProfile:profile});
    return Response.json(analysisStatus({profile,eligible:1,total:+!!sent.length,missing:+!sent.length,completed:0,
      resultBytes:0,waiting:+!!sent.length,...row}));
  };
  window.confirm = ()=>assert.fail("face dispatch must not open another confirmation");
  get("#analysis").click();
  await tick();
  get("#analysis-manage").click();
  await tick();
  const change = (key,value)=>{
    get(key).value=value;
    get(key).dispatchEvent(new window.Event("change"));
  };
  change("#analysis-module","face");
  await tick();
  change("#analysis-scope","current");
  await tick();
  assert.equal(get("#analysis-module").value,"face");
  assert.ok(!get("#semantic-model option[value=face]"));
  assert.ok(!get("#analysis-enqueue").hidden);
  assert.match(get("#analysis-dependency").textContent,/TIFF.*候选.*不自动/);
  assert.match(get("#analysis-hint").textContent,/整张原片.*同框/);
  get("#analysis-target").value=winNode;
  get("#analysis-enqueue").click();
  await tick();
  assert.deepEqual(sent,[{action:"dispatch",module:"face",profile:faceProfile,policy:"4",target:winNode,revisions:["1"]}]);
  assert.match(get("#analysis-cost").textContent,/人脸识别/);
  profile="face/obsolete";
  get("#analysis-refresh").click();
  await tick();
  assert.match(get("#analysis-status").textContent,/版本不匹配/);
  assert.ok(get("#analysis-enqueue").hidden);
});

test("selected photos can be dispatched to one named worker without changing the module preference", async t => {
  const {get,window} = await openGallery(t);
  const calls = [];
  let sent = false;
  global.fetch = async (url,options) => {
    assert.equal(url,"/api/analysis");
    const body = JSON.parse(options.body);
    calls.push(body);
    if (body.action==="dispatch") {
      sent = true;
      return Response.json({state:"ok",profile:gemmaProfile,policy:"4",
        ...dispatchReport([{revision:"3",state:"waiting",target:macNode}])});
    }
    const rows = dispatchReport([
      {revision:"3",state:sent ? "waiting" : "missing",target:sent ? macNode : null},
      {revision:"1",state:"active",device:winNode,transferred:1024,inputBytes:4096}
    ]);
    return Response.json(analysisStatus({eligible:2,total:sent?2:1,missing:+!sent,waiting:+sent,active:1,
      completed:0,nodes:rows.dispatchNodes,schedule:{mode:"balanced",node:winNode,paused:false,start:0,end:0},...rows}));
  };
  get("#pick").click();
  get("#frames button:nth-child(3)").click();
  get("#analysis").click();
  await until(()=>!get("#analysis-controls").disabled);
  const target=get("#analysis-target");
  assert.ok(target && !target.closest("[hidden]"));
  assert.equal(target.value,"");
  assert.equal(get("#analysis-node").value,winNode);
  const rows = () => [...document.querySelectorAll("#analysis-tasks li")].map(el=>el.textContent);
  assert.equal(rows().length,2);
  assert.match(rows()[0],/A.JPG.*处理中.*工作站.*1.0 KiB.*4.0 KiB.*自动/);
  assert.match(rows()[1],/C.JPG.*未排队/);
  target.value=macNode;
  target.dispatchEvent(new window.Event("change"));
  let prompt;
  window.confirm=text=>{prompt=text; return false;};
  get("#analysis-enqueue").click();
  assert.match(prompt,/所选照片.*1.*指定.*书房 Mac.*整张原片/);
  assert.deepEqual(calls.map(c=>c.action),["status"]);
  window.confirm=()=>true;
  get("#analysis-enqueue").click();
  await until(()=>calls.length===3 && !get("#analysis-controls").disabled);
  assert.deepEqual(calls,[
    {action:"status",module:"gemma",revisions:["1","3"]},
    {action:"dispatch",module:"gemma",profile:gemmaProfile,policy:"4",revisions:["3"],target:macNode},
    {action:"status",module:"gemma",revisions:["1","3"]}
  ]);
  assert.match(rows()[1],/C.JPG.*等待.*指定.*书房 Mac/);
  assert.equal(get("#analysis-node").value,winNode);
});

test("Gemma automatic dispatch excludes unapproved copies, waits through node pressure and preserves the actual assignment", async t => {
  const {get,window} = await openGallery(t);
  const calls = [];
  const nodes = dispatchReport([]).dispatchNodes;
  nodes[0].pressure = "editing";
  nodes[1].pressure = "game";
  nodes.push({...nodes[0],id:"30000000-0000-4000-8000-000000000003",name:"备用",pressure:"manual"});
  global.fetch = async (_,options) => {
    const message = JSON.parse(options.body);
    calls.push(message);
    const sent = calls.some(c=>c.action==="dispatch");
    const task = dispatchReport([
      {revision:"1",state:sent?"waiting":"missing"},
      {revision:"3",state:"waiting",target:sent?null:winNode}
    ],{dispatchProfile:gemmaProfile,dispatchNodes:nodes});
    return Response.json(analysisStatus({profile:gemmaProfile,eligible:2,total:sent?2:1,waiting:sent?2:1,
      completed:0,missing:+!sent,nodes,schedule:{mode:"balanced",paused:false},...task}));
  };
  get("#analysis-page").click();
  await until(()=>!get("#analysis-controls").disabled);
  const target = get("#analysis-target");
  assert.match(target.textContent,/选片.*游戏.*手动暂停/);
  assert.ok([...target.options].slice(1).every(o=>o.disabled));
  assert.match(get("#analysis-tasks").textContent,/B.JPG.*未获准.*C.JPG.*指定.*工作站.*游戏/);
  let text;
  window.confirm = msg => { text=msg; return true; };
  get("#analysis-enqueue").click();
  await until(()=>calls.length===3 && !get("#analysis-controls").disabled);
  assert.match(text,/Gemma.*2 张.*自动.*等待.*指定/);
  assert.deepEqual(calls[1],{action:"dispatch",module:"gemma",profile:gemmaProfile,policy:"4",target:null,revisions:["1","3"]});
  assert.match(get("#analysis-tasks").textContent,/C.JPG.*等待.*自动/);
  assert.match(get("#analysis-hint").textContent,/暂无.*节点.*排队/);
  get("#analysis-close").click();
});

test("SAM dispatch uses v4 tasks independently of existing system poses and never retries an unavailable target automatically", async t => {
  const {get,window} = await openGallery(t);
  const calls=[];
  global.fetch = async (_,options) => {
    const body = JSON.parse(options.body);
    calls.push(body);
    if (body.action === "dispatch") return Response.json({state:"unavailable"});
    const report = dispatchReport([{revision:"1",state:"missing"},{revision:"2",state:"completed"},
      {revision:"3",state:"held",target:winNode}],{dispatchProfile:samProfile});
    return Response.json(analysisStatus(body.module==="pose" ? {profile:"pose/Vision-body1-sRGB2560-v1",
      completed:3,eligible:3,total:3,missing:0,schedule:{paused:false},...report} : {eligible:3,missing:2}));
  };
  get("#analysis-page").click();
  get("#analysis-module").value="pose";
  get("#analysis-module").dispatchEvent(new window.Event("change"));
  await until(()=>!get("#analysis-controls").disabled);
  assert.match(get("#analysis-progress").textContent,/SAM.*1 \/ 3.*暂停 1/);
  assert.match(get("#analysis-hint").textContent,/未排队 1/);
  assert.match(get("#analysis-version").textContent,/SAM3DB.*v4/);
  assert.ok(!get("#analysis-enqueue").hidden);
  get("#analysis-target").value=winNode;
  window.confirm=()=>true;
  get("#analysis-enqueue").click();
  await until(()=>!get("#analysis-controls").disabled);
  assert.match(get("#analysis-status").textContent,/指定节点.*不可用.*刷新/);
  assert.deepEqual(calls.filter(c=>c.action!=="status"),[{action:"dispatch",module:"pose",profile:samProfile,
    revisions:["1"],policy:"4",target:winNode}]);
});

test("a partial, foreign or obsolete dispatch report never enables legacy enrollment", async t => {
  const {get,window}=await openGallery(t);
  const calls=[];
  const valid=dispatchReport([{revision:"1",state:"missing"}]);
  let report;
  global.fetch=async (_,options)=>{
    calls.push(JSON.parse(options.body));
    return Response.json(analysisStatus({eligible:1,missing:1,total:0,completed:0,...report}));
  };
  window.confirm=()=>true;
  for (const invalid of [
    {dispatchProfile:retiredProfile}, {dispatchNodes:undefined}, {dispatchProfile:undefined},
    {tasks:[]}, {tasks:[{revision:"2",state:"missing"}]}, {tasks:[...valid.tasks,...valid.tasks]}
  ]) {
    report={...valid,...invalid};
    get("#analysis-current").click();
    await until(()=>!get("#analysis-refresh").disabled);
    assert.ok(get("#analysis-enqueue").hidden && get("#analysis-report").hidden);
    assert.match(get("#analysis-status").textContent,/变化|版本|核对/);
    get("#analysis-enqueue").click();
    get("#analysis-close").click();
  }
  assert.equal(calls.length,6);
  assert.ok(calls.every(c=>c.action==="status"));
});

test("only a visible selected range follows its current worker without overlapping, losing a target or following a late reply", async t => {
  const {get,window}=await openGallery(t);
  const waiting = new Map();
  const set=window.setTimeout.bind(window),clear=window.clearTimeout.bind(window);
  window.setTimeout=(fn,delay,...args)=>{
    if (!(delay>=2000 && delay<15000)) return set(fn,delay,...args);
    waiting.set(fn,()=>{waiting.delete(fn);fn(...args);});
    return fn;
  };
  window.clearTimeout=id=>{if (!waiting.delete(id)) clear(id);};
  const calls=[];
  let slow;
  global.fetch=async (_,options)=>{
    calls.push(JSON.parse(options.body));
    const rows=dispatchReport([
      {revision:"1",state:calls.length===1?"waiting":"active",device:calls.length===1?null:macNode},
      {revision:"2",state:"waiting",target:winNode}
    ]);
    if (slow) await slow.promise;
    return Response.json(analysisStatus({eligible:2,missing:0,total:2,completed:0,waiting:1,nodes:rows.dispatchNodes,
      schedule:{mode:"balanced",start:0,end:0,paused:false},...rows}));
  };
  get("#analysis-page").click();
  await until(()=>!get("#analysis-controls").disabled);
  const target=get("#analysis-target");
  target.value=winNode;
  get("#analysis-mode").value="eco";
  assert.equal(waiting.size,1);
  [...waiting.values()][0]();
  await until(()=>get("#analysis-tasks").textContent.includes("处理中"));
  assert.equal(target.value,winNode);
  assert.equal(get("#analysis-mode").value,"eco");
  Object.defineProperty(document,"hidden",{value:true,configurable:true});
  document.dispatchEvent(new window.Event("visibilitychange"));
  assert.equal(waiting.size,0);
  slow=Promise.withResolvers();
  Object.defineProperty(document,"hidden",{value:false});
  document.dispatchEvent(new window.Event("visibilitychange"));
  if (waiting.size) [...waiting.values()][0]();
  await until(()=>calls.length===3);
  assert.equal(waiting.size,0);
  get("#analysis-close").click();
  slow.resolve();
  await tick();
  assert.equal(waiting.size,0);
  assert.ok(get("#analysis-tasks").hidden);
  assert.ok(calls.every(c=>c.action==="status" && c.revisions.join()==="1,2,3"));
});

test("a local SAM publication with no worker is never described as a new automatic assignment", async t => {
  const {open,get,report,pixels,requests}=await windowsPhoto(t);
  Object.assign(report,dispatchReport([{revision:"1",state:"completed"}],{dispatchProfile:samProfile}),
    {pose3d:{state:"completed",online:false}});
  open();
  await until(()=>pixels.length);
  assert.match(get("#white-3d-status").textContent,/已完成/);
  assert.doesNotMatch(get("#white-3d-status").textContent,/自动|指定/);
  assert.deepEqual(requests.filter(c=>c.url==="/api/pose-surface").map(c=>c.body.cachedOnly),[true]);
});

test("show authorized page coverage and enqueue only after confirmation, never the rest of the gallery", async t => {
  const { get, window } = await openGallery(t);
  const calls = [];
  global.fetch = async (url, options) => {
    assert.equal(url, "/api/analysis");
    const request = JSON.parse(options.body);
    if (request.action === "rated") return Response.json({state:"disabled"});
    calls.push(request);
    if (request.action === "enqueue") return Response.json(analysisStatus({
      eligible: 2, missing: 0, total: 2, focused: 2, waiting: 1
    }));
    return Response.json(analysisStatus(request.revisions ? { eligible: 2, missing: 1 } : {}));
  };
  get("#analysis").click();
  get("#analysis-manage").click();
  await until(() => !get("#analysis-controls").disabled);
  assert.match(get("#analysis-progress").textContent, /队列.*1 \/ 1/);
  assert.equal(get("#analysis-enqueue").hidden, true);
  assert.match(get("#analysis-hint").textContent, /当前页.*当前照片/);
  get("#analysis-scope").value = "page";
  get("#analysis-scope").dispatchEvent(new window.Event("change"));
  await until(() => !get("#analysis-controls").disabled);
  assert.match(get("#analysis-progress").textContent, /已覆盖 1 \/ 2.*获准画面/);
  assert.match(get("#analysis-hint").textContent, /已入队 1.*未入队 1/);
  assert.equal(get("#analysis-bar").max, 2);
  assert.equal(get("#analysis-enqueue").hidden, false);
  assert.equal(get("#analysis-enqueue").textContent, "优先分析本页");
  let prompt;
  window.confirm = text => { prompt = text; return false; };
  get("#analysis-enqueue").click();
  assert.match(prompt, /本页.*2.*新增 1.*已入队.*1.*优先/);
  assert.match(prompt, /暂停.*等待/);
  assert.equal(calls.some(c => c.action !== "status"), false);
  window.confirm = () => true;
  get("#analysis-enqueue").click();
  await until(() => get("#analysis-hint").textContent.includes("未入队 0"));
  assert.deepEqual(calls.filter(c => c.action !== "status"), [
    { module: "gemma", action: "enqueue", profile: gemmaProfile, policy: "4", revisions: ["1", "2", "3"] }
  ]);
  assert.match(get("#analysis-status").textContent, /手动暂停/);
  assert.match(get("#analysis-progress").textContent, /等待 1.*优先 2/);
  assert.ok(get("#analysis-enqueue").hidden);
});

test("analysis rejects a changed live page, edited folder and offline actions until reviewed again", async t => {
  const { get, window, sockets, items } = await liveGallery(t);
  const normal = global.fetch;
  const changes = [];
  global.fetch = async (url, options) => {
    if (url !== "/api/analysis") return normal(url, options);
    const request = JSON.parse(options.body);
    if (request.action === "rated") return Response.json({state:"disabled"});
    if (request.action !== "status") changes.push(request);
    if (!request.revisions) return Response.json(analysisStatus());
    const n = request.revisions.length;
    return Response.json(analysisStatus({ eligible: n, missing: n, total: 0, completed: 0 }));
  };
  window.confirm = () => true;
  const change = value => {
    get("#analysis-scope").value = value;
    get("#analysis-scope").dispatchEvent(new window.Event("change"));
  };
  const ready = () => !get("#analysis-controls").disabled && !get("#analysis-enqueue").hidden;
  get("#analysis").click();
  get("#analysis-manage").click();
  await until(() => !get("#analysis-controls").disabled);
  change("page");
  await until(ready);
  items.shift();
  sockets[0].notify({ inventory: "4" });
  await until(() => document.querySelectorAll("#frames button").length === 2);
  get("#analysis-enqueue").click();
  await tick();
  assert.deepEqual(changes, []);
  assert.match(get("#analysis-status").textContent, /范围.*变化/);
  assert.ok(get("#analysis-enqueue").hidden);
  get("#analysis-refresh").click();
  await until(ready);
  assert.match(get("#analysis-hint").textContent, /未入队 2/);
  change("folder");
  const folder = get("#analysis-folder");
  folder.value = "展会";
  get("#analysis-apply").click();
  await until(() => !get("#analysis-controls").disabled);
  folder.value = "展会/周日";
  folder.dispatchEvent(new window.Event("input"));
  get("[data-task='focus']").click();
  get("#analysis-save").click();
  await tick();
  assert.deepEqual(changes, []);
  assert.ok(get("#analysis-report").hidden);
  change("current");
  await until(ready);
  window.dispatchEvent(new window.Event("offline"));
  get("#analysis-enqueue").click();
  window.dispatchEvent(new window.Event("online"));
  await tick();
  assert.deepEqual(changes, []);
  assert.match(get("#analysis-status").textContent, /离线.*刷新/);
  assert.ok(get("#analysis-enqueue").hidden);
  get("#analysis-refresh").click();
  await until(ready);
  get("#analysis-enqueue").click();
  await until(() => changes.length);
  assert.deepEqual(changes, [
    { module: "gemma", action: "enqueue", profile: gemmaProfile, policy: "4", revisions: ["2"] }
  ]);
});

test("open analysis from search and recheck a stale or disconnected scope without an automatic retry", async t => {
  const { get, window } = await openGallery(t);
  let writes = 0, offline = false;
  global.fetch = async (url, options) => {
    const message = JSON.parse(options.body);
    assert.deepEqual(message.revisions, ["1", "2", "3"]);
    if (message.action === "status") {
      return Response.json(offline ? { state: "offline" } : analysisStatus({ eligible: 3, missing: 2 }));
    }
    writes++;
    return Response.json({ state: "stale" });
  };
  window.confirm = () => true;
  get("#filter").click();
  get("#analysis-page").click();
  await until(() => !get("#analysis-enqueue").hidden);
  assert.equal(get("#analysis-scope").value, "page");
  get("#analysis-enqueue").click();
  await until(() => get("#analysis-status").textContent.includes("变化"));
  assert.ok(get("#analysis-report").hidden);
  offline = true;
  get("#analysis-refresh").click();
  await until(() => get("#analysis-status").textContent.includes("离线"));
  assert.ok(get("#analysis-report").hidden);
  offline = false;
  get("#analysis-refresh").click();
  await until(() => !get("#analysis-enqueue").hidden);
  assert.equal(writes, 1);
});

test("closing a slow analysis page leaves settings available and a late reply cannot reopen its scope", async t => {
  const { get } = await openGallery(t);
  const pending = Promise.withResolvers();
  global.fetch = async (_, options) => JSON.parse(options.body).revisions ? pending.promise :
    Response.json(analysisStatus());
  get("#analysis-page").click();
  await tick();
  get("#analysis-close").click();
  await tick();
  get("#analysis").click();
  get("#analysis-manage").click();
  await until(() => !get("#analysis-dialog").hidden && !get("#analysis-controls").disabled);
  pending.resolve(Response.json(analysisStatus({ eligible: 3, missing: 2 })));
  await tick();
  assert.equal(get("#analysis-scope").value, "all");
  assert.ok(get("#analysis-enqueue").hidden);
  assert.match(get("#analysis-progress").textContent, /队列.*1 \/ 1/);
});

test("analysis module switch protects an approved pose action from disabled or late semantic reports", async t => {
  const { get, window } = await openGallery(t);
  const calls = [], delayed = Promise.withResolvers();
  let semantic = "disabled";
  const pose = analysisStatus({ profile: "pose/test", resultBytes: 244, vectorBytes: undefined,
    total: 3, waiting: 2, unsupported: 1, samples: 1, secondsPerFrame: 3,
    nodes: [{ id: "mac", name: "机房", backend: "mac", compatible: true, online: true, completed: 1,
      active: 0, resultBytes: 244, extensions: ["jpg", "png"] }] });
  global.fetch = async (_, options) => {
    const request = JSON.parse(options.body);
    calls.push(request);
    if (request.module === "pose") return Response.json(pose);
    if (semantic === "disabled") return Response.json({ state: "disabled" });
    return delayed.promise;
  };
  const module = get("#analysis-module");
  const change = value => {
    module.value = value;
    module.dispatchEvent(new window.Event("change"));
  };
  get("#analysis-page").click();
  await until(() => get("#analysis-status").textContent.includes("未启用"));
  assert.ok(!module.disabled && !module.closest("[hidden]"));
  change("pose");
  await until(() => get("#analysis-version").textContent === "pose/test");
  assert.match(get("#analysis-dependency").textContent, /Mac.*JPEG.*PNG/);
  assert.match(get("#analysis-cost").textContent, /姿态.*244 B.*串行约 3 秒/);
  assert.match(get("#analysis-hint").textContent, /1 个画面.*缺少兼容格式/);
  assert.match(get("#analysis-nodes").textContent, /机房.*244 B/);
  assert.equal(get("#analysis-scope").value, "page");
  semantic = "slow";
  change("gemma");
  await tick();
  assert.ok(get("#analysis-report").hidden);
  change("pose");
  await until(() => get("#analysis-version").textContent === "pose/test");
  delayed.resolve(Response.json(analysisStatus()));
  await tick();
  assert.equal(get("#analysis-version").textContent, "pose/test");
  let message;
  window.confirm = text => { message = text; return false; };
  get("[data-task='clear']").click();
  assert.match(message, /姿态/);
  assert.doesNotMatch(message, /语义向量/);
  assert.ok(calls.every(r => r.action === "status"));
  window.confirm = () => true;
  get("[data-task='clear']").click();
  await until(() => calls.some(r => r.action === "clear"));
  assert.deepEqual(calls.filter(r => r.action !== "status"),
    [{ action: "clear", module: "pose", profile: "pose/test", policy: "4", revisions: ["1", "2", "3"] }]);
});

test("an older Server returning a semantic profile cannot authorize a pose mutation", async t => {
  const { get, window } = await openGallery(t);
  const calls = [];
  global.fetch = async (_, options) => {
    if (JSON.parse(options.body).action === "rated") return Response.json({state:"disabled"});
    calls.push(JSON.parse(options.body));
    return Response.json(analysisStatus());
  };
  get("#analysis").click();
  get("#analysis-manage").click();
  await until(() => get("#analysis-version").textContent === gemmaProfile);
  get("#analysis-module").value = "pose";
  get("#analysis-module").dispatchEvent(new window.Event("change"));
  await until(() => get("#analysis-status").textContent.includes("版本不匹配"));
  assert.ok(get("#analysis-report").hidden);
  assert.equal(get("#analysis-version").textContent, "");
  get("#analysis-save").click();
  await tick();
  assert.ok(calls.every(r => r.action === "status"));
});

test("weak joint visibility cannot hide a verified SAM mesh or offer an estimated skeleton", async t => {
  const {open,get,pixels,projection} = await photoGallery(t);
  for (const joint of Object.values(projection.joints)) Object.assign(joint,{confidence:.32,visibility:"unknown"});
  open();
  await until(()=>pixels.length);
  assert.match(get("#white-surface-status").textContent,/推测/);
  assert.ok(!get("#white-complete") && pixels.at(-1));
  get("#white-overlay").click();
  assert.ok(pixels.at(-1));
});

test("the Gemma task inspector cannot control a Base 224 server", async t => {
  const { get } = await openGallery(t);
  const actions = [];
  global.fetch = async (_, options) => {
    if (JSON.parse(options.body).action === "rated") return Response.json({state:"disabled"});
    actions.push(JSON.parse(options.body).action);
    return Response.json(analysisStatus({ profile: "semantic/Siglip2-75de2d55-sRGB2560-v1" }));
  };
  get("#analysis").click();
  get("#analysis-manage").click();
  await tick();
  assert.match(get("#analysis-status").textContent, /版本不匹配/);
  assert.match(get("#analysis-dependency").textContent, /Gemma 2.*768 维/);
  assert.ok(get("#analysis-report").hidden);
  get("#analysis-save").click();
  assert.deepEqual(actions, ["status"]);
});

test("Web never sends a pasted image, even after submitting the next description", async t => {
  const {get,window,items} = await openGallery(t);
  const searches = [];
  global.createImageBitmap = async () => ({close() {}});
  t.after(()=>delete global.createImageBitmap);
  t.mock.method(window.HTMLCanvasElement.prototype,"getContext",()=>({
    drawImage() {}, getImageData() { return {data:new Uint8ClampedArray(4*256*256)}; }
  }));
  global.fetch = async (_,options) => {
    searches.push(JSON.parse(options.body));
    return Response.json({items,count:3,coverage:3,eligible:3,online:true,profile:gemmaProfile});
  };
  const event = new window.Event("paste");
  Object.defineProperty(event,"clipboardData",{value:{files:[{type:"image/png",size:1024}]}});
  get("#description").dispatchEvent(event);
  await tick();
  assert.equal(searches.length,0);
  assert.match(get("#condition-note").textContent,/Mac/);
  get("#description").value = "雨夜";
  get("#search").click();
  await until(()=>searches.length===1);
  assert.equal(searches[0].profile,gemmaProfile);
  assert.equal(searches[0].query,"雨夜");
  assert.equal(searches[0].screenshot,undefined);
});

test("an empty Gemma index explains missing coverage and offers to inspect gaps without adding tasks", async t => {
  const {get,window,items} = await openGallery(t);
  const calls = [];
  global.fetch = async (url,options) => {
    const body = JSON.parse(options.body);
    calls.push({url,body});
    return Response.json({items:body.pending?items:[],count:body.pending?3:0,coverage:0,eligible:3,online:true,profile:gemmaProfile});
  };
  get("#description").value = "湖边";
  get("#search").click();
  await until(()=>get("#coverage").textContent.includes("0/3"));
  assert.match(get("#message").textContent,/Gemma 2.*0\/3.*未分析/);
  get("#message button").click();
  await until(()=>get("#frames button"));
  assert.deepEqual(calls.map(({url,body})=>[url,body.profile,!!body.pending]),
    [["/api/search",gemmaProfile,false],["/api/search",gemmaProfile,true]]);
});

test("current photo Gemma indexing is opt-in and reports only that approved model and revision", async t => {
  const {get,window} = await openGallery(t);
  const calls = [];
  global.fetch = async (url,options) => {
    assert.equal(url,"/api/analysis");
    const message = JSON.parse(options.body);
    calls.push(message);
    const done = message.action==="enqueue";
    return Response.json(analysisStatus({profile:gemmaProfile,eligible:1,missing:done?0:1,total:+done,completed:+done,
      resultBytes:done?3072:0}));
  };
  get("#frames button:nth-child(2)").click();
  get("#filter").click();
  get("#analysis-current").click();
  await until(()=>!get("#analysis-enqueue").hidden);
  assert.equal(get("#analysis-module").value,"gemma");
  assert.match(get("#analysis-dependency").textContent,/560.*768/);
  assert.match(get("#analysis-progress").textContent,/Gemma 2.*已覆盖 0 \/ 1/);
  let prompt;
  window.confirm = text => { prompt=text; return false; };
  get("#analysis-enqueue").click();
  assert.match(prompt,/Gemma 2.*当前照片.*新增 1/);
  assert.deepEqual(calls,[{module:"gemma",action:"status",revisions:["2"]}]);
  window.confirm = () => true;
  get("#analysis-enqueue").click();
  await until(()=>get("#analysis-progress").textContent.includes("已覆盖 1 / 1"));
  assert.match(get("#analysis-cost").textContent,/3.0 KiB/);
  assert.deepEqual(calls.slice(1),[{module:"gemma",action:"enqueue",profile:gemmaProfile,policy:"4",revisions:["2"]}]);
  assert.ok(get("#analysis-enqueue").hidden);
});

test("a picked Gemma range is invalidated by changes and cannot enqueue the page or the library", async t => {
  const {get,window} = await openGallery(t);
  const calls = [];
  global.fetch = async (url,options) => {
    assert.equal(url,"/api/analysis");
    const message = JSON.parse(options.body);
    calls.push(message);
    const size = message.revisions?.length;
    return Response.json(analysisStatus({profile:message.module==="gemma"?gemmaProfile:gemmaProfile,
      eligible:size,missing:size,total:0,completed:0}));
  };
  get("#pick").click();
  get("#frames button:nth-child(3)").click();
  get("#analysis").click();
  assert.equal(get("#analysis-scope").value,"selected");
  get("#analysis-module").value = "gemma";
  get("#analysis-module").dispatchEvent(new window.Event("change"));
  await until(()=>!get("#analysis-enqueue").hidden);
  assert.equal(get("#analysis-enqueue").textContent,"优先分析所选照片");
  assert.ok(calls.every(c=>c.action==="status" && c.revisions.join()==="1,3"));
  window.confirm=()=>true;
  get("#frames button:nth-child(3)").click();
  get("#analysis-enqueue").click();
  assert.ok(get("#analysis-report").hidden);
  assert.match(get("#analysis-status").textContent,/变化/);
  get("#analysis-refresh").click();
  await until(()=>!get("#analysis-enqueue").hidden);
  get("#analysis-enqueue").click();
  await until(()=>calls.some(c=>c.action==="enqueue"));
  assert.deepEqual(calls.filter(c=>c.action!=="status"),
    [{module:"gemma",action:"enqueue",profile:gemmaProfile,policy:"4",revisions:["1"]}]);
});

test("Gemma rejects another model's task status and won't write even after a delayed Large reply", async t => {
  const {get,window} = await openGallery(t);
  const calls = [], delayed = Promise.withResolvers();
  global.fetch = async (_,options) => {
    const message = JSON.parse(options.body);
    calls.push(message);
    return calls.length === 1 ? delayed.promise : Response.json(analysisStatus({profile:retiredProfile,eligible:3,missing:2}));
  };
  get("#analysis-page").click();
  get("#analysis-module").value = "gemma";
  get("#analysis-module").dispatchEvent(new window.Event("change"));
  await tick();
  delayed.resolve(Response.json(analysisStatus({profile:retiredProfile,eligible:3,missing:2})));
  await tick();
  assert.match(get("#analysis-status").textContent,/Gemma 2.*版本不匹配/);
  assert.ok(get("#analysis-report").hidden);
  get("#analysis-save").click();
  get("#analysis-enqueue").click();
  assert.equal(calls.length,2);
  assert.equal(calls[1].module,"gemma");
  assert.ok(calls.every(c=>c.action==="status"));
});

test("whole sentence description bypasses tag and character parsing while preserving reviewed filters", async t => {
  const {get,window,items} = await openGallery(t);
  items.forEach(item=>item.rating.stars=5);
  const calls = [];
  global.fetch = async (url,options) => {
    const body = options?.body && JSON.parse(options.body);
    calls.push({url,body});
    return Response.json({items,count:3,coverage:3,eligible:3,online:true,profile:body?.profile});
  };
  get("#description").value = "四星以上";
  get("#search").click();
  get("#search").click();
  await until(()=>calls.length===1 && get("#frames button"));
  assert.ok(calls[0].body.strictOnly);
  const sentence = "雨夜的街道、85mm、逆光仰拍、持剑的甘雨";
  assert.equal(get("#whole-description").checked,false);
  get("#whole-description").click();
  get("#description").value = sentence;
  get("#search").click();
  await until(()=>calls.length===2 && get("#coverage").textContent);
  assert.equal(calls[1].url,"/api/search");
  assert.equal(calls[1].body.query,sentence);
  assert.equal(calls[1].body.profile,gemmaProfile);
  assert.deepEqual(calls[1].body.conditions,calls[0].body.conditions);
  assert.equal(get("#description").value,sentence);
  assert.equal(document.querySelectorAll("#conditions div").length,1);
  get("#whole-description").click();
  get("#description").value = "85mm、逆光";
  get("#search").click();
  assert.equal(get("#description").value,"逆光");
  assert.equal(document.querySelectorAll("#conditions div").length,2);
  assert.equal(calls.length,2);
});

for (const kind of ["absent","duplicate"]) test("a missing or invalid SAM menu ("+kind+") cannot reduce a group to a single automatic selection", async t => {
  const {open,get,pixels,requests} = await photoGallery(t);
  const first = {choice:"a".repeat(64),number:1};
  const send = global.fetch;
  global.fetch = async (url,options) => {
    if (!url.startsWith("/api/people/")) return send(url,options);
    const menu = await (await send(url,options)).json();
    return Response.json({...menu,people:[{id:"old",person:{role:"primary"}}],comparison:{old:first.choice},
      detected:kind==="absent"?undefined:[first,{...first,number:2}]});
  };
  open();
  await until(()=>!get("#white-refresh").disabled);
  assert.match(get("#white-status").textContent,/失败/);
  assert.deepEqual(pixels,[]);
  assert.ok(requests.every(r=>!r.url.startsWith("/api/pose-")));
});

test("selection wait follows gallery actions, never task reads or a hovering pointer", async t => {
  const pulses = [];
  const {get,key,window} = await openGallery(t, undefined, undefined, undefined, () => {
    const send = global.fetch;
    global.fetch = async (url, options) => {
      if (url === "/api/analysis") return Response.json({...ratedStatus(), selectionWait: 96});
      if (url !== "/api/selection") return send(url, options);
      const body = JSON.parse(options.body);
      pulses.push(body);
      return Response.json({state: "ok", remaining: 120});
    };
  });
  get("#analysis").click();
  await tick();
  get("#frames").dispatchEvent(new window.MouseEvent("mousemove"));
  assert.deepEqual(pulses, []);
  assert.match(get("#analysis-rated-note").textContent, /等待选片结束.*96 秒/);
  get("#analysis-close").click();
  for (const gesture of [
    () => get("#frames button").click(), () => key("ArrowRight"), () => key("z"),
    () => get("#stage").dispatchEvent(new window.WheelEvent("wheel", {deltaX: 32})),
    () => get("#compare").click(), () => get("#compare").click(),
    () => key("3"), () => key("0"), () => key("z", {metaKey:true}),
    () => get("#all-folders").click(), () => get("#search").click()
  ]) {
    gesture();
    for (let i=0; i<50 && !pulses.length; ++i) await new Promise(resolve=>setTimeout(resolve,20));
    assert.deepEqual(pulses.splice(0), [{active:true}], String(gesture));
  }
});
