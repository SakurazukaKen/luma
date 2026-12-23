// node --test deploy/test_trackpad_web.cjs. Only synthetic assets, no running site.
const test = require("node:test");
const assert = require("node:assert/strict");
const { chromium, webkit } = require("playwright");

async function gallery(t, engine, { live, portrait, folders, count = 48 } = {}) {
  const browser = await engine.launch();
  t.after(() => browser.close());
  const viewport = portrait ? { width: 1728, height: 941 } : { width: 1280, height: 900 };
  const page = await browser.newPage({ viewport, serviceWorkers: "block" });
  const [width, height] = portrait ? [1707, 2560] : [1920, 1200];
  await page.addInitScript(() => Object.defineProperty(navigator, "serviceWorker", { value: undefined }));
  page.setDefaultTimeout(4000);
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  t.after(() => assert.deepEqual(errors, []));
  const items = Array.from({ length: count }, (_, i) => ({
    name: i + ".JPG", revision: String(i), photo: String(i), files: [], rating: { stars: 0, base: [] }
  }));
  const version = { online: true, inventory: "1", journal: "0" };
  if (live) await page.routeWebSocket("**/*", socket => {
    live.removeFirst = () => {
      items.shift();
      version.inventory = "2";
      socket.send(JSON.stringify({ version }));
    };
  });
  await page.route("**/*", route => {
    const { pathname, searchParams } = new URL(route.request().url());
    const file = name => route.fulfill({ path: __dirname + "/web/" + name });
    if (pathname === "/") return file("index.html");
    if (pathname === "/luma.png" || /^\/static\/[\w-]+\.(js|css)$/.test(pathname)) return file(pathname.split("/").pop());
    if (pathname === "/api/selection") {
      assert.deepEqual(route.request().postDataJSON(), { active: true });
      return route.fulfill({ json: {state:"ok", remaining:120} });
    }
    if (pathname === "/api/folders") return route.fulfill({
      json: folders || { inventory: version.inventory, count: items.length, folders: { "261221": items.length } }
    });
    if (pathname === "/api/photos") {
      const start = Number(searchParams.get("offset")), limit = Number(searchParams.get("limit"));
      return route.fulfill({ json: { online: true, version, items: items.slice(start, start + limit), count: items.length } });
    }
    if (/^\/api\/photos\/\d+\/(thumb|preview|full)$/.test(pathname)) return route.fulfill({
      contentType: "image/svg+xml", body: `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}"><circle r="300"/></svg>`
    });
    errors.push(pathname);
    return route.abort();
  });
  await page.goto(live ? "https://gallery.invalid/" : "http://gallery.invalid/");
  await page.locator("#frames button").first().waitFor();
  return page;
}

for (const engine of [chromium, webkit]) {
  test(engine.name() + " drags a prefetched preview across a page boundary and hands it off once", async t => {
    const page = await gallery(t, engine, { count: 73 });
    const images = [];
    page.on("request", request => {
      if (/\/(preview|full)$/.test(request.url())) images.push(new URL(request.url()).pathname);
    });
    await page.locator("#frames button").last().click();
    const stage = page.locator("#stage");
    await stage.locator('img[hidden][src$="/72/preview"]').evaluate(img => img.decode());
    const drag = await stage.evaluate(stage => {
      stage.dispatchEvent(new WheelEvent("wheel", { deltaY: 94, cancelable: true }));
      return stage.querySelector("canvas")?.getBoundingClientRect().y > stage.getBoundingClientRect().y;
    });
    assert.ok(drag);
    await page.waitForFunction(() => document.querySelector("#frames [aria-current]").title === "72.JPG" &&
      document.querySelector("#stage canvas")?.getAnimations().length);
    await stage.locator("canvas").waitFor({ state: "detached" });
    assert.equal(await stage.locator("img:visible").getAttribute("alt"), "72.JPG");
    assert.deepEqual(images, ["/api/photos/71/preview", "/api/photos/72/preview"]);
  });

  test(engine.name() + " discards the cross-page drag if the listing fails or another frame is selected", async t => {
    const page = await gallery(t, engine, { count: 73 });
    await page.locator("#frames button").last().click();
    const stage = page.locator("#stage");
    await stage.locator('img[hidden][src$="/72/preview"]').evaluate(img => img.decode());
    const pending = Promise.withResolvers();
    let fail = true;
    await page.route(/offset=72&limit=72/, route => fail ? route.abort() : pending.resolve(route));
    await stage.hover();
    await page.mouse.wheel(0, 94);
    await page.locator("#message button").waitFor();
    assert.equal(await stage.locator("canvas").count(), 0);
    assert.deepEqual(await stage.locator("img:visible").boundingBox(), await stage.boundingBox());
    assert.equal(await stage.locator("img:visible").getAttribute("alt"), "71.JPG");
    fail = false;
    await page.waitForTimeout(180); // A separate stroke after the first scroll's momentum window.
    await page.mouse.wheel(0, 94);
    const listing = await pending.promise;
    await page.locator('#frames [title="70.JPG"]').click();
    await listing.fallback();
    await stage.locator('img[alt="70.JPG"]').waitFor();
    assert.equal(await stage.locator("canvas").count(), 0);
    assert.equal(await page.getAttribute("#frames [aria-current]", "title"), "70.JPG");
  });

  test(engine.name() + " keeps the preceding thumbnail visible until the slow preview takes over", async t => {
    const page = await gallery(t, engine);
    const preview = Promise.withResolvers();
    await page.route("**/api/photos/0/preview", route => preview.resolve(route));
    await page.locator("#frames button").nth(1).click();
    const stage = page.locator("#stage");
    await stage.locator("img[hidden]").evaluate(img => img.decode());
    await page.locator("#frames img").first().evaluate(img => img.decode());
    await stage.hover();
    await page.mouse.wheel(-105, 0);
    await page.waitForFunction(() => document.querySelector("#frames [aria-current]").title === "0.JPG" &&
      document.querySelector("#stage").getAnimations({ subtree: true }).length === 0);
    const thumbnail = stage.locator("canvas");
    assert.deepEqual(await thumbnail.boundingBox(), await stage.boundingBox());
    await (await preview.promise).fallback();
    await stage.locator('img[alt="0.JPG"]').evaluate(img => img.decode());
    await thumbnail.waitFor({ state: "detached" });
    assert.equal(await stage.locator("img:visible").getAttribute("alt"), "0.JPG");
  });

  test(engine.name() + " resists the first edge and skips all motion when reduced motion is enabled", async t => {
    const page = await gallery(t, engine);
    await page.locator("#frames button").first().click();
    const stage = page.locator("#stage");
    await stage.locator("img[hidden]").evaluate(img => img.decode());
    const drag = deltaX => stage.evaluate((stage, deltaX) => {
      const photo = stage.querySelector("img");
      const x = photo.getBoundingClientRect().x;
      stage.dispatchEvent(new WheelEvent("wheel", { deltaX, cancelable: true }));
      return photo.getBoundingClientRect().x - x;
    }, deltaX);
    assert.ok(Math.abs(await drag(-100) - 18) < 0.1);
    await page.waitForFunction(() => {
      const photo = document.querySelector("#stage img");
      return photo.getBoundingClientRect().x === photo.parentElement.getBoundingClientRect().x;
    });
    assert.equal(await page.getAttribute("#frames [aria-current]", "title"), "0.JPG");
    await page.emulateMedia({ reducedMotion: "reduce" });
    assert.equal(await drag(100), 0);
    await stage.locator('img[alt="1.JPG"]').waitFor();
    assert.equal(await stage.locator("canvas").count(), 0);
    assert.equal(await stage.evaluate(el => el.getAnimations({ subtree: true }).length), 0);
  });

  test(engine.name() + " eases a vertical flick into the selected preview exactly once", async t => {
    const page = await gallery(t, engine);
    await page.locator("#frames button").first().click();
    const stage = page.locator("#stage");
    await stage.locator("img[hidden]").evaluate(img => img.decode());
    await stage.hover();
    await page.mouse.wheel(0, 96);
    await page.waitForFunction(() => {
      const stage = document.querySelector("#stage");
      const incoming = stage.querySelector("canvas")?.getBoundingClientRect();
      const frame = stage.getBoundingClientRect();
      return document.querySelector("#frames [aria-current]").title === "1.JPG" && incoming &&
        incoming.y > frame.y + 1 && incoming.y < frame.bottom - 100 && incoming.x === frame.x;
    });
    await stage.locator("canvas").waitFor({ state: "detached" });
    assert.equal(await stage.locator("img:visible").getAttribute("alt"), "1.JPG");
    assert.deepEqual(await stage.locator("img:visible").boundingBox(), await stage.boundingBox());
    assert.equal(await page.getAttribute("#frames [aria-current]", "title"), "1.JPG");
    await stage.locator('img[hidden][src$="/2/preview"]').evaluate(img => img.decode());
  });

  test(engine.name() + " drags both portraits along one axis and springs back after a short scroll", async t => {
    const page = await gallery(t, engine, { portrait: true });
    await page.locator("#frames button").first().click();
    const stage = page.locator("#stage");
    await stage.locator("img[hidden]").evaluate(img => img.decode());
    const before = await stage.boundingBox();
    const drag = await stage.evaluate(stage => {
      stage.dispatchEvent(new WheelEvent("wheel", { deltaX: 35, deltaY: 3, cancelable: true }));
      return [...stage.querySelectorAll("img,canvas")].filter(el => el.getBoundingClientRect().width).map(el => {
        const { x, y } = el.getBoundingClientRect();
        return { x, y, opacity: Number(getComputedStyle(el).opacity) };
      });
    });
    assert.equal(drag.length, 2);
    assert.equal(drag[0].x, before.x - 35);
    assert.equal(drag[0].y, before.y);
    assert.ok(drag[0].opacity < 1 && drag[0].opacity > 0.95);
    assert.ok(drag[1].opacity > 0 && drag[1].opacity < 0.5);
    assert.ok(Math.abs(drag[1].x - drag[0].x - before.height * 1707 / 2560 - 30) < 1);
    await page.waitForFunction(left => {
      const x = document.querySelector("#stage img").getBoundingClientRect().x;
      return left - 35 < x && x < left;
    }, before.x);
    await page.waitForFunction(left => document.querySelector("#stage img").getBoundingClientRect().x === left, before.x);
    assert.equal(await page.getAttribute("#frames [aria-current]", "title"), "0.JPG");
    assert.equal(await stage.locator("img:visible,canvas:visible").count(), 1);
  });

  test(engine.name() + " keeps long date progress readable on desktop and phone", async t => {
    const day = "261221 冬季外拍 · 下午场";
    const page = await gallery(t, engine, { folders: {
      inventory: "1", journal: "1", count: 105231, rated: 23190,
      folders: { [day]: 105231 }, ratedFolders: { [day]: 23190 }
    } });
    const row = page.getByTitle(day, { exact: true });
    for (const [width, height] of [[924, 768], [375, 812], [812, 375]]) {
      await page.setViewportSize({ width, height });
      if (width <= 920) await page.getByRole("button", { name: "选择日期" }).click();
      await row.waitFor();
      assert.equal((await row.locator("small").textContent()).replaceAll(",", ""), "23190/105231");
      assert.ok(await row.evaluate(el => {
        const count = el.querySelector("small"), label = el.querySelector("span");
        return el.scrollWidth <= el.clientWidth && count.scrollWidth <= count.clientWidth &&
          label.clientWidth >= 70 && document.body.scrollWidth <= innerWidth;
      }));
      if (width <= 920) {
        await row.click();
        await row.waitFor({ state: "hidden" });
        const current = page.getByRole("button", { name: "清除日期筛选 " + day });
        await current.waitFor();
        assert.match((await current.textContent()).replaceAll(",", ""), /23190\/105231/);
        assert.ok(await current.evaluate(el => el.scrollWidth <= el.clientWidth));
        await current.click();
      }
    }
  });

  test(engine.name() + " pinches linked comparisons around the pointer and pans both axes", async t => {
    const page = await gallery(t, engine);
    await page.locator("#frames button").first().click();
    await page.click("#compare");
    const images = page.locator("#comparison img");
    const boxes = () => Promise.all([images.first().boundingBox(), images.last().boundingBox()]);
    await page.waitForFunction(() => [...document.querySelectorAll("#comparison img")].every(img => img.naturalWidth));
    const before = await boxes();
    const x = Math.round(before[1].x + before[1].width / 2 + 28);
    const y = Math.round(before[1].y + before[1].height / 2 - 15);
    await page.mouse.move(x, y);
    if (engine === webkit) {
      await images.last().evaluate((img, point) => {
        for (const [type, scale] of [["gesturestart", 1], ["gesturechange", 2.5], ["gesturechange", 3], ["gestureend", 3]]) {
          const event = Object.assign(new Event(type, { bubbles: true, cancelable: true }), point, { scale });
          if (img.dispatchEvent(event)) throw Error(type + " escaped to browser");
        }
      }, { clientX: x, clientY: y });
    } else {
      await page.keyboard.down("Control");
      await page.mouse.wheel(0, -110);
      await page.keyboard.up("Control");
    }
    await page.waitForFunction(width => document.querySelector("#comparison img").getBoundingClientRect().width > width * 2.9, before[0].width);
    const after = await boxes();
    assert.ok(Math.abs(after[1].width / before[1].width - 3) < 0.02);
    assert.ok(Math.abs(after[1].x + (x - before[1].x) * after[1].width / before[1].width - x) < 2);
    assert.ok(Math.abs(after[1].y + (y - before[1].y) * after[1].height / before[1].height - y) < 2);
    await page.mouse.wheel(38, -21);
    await page.waitForFunction(left => document.querySelector("#comparison img").getBoundingClientRect().x < left - 35, after[0].x);
    const panned = await boxes();
    for (const i of [0, 1]) {
      assert.ok(Math.abs(panned[i].x - after[i].x + 38) < 2);
      assert.ok(Math.abs(panned[i].y - after[i].y - 21) < 2);
      assert.equal(panned[i].width, after[i].width);
    }
    assert.equal(await page.evaluate(() => visualViewport.scale), 1);
  });

  test(engine.name() + " live removal of an offscreen selection does not rewind the scrolled grid", async t => {
    const live = {};
    const page = await gallery(t, engine, { live });
    await page.locator("#frames").hover();
    await page.mouse.wheel(0, 850);
    await page.waitForFunction(() => document.querySelector("#frames").scrollTop > 800);
    live.removeFirst();
    await page.locator('#frames [aria-current][title="1.JPG"]').waitFor();
    assert.ok(await page.locator("#frames").evaluate(el => el.scrollTop > 800));
  });

  test(engine.name() + " pans originals natively, pinches in place and can return to fit and original", async t => {
    const page = await gallery(t, engine);
    await page.locator("#frames button").first().click();
    await page.click("#zoom");
    const image = page.locator('#stage img[src$="/full"]');
    await image.waitFor();
    await page.locator("#stage").hover();
    const center = await image.boundingBox();
    await page.mouse.wheel(50, -45);
    await page.waitForFunction(top => document.querySelector("#stage img").getBoundingClientRect().y > top + 40, center.y);
    const before = await image.boundingBox();
    assert.ok(Math.abs(before.x - center.x + 50) < 2);
    const x = 740, y = 260;
    await page.mouse.move(x, y);
    await page.keyboard.down("Control");
    await page.mouse.wheel(0, -30);
    await page.waitForFunction(() => document.querySelector("#stage img").offsetWidth > 1920);
    const after = await image.boundingBox();
    assert.ok(Math.abs(after.x + (x - before.x) * after.width / before.width - x) < 2);
    assert.ok(Math.abs(after.y + (y - before.y) * after.height / before.height - y) < 2);
    await page.mouse.wheel(0, 220);
    await page.keyboard.up("Control");
    await page.locator('#stage img[src$="/preview"]:visible').waitFor();
    assert.equal(await page.innerText("#zoom"), "原大");
    await page.click("#zoom");
    await image.waitFor();
    assert.equal((await image.boundingBox()).width, 1920);
  });

  test(engine.name() + " scrolls the filmstrip on either axis without moving the active photo", async t => {
    const page = await gallery(t, engine);
    const frames = page.locator("#frames");
    await frames.locator("button").first().click();
    await frames.hover();
    await page.mouse.wheel(190, 0);
    await page.waitForFunction(() => document.querySelector("#frames").scrollLeft > 150);
    const left = await frames.evaluate(el => el.scrollLeft);
    await page.mouse.wheel(0, 160);
    await page.waitForFunction(x => document.querySelector("#frames").scrollLeft > x + 125, left);
    assert.equal(await page.getAttribute("#frames [aria-current]", "title"), "0.JPG");
    assert.equal(await page.getAttribute("#stage img:not([hidden])", "alt"), "0.JPG");
  });

  test(engine.name() + " keeps native grid scrolling and the pointed thumbnail in view while pinching", async t => {
    const page = await gallery(t, engine);
    const frames = page.locator("#frames");
    await frames.hover();
    await page.mouse.wheel(0, 610);
    await page.waitForFunction(() => document.querySelector("#frames").scrollTop > 500);
    const card = frames.locator("button").nth(16);
    const before = await card.boundingBox();
    const x = before.x + before.width / 2, y = before.y + before.height / 2;
    await page.mouse.move(x, y);
    await page.keyboard.down("Control");
    await page.mouse.wheel(0, -65);
    await page.keyboard.up("Control");
    await page.waitForFunction(w => document.querySelector("#frames button").offsetWidth > w + 25, before.width);
    const after = await card.boundingBox();
    assert.ok(Math.abs(after.y + after.height / 2 - y) < 3);
    assert.equal(await page.evaluate(() => visualViewport.scale), 1);
    assert.equal(await page.getAttribute("#frames [aria-current]", "title"), "0.JPG");
  });

  test(engine.name() + " scrolls through portraits and pinches around the pointer", async t => {
    const page = await gallery(t, engine, { portrait: true });
    await page.locator("#frames button").first().click();
    await page.locator("#stage").hover();
    await page.mouse.wheel(0, 80);
    const image = page.locator('#stage img[alt="1.JPG"]');
    await image.waitFor();
    const before = await image.boundingBox();
    const x = Math.round(before.x + before.width / 2 + 28), y = Math.round(before.y + before.height * 0.55);
    await page.mouse.move(x, y);
    await page.keyboard.down("Control");
    await page.mouse.wheel(0, -150);
    await page.keyboard.up("Control");
    await page.locator('#zoom[aria-pressed="true"]').waitFor();
    assert.equal(await page.locator("#stage canvas").count(), 0);
    const after = await image.boundingBox();
    assert.ok(after.width > before.width);
    assert.ok(Math.abs(after.x + (x - before.x) * after.width / before.width - x) < 2);
    assert.ok(Math.abs(after.y + (y - before.y) * after.height / before.height - y) < 2);
    assert.equal(await page.evaluate(() => visualViewport.scale), 1);
    await page.mouse.wheel(38, -21);
    await page.waitForFunction(left => document.querySelector("#stage img").getBoundingClientRect().x < left - 35, after.x);
    const panned = await image.boundingBox();
    assert.ok(Math.abs(panned.y - after.y - 21) < 2);
    await page.click("#zoom");
    assert.deepEqual(await image.boundingBox(), before);
    assert.equal(await page.innerText("#zoom"), "原大");
  });
}
