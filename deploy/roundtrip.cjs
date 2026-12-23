// Synthetic landscape tablet. Only the DOM, IndexedDB and lost response are simulated.
const assert = require("node:assert/strict");
const { createInterface } = require("node:readline");
const { setTimeout: sleep } = require("node:timers/promises");
const { IDBFactory } = require("fake-indexeddb");
const { Window } = require("happy-dom");

const origin = process.argv[2];
const input = createInterface({ input: process.stdin })[Symbol.asyncIterator]();
let cookie;
const send = global.fetch;
global.indexedDB = new IDBFactory();
let dropped;
global.fetch = async (path, options = {}) => {
  const url = new URL(path, origin);
  assert.equal(url.origin, origin);
  const response = await send(url, { ...options, headers: { ...options.headers, origin, cookie } });
  if (path === "/api/ratings" && !dropped && response.ok) {
    dropped = (await response.json()).id;
    throw new TypeError("lost reply");
  }
  return response;
};

async function until(ready, attempts = 300) {
  for (let i = 0; i < attempts; i++) {
    if (ready()) return;
    await sleep(10);
  }
  assert.fail(document.getElementById("sync").textContent);
}

async function open(beforeScan = false) {
  const window = new Window({ url: origin, width: 1024, height: 768,
    settings: { disableJavaScriptFileLoading: true, disableCSSFileLoading: true,
      navigator: { userAgent: "Mozilla/5.0 (iPad)" } } });
  global.document = window.document;
  // happy-dom's WebSocket reads its own jar. Use the same isolated session
  // and Caddy CA as this tablet's fetch requests.
  document.cookie = cookie + "; Secure; Path=/; SameSite=Strict";
  document.write(await (await fetch("/")).text());
  await import("./web/gallery.js?" + crypto.randomUUID());
  if (beforeScan) {
    await until(() => document.getElementById("message").textContent.includes("无法读取图库"));
    assert.equal(document.querySelector("#frames button"), null);
    console.log("empty");
  }
  await until(() => document.querySelector("#frames button"), 1200);
  return window;
}

(async () => {
  const photo = () => Array.from(document.querySelectorAll("#frames button"))
    .find(button => button.textContent.includes("A.JPG"));
  const status = () => document.getElementById("sync").textContent;
  cookie = "__Host-luma=" + (await input.next()).value;
  let window = await open(true);
  assert.equal(document.querySelectorAll("#frames button").length, 2);
  assert.equal(photo().textContent, "A.JPG");
  document.getElementById("analysis").click();
  await until(() => document.getElementById("analysis-inventory").textContent.includes("就绪 2 组"));
  assert.ok(document.getElementById("analysis-controls").disabled);
  document.getElementById("analysis-close").click();
  console.log("ingested");
  assert.equal((await input.next()).value, "paired");
  await until(() => photo()?.textContent.match(/★/g)?.length === 3, 1200);
  assert.equal(photo().textContent.match(/★/g)?.length, 3);
  photo().click();
  document.querySelector('[aria-label="4 星"]').click();
  await until(() => dropped && status().includes("待同步"));
  assert.doesNotMatch(status(), /已保存/);
  window.dispatchEvent(new window.Event("pagehide"));
  await window.happyDOM.close();

  window = await open();
  await until(() => status().includes("已保存"));
  assert.equal(photo().textContent.match(/★/g)?.length, 4);
  const page = await (await fetch("/api/photos")).json();
  assert.deepEqual(page.items.find(row => row.name === "A.JPG").rating, { stars: 4, base: [dropped] });
  photo().click();
  document.getElementById("zoom").click();
  const image = document.querySelector("#stage img");
  console.log("saved");
  await until(() => photo()?.textContent === "A.JPG", 15000);
  assert.equal(document.querySelector("#stage img") === image, true);
  assert.equal(document.getElementById("clear").getAttribute("aria-pressed"), "true");
  console.log("cleared");
  await until(() => document.getElementById("frames").textContent.includes("B.JPG冲突"), 15000);
  assert.equal(document.querySelector("#stage img") === image, true);
  window.dispatchEvent(new window.Event("pagehide"));
  await window.happyDOM.close();
  console.log("conflict");
})();
