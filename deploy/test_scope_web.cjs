// Optional isolated touch check. Use LUMA_TEST_SCOPE_WEBKIT=1 sh test_web.sh scope.
const assert = require("node:assert/strict");
const { webkit, chromium } = require("playwright");

async function run() {
  const { PGHOST, WEB_IP, WEB_PORT, WEB_ORIGINALS, SCOPE_REPORT } = process.env;
  assert.match(PGHOST, /^\/tmp\/luma48-test\.[a-zA-Z0-9]+$/);
  assert.equal(WEB_ORIGINALS, PGHOST + "/originals");
  assert.equal(WEB_IP, "127.0.0.1");
  assert.match(WEB_PORT, /^\d+$/);
  const origin = "https://127.0.0.1:" + WEB_PORT;
  const target = process.argv[2];
  const current = target === "current";
  const viewport = current ? { width: 390, height: 790 } : { width: 1133, height: 744 };
  const pose = Boolean(process.argv[3]);
  const engine = process.argv[3] || "webkit";
  const browser = await ({ webkit, chromium })[engine].launch();
  try {
    const context = await browser.newContext({ viewport, hasTouch: true, isMobile: true,
      ignoreHTTPSErrors: true, serviceWorkers: "block" });
    await context.route("**/*", route => new URL(route.request().url()).origin === origin ?
      route.continue() : route.abort());
    const page = await context.newPage();
    page.setDefaultTimeout(8000);
    const errors = [];
    page.on("pageerror", e => errors.push(e.message));
    await page.goto(origin);
    await page.fill("[name=password]", "password-for-test");
    await page.tap("form button");
    await page.waitForSelector("#frames button");
    if (current) {
      await page.tap("#analysis");
      await page.waitForSelector("#analysis-summary");
      assert.equal(await page.isVisible("#analysis-module"), false);
      assert.deepEqual(await page.locator("#analysis-modules strong").allInnerTexts(),["SAM 白模","Gemma 2 · 560","人脸识别"]);
      assert.ok(await page.locator("#analysis-dialog").evaluate(dialog => dialog.scrollWidth <= dialog.clientWidth));
      assert.ok(await page.locator("#analysis-pause").evaluate(button => button.offsetHeight >= 44 && button.offsetWidth >= 44));
      await page.tap("#analysis-manage");
    } else {
      await page.tap("#filter");
      await page.tap("#analysis-page");
    }
    if (pose) {
      if (!current) await page.waitForFunction(() => document.querySelector("#analysis-status").textContent.includes("未启用"));
      await page.selectOption("#analysis-module", "pose");
      await page.waitForFunction(() => document.querySelector("#analysis-version").textContent.startsWith("pose/"));
      assert.match(await page.innerText("#analysis-dependency"), /Mac.*JPEG.*PNG/);
    }
    if (current) await page.selectOption("#analysis-scope", "current");
    await page.waitForSelector("#analysis-enqueue");
    assert.match(await page.innerText("#analysis-enqueue"), current ? /^派发当前照片 · 1 张$/ : /^派发本页 · [1-9]\d* 张$/);
    const hint = page.locator("#analysis-hint");
    const before = await hint.innerText();
    assert.match(before, /未排队 [1-9]/);
    assert.equal(await page.inputValue("#analysis-scope"), target);
    const check = await page.locator("#analysis-dialog").evaluate(dialog => ({
      overflow: dialog.scrollWidth > dialog.clientWidth,
      cramped: [...dialog.querySelectorAll("button,input,select")].filter(el =>
        el.offsetWidth && (el.offsetHeight < 44 || el.offsetWidth < 44)).map(el => el.id || el.textContent)
    }));
    const prefix = pose ? "pose-" + engine + "-" : "";
    if (SCOPE_REPORT) await page.screenshot({ path: SCOPE_REPORT + "/" + prefix + target + ".png" });
    assert.deepEqual(check, { overflow: false, cramped: [] });
    let message;
    page.once("dialog", d => { message = d.message(); return d.dismiss(); });
    await page.tap("#analysis-enqueue");
    assert.equal(await hint.innerText(), before);
    assert.match(message, /整张原片/);
    if (pose) assert.match(message, /SAM/);
    page.once("dialog", d => d.accept());
    await page.tap("#analysis-enqueue");
    await page.waitForFunction(() => document.getElementById("analysis-hint").textContent.includes("未排队 0"));
    assert.match(await page.innerText("#analysis-status"), /手动暂停/);
    await page.tap("#analysis-refresh");
    await page.waitForFunction(() => document.getElementById("analysis-hint").textContent.includes("未排队 0"));
    const summary = await page.innerText("#analysis-progress");
    const rows = page.locator("#analysis-tasks li:not([data-state=excluded])");
    const total = await rows.count();
    assert.ok(current ? total === 1 : pose ? total === 3 : total >= 4);
    assert.ok(summary.includes("0 / "+total+" 张已完成") && summary.includes("等待 "+total));
    assert.equal(await page.locator("#analysis-tasks [data-state=waiting]").count(), total);
    if (pose) {
      assert.match(await page.innerText("#analysis-cost"), /姿态结果.*B/);
      await page.tap("#analysis-sample");
      await page.waitForFunction(() => document.querySelector("#analysis-status").textContent.includes("采样 20"));
      await page.tap("#analysis-save");
      await page.waitForFunction(() => document.querySelector("#analysis-status").textContent.includes("手动暂停") &&
        !document.querySelector("#analysis-status").textContent.includes("采样"));
      await page.selectOption("#analysis-module", "semantic");
      await page.waitForFunction(() => document.querySelector("#analysis-status").textContent.includes("未启用"));
      assert.equal(await page.isVisible("#analysis-report"), false);
    }
    await page.tap("#analysis-close");
    assert.deepEqual(errors, []);
    console.log("PASS", engine, pose ? "pose" : "semantic", target, viewport, summary);
  } finally {
    await browser.close();
  }
}

run().catch(error => { console.error(error); process.exitCode = 1; });
