// Touch UI against test_web.sh's isolated gallery. Headless WebKit, no real profile or trust changes.
const assert = require("node:assert/strict");
const { webkit } = require("playwright");
const { PGHOST, WEB_IP, WEB_PORT, WEB_ORIGINALS, COLORS_REPORT } = process.env;

async function check(browser, viewport) {
  const origin = "https://127.0.0.1:" + WEB_PORT;
  const context = await browser.newContext({ viewport, hasTouch: true, isMobile: true,
    ignoreHTTPSErrors: true, serviceWorkers: "block" });
  await context.route("**/*", route => new URL(route.request().url()).origin === origin ?
    route.continue() : route.abort());
  const page = await context.newPage();
  page.setDefaultTimeout(8000);
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  const primary = page.locator("#people-list button").filter({ hasText: "主要" });
  const secondary = page.locator("#people-list button").filter({ hasText: "次要" });
  async function open() {
    await page.waitForSelector("#frames button");
    await page.tap("#organize");
    await page.tap("#people");
    await primary.tap();
  }
  async function save() {
    const reply = page.waitForResponse(r => r.url().includes("/api/people/") && r.request().method() === "POST");
    await page.tap("#person-save");
    assert.equal((await reply).status(), 200);
    await page.waitForSelector("#person-save:enabled");
    assert.equal(await page.innerText("#people-status"), "此人已保存");
  }
  async function fill(hair, clothing, iris) {
    await page.fill("#person-hair", hair);
    await page.fill("#person-clothing", clothing);
    await page.fill("#person-iris", iris);
  }
  try {
    await page.goto(origin);
    await page.fill("[name=password]", "password-for-test");
    await page.tap("form button");
    await open();
    assert.equal(await page.inputValue("#person-hair"), "银色、深蓝");
    await fill("冰蓝、粉", "白、蓝", "金、紫");
    await page.locator("#person-colors").evaluate(node => node.scrollIntoView({ block: "center" }));
    const layout = await page.locator("#people-panel").evaluate(dialog => ({
      saveVisible: dialog.querySelector("#person-save").getBoundingClientRect().top >= 0 &&
        dialog.querySelector("#person-save").getBoundingClientRect().bottom <= innerHeight,
      overflow: dialog.scrollWidth > dialog.clientWidth,
      cramped: [...dialog.querySelectorAll("#person-colors input,#person-colors button,#person-save")].filter(el =>
        el.offsetHeight < 44 || el.offsetWidth < 44).map(el => el.id)
    }));
    if (COLORS_REPORT) await page.screenshot({ path: COLORS_REPORT + "/colors-" + viewport.width + ".png" });
    assert.deepEqual(layout, { overflow: false, cramped: [], saveVisible: true });
    await page.tap("#people-close");
    assert.equal(await page.isVisible("#person-colors"), false);
    await page.tap("#people");
    await secondary.tap();
    assert.equal(await page.inputValue("#person-iris"), "");
    await primary.tap();
    assert.equal(await page.inputValue("#person-iris"), "金、紫");
    await save();
    await secondary.tap();
    assert.equal(await page.inputValue("#person-hair"), "黑");
    assert.equal(await page.inputValue("#person-iris"), "");
    await page.reload();
    await open();
    assert.equal(await page.inputValue("#person-iris"), "金、紫");
    await page.tap("#people-close");
    await page.tap("#filter");
    await page.fill("#description", "模特甲、发色冰蓝、服装颜色蓝、瞳色紫色");
    await page.tap("#search");
    const result = page.waitForResponse(r => r.url().includes("/api/search"));
    await page.tap("#search");
    assert.equal((await (await result).json()).count, 1);
    await page.reload();
    await open();
    await page.tap("#clear-person-colors");
    await save();
    assert.equal(await page.inputValue("#person-iris"), "");
    await fill("银色、深蓝", "黑、白", "金、红");
    await save();
    assert.deepEqual(errors, []);
    console.log("PASS WebKit", viewport, "edit, separate subjects, reload, strict search, clear and re-confirm");
  } finally {
    await context.close();
  }
}

async function run() {
  assert.match(PGHOST, /^\/tmp\/luma48-test\.[a-zA-Z0-9]+$/);
  assert.equal(WEB_ORIGINALS, PGHOST + "/originals");
  assert.equal(WEB_IP, "127.0.0.1");
  assert.match(WEB_PORT, /^\d+$/);
  const browser = await webkit.launch();
  try {
    for (const [width, height] of [[1133, 744], [744, 1133], [390, 790]]) {
      await check(browser, { width, height });
    }
  } finally {
    await browser.close();
  }
}

run().catch(error => { console.error(error); process.exitCode = 1; });
