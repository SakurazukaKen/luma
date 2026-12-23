// Only for test_web.sh comparison --chromium/--webkit. No user data or global CA changes.
const assert = require("node:assert/strict");
const { stylePair } = require("./pose-style-fixture.cjs");
const { execFileSync } = require("node:child_process");
const { chromium, webkit, devices } = require("playwright");
const origin = process.argv[2];
const { PGHOST, WEB_ORIGINALS, WEB_TEST_BROWSER: engine, POSE_REPORT } = process.env;
assert.match(PGHOST, /^\/tmp\/luma48-test\.[a-zA-Z0-9]+$/);
assert.equal(WEB_ORIGINALS, PGHOST + "/originals");
assert.match(origin, /^https:\/\/127\.0\.0\.1:\d+$/);
assert.ok(["chromium", "webkit"].includes(engine));
const tablet = engine === "webkit";
const viewport = tablet ? { width: 1194, height: 834 } : { width: 1280, height: 820 };

function syntheticMesh(number) {
  const {data} = stylePair();
  const width = 900, height = 600;
  const pixels = Math.hypot(width,height)*50/Math.hypot(36,24);
  const offset = (number === 1 ? -.25 : .25)*width;
  const xyz = Buffer.from(data.vertices,"base64");
  for (let i=0; i<xyz.length; i+=12) {
    const z = xyz.readFloatLE(i+8);
    xyz.writeFloatLE((offset*z+800*xyz.readFloatLE(i))/pixels,i);
    xyz.writeFloatLE(800*xyz.readFloatLE(i+4)/pixels,i+4);
  }
  return {...data,width,height,vertices:xyz.toString("base64")};
}

async function run(browser) {
  const context = await browser.newContext({ ...(tablet && devices["iPad Pro 11"]),
    viewport, screen: viewport, deviceScaleFactor: 1, ignoreHTTPSErrors: true,
    serviceWorkers: tablet ? "allow" : "block" });
  const errors = [], requests = [];
  context.setDefaultTimeout(6000);
  await context.route("**/*", route => {
    if (new URL(route.request().url()).origin === origin) return route.continue();
    errors.push("unexpected origin");
    return route.abort();
  });
  let capturing;
  context.on("page", page => {
    page.on("pageerror", error => errors.push(error.message));
    page.on("console", entry => {
      // Playwright synchronizes WebKit screenshots by inserting "body {}".
      // The viewer deliberately disallows that injected inline stylesheet.
      if (tablet && page === capturing && entry.text().startsWith("Refused to apply a stylesheet")) return;
      if (/security policy/i.test(entry.text())) errors.push(entry.text());
    });
  });
  const endpoint = origin + "/api/pose-comparison";
  context.on("request", request => {
    if (request.url() === endpoint) requests.push(request);
  });
  const press = locator => tablet ? locator.tap() : locator.click();
  const paint = tab => tab.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve()))));
  const screen = async (tab, name) => {
    await paint(tab);
    if (POSE_REPORT) {
      capturing = tab;
      try { await tab.screenshot({ path: POSE_REPORT + "/" + engine + "-" + name + ".png" }); }
      finally { capturing = null; }
    }
  };
  let page;
  async function login(reuse) {
    page = reuse || await context.newPage();
    await page.goto(origin);
    await page.fill("[name=password]", "password-for-test");
    await press(page.locator("form button"));
    await page.locator("#frames button").waitFor();
    if (tablet) await page.waitForFunction(() => navigator.serviceWorker?.controller?.state === "activated");
    await press(page.locator("#frames button"));
    await press(page.locator("#organize"));
  }
  // Only the mesh payload is synthetic. The web server authenticates this
  // exact subject/binding on every request. No relay or GPU is needed here.
  const surfaceURL = origin + "/api/pose-surface";
  const meshes = [], actions = [];
  let failure = false;
  context.on("request", request => {
    if (request.url() === origin + "/api/analysis") actions.push(request.postDataJSON().action);
    if (request.url() === origin + "/api/poses" && request.method() !== "GET") errors.push("unexpected pose write");
  });
  await context.route(surfaceURL, async route => {
    const data = route.request().postDataJSON();
    assert.deepEqual(Object.keys(data).sort(), ["binding", "choice", "revision"]);
    const cached = await context.request.post(surfaceURL, {
      headers:{Origin:origin}, data:{...data,cachedOnly:true}
    });
    assert.equal(cached.status(),404, "the server must recognise the selection and report an empty cache");
    const result = await context.request.get(origin+"/api/people/"+data.revision+"?pose=1");
    const menu = await result.json();
    const number = menu.detected.find(row=>row.choice===data.choice)?.number;
    assert.ok(number === 1 || number === 2);
    meshes.push(number);
    if (failure) return route.fulfill({status:422});
    return route.fulfill({json:syntheticMesh(number),headers:{"Cache-Control":"no-store"}});
  });
  await login();
  await press(page.locator("#people"));
  const row = role => page.locator("#people-list button").filter({hasText:role});
  const compare = page.locator("#person-compare");
  const tap = id => press(page.locator("#white-" + id));
  const preview = page.locator("#white-preview");
  const surface = page.locator("#white-surface");
  const choices = page.locator("#white-choices button");
  const figure = page.locator("#white-figure");
  const mark = number => press(choices.nth(number-1));
  const status = pattern => page.locator("#white-status").filter({hasText:pattern}).waitFor();
  const stop = async () => {
    await preview.waitFor({state:"hidden"});
    assert.ok(await page.locator("#white-controls").isHidden());
    assert.ok(await page.evaluate(()=>[...document.querySelectorAll("#white-preview canvas")].every(c=>!c.width && !c.height)));
  };
  async function generate(number) {
    await surface.waitFor();
    assert.ok(await preview.isHidden());
    assert.equal(await choices.count(),2);
    assert.equal(await choices.nth(number-1).getAttribute("aria-pressed"),"true");
    const before = meshes.length;
    await press(surface);
    await preview.waitFor();
    assert.equal(meshes.length,before+1);
    assert.equal(meshes.at(-1),number);
    assert.equal(await preview.getAttribute("data-mode"),"pair");
    assert.equal(await page.locator("#white-lens-reading").textContent(),"EXIF 50 mm");
    assert.equal(context.pages().length,1);
    assert.equal(await page.locator("#white-open, #white-estimate, #white-surface-original, #white-edit").count(),0);
  }
  async function aligned(position) {
    // The independently drawn marker and the mesh waist must coincide on
    // the upright, letterboxed frame. No second body in the figure layer.
    await paint(page);
    await page.waitForFunction(position => {
      const photo = document.querySelector("#white-photo"), figure = document.querySelector("#white-figure");
      if (figure.hidden || !figure.width || figure.width!==photo.width || figure.height!==photo.height) return false;
      const scale = Math.min(figure.width/900, figure.height/600);
      const waist = (canvas,x) => canvas.getContext("2d").getImageData(
        Math.floor(canvas.width/2+(x-.5)*900*scale),Math.floor(canvas.height/2),1,1).data;
      const marker = waist(photo,position);
      return marker[0]>200 && marker[2]<90 && waist(figure,position)[3]>200 && waist(figure,1-position)[3]===0;
    },position);
  }
  const api = () => origin+"/api/people/"+requests[0].postDataJSON().revision;
  async function changed() {
    const {people} = await (await context.request.get(api())).json();
    const {id,version,person} = people.find(row=>row.person.role==="secondary");
    const change = {id,base:version,version:crypto.randomUUID().toUpperCase(),person:{...person,look:"new look"}};
    assert.ok((await context.request.post(api(),{headers:{Origin:origin},data:change})).ok());
  }

  await press(row("忽略"));
  assert.ok(await compare.isHidden());
  await press(row("主要"));
  await compare.waitFor();
  await page.selectOption("#person-role","secondary");
  assert.ok(await compare.isHidden(),"do not offer comparison for an unsaved role");
  await page.selectOption("#person-role","primary");
  await compare.waitFor();
  await screen(page,"choose");
  assert.equal(requests.length,0);
  await press(compare);
  await surface.waitFor();
  assert.deepEqual(meshes,[],"the annotation alone cannot authorize a Windows transfer");
  await generate(1);
  await screen(page,"pair");
  await tap("overlay");
  await aligned(.25);
  await screen(page,"left");
  await mark(2);
  await stop();
  await generate(2);
  await tap("overlay");
  await aligned(.75);
  await screen(page,"right");
  if (tablet) {
    await page.setViewportSize({width:834,height:1194});
    await aligned(.75);
    assert.ok(await page.evaluate(()=>document.documentElement.scrollWidth===innerWidth));
    await screen(page,"portrait");
    await page.setViewportSize(viewport);
    await aligned(.75);
  }
  await tap("focus");
  assert.equal(await page.getAttribute("#white-focus","aria-pressed"),"true");
  await screen(page,"focus");
  await tap("surface-whole");
  assert.equal(await preview.getAttribute("data-mode"),"pair");
  await press(page.locator("#white-lens [data-focal='85']"));
  assert.equal(await page.locator("#white-lens-reading").textContent(),"手调 85 mm");
  await figure.press("ArrowRight");
  await tap("surface-reset");
  await aligned(.75);
  assert.equal(await page.locator("#white-lens-reading").textContent(),"EXIF 50 mm");
  assert.deepEqual(meshes,[1,2],"camera and layout must not request more meshes");
  await changed();
  await status(/授权或画面已变化/);
  await stop();

  // Opening a multi-person photo directly always needs a fresh selection.
  await tap("close");
  await press(page.locator("#white"));
  await status(/请选择人物/);
  assert.deepEqual(meshes,[1,2]);
  assert.equal(await page.locator("#white-choices [aria-pressed=true]").count(),0);
  await mark(1);
  failure = true;
  await press(surface);
  await status(/生成失败/);
  await stop();
  failure = false;
  await mark(2);
  await generate(2);
  await page.evaluate(()=>{
    Object.defineProperty(document,"hidden",{value:true,configurable:true});
    document.dispatchEvent(new Event("visibilitychange"));
  });
  await stop();
  await page.evaluate(()=>{
    delete document.hidden;
    document.dispatchEvent(new Event("visibilitychange"));
  });
  await tap("refresh");
  await status(/请选择人物/);
  await mark(1);
  await generate(1);
  await context.setOffline(true);
  await stop();
  await context.setOffline(false);
  if (tablet) {
    const keys = await page.evaluate(()=>new Promise((resolve,reject)=>{
      const request = indexedDB.open("luma2-previews");
      request.onerror = ()=>reject(request.error);
      request.onsuccess = ()=>{
        const db = request.result;
        const query = db.transaction("bytes").objectStore("bytes").getAllKeys();
        query.onsuccess = ()=>resolve(query.result);
        query.onerror = ()=>reject(query.error);
        db.close();
      };
    }));
    assert.ok(!keys.some(key=>/pose-comparison|pose-surface|\/people\/|\/portrait$/.test(key)));
  }
  await status(/请选择人物/);
  await mark(1);
  await generate(1);
  const logout = await context.request.post(origin+"/logout",{headers:{"X-Luma-Logout":"keep",Origin:origin}});
  assert.equal(logout.status(),204);
  await page.waitForFunction(()=>!document.querySelector("#white-preview:not([hidden])"));
  await login(page);

  // A duplicate annotation cannot select an ambiguous person. A unique
  // subject remains usable until a real policy change revokes the frame.
  const {people} = await (await context.request.get(api())).json();
  const {person} = people.find(row=>row.person.role==="primary");
  const duplicate = {id:crypto.randomUUID().toUpperCase(),version:crypto.randomUUID().toUpperCase(),person};
  assert.ok((await context.request.post(api(),{headers:{Origin:origin},data:duplicate})).ok());
  await press(page.locator("#people"));
  await press(row("主要").first());
  await press(page.locator("#person-compare"));
  await status(/无法唯一定位/);
  assert.ok(await page.locator("#white-preview").isHidden());
  await screen(page,"ambiguous");
  await tap("close");
  await press(row("次要"));
  await press(page.locator("#person-compare"));
  await generate(2);
  execFileSync("python3",["ingest.py","exclude","--ai","DAY"]);
  await status(/授权或画面已变化/);
  await stop();
  await screen(page,"stopped");
  assert.ok(requests.length && requests.every(req=>req.method()==="POST"));
  assert.ok(actions.length && actions.every(action=>action==="status"));
  assert.deepEqual(errors, []);
  console.log("PASS", engine, browser.version(), viewport);
}

(async () => {
  const browser = await (tablet ? webkit : chromium).launch();
  try { await run(browser); }
  finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
