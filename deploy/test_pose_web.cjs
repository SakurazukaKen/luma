// Offline browser check with a temporary pose library and a simulated share sheet.
// Page assets come from this checkout. Downloads go to Playwright's temp directory.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const {chromium, webkit, devices} = require("playwright");
const {PNG} = require("pngjs");

function checkImage(bytes, kind, mirrored) {
  const {width:w, height:h, data} = PNG.sync.read(bytes);
  const triple = kind === "views", transparent = kind === "transparent";
  if (triple) assert.deepEqual([w,h],[2880,1280]);
  else assert.equal(Math.max(w,h),1920);
  const tiles = triple ? 3 : 1;
  const count = Array(tiles).fill(0), sum = Array(tiles).fill(0);
  const width = w / tiles;
  let pixels = 0;
  for (let y=0, i=0; y<h; y++) {
    for (let x=0; x<w; x++, i+=4) {
      if (!transparent && data[i+3] !== 255) assert.fail("ordinary PNG must be opaque");
      if (mirrored && x<170 && y<64) continue; // inference notice
      if (!data[i+3] || data[i] < 95) continue;
      pixels++;
      const tile = Math.floor(x/width), u = x % width;
      if (u < 2 || u >= width-2 || y < 2 || y >= h-2) assert.fail("figure clipped");
      if (y < h * .22) { count[tile]++; sum[tile] += u; }
    }
  }
  assert.ok(pixels > 10000);
  assert.equal(data[3],transparent ? 0 : 255);
  if (transparent) assert.equal(data[(Math.floor(h*.96)*w + Math.floor(w/2))*4+3],0);
  // Front-facing anatomical left is on the right. With the camera behind,
  // the hand moves left. The profile sees it in front of the body.
  const offset = sum.map((s,i) => Math.round(s/count[i]-width/2));
  if (mirrored) assert.ok(offset[0]<-20 && offset[2]>20,offset.join(", "));
  else if (triple) assert.ok(offset[0]>45 && offset[1]<-15 && offset[2]<-45,offset.join(", "));
  else assert.ok(transparent ? offset[0]<-20 : offset[0]>20,offset.join(", "));
  return [w,h,offset];
}

async function checkPresentation(page, press, label, touch) {
  const initial = await page.evaluate(() => PoseViewer.snapshot);
  const enter = page.getByRole("button",{name:"独立示范"});
  if (touch) await enter.tap();
  else await enter.press("Enter");
  const exit = page.getByRole("button",{name:"退出示范"});
  assert.ok(await page.evaluate(() => document.activeElement === document.querySelector("main canvas")));
  assert.ok(await page.getByRole("heading",{name:"白模示范中"}).isVisible());
  assert.doesNotMatch(await page.locator("body").ariaSnapshot(),/private-|姿势名称|编辑姿势|导出|自定义姿势|实拍对照/);
  assert.equal(await page.locator("img,input:not(#lens-range),#saved-poses").count(),0);
  await page.keyboard.press("ArrowLeft");
  await page.keyboard.press("Shift+ArrowRight");
  await page.keyboard.press("=");
  const camera = await page.evaluate(() => PoseViewer.view);
  assert.ok(camera.yaw > 0 && camera.panX > 0 && camera.zoom === 1.25);
  await page.keyboard.press("0");
  if (!touch) {
    // The editor separately exercises two contacts in both engines.
    const input = await page.context().newCDPSession(page);
    const send = (type,...touchPoints) => input.send("Input.dispatchTouchEvent",{type,touchPoints});
    await send("touchStart",{id:1,x:490,y:400},{id:2,x:690,y:400});
    await send("touchMove",{id:1,x:450,y:440},{id:2,x:750,y:440});
    await send("touchEnd");
    const pinched = await page.evaluate(() => PoseViewer.view);
    assert.ok(Math.abs(pinched.zoom-1.5)<.01 && pinched.panX>0 && pinched.panY>.05);
    await input.detach();
    await press("#reset");
  }
  await press("[data-view=left]");
  await press("#ground");
  await page.selectOption("#background","transparent");
  const left = await page.evaluate(() => PoseViewer.view);
  assert.ok(left.yaw === Math.PI/2 && left.panX === 0 && left.zoom === 1 && !left.ground);
  assert.equal(left.background,"transparent");
  await press("#ground");
  await page.selectOption("#background","dark");
  await press("#reset");
  const original = page.viewportSize();
  const sizes = touch ? [original,{width:320,height:568},{width:568,height:320}] : [original,{width:680,height:480}];
  for (const size of sizes) {
    await page.setViewportSize(size);
    await page.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))));
    const result = await page.evaluate(() => {
      const controls = [...document.querySelectorAll("button,select,#lens-range")].filter(b => b.offsetWidth);
      const canvas = document.querySelector("main canvas");
      const camera = [...document.querySelectorAll("footer button,footer input,footer output")];
      return {
        overflow:document.documentElement.scrollWidth > innerWidth || document.documentElement.scrollHeight > innerHeight,
        cramped:controls.filter(b => b.offsetHeight < 44 || b.offsetWidth < 44).map(b => b.textContent),
        covered:camera.filter(control => {
          const {left,top,width,height} = control.getBoundingClientRect();
          return !width || !height || !control.contains(document.elementFromPoint(left+width/2,top+height/2));
        }).map(control => control.id || control.textContent),
        canvas:canvas.clientHeight / innerHeight
      };
    });
    if (process.env.POSE_REPORT) await page.screenshot({
      path:path.join(process.env.POSE_REPORT,label+"-presentation-"+size.width+".png"),scale:"css"
    });
    assert.ok(!result.overflow && result.canvas > .55 && !result.cramped.length && !result.covered.length,JSON.stringify({size,result}));
  }
  await page.setViewportSize(original);
  assert.equal(await exit.getAttribute("aria-keyshortcuts"),"Escape");
  if (touch) await exit.tap();
  else await page.keyboard.press("Escape");
  assert.ok(await enter.isVisible() && !(await page.locator("#pose-name").isVisible()));
  assert.ok(await page.getByRole("heading",{name:"三维人体白模"}).isVisible());
  await press("#edit");
  assert.equal(await page.locator("#pose-name").inputValue(),"private-version");
  assert.deepEqual(await page.evaluate(() => PoseViewer.snapshot),initial);
  console.log("PASS · camera-only presentation, names, focus, keyboard and compact layout");
}

async function checkEditing(page, press, label, touch, download) {
  await page.reload();
  await press("#edit");
  await press("[data-view=front]");
  // Match the JSON storage boundary, including its normalization of -0.
  const snapshot = () => page.evaluate(() => JSON.parse(JSON.stringify(PoseViewer.snapshot)));
  const original = await snapshot();
  const canvas = page.locator("main canvas");
  const box = await canvas.boundingBox();
  // The Playwright tap API has no drag. Drive the pinned browser's own
  // input protocol, and verify it delivered trusted touch events to the page.
  const input = touch ? page._connection.toImpl(page).delegate._pageProxySession
    : await page.context().newCDPSession(page);
  const point = (x,y,id=1) => ({id,x:Math.round(box.x+box.width/2+x*box.height),y:Math.round(box.y+y*box.height)});
  const send = (type,...touchPoints) => input.send("Input.dispatchTouchEvent",{type,touchPoints});
  const end = p => touch ? send("touchEnd",p) : send("touchEnd");
  await canvas.evaluate(c => {
    window.touchDrags = [];
    c.addEventListener("pointermove", e => {
      if (e.isTrusted && e.pointerType === "touch") window.touchDrags.push(e.pointerId);
    });
  });
  assert.ok(box.height > page.viewportSize().height*.6);
  assert.ok(await page.evaluate(() => {
    const controls = [...document.querySelectorAll("#editor button,#editor select,#editor input")];
    return document.documentElement.scrollWidth <= innerWidth && controls.every(c => {
      const rect = c.getBoundingClientRect();
      return rect.width >= 44 && rect.height >= 44 && rect.left >= 0 && rect.right <= innerWidth;
    });
  }),label+" editing layout");
  const hand = point(.215,.14), moved = point(.15,.25);
  await send("touchStart",hand);
  await send("touchMove",moved);
  if (touch) await send("touchCancel",moved);
  else await send("touchCancel");
  assert.deepEqual(await snapshot(),original);
  await send("touchStart",hand);
  await send("touchMove",moved);
  const second = point(-.11,.25,2), wide = point(-.22,.25,2);
  // WebKit takes changed contacts. Chromium takes the active touch set.
  await send("touchStart",...(touch ? [second] : [moved,second]));
  await send("touchMove",...(touch ? [wide] : [moved,wide]));
  if (touch) await end(wide);
  await end(moved);
  assert.ok(await page.evaluate(() => PoseViewer.view.zoom > 1.2));
  assert.deepEqual(await snapshot(),original);
  assert.ok(await page.isDisabled("#pose-undo"));
  await press("#reset");
  await press("[data-view=front]");
  // Normalized front-facing landmarks of the test action. The chest
  // moves its children too, so test it after the arms and head.
  for (const [name,key,x,y] of [
    ["左手","leftWrist",.215,.14],["右手","rightWrist",-.16,.48],
    ["左脚","leftAnkle",.11,.9],["右脚","rightAnkle",-.11,.9],
    ["头部","centerHead",.015,.15],["躯干","centerShoulder",0,.32]
  ]) {
    const before = await snapshot();
    await send("touchStart",point(x,y));
    await send("touchMove",point(x+.022,y-.018));
    await send("touchMove",point(x+.044,y-.036));
    assert.equal(await page.locator("#edit-guide").innerText(),"正在调整"+name);
    assert.deepEqual(await snapshot(),before);
    await end(point(x+.044,y-.036));
    const edited = await snapshot();
    assert.notDeepEqual(edited.body[key],before.body[key],name);
    assert.ok(edited.manual.includes(key) && edited.sources[key] === "demo");
    assert.deepEqual(edited.initial,original.body);
    await press("#pose-undo");
    assert.deepEqual(await snapshot(),before);
    await press("#pose-redo");
    assert.deepEqual(await snapshot(),edited);
    // In profile, each named target must be reachable even when the
    // pointer starts far away. Exercise the mouse and the touch driver.
    await press("[data-view=left]");
    await page.selectOption("#edit-target",key);
    const start = point(-.32,.48), finish = point(-.25,.43);
    if (touch) {
      await send("touchStart",start);
      await send("touchMove",finish);
      await end(finish);
    } else {
      await page.mouse.move(start.x,start.y);
      await page.mouse.down();
      await page.mouse.move(finish.x,finish.y,{steps:2});
      await page.mouse.up();
    }
    const profile = await snapshot();
    assert.notDeepEqual(profile.body[key],edited.body[key],name+" in profile");
    assert.equal(await page.evaluate(() => PoseViewer.view.yaw),Math.PI/2);
    if (touch) await press("#pose-undo");
    else await page.keyboard.press("Control+z");
    assert.deepEqual(await snapshot(),edited);
    await page.selectOption("#edit-target","");
    await press("[data-view=front]");
  }
  assert.ok(await page.evaluate(() => window.touchDrags.length >= 6));
  console.log("PASS · trusted touch cancellation, pinch takeover, six front and six profile drags, undo and redo");

  async function save(name) {
    await page.fill("#pose-name",name);
    await press("#save-pose");
    await page.getByText("已保存到服务器",{exact:true}).waitFor();
    return page.locator("#saved-poses").inputValue();
  }
  await press("#mirror");
  const demo = await snapshot();
  const demoId = await save("private-demo");
  await press("#restore");
  assert.deepEqual(await snapshot(),original);
  await press("#pose-undo");
  assert.deepEqual(await snapshot(),demo);
  await press("#pose-redo");
  assert.deepEqual(await snapshot(),original);

  // Independently exercise an occluded hand from the side, dragging on
  // clear canvas. The editor keeps its source when mirrored and reopened.
  await page.evaluate(() => PoseViewer.show({...PoseModel.demo(),path:"/Users/private-photo.jpg"}, {
    evidence:{leftWrist:{visibility:"occluded",depth:"uncertain",confidence:.21,profile:"private-person"},
      leftAnkle:{visibility:"missing"},rightKnee:{visibility:"visible",confidence:.94}}
  }));
  const estimated = await snapshot();
  await press("[data-view=left]");
  await page.selectOption("#edit-target","leftWrist");
  assert.match(await page.locator("#edit-guide").innerText(),/左手.*推测补全/);
  await press("#completion");
  await send("touchStart",point(-.3,.44));
  await send("touchMove",point(-.24,.52));
  await page.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))));
  if (process.env.POSE_REPORT) await page.screenshot({
    path:path.join(process.env.POSE_REPORT,label+"-editing.png"),scale:"css"
  });
  await end(point(-.24,.52));
  if (!touch) await input.detach();
  const adjusted = await snapshot();
  assert.deepEqual(adjusted.body.rightWrist,estimated.body.rightWrist);
  assert.notDeepEqual(adjusted.body.leftWrist,estimated.body.leftWrist);
  await press("#mirror");
  const mixed = await snapshot();
  const mixedId = await save("private-mixed");
  assert.notEqual(demoId,mixedId);
  await page.reload();
  await press("#edit");
  for (const [id,saved,initial] of [[demoId,demo,original],[mixedId,mixed,estimated]]) {
    await page.selectOption("#saved-poses",id);
    await press("#open-pose");
    assert.deepEqual(await snapshot(),saved);
    assert.ok(await page.isDisabled("#pose-undo") && await page.isDisabled("#pose-redo"));
    await press("#restore");
    assert.deepEqual(await snapshot(),initial);
    await press("#open-pose");
    assert.deepEqual(await snapshot(),saved);
  }
  const {joints} = await download("json");
  assert.equal(joints.rightWrist.source,"manual");
  assert.equal(joints.rightWrist.basis,"inferred");
  assert.equal(joints.rightWrist.visibility,"occluded");
  assert.equal(joints.rightWrist.confidence,.21);
  assert.equal(joints.rightAnkle.source,"inferred");
  assert.equal(joints.leftKnee.source,"estimated");
  await press("#independent");
  for (const key of ["Control+z","Escape","Control+z"]) {
    await page.keyboard.press(key);
    assert.equal(await page.locator("img,input:not(#lens-range),#saved-poses").count(),0);
    assert.doesNotMatch(await page.locator("body").textContent(),/private-/);
    assert.deepEqual(await snapshot(),mixed);
  }
  console.log("PASS · side selection, two immutable versions after reload, sources, restore and private exit");
}

// The Web client has no photo source. Exercise the bundled page offline with
// an in-memory replacement for the Mac handler and a two-colour test card.
async function checkComparison(page, press, label, touch) {
  await page.addInitScript(() => {
    const width = 1200, height = 400;
    let released = false;
    const posePhoto = {async postMessage(index) {
      if (index === -2) { released = true; return true; }
      if (released) throw Error("released");
      index = Math.max(0,index);
      const center = index === 0 ? 240 : 1080;
      const points = {
        nose:[0,-143],leftShoulder:[36,-104],rightShoulder:[-36,-104],
        leftHip:[21,0],rightHip:[-21,0],leftElbow:[96,-104],rightElbow:[-72,-56],
        leftWrist:[96,-156],rightWrist:[-72,-30],leftKnee:[21,85],rightKnee:[-21,85],
        leftAnkle:[21,169],rightAnkle:[-21,169]
      };
      const joints = Object.fromEntries(Object.entries(points).map(([k,[x,y]]) =>
        [k,{x:(center+x)/width,y:(200+y)/height,confidence:.94,visibility:"visible"}]));
      if (index === 0) delete joints.rightWrist;
      // The second person is against the edge. A projected wrist lies
      // outside the reach of our fixed-proportion mannequin.
      if (index === 1) joints.rightWrist.x = 900/width;
      const card = document.createElement("canvas");
      card.width = width;
      card.height = height;
      const ctx = card.getContext("2d");
      for (const x of [240,1080]) {
        ctx.fillStyle = x === 240 ? "#145077" : "#135649";
        ctx.fillRect(x < 600 ? 0 : 600,0,600,400);
        ctx.fillStyle = "#fcaf57";
        for (const [u,v] of [[x,200],[x+96,44]]) ctx.fillRect(u-12,v-12,24,24);
      }
      ctx.fillRect(888,158,24,24);
      const jpeg = card.toDataURL("image/jpeg").split(",")[1];
      return {index,count:3,width,height,jpeg,joints:index === 2 ? {} : joints};
    }};
    Object.defineProperty(window,"webkit",{value:{messageHandlers:{posePhoto}}});
  });
  await page.reload();
  const canvas = page.locator("main canvas");
  const check = async (center,focused,suffix) => {
    await page.locator("main img").evaluate(img => img.decode());
    const result = await page.evaluate(async center => {
      await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
      const rect = selector => document.querySelector(selector).getBoundingClientRect();
      const canvas = rect("main canvas"), picture = rect("main img"), crop = rect("#photo-frame");
      const {width,height} = canvas;
      const camera = PoseModel.camera({...PoseViewer.view,width,height});
      const coords = [["root",center,200],["leftWrist",center+96,44]].map(([k,u,v]) => {
        const [x,y] = camera.project(PoseViewer.body[k]);
        const px = picture.left+u*picture.width/1200;
        const py = picture.top+v*picture.height/400;
        return {px,py,dx:x-width/2-(px-crop.left-crop.width/2),dy:y-height/2-(py-crop.top-crop.height/2)};
      });
      const controls = [...document.querySelectorAll("button,input,select")].filter(b => b.offsetWidth);
      return {
        coords, width:picture.width, crop:crop.width, center:crop.left+crop.width/2, height:height/innerHeight,
        wristInset:picture.left+900*picture.width/1200-crop.left, rightGap:picture.right-crop.right,
        overflow:document.documentElement.scrollWidth>innerWidth || document.documentElement.scrollHeight>innerHeight,
        cramped:controls.filter(b => b.offsetHeight<44 || b.offsetWidth<44).map(b => b.id)
      };
    },center);
    if (process.env.POSE_REPORT) await page.screenshot({
      path:path.join(process.env.POSE_REPORT,label+"-comparison-"+suffix+".png"),scale:"css"
    });
    const detail = label+" "+suffix+" "+JSON.stringify(result);
    assert.ok(!result.overflow && !result.cramped.length && result.height > .42,detail);
    assert.ok(result.coords.every(p => Math.hypot(p.dx,p.dy)<1),detail);
    if (focused) {
      assert.ok(result.width > 2*result.crop,detail);
      if (center === 240) assert.ok(Math.abs(result.coords[0].px-result.center)<1,detail);
      else assert.ok(result.wristInset > 0 && Math.abs(result.rightGap)<1,detail);
    } else assert.ok(Math.abs(result.width-result.crop)<1,detail);
    return result;
  };
  await check(240,false,"pair");
  await press("#focus-subject");
  await check(240,true,"focus");
  await press("#overlay");
  const original = page.viewportSize();
  if (!touch) {
    await page.setViewportSize({width:680,height:480});
    await press("#edit");
    await check(240,true,"compact");
    await press("#edit");
    await page.setViewportSize(original);
  }
  const {coords} = await check(240,true,"overlay");
  const alpha = () => canvas.evaluate(c => Number(getComputedStyle(c).opacity));
  assert.equal(await alpha(),.62);
  const slider = page.locator("#figure-opacity");
  const sliderBox = await slider.boundingBox();
  await slider[touch ? "tap" : "click"]({position:{x:Math.round(sliderBox.width*.33),y:22}});
  const adjusted = await alpha();
  assert.ok(adjusted > .25 && adjusted < .5,label+" opacity "+adjusted);
  const button = await page.locator("#peek-original").boundingBox();
  const point = {x:Math.round(button.x+button.width/2),y:Math.round(button.y+button.height/2),id:1};
  const input = touch && page._connection.toImpl(page).delegate._pageProxySession;
  if (touch) await input.send("Input.dispatchTouchEvent",{type:"touchStart",touchPoints:[point]});
  else { await page.mouse.move(point.x,point.y); await page.mouse.down(); }
  assert.equal(await alpha(),0);
  const pixel = async () => {
    const {data,width} = PNG.sync.read(await page.screenshot({scale:"css"}));
    const i = 4*(Math.round(coords[0].py)*width+Math.round(coords[0].px));
    return Array.from(data.slice(i,i+3));
  };
  const rgb = await pixel();
  assert.ok(rgb[0]>230 && rgb[2]<110,"original waist marker "+rgb);
  if (touch) await input.send("Input.dispatchTouchEvent",{type:"touchEnd",touchPoints:[point]});
  else { await page.mouse.move(2,2); await page.mouse.up(); }
  assert.equal(await alpha(),adjusted);
  assert.ok((await pixel())[2] > rgb[2]+15,"mannequin covers the same marker");
  await press("#hide-figure");
  assert.ok(!await canvas.isVisible() && await page.locator("main img").isVisible());
  await press("#hide-figure");
  await press("[data-view=back]");
  await press("#in");
  await press("#estimated");
  await check(240,true,"recovered");
  await press("#edit");
  await press("#mirror");
  await page.selectOption("#subject","1");
  await press("#keep-subject");
  assert.equal(await page.locator("#subject").inputValue(),"0");
  assert.ok(await page.evaluate(() => PoseViewer.snapshot.mirrored));
  await page.selectOption("#subject","2");
  await press("#discard-subject");
  await page.locator("#photo-status").filter({hasText:"无法定位"}).waitFor();
  assert.ok(!await canvas.isVisible() && await page.locator("#export").isDisabled());
  await page.selectOption("#subject","1");
  await canvas.waitFor();
  await check(1080,true,"second");
  await press("#focus-subject");
  await check(1080,false,"full");
  await press("#independent");
  assert.equal(await page.locator("img,input:not(#lens-range),#saved-poses,main[data-comparison]").count(),0);
  await assert.rejects(page.evaluate(() => webkit.messageHandlers.posePhoto.postMessage(-1)),/released/);
  console.log("PASS · synthetic Mac bridge, aligned crop and pixels, opacity, hold, subject changes and release");
}

async function check(engine, width, height, touch) {
  const label = engine.name()+"-"+width+"x"+height;
  const browser = await engine.launch({headless:true});
  try {
    const context = await browser.newContext({
      ...(touch && devices["iPad Pro 11"]), viewport:{width,height}, screen:{width,height},
      serviceWorkers:"block", acceptDownloads:true, offline:true
    });
    const unexpected = [], poses = [];
    await context.route("**/*", route => {
      const url = new URL(route.request().url());
      if (url.origin === "https://pose.invalid" && route.request().method() === "GET") {
        if (/^\/pose(?:-female|-model|-export)?\.(?:html|css|js)$/.test(url.pathname))
          return route.fulfill({path:path.join(__dirname,"web",url.pathname)});
        if (url.pathname === "/api/poses") return route.fulfill({json:{poses}});
        if (url.pathname === "/favicon.ico") return route.fulfill({status:204});
      }
      if (url.href === "https://pose.invalid/api/poses" && route.request().method() === "POST") {
        const item = route.request().postDataJSON();
        assert.doesNotMatch(JSON.stringify(item.snapshot),/private-|\/Users\/|data:image\//);
        assert.ok(!poses.some(other => item.id === other.id));
        poses.unshift(item);
        return route.fulfill({json:{id:item.id}});
      }
      unexpected.push(url.href);
      return route.abort();
    });
    // Never invoke an installed app. Emulate a browser that can share only PNG.
    await context.addInitScript(() => {
      Object.defineProperties(navigator,{
        canShare:{value:({files}) => files.length === 1 && files[0].type === "image/png"},
        share:{value:async data => {
          window.handoff = {file:data.files[0],keys:Object.keys(data),active:navigator.userActivation.isActive};
          throw new DOMException("cancelled","AbortError");
        }}
      });
    });
    const page = await context.newPage();
    page.setDefaultTimeout(8000);
    page.on("pageerror", e => unexpected.push(e.message));
    const press = selector => page.locator(selector)[touch ? "tap" : "click"]();
    await page.goto("https://pose.invalid/pose.html");
    console.log(label,browser.version());
    const mannequin = page.getByRole("combobox",{name:"白模外形"});
    assert.equal(await mannequin.inputValue(),"female");
    await mannequin.selectOption("neutral");
    assert.equal(await page.evaluate(() => PoseViewer.view.figure),"neutral");
    await mannequin.selectOption("female");
    await press("#independent");
    assert.ok(await page.getByRole("heading",{name:"白模示范中"}).isVisible());
    assert.ok(await page.locator("main canvas").isVisible());
    assert.equal(await page.locator("img,input:not(#lens-range),#saved-poses").count(),0);
    if (process.env.POSE_REPORT) await page.screenshot({
      path:path.join(process.env.POSE_REPORT,label+"-demo.png"),scale:"css"
    });
    await press("#independent");
    async function download(kind, direct=false, mirrored=false) {
      const json = kind === "json";
      let expected;
      await press("#export");
      assert.equal(await page.locator("#pose-name").isVisible(),false,"private name behind dialog");
      if (process.env.POSE_REPORT && kind === "png") await page.screenshot({
        path:path.join(process.env.POSE_REPORT,label+"-formats.png"),scale:"css"
      });
      if (!direct) {
        await press('[data-preview="'+kind+'"]');
        assert.equal(await page.locator("#export-share").isVisible(),!json);
        expected = json ? Buffer.from(await page.locator("#export-panel pre").textContent())
          : Buffer.from(await page.locator("#export-panel canvas").evaluate(c => c.toDataURL().split(",")[1]),"base64");
        assert.equal(await page.evaluate(() => {
          const panel = document.getElementById("export-panel");
          const buttons = [...panel.querySelectorAll("button")].filter(b => b.offsetWidth);
          const image = panel.querySelector("canvas");
          return document.documentElement.scrollWidth <= innerWidth &&
            panel.scrollWidth <= panel.clientWidth && panel.scrollHeight <= panel.clientHeight+1 &&
            buttons.every(b => b.offsetHeight >= 44 && b.offsetWidth >= 44) &&
            (!image || Math.abs(image.offsetWidth/image.offsetHeight - image.width/image.height)<.015);
        }),true,label+" "+kind+" layout");
        if (process.env.POSE_REPORT) await page.screenshot({
          path:path.join(process.env.POSE_REPORT,label+"-"+kind+(mirrored?"-edit":"")+".png"),scale:"css"
        });
        if (kind === "transparent") {
          assert.equal(await page.evaluate(() => !!window.handoff),false);
          await press("#export-share");
          assert.match(await page.locator("#export-status").innerText(),/已取消/);
        }
      }
      const [item] = await Promise.all([page.waitForEvent("download"),
        press(direct ? '[data-export="'+kind+'"]' : "#export-download")]);
      const bytes = fs.readFileSync(await item.path());
      if (expected) assert.ok(bytes.equals(expected),"the downloaded file must match its preview");
      const name = item.suggestedFilename();
      assert.equal(name,{
        png:"Luma-pose.png",transparent:"Luma-pose-transparent.png",
        views:"Luma-pose-views.png",json:"Luma-pose.json"
      }[kind]);
      assert.doesNotMatch(bytes.toString("latin1"),/private-|\/Users\/|file:\/\/|data:image\//);
      if (kind === "transparent") {
        const info = await page.evaluate(async () => {
          const {file,keys,active} = window.handoff;
          const data = new Uint8Array(await file.arrayBuffer());
          return {keys,active,name:file.name,type:file.type,bytes:data.toBase64()};
        });
        assert.deepEqual(info.keys,["files"]);
        assert.ok(info.active && info.name === name && info.type === "image/png");
        assert.ok(bytes.equals(Buffer.from(info.bytes,"base64")),"share and download must have identical bytes");
      }
      console.log(name, json ? bytes.length : checkImage(bytes,kind,mirrored));
      if (json) return JSON.parse(bytes);
    }
    await press("[data-view=front]");
    await download("png");
    await press("[data-view=back]");
    await press("#out");
    await download("transparent");
    await press("[data-view=right]");
    for (let i=0; i<7; i++) await press("#in");
    await download("views");
    const camera = (await download("json",true)).camera;
    assert.equal(camera.yaw,-Math.PI/2);
    assert.ok(camera.zoom>3);
    await page.evaluate(() => PoseViewer.show({...PoseModel.demo(),path:"/Users/private-photo.jpg"}, {
      evidence:{leftWrist:{visibility:"missing",depth:"uncertain",confidence:.2,profile:"private-person"}}
    }));
    await press("#reset");
    await press("[data-view=front]");
    await press("#completion");
    await press("#edit");
    await page.fill("#pose-name","private-version");
    // Exercise a desktop mouse drag straight out of an active text field.
    if (!touch) {
      const {x,y,width:w,height:h} = await page.locator("main canvas").boundingBox();
      await page.mouse.move(x+w/2+.215*h,y+.14*h);
      await page.mouse.down();
      await page.mouse.move(x+w/2+.19*h,y+.19*h,{steps:2});
      await page.mouse.up();
    }
    await press("#mirror");
    const pose = await download("json");
    assert.equal(pose.mirrored,true);
    assert.deepEqual(pose.axes,{x:"left",y:"up",z:"front"});
    const hand = pose.joints.rightWrist;
    assert.equal(hand.basis,"inferred");
    assert.equal(hand.source,touch ? "inferred" : "manual");
    assert.equal(hand.visibility,"missing");
    assert.equal(hand.depth,"uncertain");
    assert.equal(hand.confidence,.2);
    assert.ok(hand.position[0]<0);
    assert.equal(await page.locator("#pose-name").inputValue(),"private-version");
    assert.equal(await page.locator("#pose-name").isVisible(),true);
    await download("views",false,true);
    await checkPresentation(page,press,label,touch);
    await checkEditing(page,press,label,touch,download);
    await checkComparison(page,press,label,touch);
    assert.deepEqual(unexpected,[]);
  } finally {
    await browser.close();
  }
}

(async () => {
  await check(chromium,1280,820,false);
  await check(webkit,1133,744,true);
  await check(webkit,744,1133,true);
})().catch(error => { console.error(error); process.exitCode = 1; });
