// Authenticated WebKit tablet or Chromium desktop. Stdout is the scenario protocol.
const assert = require("node:assert/strict");
const { createInterface } = require("node:readline");
const path = require("node:path");
const { webkit, chromium, devices } = require("playwright");

const origin = process.argv[2];
const engine = process.env.WEB_TEST_BROWSER;
assert.match(origin, /^https:\/\/127\.0\.0\.1:\d+$/);
assert.ok(["webkit", "chromium", "pwa"].includes(engine));
const pwa = engine === "pwa";
const touch = engine !== "chromium";
const viewport = touch ? { width: 1194, height: 834 } : { width: 1280, height: 820 };

async function run(browser) {
  const context = await browser.newContext({
    ...(touch && devices["iPad Pro 11"]), viewport, screen: viewport, deviceScaleFactor: 1,
    // The loopback certificate exception is confined to this disposable context.
    // Only the lost-reply tests need to intercept traffic ahead of the worker.
    ignoreHTTPSErrors: true, serviceWorkers: pwa ? "allow" : "block"
  });
  const unexpected = [];
  await context.route("**/*", route => {
    if (new URL(route.request().url()).origin === origin) return route.continue();
    unexpected.push("unexpected origin");
    return route.abort();
  });
  const control = createInterface({ input: process.stdin });
  const input = control[Symbol.asyncIterator]();
  context.setDefaultTimeout(12000);
  context.on("page", tab => tab.on("pageerror", error => unexpected.push(error.message)));
  const messages = [];
  async function openPage() {
    const tab = await context.newPage();
    tab.on("websocket", socket => {
      if (socket.url() !== origin.replace("https:", "wss:") + "/ws?gallery=1") unexpected.push("unexpected socket");
      socket.on("framereceived", ({ payload }) => messages.push(JSON.parse(payload)));
    });
    return tab;
  }
  let page = await openPage();
  const a = '#frames button[title="A.JPG"]';
  const b = '#frames button[title="B.JPG"]';
  const get = selector => page.locator(selector);
  const press = (selector, tab = page) => touch ? tab.locator(selector).tap() : tab.locator(selector).click();
  const screen = async (name, tab = page) => {
    const folder = process.env.ROUNDTRIP_REPORT;
    if (folder) await tab.screenshot({ path: path.join(folder, engine + "-" + name + ".png") });
  };
  async function controlled() {
    await page.waitForFunction(() => navigator.serviceWorker?.controller?.state === "activated");
    assert.equal(await page.evaluate(() => navigator.serviceWorker.controller.scriptURL),
      origin + "/offline.js?device=tablet&site=2");
  }
  async function preview(frame) {
    await press(frame);
    const name = await get(frame).getAttribute("title");
    const photo = get('#stage img[alt="' + name + '"]');
    await photo.waitFor();
    await photo.evaluate(image => image.decode());
    assert.equal(await photo.evaluate(image => image.naturalWidth), 2560);
  }
  async function offlinePage(stars) {
    page = await openPage();
    const shell = await page.goto(origin);
    await controlled();
    const budget = Number(await shell.headerValue("x-luma-budget"));
    assert.ok(budget > 0 && budget <= 2 * 1024 ** 3);
    await get("#sync").filter({ hasText: "离线" }).waitFor();
    assert.equal(await get("#frames button").count(), 2);
    assert.equal(await get(a + " small").textContent(), stars);
    for (const frame of [a, b]) await get(frame + " img").evaluate(img => img.decode());
    await preview(a);
  }
  async function pending(count) {
    await page.getByText("离线 · 待同步 · " + count, { exact: true }).waitFor();
    await get("#resend").waitFor();
    assert.equal(await get(a + " small").textContent(), "★★★★");
  }
  async function disconnected() {
    await preview(b);
    for (const frame of [a, b]) await get(frame + " img").evaluate(img => img.decode());
    await page.close();
    console.log("cached");
    assert.equal((await input.next()).value, "offline");
    await offlinePage("★★★");
    await screen("offline");
    await press('[aria-label="4 星"]');
    await pending(1);
    await screen("pending");
    await preview(b);
    await press("#organize");
    await get("#mark-name").fill("断网");
    await press("#mark-add");
    await pending(2);
    await page.close();
    await offlinePage("★★★★");
    await pending(2);
    await screen("reopened");
    await preview(b);
    await press("#organize");
    await get("#memberships button").filter({ hasText: "标签 · 断网" }).waitFor();
    await screen("tag");
    await press("#organize");
    await preview(a);
    console.log("reopened");
    await get("#sync").filter({ hasText: /^已保存$/ }).waitFor();
    assert.ok(await get("#resend").isHidden());
  }
  async function lostReply() {
    // The server commits the first request through Caddy. Only its reply is lost.
    const edits = [];
    let receipt;
    await page.route(origin + "/api/ratings", async route => {
      edits.push(route.request().postDataJSON());
      if (edits.length > 1) return route.continue();
      const response = await route.fetch({ maxRedirects: 0 });
      receipt = response.ok() ? await response.json() : response.status();
      return route.abort();
    });
    await press('[aria-label="4 星"]');
    await get("#resend").waitFor();
    assert.equal(receipt?.status, "accepted", JSON.stringify(receipt));
    assert.equal(receipt.id, edits[0].id);
    assert.deepEqual(receipt.rating, { stars: 4, base: [receipt.id] });
    assert.match(await get("#sync").textContent(), /待同步 · 1/);
    assert.doesNotMatch(await get("#sync").textContent(), /已保存/);
    await screen("pending");

    // The saved view exists, but the first request for its photos never arrives.
    await page.route(url => url.origin === origin && url.pathname === "/api/photos" && url.searchParams.has("view"),
      route => route.abort(), { times: 1 });
    await press("#views");
    await get("#view-text").fill("B.JPG");
    await get("#view-order").selectOption("ascending");
    await get("#view-name").fill("仅 B");
    await press("#save-album");
    await get("#message button").waitFor();
    assert.equal(await get("#frames [aria-current]").textContent(), "A.JPG★★★★");
    await press("#grid");
    assert.equal(await get("#order").innerText(), "拍摄日 ↓ · 当天时间 ↑");
    assert.match(await get("#sync").textContent(), /待同步 · 1/);
    await screen("range");
    await press("#message button");
    await get("#view-status").filter({ hasText: "仅 B" }).waitFor();
    assert.equal(await get("#order").innerText(), "路径升序");
    assert.equal(await get("#frames").textContent(), "B.JPG");
    assert.match(await get("#sync").textContent(), /待同步 · 1/);

    await page.reload();
    await get("#sync").filter({ hasText: "已保存" }).waitFor();
    assert.deepEqual(edits, [edits[0], edits[0]], "replay the durable edit, including the original ID and base");
  }

  try {
    await page.goto(origin);
    await get("input[type=password]").fill("password-for-test");
    await press("form button");
    await get("#message").filter({ hasText: "无法读取图库" }).waitFor();
    if (pwa) await controlled();
    assert.equal(await get("#frames button").count(), 0);
    console.log("empty");
    await get(a).waitFor();
    assert.equal(await get("#frames button").count(), 2);
    assert.ok(messages.some(m => m.username === "admin" && m.version), "authenticated gallery WSS");
    await press("#analysis");
    await get("#analysis-inventory").filter({ hasText: "就绪 2 组" }).waitFor();
    assert.ok(await get("#analysis-controls").isHidden());
    assert.ok(await get("#analysis-scope").isDisabled());
    await press("#analysis-close");
    console.log("ingested");
    assert.equal((await input.next()).value, "paired");
    await get(a + " small").filter({ hasText: /^★★★$/ }).waitFor();
    await preview(a);
    await screen("paired");

    if (pwa) await disconnected();
    else await lostReply();
    assert.equal(await get(a + " small").textContent(), "★★★★");
    if (!pwa) await press(a);
    await press("#zoom");
    const image = await get('#stage img[alt="A.JPG"][src$="/full"]').elementHandle();
    await image.evaluate(img => img.decode());
    assert.equal(await image.evaluate(img => img.naturalWidth), 2880);
    assert.ok(await image.evaluate(img => img.width > img.parentElement.clientWidth));
    await screen("saved");
    console.log("saved");

    await get('#clear[aria-pressed="true"]').waitFor({ timeout: 30000 });
    assert.equal(await get(a + " small").textContent(), "");
    assert.ok(await image.evaluate(img => img.isConnected));
    assert.equal(await get("#zoom").getAttribute("aria-pressed"), "true");
    await screen("cleared");

    // Keep A open at full resolution. Make the competing choice on a second
    // already loaded tab while only Caddy and the backed-up files remain.
    const tab = await context.newPage();
    await tab.goto(origin);
    await press(b, tab);
    await tab.locator('#stage img[alt="B.JPG"]').evaluate(img => img.decode());
    const status = tab.locator("#sync");
    const greetingCount = messages.filter(m => m.username === "admin").length;
    console.log("cleared");
    assert.equal((await input.next()).value, "stopped");
    const failed = tab.waitForResponse(origin + "/api/ratings");
    await press('[aria-label="5 星"]', tab);
    const rejected = await failed;
    assert.equal(rejected.status(), 502);
    await tab.locator("#resend").waitFor();
    assert.equal(await tab.locator(b + " small").textContent(), "★★★★★");
    await screen("queued", tab);
    assert.match(await status.textContent(), /待同步 · 1/);
    const retry = tab.waitForResponse(r => r.url() === origin + "/api/ratings" && r.ok());
    console.log("queued");
    assert.deepEqual((await retry).request().postDataJSON(), rejected.request().postDataJSON());
    await status.filter({ hasText: "已保存" }).waitFor();
    console.log("reconnected");
    await get(b + " small").filter({ hasText: "冲突" }).waitFor({ timeout: 30000 });
    assert.ok(await image.evaluate(img => img.isConnected));
    assert.ok(messages.filter(m => m.username === "admin").length > greetingCount, "new authenticated WSS");
    await screen("conflict");
    await status.filter({ hasText: "评分冲突" }).waitFor();
    assert.ok(await tab.locator("#clear").isDisabled());
    await screen("disputed", tab);
    assert.deepEqual(unexpected, []);
    console.error("PASS ·", browser.version(), engine, viewport, "Caddy HTTPS + WSS, reload, clear, reconnect");
    console.log("conflict");
  } catch (error) {
    await screen("failure").catch(() => {});
    throw error;
  } finally { control.close(); }
}

(async () => {
  const browser = await (touch ? webkit : chromium).launch({ headless: true });
  try { await run(browser); } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
