// Run only under test_web.sh against its synthetic two-subject gallery.
const assert = require("node:assert/strict");
const { createHash, X509Certificate } = require("node:crypto");
const { readFileSync } = require("node:fs");
const { webkit, chromium } = require("playwright");
const { PGHOST, WEB_IP, WEB_PORT, WEB_ORIGINALS, SCENE_REPORT } = process.env;

async function check(engine, viewport, mobile = true) {
  const origin = "https://127.0.0.1:" + WEB_PORT;
  // Chromium checks the worker script outside the Playwright context. Pin only
  // this disposable Caddy instance's public leaf key, leaving system trust alone.
  const path = PGHOST + "/test_people_search/caddy/certificates/local/127.0.0.1/127.0.0.1.crt";
  const key = new X509Certificate(readFileSync(path)).publicKey.export({ type: "spki", format: "der" });
  const pin = createHash("sha256").update(key).digest("base64");
  const browser = await engine.launch(engine === chromium ? { args: ["--ignore-certificate-errors-spki-list=" + pin] } : {});
  try {
    const context = await browser.newContext({ viewport, hasTouch: true, isMobile: mobile, ignoreHTTPSErrors: engine === webkit });
    await context.route("**/*", route => new URL(route.request().url()).origin === origin ?
      route.continue() : route.abort());
    const page = await context.newPage();
    const errors = [];
    page.setDefaultTimeout(8000);
    page.on("pageerror", error => errors.push(error.message));
    page.on("console", message => {
      if (message.type() === "error") console.log("Browser error", message.text());
    });
    const pitch = page.locator('#conditions select[aria-label="机位"]');
    const device = engine.name() + "-" + viewport.width;
    const name = "秋景选片 " + device;
    async function search(expected, button = "#search") {
      const result = page.waitForResponse(r => r.url().endsWith("/api/search"));
      await page.tap(button);
      const response = await result;
      assert.equal(response.status(), 200);
      assert.equal(response.request().postDataJSON().strictOnly, true);
      assert.equal((await response.json()).count, expected);
      await page.waitForFunction(n => document.querySelectorAll("#frames button").length === n, expected);
    }
    await page.goto(origin);
    await page.fill("[name=password]", "password-for-test");
    await page.tap("form button");
    await page.waitForSelector("#frames button");
    await page.waitForFunction(() => navigator.serviceWorker.controller?.state === "activated");
    await page.selectOption("#collection", "album:秋景");
    await page.waitForFunction(() => document.querySelector("#collection").value === "album:秋景");
    await page.tap("#filter");
    await page.fill("#description", "四星以上、85mm、逆光仰拍、持剑的甘雨");
    await page.tap("#search");
    await pitch.waitFor();
    assert.equal(await page.inputValue("#description"), "逆光");
    assert.equal(await pitch.inputValue(), "仰拍");
    assert.equal(await page.locator("#conditions > div").count(), 5);
    const strict = page.getByRole("button", { name: "仅查条件" });
    assert.equal(await strict.count(), 1);
    await search(1, "#strict-search");
    if (!await page.locator("#applied-search").evaluate(node => node.open)) await page.tap("#applied-title");
    assert.match(await page.innerText("#applied-rules"), /同一人.*姿势持剑.*角色甘雨/s);
    if (SCENE_REPORT) {
      await page.waitForFunction(() => document.querySelector("#frames img")?.naturalWidth > 0);
      await page.locator("#applied-search").evaluate(node => node.scrollIntoView({ block: "center" }));
      await page.screenshot({ path: SCENE_REPORT + "/" + device + "-phrase.png" });
    }
    await page.tap("#reset-search");
    await page.fill("#description", "四星以上、85mm、机位仰拍、背景枫叶、背景月亮、模特甲、发色深蓝、服装颜色白、瞳色金、角色甘雨、姿势持剑、动作扶帽");
    await page.tap("#search");
    assert.equal(await page.locator("#conditions > div").count(), 12);
    const action = page.locator("#conditions > div").last().locator("input").first();
    assert.equal(await action.inputValue(), "扶帽");
    await search(0); // A different subject is touching the hat.
    await action.fill("举左手");
    assert.equal(await pitch.inputValue(), "仰拍");
    await pitch.selectOption("俯拍");
    await search(0);
    await pitch.selectOption("仰拍");
    const clothing = page.locator("#conditions > div").nth(7).locator("input").first();
    await clothing.fill("绿");
    await search(0);
    await clothing.fill("白");
    await search(1);
    await page.waitForFunction(() => document.querySelector("#frames img")?.naturalWidth > 0);
    await action.evaluate(node => node.scrollIntoView({ block: "center" }));
    if (SCENE_REPORT) await page.screenshot({ path: SCENE_REPORT + "/" + device + "-query.png" });
    const layout = await page.locator("#semantic").evaluate(panel => {
      const inputs = panel.querySelectorAll("#conditions select,#conditions input:not([hidden], [type=checkbox]),#semantic > label");
      const search = document.querySelector("#search").getBoundingClientRect();
      return { cramped: [...inputs].some(node => node.offsetHeight < 44 || node.offsetWidth < 44),
        overflow: panel.scrollWidth > panel.clientWidth, visible: search.top >= 0 && search.bottom <= innerHeight };
    });
    assert.deepEqual(layout, { cramped: false, overflow: false, visible: true });
    await page.tap("#views");
    await page.fill("#view-name", name);
    await page.tap("#save-album");
    await page.locator("#view-status").filter({ hasText: name }).waitFor();
    await page.reload();
    await page.waitForSelector("#frames button");
    await page.tap("#views");
    await page.locator("#saved-list button").filter({ hasText: name }).tap();
    await page.locator("#view-status").filter({ hasText: name }).waitFor();
    assert.equal(await page.inputValue("#collection"), "album:秋景");
    assert.equal(await pitch.inputValue(), "仰拍");
    await page.tap("#views");
    await page.tap("#save-position");
    await page.locator("#view-status").filter({ hasText: "续选" }).waitFor();
    await page.reload();
    await page.waitForSelector("#frames button");
    await page.tap("#views");
    await page.getByRole("button", { name: "继续上次选片" }).tap();
    await page.locator("#view-status").filter({ hasText: "续选" }).waitFor();
    assert.equal(await page.locator("#conditions > div").count(), 12);
    assert.equal(await action.inputValue(), "举左手");
    assert.equal(await page.inputValue("#collection"), "album:秋景");
    assert.match(await page.innerText("#frames"), /同框\.ARW/);
    assert.deepEqual(errors, []);
    if (!await page.locator("#applied-search").evaluate(node => node.open)) await page.tap("#applied-title");
    await page.locator("#applied-search").evaluate(node => node.scrollIntoView({ block: "center" }));
    assert.match(await page.innerText("#applied-rules"), /机位仰拍.*背景枫叶.*背景月亮.*同一人.*模特甲.*发色深蓝.*服装颜色白.*瞳色金.*角色甘雨.*姿势持剑.*姿势举左手/s);
    await page.waitForFunction(() => document.querySelector("#frames img")?.naturalWidth > 0);
    if (SCENE_REPORT) await page.screenshot({ path: SCENE_REPORT + "/" + device + "-resume.png" });
    // A second authenticated client withdraws and later confirms the pose.
    // The open bookmark must lose and regain its member without a page reload.
    const second = await context.newPage();
    await second.goto(origin + "/api/photos");
    async function correct(tags, expected) {
      const status = await second.evaluate(async tags => {
        const revision = (await (await fetch("/api/photos")).json()).items[0].revision;
        const url = "/api/people/" + revision;
        const { people } = await (await fetch(url)).json();
        const { id, version: base, person } = people.find(row => row.person.role === "primary");
        const version = crypto.randomUUID().toUpperCase();
        return (await fetch(url, { method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ id, base, version, person: { ...person, pose: { subject: id, tags } } }) })).status;
      }, tags);
      assert.equal(status, 200);
      await page.waitForFunction(n => document.querySelectorAll("#frames button").length === n, expected);
    }
    await correct(undefined, 0);
    await correct(["持剑", "举左手"], 1);
    await second.close();
    assert.deepEqual(errors, []);
    console.log("PASS", engine.name(), browser.version(), viewport, "PWA, strict query, scene edits, album and resume");
  } finally {
    await browser.close();
  }
}

async function run() {
  assert.match(PGHOST, /^\/tmp\/luma48-test\.[a-zA-Z0-9]+$/);
  assert.equal(WEB_ORIGINALS, PGHOST + "/originals");
  assert.equal(WEB_IP, "127.0.0.1");
  assert.match(WEB_PORT, /^\d+$/);
  await check(webkit, { width: 1194, height: 834 });
  await check(chromium, { width: 1440, height: 900 }, false);
  await check(chromium, { width: 390, height: 844 });
}

run().catch(error => { console.error(error); process.exitCode = 1; });
