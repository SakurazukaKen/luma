const test = require("node:test");
const assert = require("node:assert/strict");
const pose = require("./web/pose-model.js");

test("a raised anatomical left hand survives retargeting without carrying body size or identity", () => {
  const sample = pose.demo();
  const input = Object.fromEntries(Object.entries(sample).map(([name, v]) =>
    [name, v.map(n => n * 2 + 5)]));
  input.name = "private";
  input.leftWrist = input.leftWrist.map((n, i) => n * 2 - input.leftElbow[i]);
  const body = pose.fit(input);
  assert.equal(body.name, undefined);
  assert.ok(body.leftWrist[0] > body.rightWrist[0]);
  assert.ok(body.leftWrist[1] > body.centerHead[1]);
  for (const [name, point] of Object.entries(sample)) {
    assert.ok(point.every((n, i) => Math.abs(n - body[name][i]) < 1e-6), name);
  }
  assert.throws(() => pose.fit({ ...sample, leftWrist: sample.leftElbow }));
});

test("the front view shows solid shaded surfaces, with fingers above the head and transparent margins", () => {
  const view = {width: 500, height: 500, background: "transparent", ground: false};
  const pixels = pose.render(pose.demo(), view);
  const pixel = (x, y) => pixels.slice((y*500+x)*4, (y*500+x)*4+4);
  const shades = new Set();
  for (let y = 145; y < 245; y++) {
    for (let x = 228; x < 272; x++) {
      const [r,g,b,a] = pixel(x,y);
      assert.equal(a, 255);
      assert.ok(r > 90 && Math.abs(r-b) < 20 && Math.abs(g-b) < 20);
      shades.add(g);
    }
  }
  assert.ok(shades.size > 20);
  const row = (y, x, end) => Array.from({length:end-x}, (_, i) => pixel(x+i,y)[3]).filter(Boolean).length;
  assert.ok(row(75, 220, 280) > 30);
  assert.ok(row(48, 300, 400) > 4);
  assert.equal(row(48, 100, 200), 0);
  for (const y of [0, 499]) assert.equal(row(y, 0, 500), 0);
});

test("the default female mannequin has its own silhouette with the same raised wrist as the neutral figure", () => {
  const body = pose.demo(), view = {width:800,height:960};
  const female = pose.render(body,view), neutral = pose.render(body,{...view,figure:"neutral"});
  const camera = pose.camera(view);
  const opaque = (pixels,x,y) => pixels[4*(y*view.width+x)+3] === 255;
  const [x,y] = camera.project(body.leftWrist).map(Math.round);
  for (const image of [female,neutral]) assert.ok(opaque(image,x,y));
  // Compare the contours, so a change in lighting alone cannot pass.
  const outline = image => image.filter((_,i) => i%4===3);
  const a = outline(female), b = outline(neutral);
  assert.ok(a.filter((alpha,i) => alpha !== b[i]).length > 2000);
});

test("the white mannequin has smooth transparent edges without a dark halo on hair or fingers", () => {
  const width = 480, height = 630;
  const pixels = pose.render(pose.demo(),{width,height,background:"transparent"});
  let soft = 0;
  for (let i=0;i<width*height*.24;i++) {
    const alpha = pixels[4*i+3];
    if (alpha > 0 && alpha < 255) {
      assert.ok(pixels[4*i] > 70);
      soft++;
    }
  }
  assert.ok(soft > 100);
});

test("presets reverse the raised hand at the back, and expose wrist depth in profile", () => {
  const body = pose.demo();
  const options = {width: 400, height: 400};
  const back = {...options, ...pose.presets.back};
  const side = {...options, ...pose.presets.left};
  const occupied = (view,x,y) => {
    const pixels = pose.render(body,view);
    return pixels[(y*400+x)*4+3] === 255;
  };
  assert.ok(occupied(back,117,58));
  assert.ok(!occupied(back,283,58));
  assert.ok(occupied(side,169,58));
  assert.ok(!occupied(side,231,58));
  const view = {...options, yaw:.36, pitch:.8, zoom:1.5, panX:.1, panY:-.2};
  const camera = pose.camera(view);
  const root = camera.project(body.root);
  assert.deepEqual(root.slice(0,2), [240,120]);
  const wrist = camera.unproject(camera.project(body.leftWrist));
  assert.ok(wrist.every((n,i) => Math.abs(n-body.leftWrist[i]) < 1e-6));
});

test("light, dark and transparent backgrounds keep an opaque figure, with an optional floor", () => {
  const render = (background, ground=false) =>
    pose.render(pose.demo(), {width:300, height:300, ...pose.presets.threeQuarter, background, ground});
  const light = render("light"), dark = render("dark"), alpha = render("transparent");
  assert.ok(light[0] > 180 && light[3] === 255);
  assert.ok(dark[0] < 60 && dark[3] === 255);
  assert.equal(alpha[3], 0);
  const chest = 4*(150+300*100);
  assert.equal(alpha[chest+3], 255);
  assert.equal(alpha[chest], dark[chest]);
  const floor = render("transparent",true);
  let added = 0;
  for (let i=3; i<floor.length; i+=4) if (alpha[i] === 0 && floor[i]) {
    assert.ok(i > 4*300*210);
    added++;
  }
  assert.ok(added > 150);
});

const fs = require("node:fs");
const vm = require("node:vm");
const {Window} = require("happy-dom");
const {setImmediate: tick} = require("node:timers/promises");

async function viewer(t, width=400, height=360, platform={}) {
  const window = new Window({settings: {
    disableJavaScriptFileLoading:true, disableCSSFileLoading:true, handleDisabledFileLoadingAsSuccess:true
  }});
  t.after(() => window.happyDOM.close());
  const {document, ResizeObserver, ImageData} = window;
  const read = file => fs.readFileSync(__dirname + "/web/" + file,"utf8");
  document.write(read("pose.html"));
  assert.equal(document.querySelector("img, iframe, video"), null);
  const canvas = document.querySelector("canvas");
  let frame;
  canvas.getContext = () => ({putImageData: image => frame = image.data});
  canvas.getBoundingClientRect = () => ({width, height, x:0, y:0});
  const context = vm.createContext({window, URL, Blob, File, document, ResizeObserver, ImageData, Uint8ClampedArray,
    structuredClone, Event:window.Event, crypto, ...platform, devicePixelRatio:1, requestAnimationFrame:setImmediate});
  for (const tag of document.querySelectorAll("script[src]")) {
    vm.runInContext(read(tag.getAttribute("src")), context);
  }
  await tick();
  const pointer = (type, pointerId, clientX, clientY) =>
    canvas.dispatchEvent(new window.PointerEvent("pointer"+type,{pointerId, clientX, clientY}));
  return {
    frame: () => Buffer.from(frame), pointer, document, api: vm.runInContext("PoseViewer",context),
    click: selector => document.querySelector(selector).click(),
    wheel: deltaY => canvas.dispatchEvent(new window.WheelEvent("wheel",{deltaY}))
  };
}

test("the independent Web mannequin offers all focal presets beside the camera controls on arrival", async t => {
  const {api,document,click,frame} = await viewer(t);
  const original = frame();
  const panel = document.getElementById("lens-panel");
  assert.ok(!panel.hidden && !document.getElementById("lens-toggle"));
  assert.equal(document.getElementById("lens-reading").textContent,"正交");
  assert.equal(document.getElementById("lens-reset").textContent,"恢复正交");
  for (const mm of [24,35,50,85,135]) {
    const preset = panel.querySelector(`[data-focal="${mm}"]`);
    preset.click();
    assert.equal(api.view.focal35,mm);
    assert.equal(preset.getAttribute("aria-pressed"),"true");
    assert.equal(document.getElementById("lens-range").value,String(mm));
  }
  await tick();
  assert.ok(!frame().equals(original));
  click("#lens-reset");
  await tick();
  assert.ok(frame().equals(original));
});

test("switching mannequins keeps the camera, mirrored edit, trusted visibility and undo history", async t => {
  const {api,document,frame,click} = await viewer(t);
  const picker = document.querySelector('select[aria-label="白模外形"]');
  assert.equal(picker.value,"female");
  api.show(pose.demo(),{sources:{rightAnkle:"inferred"}});
  click("#edit");
  click("#mirror");
  click('[data-view="back"]');
  await tick();
  const original = frame(), snapshot = api.snapshot;
  async function select(figure) {
    picker.value = figure;
    picker.dispatchEvent(new document.defaultView.Event("change"));
    await tick();
    assert.equal(api.view.figure,figure);
    assert.equal(api.view.yaw,Math.PI);
    assert.ok(api.view.trusted);
    assert.deepEqual(api.snapshot,snapshot);
  }
  await select("neutral");
  assert.ok(!frame().equals(original));
  const reference = pose.render(snapshot.body,{width:400,height:360,...api.view,hideInferred:snapshot.sources});
  assert.ok(frame().equals(Buffer.from(reference)));
  await select("female");
  assert.ok(frame().equals(original));
  click("#pose-undo");
  await tick();
  assert.ok(!api.snapshot.mirrored);
});

test("standalone viewer rotates, zooms, pans with two fingers, and resets to the same frame", async t => {
  const {frame, pointer, click, wheel} = await viewer(t);
  const first = frame();
  assert.equal(first.length, 400*360*4);
  pointer("down",1,100,120);
  pointer("move",1,200,150);
  await tick();
  const rotated = frame();
  assert.ok(!rotated.equals(first));
  pointer("down",2,250,150);
  pointer("move",1,160,150);
  pointer("move",2,290,150);
  await tick();
  const zoomed = frame();
  assert.ok(!zoomed.equals(rotated));
  pointer("move",1,180,150);
  pointer("move",2,310,150);
  pointer("up",1,180,150);
  pointer("up",2,310,150);
  await tick();
  const moved = frame();
  assert.ok(!moved.equals(zoomed));
  wheel(300);
  await tick();
  assert.ok(!frame().equals(moved));
  click("#reset");
  await tick();
  assert.ok(first.equals(frame()));
  click('[data-view="back"]');
  click("#ground");
  await tick();
  assert.ok(frame().equals(Buffer.from(pose.render(pose.demo(), {width:400,height:360,
    ...pose.presets.back, ground:false, background:"dark"}))));
});

test("the test action enters a camera-only demonstration and Escape returns to a closed editor", async t => {
  const {document,click,api,pointer} = await viewer(t,800,800);
  const get = id => document.getElementById(id);
  const canvas = document.querySelector("canvas");
  const original = api.snapshot;
  assert.ok(!get("independent").closest("[hidden]"));
  click("#independent");
  assert.equal(get("independent").textContent,"退出示范");
  assert.ok(document.activeElement === canvas);
  for (const id of ["comparison","editor","edit","export"]) assert.ok(get(id).hidden,id);
  click('[data-view="front"]');
  pointer("down",1,563,110);
  pointer("move",1,508,170);
  pointer("up",1,508,170);
  assert.notEqual(api.view.yaw,0);
  assert.deepEqual(api.snapshot,original);
  canvas.dispatchEvent(new document.defaultView.KeyboardEvent("keydown",{key:"Escape",bubbles:true}));
  assert.ok(document.activeElement === get("independent"));
  assert.equal(get("independent").textContent,"独立示范");
  assert.ok(!get("edit").hidden && !get("export").hidden && get("editor").hidden);
  await tick();
});

test("a straight leg has a continuous matte finish across the knee", () => {
  const points = pose.demo();
  const view = {width:512,height:800};
  const [x,y] = pose.camera(view).project(points.leftKnee).map(Math.round);
  const rgba = pose.render(points,view);
  for (let row=y-25; row<y+25; row++) {
    const i = (x + row*view.width)*4;
    assert.equal(rgba[i+3],255);
    assert.ok(Math.abs(rgba[i] - rgba[i+4*view.width]) < 10);
  }
});

test("a large canvas stays within the drag budget and restores detail on interruption", async t => {
  const {frame, pointer} = await viewer(t,1600,1200);
  assert.equal(frame().length,1600*1200*4);
  pointer("down",1,100,120);
  pointer("move",1,200,150);
  await tick();
  assert.ok(frame().length < 1100000*4);
  pointer("cancel",1,200,150);
  await tick();
  assert.equal(frame().length,1600*1200*4);
});

test("the editor moves hands and feet in view space while keeping proportions and input intact", async t => {
  const {api, pointer, click, frame} = await viewer(t,800,800);
  const sample = pose.demo(), original = structuredClone(sample);
  api.show(sample,{sources:{leftAnkle:"inferred"}});
  const cam = pose.camera({width:800,height:800,...api.view});
  click("#completion");
  click("#edit");
  await tick();
  const before = frame();
  function drag(key,dx,dy) {
    const [x,y] = cam.project(api.body[key]);
    pointer("down",1,x,y);
    pointer("move",1,x+dx,y+dy);
    pointer("up",1,x+dx,y+dy);
    const [u,v] = cam.project(api.body[key]);
    assert.ok(Math.abs(u-x-dx)<1 && Math.abs(v-y-dy)<1,key);
  }
  drag("leftWrist",-72,45);
  drag("rightWrist",23,-40);
  drag("rightAnkle",15,-90);
  drag("leftAnkle",-8,-42);
  const length = (a,b) => Math.hypot(...api.body[a].map((n,i) => n-api.body[b][i]));
  for (const side of ["right","left"]) {
    assert.ok(Math.abs(length(side+"Shoulder",side+"Elbow")-.30)<1e-6);
    assert.ok(Math.abs(length(side+"Knee",side+"Ankle")-.42)<1e-6);
  }
  await tick();
  assert.ok(!before.equals(frame()));
  assert.deepEqual(sample,original);
  assert.equal(api.snapshot.sources.leftAnkle,"inferred");
  assert.ok(api.snapshot.manual.includes("leftAnkle"));
});

test("anatomical selection distinguishes overlapping hands in profile and names the live target", async t => {
  const {api,click,pointer,document} = await viewer(t,800,800);
  const points = pose.demo();
  for (const part of ["Elbow","Wrist"]) {
    const [x,y,z] = points["left"+part];
    points["right"+part] = [-x,y,z];
  }
  api.show(points);
  click('[data-view="left"]');
  click("#edit");
  const before = api.snapshot;
  const target = document.getElementById("edit-target"), hint = document.getElementById("edit-guide");
  target.value = "leftWrist";
  target.dispatchEvent(new document.defaultView.Event("change"));
  assert.match(hint.textContent,/左手/);
  // A fixed target can be dragged from an unobstructed area of the canvas.
  pointer("down",1,112,325);
  pointer("move",1,146,363);
  assert.match(hint.textContent,/调整左手/);
  pointer("up",1,146,363);
  assert.deepEqual(api.body.rightWrist,before.body.rightWrist);
  assert.notDeepEqual(api.body.leftWrist,before.body.leftWrist);
  assert.equal(api.view.yaw,Math.PI/2);
  click("#edit");
  assert.ok(hint.hidden);
  click("#edit");
  assert.equal(target.value,"");
  pointer("down",1,400,250);
  assert.match(hint.textContent,/躯干/);
  pointer("up",1,400,250);
  await tick();
});

test("hidden targets wait for explicit completion and stay inferred after editing, switching back and restoring", async t => {
  const {api,click,pointer,document} = await viewer(t,800,800);
  api.show(pose.demo(),{evidence:{leftWrist:{visibility:"occluded",confidence:.32,depth:"uncertain"}}});
  click("#edit");
  const before = api.snapshot;
  function drag() {
    click('[data-view="front"]');
    pointer("down",1,563,110);
    pointer("move",1,491,185);
    pointer("up",1,491,185);
  }
  drag();
  assert.deepEqual(api.snapshot,before);
  const target = document.getElementById("edit-target");
  target.value = "leftWrist";
  target.dispatchEvent(new document.defaultView.Event("change"));
  const guide = document.getElementById("edit-guide");
  assert.match(guide.textContent,/左手.*推测补全/);
  drag();
  assert.deepEqual(api.snapshot,before);
  assert.ok(document.getElementById("pose-undo").disabled);
  click("#completion");
  drag();
  const edited = api.snapshot;
  assert.ok(edited.manual.includes("leftWrist"));
  assert.equal(edited.sources.leftWrist,"inferred");
  assert.deepEqual(edited.evidence,before.evidence);
  click("#completion");
  assert.match(guide.textContent,/左手.*推测补全/);
  drag();
  assert.deepEqual(api.snapshot,edited);
  click("#restore");
  assert.deepEqual(api.snapshot,before);
  click("#pose-undo");
  assert.deepEqual(api.snapshot,edited);
  assert.ok(api.view.trusted);
  await tick();
});

test("a cancelled hand drag or a pinch taking over a drag leaves the pose and its evidence intact", async t => {
  const {api,click,pointer,frame,document} = await viewer(t,800,800);
  click("#edit");
  click('[data-view="front"]');
  await tick();
  const before = api.snapshot, original = frame();
  for (const reason of ["cancel","lostpointercapture","escape","pinch"]) {
    pointer("down",1,563,110);
    pointer("move",1,487,183);
    await tick();
    assert.ok(!frame().equals(original));
    if (reason === "pinch") {
      pointer("down",2,210,183);
      pointer("move",2,162,183);
      pointer("up",2,162,183);
      assert.ok(api.view.zoom>1);
    } else if (reason === "cancel") pointer("cancel",1,487,183);
    else if (reason === "escape") document.dispatchEvent(
      new document.defaultView.KeyboardEvent("keydown",{key:"Escape"}));
    else document.querySelector("canvas").dispatchEvent(
      new document.defaultView.PointerEvent(reason,{pointerId:1}));
    pointer("move",1,470,192);
    pointer("up",1,470,192);
    assert.deepEqual(api.snapshot,before,reason);
    await tick();
    if (reason !== "pinch") assert.ok(frame().equals(original));
  }
});

test("tapping, returning to the start, closing editing and changing subjects never commit a stray drag", async t => {
  const {api,click,pointer,document} = await viewer(t,800,800);
  click("#edit");
  click('[data-view="front"]');
  const before = api.snapshot;
  for (const interrupt of ["jitter","return","close","replace"]) {
    pointer("down",1,563,110);
    if (interrupt !== "jitter") pointer("move",1,495,185);
    assert.deepEqual(api.snapshot,before);
    if (interrupt === "close") click("#edit");
    if (interrupt === "replace") {
      document.querySelector("#pose-name").value = "previous subject";
      api.show(pose.demo(),{sources:{leftWrist:"inferred"}});
    }
    const next = api.snapshot;
    const end = ["jitter","return"].includes(interrupt) ? [564,111] : [476,177];
    pointer("move",1,...end);
    pointer("up",1,...end);
    await tick();
    assert.deepEqual(api.snapshot,next,interrupt);
    if (interrupt === "close") click("#edit");
  }
  assert.equal(document.querySelector("#pose-name").value,"");
});

test("head and torso edits follow their pivots, mirror swaps provenance, pose reset keeps the view", async t => {
  const {api, pointer, click} = await viewer(t,800,800);
  api.show(pose.demo(),{sources:{rightWrist:"inferred"}});
  const initial = api.snapshot;
  click('[data-view="front"]');
  click("#edit");
  pointer("down",1,410,120);
  pointer("move",1,366,120);
  pointer("up",1,366,120);
  assert.ok(api.body.centerHead[0] < -.04);
  assert.deepEqual(api.body.leftShoulder,initial.body.leftShoulder);
  pointer("down",1,400,255);
  pointer("move",1,455,255);
  pointer("up",1,455,255);
  const adjusted = api.snapshot;
  assert.ok(adjusted.body.centerShoulder[0] > .1);
  assert.deepEqual(api.body.leftAnkle,initial.body.leftAnkle);
  click("#mirror");
  assert.equal(api.body.rightWrist[0],-adjusted.body.leftWrist[0]);
  assert.equal(api.snapshot.sources.leftWrist,"inferred");
  assert.equal(api.snapshot.mirrored,true);
  click("#mirror");
  assert.deepEqual(api.snapshot,adjusted);
  click("#mirror");
  click("#restore");
  assert.deepEqual(api.snapshot,initial);
  assert.equal(api.view.yaw,0);
  await tick();
});

test("undo and redo treat each complete drag, mirror and restore as one step without rewinding the view", async t => {
  const {api,click,pointer,document} = await viewer(t,800,800);
  api.show(pose.demo(),{evidence:{rightAnkle:{visibility:"occluded",confidence:.4,depth:"uncertain"}}});
  click("#edit");
  click('[data-view="front"]');
  const initial = api.snapshot;
  pointer("down",1,563,110);
  pointer("move",1,550,130);
  pointer("move",1,530,140);
  pointer("move",1,520,173);
  pointer("up",1,520,173);
  const hand = api.snapshot;
  click("#mirror");
  const mirrored = api.snapshot;
  click("#restore");
  click("#restore");
  click('[data-view="left"]');
  click("#in");
  const view = api.view;
  for (const expected of [mirrored,hand,initial]) {
    click("#pose-undo");
    assert.deepEqual(api.snapshot,expected);
    assert.deepEqual(api.view,view);
  }
  assert.ok(document.querySelector("#pose-undo").disabled);
  for (const expected of [hand,mirrored,initial]) {
    click("#pose-redo");
    assert.deepEqual(api.snapshot,expected);
  }
  assert.ok(document.querySelector("#pose-redo").disabled);
  click("#pose-undo");
  click("#mirror");
  assert.deepEqual(api.snapshot,hand);
  assert.ok(document.querySelector("#pose-redo").disabled);
  await tick();
});

test("pose shortcuts leave typing, the export dialog and private presentation alone", async t => {
  const {api,click,document} = await viewer(t);
  const key = (target,modifiers) => document.querySelector(target).dispatchEvent(
    new document.defaultView.KeyboardEvent("keydown",{key:"z",bubbles:true,cancelable:true,...modifiers}));
  click("#edit");
  click("#mirror");
  const changed = api.snapshot;
  assert.equal(key("#pose-name",{metaKey:true}),true);
  assert.deepEqual(api.snapshot,changed);
  assert.equal(key("canvas",{metaKey:true}),false);
  assert.equal(api.snapshot.mirrored,false);
  assert.equal(key("canvas",{metaKey:true,shiftKey:true,key:"Z"}),false);
  assert.deepEqual(api.snapshot,changed);
  click("#export");
  assert.equal(key("#export-cancel",{ctrlKey:true}),true);
  click("#export-cancel");
  click("#independent");
  assert.equal(key("canvas",{metaKey:true}),true);
  click("#independent");
  assert.equal(key("canvas",{ctrlKey:true}),true);
  assert.deepEqual(api.snapshot,changed);
  click("#edit");
  assert.equal(key("canvas",{ctrlKey:true}),false);
  assert.equal(api.snapshot.mirrored,false);
  assert.equal(key("canvas",{ctrlKey:true,key:"y"}),false);
  assert.deepEqual(api.snapshot,changed);
  await tick();
});

test("the last fifty changes belong only to the current pose and do not follow a new subject or saved version", async t => {
  const {api,click,document} = await viewer(t,400,360,{fetch:async () => Response.json({poses:[
    {id:"earlier",name:"saved",snapshot:{body:pose.demo(),initial:pose.demo(),manual:[],
      sources:{leftWrist:"demo"},evidence:{},mirrored:false}}
  ]})});
  click("#edit");
  for (let i=0; i<51; i++) click("#mirror");
  for (let i=0; i<50; i++) click("#pose-undo");
  await tick();
  assert.ok(document.getElementById("pose-undo").disabled);
  assert.equal(api.snapshot.mirrored,true);
  click("#pose-redo");
  api.show(pose.demo(),{sources:{rightWrist:"inferred"}});
  const checkFresh = () => {
    assert.ok(document.getElementById("pose-undo").disabled);
    assert.ok(document.getElementById("pose-redo").disabled);
  };
  checkFresh();
  click("#mirror");
  click("#restore");
  click("#pose-undo");
  document.getElementById("saved-poses").value = "earlier";
  click("#open-pose");
  await tick();
  checkFresh();
  assert.equal(api.snapshot.sources.leftWrist,"demo");
  click("#restore");
  await tick();
  checkFresh();
});

test("saved versions reopen in a fresh viewer, with mirrored inferred and manual evidence intact", async t => {
  const poses = [];
  const platform = {fetch:async (path,options={}) => {
    assert.equal(path,"/api/poses");
    if (!options.body) return Response.json({poses});
    const item = JSON.parse(options.body);
    poses.push(item);
    return Response.json({id:item.id});
  }};
  const {api,click,pointer,document} = await viewer(t,800,800,platform);
  const sample = pose.demo();
  const points = {...sample, photo:"private.jpg"};
  api.show(points,{sources:{rightWrist:"inferred"},evidence:{rightWrist:{visibility:"occluded",confidence:.4,path:"private"}}});
  click("#edit");
  click('[data-view="front"]');
  pointer("down",1,563,110);
  pointer("move",1,504,180);
  pointer("up",1,504,180);
  click("#mirror");
  const saved = JSON.parse(JSON.stringify(api.snapshot));
  assert.ok(saved.manual.includes("rightWrist"));
  assert.equal(saved.evidence.leftWrist.visibility,"occluded");
  document.querySelector("#pose-name").value = "欢迎";
  await document.querySelector("#save-pose").onclick();
  assert.equal(poses.length,1);
  assert.ok(!JSON.stringify(poses).includes("private"));
  click("#restore");
  const reopened = await viewer(t,800,800,platform);
  reopened.click("#edit");
  await tick();
  const select = reopened.document.querySelector("#saved-poses");
  select.value = poses[0].id;
  await reopened.document.querySelector("#open-pose").onclick();
  assert.deepEqual(reopened.api.snapshot,saved);
  reopened.click("#restore");
  assert.equal(reopened.api.snapshot.sources.rightWrist,"inferred");
  assert.deepEqual(reopened.api.snapshot.manual,[]);
  assert.deepEqual(reopened.api.body,saved.initial);
  assert.deepEqual(poses[0].snapshot,saved);
  await tick();
});

test("saved names and the draft stay out of the closed editor until the user explicitly resumes editing", async t => {
  const {click,document} = await viewer(t,600,600,{fetch:async (path,options={}) =>
    Response.json(options.body ? {id:JSON.parse(options.body).id} : {poses:[]})});
  click("#edit");
  await tick();
  const get = id => document.getElementById(id);
  assert.ok(get("saved-poses").disabled && get("open-pose").disabled);
  assert.match(get("saved-poses").textContent,/暂无/);
  get("pose-name").value = "private-title";
  await get("save-pose").onclick();
  assert.ok(!get("saved-poses").disabled && !get("open-pose").disabled);
  assert.doesNotMatch(get("saved-poses").textContent,/暂无/);
  click("#edit");
  assert.ok(!document.querySelector("#pose-name,#saved-poses"));
  assert.doesNotMatch(document.body.textContent,/private-title/);
  click("#edit");
  assert.equal(get("pose-name").value,"private-title");
  await tick();
});

test("presentation removes saved names and drafts even when a library response arrives late", async t => {
  const body = pose.demo();
  const snapshot = {body,initial:body,sources:{leftAnkle:"inferred"},manual:[],mirrored:false,evidence:{}};
  const saved = {name:"secret-person",id:"1",snapshot};
  let poses = Promise.resolve([saved]);
  const app = await viewer(t,800,800,{fetch:async () => Response.json({poses:await poses})});
  const {api,click,document,pointer} = app;
  const get = id => document.getElementById(id);
  click("#edit");
  await tick();
  get("saved-poses").value = saved.id;
  click("#open-pose");
  assert.equal(get("pose-name").value,saved.name);
  click("#mirror");
  click("#completion");
  click("#edit");
  let finish;
  poses = new Promise(done => finish=done);
  click("#edit");
  get("pose-name").value = "secret-draft";
  click('[data-view="front"]');
  const adjusted = api.snapshot;
  pointer("down",1,228,110);
  click("#independent");
  finish([{name:"secret-late",id:"2",snapshot}]);
  await tick();
  assert.ok(!document.querySelector("input:not(#lens-range),#saved-poses"));
  assert.ok(!document.body.textContent.includes("secret"));
  assert.equal(get("editor").hidden,true);
  assert.match(get("completion").textContent,/推测补全/);
  pointer("move",1,289,169);
  pointer("up",1,289,169);
  assert.deepEqual(api.snapshot,adjusted);
  assert.equal(api.view.yaw,0);
  click("#independent");
  assert.equal(get("editor").hidden,true);
  assert.ok(!document.querySelector("#pose-name,#saved-poses"));
  assert.doesNotMatch(document.body.textContent,/secret/);
  click("#edit");
  assert.equal(get("pose-name").value,"secret-draft");
  assert.match(get("saved-poses").textContent,/secret-late/);
  assert.deepEqual(api.snapshot,adjusted);
  await tick();
});

test("the Mac bridge saves a test pose without a network, a path or any photo evidence", async t => {
  const poses = [];
  const bridge = {postMessage:async item => {
    if (!item.id) return {poses:[]};
    poses.push(structuredClone(item));
    return {id:item.id};
  }};
  const {document,click,pointer} = await viewer(t,800,800,{webkit:{messageHandlers:{customPoses:bridge}}});
  click("#edit");
  click('[data-view="front"]');
  pointer("down",1,563,110);
  pointer("move",1,493,154);
  pointer("up",1,493,154);
  document.querySelector("#pose-name").value = "招呼";
  await document.querySelector("#save-pose").onclick();
  assert.equal(document.querySelector("#pose-status").textContent,"已保存到本机");
  assert.equal(poses[0].snapshot.sources.leftWrist,"demo");
  assert.ok(poses[0].snapshot.manual.includes("leftWrist"));
  assert.deepEqual(poses[0].snapshot.evidence,{});
  click("#mirror");
  assert.doesNotMatch(document.querySelector("#pose-status").textContent,/已保存/);
  await tick();
});

test("a lost Web reply leaves the work intact and a retry uses the same version", async t => {
  const ids = new Set();
  let lost = true;
  const {api,document,click} = await viewer(t,800,800,{fetch:async (path,options={}) => {
    if (!options.body) return Response.json({poses:[]});
    const {id} = JSON.parse(options.body);
    ids.add(id);
    if (lost) throw Error("lost reply");
    return Response.json({id});
  }});
  click("#edit");
  click("#mirror");
  const saved = api.snapshot;
  document.querySelector("#pose-name").value = "反向";
  const status = document.querySelector("#pose-status");
  await document.querySelector("#save-pose").onclick();
  assert.match(status.textContent,/未确认/);
  assert.deepEqual(api.snapshot,saved);
  lost = false;
  await document.querySelector("#save-pose").onclick();
  assert.match(status.textContent,/已保存到服务器/);
  assert.equal(ids.size,1);
  await tick();
});

async function downloadPose({document,click}) {
  let file;
  document.addEventListener("click", event => {
    if (event.target.download) {
      event.preventDefault();
      assert.equal(event.target.download,"Luma-pose.json");
      file = require("node:buffer").resolveObjectURL(event.target.href);
    }
  });
  click("#export");
  click('[data-export="json"]');
  await tick();
  assert.equal(file.type,"application/json");
  return JSON.parse(await file.text());
}

test("the standalone demo downloads only the current pose and camera, with no measured joints", async t => {
  const app = await viewer(t);
  app.click('[data-view="back"]');
  const data = await downloadPose(app);
  assert.equal(data.camera.yaw,Math.PI);
  assert.equal(data.camera.pitch,0);
  assert.equal(Object.keys(data.joints).length,15);
  assert.ok(data.joints.leftWrist.position[1] > data.joints.centerHead.position[1]);
  for (const joint of Object.values(data.joints)) {
    assert.equal(joint.source,"demo");
    assert.equal(joint.visibility,"unknown");
    assert.equal(joint.confidence,null);
    assert.equal(joint.depth,"unknown");
  }
});

test("Web preview shows only the export and waits for a separate download tap", async t => {
  const {api,click,document} = await viewer(t);
  const downloads = [];
  document.addEventListener("click", event => {
    if (!event.target.download) return;
    event.preventDefault();
    downloads.push(require("node:buffer").resolveObjectURL(event.target.href));
  });
  api.show({...pose.demo(),photo:"private.jpg"}, {
    evidence:{leftWrist:{visibility:"missing",depth:"uncertain",path:"/private"}}
  });
  await tick();
  click("#export");
  click('[data-preview="json"]');
  const panel = document.querySelector("#export-panel");
  const preview = panel.querySelector("pre").textContent;
  assert.equal(JSON.parse(preview).joints.leftWrist.basis,"inferred");
  assert.doesNotMatch(panel.textContent,/private/);
  assert.equal(panel.querySelector("#export-share").hidden,true);
  assert.equal(downloads.length,0);
  click("#export-download");
  assert.equal(downloads.length,1);
  assert.equal(await downloads[0].text(),preview);
  assert.equal(panel.open,false);
});

test("file sharing sends only the prepared file after an explicit tap", async t => {
  const shared = [];
  const navigator = {
    canShare: ({files}) => files?.length === 1 && files[0] instanceof File,
    share: async data => { shared.push(data); }
  };
  const {click,document} = await viewer(t,400,360,{navigator});
  click("#export");
  click('[data-preview="json"]');
  const share = document.querySelector("#export-share");
  assert.equal(share.hidden,false);
  assert.equal(shared.length,0);
  click("#export-share");
  await tick();
  assert.equal(shared.length,1);
  assert.deepEqual(Object.keys(shared[0]),["files"]);
  const [file] = shared[0].files;
  assert.equal(file.name,"Luma-pose.json");
  assert.equal(file.type,"application/json");
  assert.equal(await file.text(),document.querySelector("#export-panel pre").textContent);
});

test("cancelled or refused sharing leaves the same preview downloadable with no automatic save", async t => {
  let reason = "AbortError";
  const navigator = {
    canShare: () => true,
    share: async () => { throw new DOMException("/private/hidden.json",reason); }
  };
  const {click,document} = await viewer(t,400,360,{navigator});
  let saved;
  document.addEventListener("click", event => {
    if (!event.target.download) return;
    event.preventDefault();
    saved = event.target.download;
  });
  click("#export");
  click('[data-preview="json"]');
  const panel = document.querySelector("#export-panel");
  click("#export-share");
  await tick();
  assert.match(panel.querySelector('[role="status"]').textContent,/已取消/);
  assert.equal(panel.querySelector('[role="alert"]').hidden,true);
  reason = "NotAllowedError";
  click("#export-share");
  await tick();
  assert.equal(panel.querySelector('[role="alert"]').hidden,false);
  assert.doesNotMatch(panel.textContent,/private|已取消/);
  assert.equal(panel.open,true);
  assert.equal(saved,undefined);
  click("#export-download");
  assert.equal(saved,"Luma-pose.json");
});

test("a browser that refuses to check file support still permits preview, back and download", async t => {
  const navigator = {
    canShare: () => { throw new DOMException("private","NotAllowedError"); },
    share: async () => assert.fail("share unavailable")
  };
  const app = await viewer(t,400,360,{navigator});
  const {click,document} = app;
  click("#export");
  click('[data-preview="json"]');
  const panel = document.querySelector("#export-panel");
  assert.equal(panel.querySelector("#export-share").hidden,true);
  assert.equal(panel.querySelector("#export-download").disabled,false);
  assert.equal(panel.querySelector('[role="alert"]').hidden,true);
  click("#export-back");
  assert.equal(panel.open,true);
  assert.equal(panel.querySelector("pre"),null);
  click("#export-cancel");
  assert.equal((await downloadPose(app)).joints.leftWrist.source,"demo");
});

test("an empty viewport cannot offer a stale image and JSON preview still works", async t => {
  const {click,document} = await viewer(t,400,0);
  click("#export");
  const panel = document.querySelector("#export-panel");
  click('[data-preview="png"]');
  assert.equal(panel.querySelector('[role="alert"]').hidden,false);
  assert.equal(panel.querySelector("#export-preview").hidden,true);
  click('[data-preview="json"]');
  assert.equal(panel.querySelector('[role="alert"]').hidden,true);
  assert.equal(JSON.parse(panel.querySelector("pre").textContent).units,"m");
});

test("export retains mirrored edits and input uncertainty, without carrying any private fields", async t => {
  const app = await viewer(t);
  const secret = "/Volumes/private/model.jpg";
  app.api.show({...pose.demo(), path:secret}, {
    sources:{leftWrist:"inferred",rightWrist:"original",centerHead:secret},
    evidence:{
      leftWrist:{visibility:"missing",depth:"unknown",name:secret},
      rightWrist:{visibility:"visible",confidence:.63,depth:"uncertain"},
      centerHead:{visibility:secret,depth:secret,confidence:secret},
      profile:secret
    }
  });
  app.click('[data-view="front"]');
  app.click("#completion");
  app.click("#edit");
  app.pointer("down",1,275,48);
  app.pointer("move",1,290,70);
  app.pointer("up",1,290,70);
  app.click("#mirror");
  const data = await downloadPose(app);
  assert.ok(!JSON.stringify(data).includes(secret));
  assert.equal(data.mirrored,true);
  assert.equal(app.document.getElementById("export-warning").hidden,false);
  const {rightWrist,leftWrist} = data.joints;
  assert.equal(rightWrist.source,"manual");
  assert.equal(rightWrist.basis,"inferred");
  assert.equal(rightWrist.visibility,"missing");
  assert.ok(rightWrist.position[0] < 0 && rightWrist.position[1] < .7);
  assert.equal(leftWrist.source,"estimated");
  assert.equal(leftWrist.visibility,"visible");
  assert.equal(leftWrist.depth,"uncertain");
  assert.equal(leftWrist.confidence,.63);
});

test("transparent PNG and every view in the sheet use the chosen mannequin without changing exported pose data", async t => {
  const tiles = [];
  const app = await viewer(t,400,360,{atob});
  const {click,document} = app;
  const canvas = document.defaultView.HTMLCanvasElement.prototype;
  canvas.getContext = () => ({putImageData: image => tiles.push(Buffer.from(image.data))});
  canvas.toDataURL = () => "data:image/png;base64,iVBORw0KGgo=";
  async function exportTiles() {
    tiles.length = 0;
    for (const format of ["transparent","views"]) {
      click("#export");
      click('[data-preview="'+format+'"]');
      await tick();
      assert.ok(document.querySelector("#export-content canvas"));
      click("#export-cancel");
      await tick();
    }
    assert.equal(tiles.length,4);
    assert.equal(tiles[0][3],0);
    for (const tile of tiles.slice(1)) assert.equal(tile[3],255);
    return tiles.slice();
  }
  const original = await downloadPose(app);
  const female = await exportTiles();
  const picker = document.getElementById("figure");
  picker.value = "neutral";
  picker.dispatchEvent(new document.defaultView.Event("change"));
  const neutral = await exportTiles();
  for (let i=0; i<4; i++) assert.ok(!neutral[i].equals(female[i]),"tile "+i);
  assert.deepEqual(await downloadPose(app),original);
});

test("failed Mac export keeps the panel open and reports no private path", async t => {
  const app = await viewer(t,400,360,{webkit:{messageHandlers:{
    poseExport:{async postMessage() { throw Error("/private/unwritable"); }}
  }}});
  app.click("#export");
  app.click('[data-export="json"]');
  await tick();
  const panel = app.document.querySelector("#export-panel");
  assert.equal(panel.open,true);
  assert.equal(panel.querySelector('[role="alert"]').hidden,false);
  assert.ok(!panel.textContent.includes("/private"));
  app.click("#export-cancel");
  assert.equal(panel.open,false);
});

test("Mac save cancellation stays in the native flow and can be retried", async t => {
  let saved = false;
  const poseExport = {postMessage: async () => saved};
  const {click,document} = await viewer(t,400,360,{webkit:{messageHandlers:{poseExport}}});
  click("#export");
  const panel = document.querySelector("#export-panel");
  assert.equal(panel.querySelector("[data-preview]:not([hidden])"),null);
  click('[data-export="json"]');
  await tick();
  assert.equal(panel.open,true);
  assert.match(panel.querySelector('[role="status"]').textContent,/已取消/);
  assert.equal(panel.querySelector('[role="alert"]').hidden,true);
  saved = true;
  click('[data-export="json"]');
  await tick();
  assert.equal(panel.open,false);
});

test("reopening an old version marks occluded estimates on the PNG warning and JSON", async t => {
  const body = pose.demo();
  const sources = Object.fromEntries(Object.keys(body).map(key => [key,"original"]));
  const snapshot = {body, initial:body, sources, manual:[], mirrored:false, evidence:{leftWrist:{visibility:"occluded"}}};
  const item = {id:"old", name:"旧版", snapshot};
  const app = await viewer(t,400,360,{fetch:async () => Response.json({poses:[item]})});
  app.click("#edit");
  await tick();
  app.document.querySelector("#saved-poses").value = "old";
  app.click("#open-pose");
  const data = await downloadPose(app);
  assert.equal(app.document.getElementById("export-warning").hidden,false);
  assert.equal(data.joints.leftWrist.basis,"inferred");
});

test("a missing joint cannot inherit a reliable depth claim from inconsistent evidence", async t => {
  const app = await viewer(t);
  app.api.show(pose.demo(),{evidence:{
    leftWrist:{visibility:"missing",depth:"reliable"},
    rightWrist:{visibility:"visible",depth:"reliable"}
  }});
  const {joints} = await downloadPose(app);
  assert.equal(joints.leftWrist.basis,"inferred");
  assert.equal(joints.leftWrist.depth,"unknown");
  assert.equal(joints.rightWrist.depth,"reliable");
});

// Independent synthetic 1200 × 800 capture. Waist at 1/4 frame, scale
// 400 px/m. Right forearm is foreshortened, left hand raised.
function capture(center=300, facing=1) {
  const coordinates = {
    leftShoulder:[72,-208], rightShoulder:[-72,-208], nose:[0,-286],
    leftHip:[42,0], rightHip:[-42,0], leftElbow:[192,-208], leftWrist:[192,-312],
    rightElbow:[-144,-112], rightWrist:[-144,-60],
    leftKnee:[42,170], leftAnkle:[42,338], rightKnee:[-42,170], rightAnkle:[-42,338]
  };
  const joints = Object.fromEntries(Object.entries(coordinates).map(([name,[x,y]]) =>
    [name,{x:(center+facing*x)/1200,y:(400+y)/800,confidence:.93,visibility:"visible"}]));
  return {width:1200,height:800,joints};
}

test("estimated camera places each selected figure at its own waist and preserves anatomical sides", () => {
  for (const sign of [1,-1]) {
    const frame = capture(sign===1 ? 300 : 900,sign);
    const {body,view,evidence} = pose.fromPhoto(frame);
    const camera = pose.camera({width:600,height:400,...view});
    for (const [name,p] of Object.entries(frame.joints)) {
      if (name==="nose") continue;
      const [x,y] = camera.project(body[name]);
      assert.ok(Math.hypot(x-p.x*600,y-p.y*400)<.01,name);
      assert.equal(evidence[name].depth,"uncertain");
    }
    assert.ok(body.leftWrist[0] > 0 && body.leftWrist[1] > body.centerHead[1]);
    assert.ok(body.rightWrist[2] > .21 && body.rightWrist[2] < .23);
    assert.ok(Math.abs(view.yaw-(sign===1 ? 0 : Math.PI)) < .001);
    assert.ok(pose.render(body,{width:600,height:400,...view}).some(Boolean));
  }
});

test("a temporary estimate follows low-confidence hands and head without certifying them", () => {
  const frame = capture();
  for (const point of Object.values(frame.joints)) {
    point.confidence = .36;
    point.visibility = "unknown";
  }
  frame.joints.leftHip.confidence = .15;
  assert.throws(() => pose.fromPhoto(frame), /无法定位/);
  frame.allowEstimate = true;
  const {body,sources,evidence,view} = pose.fromPhoto(frame);
  assert.ok(body.leftWrist[1] > body.centerHead[1] && body.rightWrist[1] < body.rightElbow[1]);
  assert.ok(Object.values(sources).every(x => x === "inferred"));
  assert.equal(evidence.leftHip.confidence, .15);
  assert.equal(evidence.leftWrist.visibility, "unknown");
  assert.equal(evidence.root.depth, "uncertain");
  const [x,y] = pose.camera({...view,width:1200,height:800}).project(body.root);
  assert.ok(Math.hypot(x-300,y-400) < .1);
  frame.joints.nose.x -= .04;
  assert.ok(pose.fromPhoto(frame).body.centerHead[0] < 0);
  delete frame.joints.rightHip;
  frame.joints.root = {x:.83,y:.12,confidence:.058,visibility:"unknown"};
  assert.throws(() => pose.fromPhoto(frame), /无法定位/);
});

function portraitCrop() {
  const frame = capture(600);
  frame.height = 300;
  for (const [name,p] of Object.entries(frame.joints)) {
    if (p.y >= .5) delete frame.joints[name];
    else p.y = (p.y*800 - 80)/frame.height;
  }
  return frame;
}

test("a shoulder crop estimates an off-frame waist only for review and anchors the visible joints", () => {
  const frame = portraitCrop();
  assert.throws(() => pose.fromPhoto(frame), /无法定位/);
  frame.allowEstimate = true;
  const {body,view,sources,evidence} = pose.fromPhoto(frame);
  const camera = pose.camera({...frame,...view});
  assert.ok(camera.project(body.root)[1] > frame.height);
  assert.equal(sources.root,"inferred");
  assert.equal(evidence.leftHip.visibility,"missing");
  assert.equal(sources.leftWrist,"original");
  for (const key of ["leftShoulder","rightShoulder","leftWrist"]) {
    const [x,y] = camera.project(body[key]), p = frame.joints[key];
    assert.ok(Math.hypot(x-p.x*frame.width,y-p.y*frame.height) < .01,key);
  }
  delete frame.joints.nose;
  delete frame.joints.leftElbow;
  assert.throws(() => pose.fromPhoto(frame), /无法定位/);
});

test("a foreshortened profile preserves individual observations and matches shoulder and nose scale", () => {
  const points = {nose:[.65,.23,.90],rightShoulder:[.52,.51,.72],leftShoulder:[.59,.45,.44],rightElbow:[.59,.94,.59]};
  const joints = Object.fromEntries(Object.entries(points).map(([k,[x,y,confidence]]) =>
    [k,{x,y,confidence,visibility:confidence>=.7 ? "visible" : "unknown"}]));
  const frame = {width:1024,height:1536,allowEstimate:true,joints};
  const {view,body,evidence,sources} = pose.fromPhoto(frame);
  const camera = pose.camera({...frame,...view});
  assert.equal(evidence.centerHead.visibility,"visible");
  assert.equal(evidence.centerHead.confidence,.9);
  assert.equal(sources.root,"inferred");
  for (const key of ["leftShoulder","rightShoulder","centerHead"]) {
    const [x,y] = camera.project(body[key]), p = joints[key==="centerHead" ? "nose" : key];
    assert.ok(Math.hypot(x-p.x*frame.width, y-p.y*frame.height)<1,key);
  }
  delete joints.rightElbow;
  assert.throws(() => pose.fromPhoto(frame), /无法定位/);
});

test("embedded and standalone photo framing use the same selected person box and side margins", () => {
  const raw = capture(300), fitted = pose.fromPhoto(raw);
  const screen = {width:600, height:600, focus:true};
  const around = pose.photoFrame(fitted,raw,"neutral",screen);
  const projection = {...raw,subjectBox:[.02,.1,.6,.97]};
  const wider = pose.photoFrame(fitted,projection,"neutral",screen);
  assert.ok(wider.photo.width < around.photo.width);
  for (const {view,photo,clip} of [around,wider]) {
    const [x,y] = pose.camera({...screen,...view}).project(fitted.body.root);
    assert.ok(Math.hypot(x-photo.left-.25*photo.width,y-photo.top-.5*photo.height)<.01);
    assert.equal(clip.left*2+clip.width,screen.width);
    assert.equal(clip.top*2+clip.height,screen.height);
  }
});

test("photo bounds clip the figure through rotation and restore a close crop after full-body inspection", async t => {
  const posePhoto = {async postMessage(index) {
    return {...(index === 1 ? capture(900) : portraitCrop()),allowEstimate:true,
      count:2,index:Math.max(index,0),jpeg:"private"};
  }};
  const {click,api,document,pointer} = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto}}});
  const get = id => document.getElementById(id), canvas = document.querySelector("main > canvas");
  const clip = () => canvas.style.clipPath;
  assert.ok(api.snapshot);
  const original = api.view;
  assert.match(clip(),/inset\(225px 0px/);
  assert.match(get("photo-evidence").textContent,/腰线.*推测/);
  click("#overlay");
  pointer("down",1,300,300);
  pointer("move",1,352,300);
  pointer("up",1,352,300);
  assert.notEqual(api.view.yaw,original.yaw);
  assert.match(clip(),/inset\(225px 0px/);
  click("#whole-body");
  assert.equal(clip(),"");
  const full = pose.camera({...api.view,width:600,height:600});
  for (const [x,y] of Object.values(api.body).map(full.project)) assert.ok(x>0 && x<600 && y>0 && y<600);
  click("#estimated");
  assert.deepEqual(api.view,original);
  assert.match(clip(),/inset\(225px 0px/);
  get("subject").value = "1";
  await get("subject").onchange();
  assert.match(clip(),/inset\(100px 0px/);
  assert.equal(get("photo-evidence").textContent,"");
  click("#independent");
  assert.equal(clip(),"");
  await tick();
});

test("trusted rendering removes inferred limbs, while completion keeps their uncertainty", () => {
  const photo = capture();
  delete photo.joints.leftWrist;
  photo.joints.leftAnkle.visibility = "occluded";
  photo.joints.rightWrist.confidence = .15;
  const {body,view,evidence,sources} = pose.fromPhoto(photo);
  assert.equal(sources.leftWrist,"inferred");
  assert.equal(evidence.leftWrist.visibility,"missing");
  assert.equal(evidence.rightWrist.visibility,"unknown");
  assert.equal(evidence.leftAnkle.visibility,"occluded");
  const options = {...view,width:1200,height:800};
  const trusted = pose.render(body,{...options,hideInferred:sources});
  const full = pose.render(body,options);
  for (const [x,y] of [[492,259],[156,372],[342,688]]) {
    const alpha = (y*1200+x)*4+3;
    assert.equal(full[alpha],255);
    assert.equal(trusted[alpha],0);
  }
  assert.equal(trusted[(505*1200+342)*4+3],255);
  delete photo.joints.leftShoulder;
  assert.throws(()=>pose.fromPhoto(photo),/无法定位/);
});

test("trusted display hides the whole arm or leg beyond a missing parent joint, including its shadow", () => {
  const body = pose.demo();
  const hideInferred = {leftElbow:"inferred",rightHip:"inferred"};
  const view = {...pose.presets.threeQuarter,width:640,height:860,ground:true,hideInferred};
  const frame = Buffer.from(pose.render(body,view));
  const camera = pose.camera(view);
  for (const key of ["leftWrist","rightKnee"]) {
    const [x,y] = camera.project(body[key]).map(Math.round);
    assert.equal(frame[(y*view.width+x)*4+3],0,key);
  }
  const different = {...body,...pose.reach(body,"rightAnkle",[-.14,-.50,.25]),
    ...pose.reach(body,"leftWrist",[.26,.55,.22])};
  assert.ok(frame.equals(Buffer.from(pose.render(different,view))));
});

test("focus and full frame keep an off-centre group subject matched to the estimated camera", async t => {
  const posePhoto = {async postMessage(index) {
    return {...capture(index === 1 ? 900 : 300),count:2,index:Math.max(index,0),jpeg:"private"};
  }};
  const {click,api,document,wheel} = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto}}});
  const get = id => document.getElementById(id);
  const project = key => pose.camera({width:600,height:600,...api.view}).project(api.body[key]).slice(0,2).map(Math.round);
  const original = api.view;
  assert.deepEqual(project("root"),[150,300]);
  click("#focus-subject");
  assert.deepEqual(project("root"),[300,300]);
  assert.deepEqual(project("leftWrist"),[444,66]);
  click("#overlay");
  const aligned = api.view;
  assert.ok(aligned.zoom > original.zoom);
  click("[data-view=left]");
  wheel(120);
  assert.equal(get("estimated").getAttribute("aria-pressed"),"false");
  click("#estimated");
  assert.deepEqual(api.view,aligned);
  assert.equal(get("estimated").getAttribute("aria-pressed"),"true");
  click("[data-view=back]");
  click("#hide-figure");
  click("#estimated");
  click("#hide-figure");
  assert.deepEqual(api.view,aligned);
  get("subject").value = "1";
  await get("subject").onchange();
  assert.deepEqual(project("root"),[300,300]);
  click("#focus-subject");
  assert.deepEqual(project("root"),[450,300]);
  assert.equal(api.view.zoom,original.zoom);
  await tick();
});

test("overlay opacity and a momentary original peek survive pointer cancellation, blur and persistent hiding", async t => {
  const posePhoto = {async postMessage() { return {...capture(),count:1,index:0,jpeg:"private"}; }};
  const {document,api,click} = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto}}});
  const win = document.defaultView;
  const get = id => document.getElementById(id);
  click("#overlay");
  const opacity = get("figure-opacity"), hold = get("peek-original");
  const view = api.view;
  assert.equal(opacity.value,"62");
  opacity.value = "37";
  opacity.dispatchEvent(new win.Event("input"));
  assert.equal(get("opacity-value").textContent,"37%");
  const pressed = () => hold.getAttribute("aria-pressed");
  hold.dispatchEvent(new win.PointerEvent("pointerdown",{pointerId:1,button:0}));
  assert.equal(pressed(),"true");
  hold.dispatchEvent(new win.PointerEvent("pointercancel",{pointerId:1}));
  assert.equal(pressed(),"false");
  hold.dispatchEvent(new win.KeyboardEvent("keydown",{key:" "}));
  assert.equal(pressed(),"true");
  win.dispatchEvent(new win.Event("blur"));
  assert.equal(pressed(),"false");
  click("#hide-figure");
  assert.ok(document.querySelector("main canvas").hidden && hold.closest("[hidden]"));
  click("#hide-figure");
  assert.equal(opacity.value,"37");
  assert.deepEqual(api.view,view);
  click("#pair");
  assert.ok(hold.closest("[hidden]"));
  click("#independent");
  assert.equal(document.querySelector("img,input:not(#lens-range)"),null);
  await tick();
});

test("a low-confidence torso opens for manual review with an explicit return to trusted display", async t => {
  const posePhoto = {async postMessage() {
    const frame = capture();
    for (const p of Object.values(frame.joints)) Object.assign(p,{confidence:.32,visibility:"unknown"});
    return {...frame,count:1,index:0,jpeg:"private",allowEstimate:true};
  }};
  const {document,api,click} = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto}}});
  assert.equal(api.view.trusted,false);
  assert.match(document.getElementById("photo-evidence").textContent,/躯干.*推测/);
  assert.ok(api.body.leftWrist[1] > api.body.centerHead[1]);
  click("#completion");
  assert.equal(api.view.trusted,true);
  assert.match(document.getElementById("photo-evidence").textContent,/已隐藏/);
  assert.equal(api.snapshot.sources.leftWrist,"inferred");
  click("#completion");
  await tick();
});

test("comparison explains inferred parts on the mannequin's own sides without claiming known depth", async t => {
  const posePhoto = {async postMessage(index) {
    const photo = capture();
    if (index < 1) {
      delete photo.joints.rightElbow;
      photo.joints.leftWrist.visibility = "occluded";
      photo.joints.leftAnkle.confidence = .4;
    }
    return {...photo,count:2,index:Math.max(index,0),jpeg:"private"};
  }};
  const {document,click} = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto}}});
  const get = id => document.getElementById(id);
  const message = () => get("photo-status").textContent;
  const evidence = () => get("photo-evidence").textContent;
  assert.match(message(),/近似投影.*深度与接触未知.*逐人/);
  assert.match(evidence(),/已隐藏/);
  assert.match(evidence(),/左前臂及手（遮挡）/);
  assert.match(evidence(),/左小腿及脚（低可信）/);
  assert.match(evidence(),/右臂及手（缺失）/);
  click("#completion");
  assert.match(evidence(),/推测补全/);
  click("#edit");
  click("#mirror");
  assert.match(evidence(),/镜像.*右前臂及手（遮挡）/);
  click("#pose-undo");
  assert.match(evidence(),/左前臂及手（遮挡）/);
  click("[data-view=back]");
  assert.match(message(),/自由视角.*深度与接触未知/);
  get("subject").value = "1";
  await get("subject").onchange();
  assert.match(message(),/近似投影.*深度与接触未知/);
  assert.equal(evidence(),"");
  click("#independent");
  assert.equal(message(),"");
  await tick();
});

test("switching subjects protects unsaved changes, including a draft name in the closed editor", async t => {
  const posePhoto = {async postMessage(index) {
    return {...capture(),count:2,index:Math.max(index,0),jpeg:"private"};
  }};
  const customPoses = {async postMessage(item) { return item.id ? {id:item.id} : {poses:[]}; }};
  const {document,api,click} = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto,customPoses}}});
  const get = id => document.getElementById(id);
  const change = index => {
    get("subject").value = String(index);
    return get("subject").onchange();
  };
  click("#edit");
  click("#mirror");
  await change(1);
  assert.equal(get("subject").value,"0");
  assert.ok(get("switch-warning").open && api.snapshot.mirrored);
  click("#keep-subject");
  assert.equal(get("switch-warning").open,false);
  assert.ok(api.snapshot.mirrored && !get("pose-undo").disabled);
  get("pose-name").value = "first";
  await get("save-pose").onclick();
  await change(1);
  assert.ok(!get("switch-warning").open && !api.snapshot.mirrored);
  assert.equal(get("subject").value,"1");
  click("#edit");
  get("pose-name").value = "private draft";
  click("#edit");
  await change(0);
  assert.ok(get("switch-warning").open);
  await get("discard-subject").onclick();
  assert.equal(get("subject").value,"0");
  click("#edit");
  assert.equal(get("pose-name").value,"");
  assert.ok(get("pose-undo").disabled);
  await tick();
});

test("late library and save replies for a previous subject cannot rename or acknowledge the next one", async t => {
  const posePhoto = {async postMessage(index) {
    return {...capture(),count:2,index:Math.max(index,0),jpeg:"private"};
  }};
  let finishList, finishSave;
  const customPoses = {postMessage(item) {
    if (item.id) return new Promise(resolve => finishSave = () => resolve({id:item.id}));
    if (finishList) return Promise.resolve({poses:[]});
    return new Promise(resolve => finishList = () => resolve({poses:[{id:"old",name:"private-list"}]}));
  }};
  const {document,click} = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto,customPoses}}});
  const get = id => document.getElementById(id);
  click("#edit");
  get("pose-name").value = "private-previous";
  const saving = get("save-pose").onclick();
  get("subject").value = "1";
  await get("subject").onchange();
  await get("discard-subject").onclick();
  click("#edit");
  get("pose-name").value = "new";
  assert.equal(get("save-pose").disabled,false);
  finishList();
  finishSave();
  await saving;
  await tick();
  assert.equal(get("pose-status").textContent,"");
  assert.doesNotMatch(get("saved-poses").textContent,/private/);
  assert.equal(get("pose-name").value,"new");
  get("subject").value = "0";
  await get("subject").onchange();
  assert.ok(get("switch-warning").open);
});

test("an unavailable or mismatched subject never exposes the previous figure, evidence or photograph", async t => {
  let respond;
  const posePhoto = {async postMessage(index) {
    const row = {...capture(),count:3,index:0,jpeg:"private"};
    if (index === 1) return new Promise(resolve => respond = () => resolve({...row,index,joints:{}}));
    return row;
  }};
  const {document,api} = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto}}});
  const get = id => document.getElementById(id);
  assert.ok(api.snapshot && api.body);
  get("subject").value = "1";
  const pending = get("subject").onchange();
  assert.equal(api.snapshot,null);
  assert.equal(api.body,null);
  assert.equal(document.querySelector("img"),null);
  respond();
  await pending;
  assert.equal(api.snapshot,null);
  assert.equal(get("photo-evidence").textContent,"");
  assert.match(get("photo-status").textContent,/无法定位/);
  get("subject").value = "2";
  await get("subject").onchange();
  assert.match(get("photo-status").textContent,/重新核对/);
  assert.equal(document.querySelector("img"),null);
  assert.equal(api.snapshot,null);
  assert.ok(get("export").disabled && get("independent").disabled && get("edit").disabled);
  await tick();
});

test("a photo comparison selects one subject at a time and can permanently drop the photo for demonstration", async t => {
  const bridge = {async postMessage(index) {
    const i = index < 0 ? 0 : index;
    const photo = capture(i===0 ? 300 : 900);
    if (i===0) delete photo.joints.rightWrist;
    if (i===2) photo.joints = {};
    return {...photo,index:i,count:3,jpeg:"private",face:"secret"};
  }};
  const app = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto:bridge}}});
  const {document,click,api} = app;
  await tick();
  const main = document.querySelector("main");
  assert.equal(main.dataset.comparison,"pair");
  assert.match(main.querySelector("img").src,/^data:image\/jpeg;base64,private$/);
  const camera = () => pose.camera({width:600,height:600,...api.view});
  assert.deepEqual(camera().project(api.body.root).slice(0,2),[150,300]);
  click("#overlay");
  assert.equal(main.dataset.comparison,"overlay");
  click("#hide-figure");
  assert.equal(main.querySelector("canvas").hidden,true);
  click("#hide-figure");
  click('[data-view="back"]');
  assert.equal(api.view.yaw,Math.PI);
  click("#estimated");
  assert.equal(api.view.yaw,0);
  const data = await downloadPose(app);
  assert.equal(data.joints.rightWrist.source,"inferred");
  assert.ok(!/private|secret|jpeg/i.test(JSON.stringify(data)));
  const select = document.querySelector("#subject");
  select.value = "2";
  await select.onchange();
  assert.match(document.querySelector("#photo-status").textContent,/无法定位/);
  assert.equal(document.querySelector("#export").disabled,true);
  assert.equal(main.querySelector("canvas").hidden,true);
  select.value = "1";
  await select.onchange();
  assert.deepEqual(camera().project(api.body.root).slice(0,2),[450,300]);
  assert.equal(api.snapshot.sources.rightWrist,"original");
  click("#independent");
  assert.equal(document.querySelector("img"),null);
  assert.equal(document.querySelector("#comparison").hidden,true);
  assert.deepEqual(camera().project(api.body.root).slice(0,2),[300,300]);
  assert.equal(api.snapshot.sources.rightWrist,"original");
  await tick();
});

test("leaving an overlay by demonstration cannot revive it through Escape or a late subject selection", async t => {
  const posePhoto = {async postMessage() { return {...capture(),count:2,index:0,jpeg:"private"}; }};
  const {document,click} = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto}}});
  const get = id => document.getElementById(id);
  await tick();
  click("#overlay");
  click("#edit");
  get("pose-name").value = "private-photo-draft";
  click("#mirror");
  click("#independent");
  assert.ok(!document.querySelector("img,main[data-comparison]"));
  assert.ok(get("editor").hidden && get("export").hidden);
  document.dispatchEvent(new document.defaultView.KeyboardEvent("keydown",{key:"Escape"}));
  assert.ok(!get("edit").hidden && !get("export").hidden);
  assert.ok(get("editor").hidden && get("comparison").hidden);
  const picker = get("subject");
  picker.dispatchEvent(new document.defaultView.Event("change"));
  await tick();
  assert.ok(!document.querySelector("img,main[data-comparison]"));
  assert.ok(get("comparison").hidden && !document.querySelector("canvas").hidden);
  click("#edit");
  assert.equal(get("pose-name").value,"");
  assert.equal(get("mirror").getAttribute("aria-pressed"),"true");
  await tick();
});

test("synced poses default to trusted display and switch to explicit completion without rewriting evidence", async t => {
  const sample = capture();
  delete sample.joints.leftAnkle;
  const {body,sources,evidence} = pose.fromPhoto(sample);
  const snapshot = {body,initial:body,sources,evidence,manual:[],mirrored:false};
  const app = await viewer(t,600,600,{fetch:async()=>Response.json({poses:[{id:"1",name:"实拍",snapshot}]})});
  app.click("#edit");
  await tick();
  app.document.querySelector("#saved-poses").value = "1";
  app.click("#open-pose");
  await tick();
  const mode = app.document.querySelector("#completion");
  assert.equal(mode.hidden,false);
  assert.match(mode.textContent,/可信/);
  const trusted = app.frame();
  mode.click();
  await tick();
  assert.match(mode.textContent,/推测补全/);
  assert.ok(!trusted.equals(app.frame()));
  const data = await downloadPose(app);
  assert.equal(data.joints.leftAnkle.visibility,"missing");
  assert.equal(data.joints.leftAnkle.depth,"uncertain");
  mode.click();
  await tick();
  assert.ok(trusted.equals(app.frame()));
});

test("foreshortened shoulders remain on their anatomical sides when switching from camera to front", () => {
  const frame = capture();
  for (const point of Object.values(frame.joints)) point.x = .25 + (point.x-.25)/2;
  const {view,body} = pose.fromPhoto(frame);
  assert.ok(Math.abs(view.yaw-Math.PI/3)<1e-6);
  assert.ok(body.leftShoulder[0]>.179 && body.leftHip[0]>.104);
  assert.ok(Math.abs(body.leftShoulder[2])<1e-6);
  const projected = pose.camera({width:1200,height:800,...view}).project(body.leftShoulder);
  assert.ok(Math.abs(projected[0]-336)<1e-6);
});

test("switching from edits to an unlocatable subject cannot leave the previous model available for saving", async t => {
  const bridge = {async postMessage(index) {
    return { ...capture(), count:2, index:index<0 ? 0 : index, jpeg:"private",
      ...(index===1 && {joints:{}})};
  }};
  const app = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto:bridge}}});
  await tick();
  app.click("#edit");
  const get = id => app.document.getElementById(id);
  get("subject").value = "1";
  await get("subject").onchange();
  assert.equal(get("editor").hidden,true);
  assert.equal(get("edit").disabled,true);
  get("subject").value = "0";
  await get("subject").onchange();
  app.click("#hide-figure");
  app.click("#independent");
  assert.equal(app.document.querySelector("canvas").hidden,false);
  assert.equal(get("edit").disabled,false);
  await tick();
});

test("the reference library opens only a rotatable estimated mannequin and never the comparison UI", async t => {
  const input = capture();
  delete input.joints.leftWrist;
  const {body, sources, evidence} = pose.fromPhoto(input);
  const poseDemo = {async postMessage() { return {body, sources, evidence}; }};
  const app = await viewer(t,600,600,{webkit:{messageHandlers:{poseDemo}}});
  const {document,click,api} = app;
  await tick();
  assert.equal(api.snapshot.sources.leftWrist,"inferred");
  assert.equal(api.snapshot.evidence.leftWrist.visibility,"missing");
  assert.equal(document.querySelector("#comparison").hidden,true);
  assert.equal(document.querySelector("img"),null);
  assert.equal(document.querySelector("#independent").textContent,"退出示范");
  assert.ok(document.querySelector("#edit").hidden && document.querySelector("#export").hidden);
  click('[data-view="back"]');
  assert.equal(api.view.yaw,Math.PI);
  click("#independent");
  click("#edit");
  click("#mirror");
  assert.equal(api.snapshot.mirrored,true);
  assert.equal(api.snapshot.sources.rightWrist,"inferred");
  await tick();
  assert.equal(document.querySelector("#error").hidden,true);
  assert.equal(document.querySelector("img"),null);
});

test("a standard install stays independent of the optional local mannequin data", () => {
  assert.deepEqual(pose.figures,[]);
  const body = pose.demo(), camera = {width:360,height:470};
  assert.deepEqual(pose.landmarks(body,"female"),pose.fit(body));
  assert.deepEqual(pose.landmarks(body,"unknown"),pose.fit(body));
  assert.ok(Buffer.from(pose.render(body,camera)).equals(Buffer.from(pose.render(body,{...camera,figure:"unknown"}))));
});

test("hair has ten distinct silhouettes in profile and follows the trusted head", () => {
  const body = pose.demo();
  const view = {width:400,height:680,...pose.presets.left};
  const render = (hair, options) => Buffer.from(pose.render(body,{...view,hair,...options}));
  const silhouettes = new Set();
  const hidden = {hideInferred:{centerHead:"inferred"}};
  for (const key of ["short","long","pony","twin","crop","none","bun","doubleBun","lowPony","waves"]) {
    const image = render(key);
    silhouettes.add(image.filter((_,i) => i%4===3).toString("base64"));
    assert.ok(render(key,hidden).equals(render("none",hidden)));
    assert.ok(render(key,{figure:"neutral"}).equals(render("none",{figure:"neutral"})));
    assert.ok(image.equals(Buffer.from(pose.prepare(body,null,"female",key)(view))));
  }
  assert.equal(silhouettes.size,10);
});

test("optional sizes use local dimensions, reject an incomplete group and never alter saved joint lengths", () => {
  // One synthetic triangle per size. No private asset is required by CI.
  const block = Buffer.alloc(26+3*10+6);
  [3,1,350,180,130,90,240,200,350,360,70,900,900].forEach((value,k) => block.writeUInt16LE(value,2*k));
  for (let i=0;i<3;i++) {
    const start = 26+i*10;
    block.writeInt16LE(2000*(i-1),start);
    block.writeInt16LE(i===1 ? 1000 : 0,start+2);
    block[start+7] = 32;
    block[start+8] = 255;
    block.writeUInt16LE(i,56+i*2);
  }
  const valid = Buffer.concat([Buffer.from("LMF1"),...Array(8).fill(block)]);
  const viewerCode = fs.readFileSync(__dirname+"/web/pose-model.js","utf8");
  function load(payload) {
    const PoseFemale = [...require("./web/pose-female.js"),payload.toString("base64")];
    return vm.runInNewContext(viewerCode+"\nPoseModel",{PoseFemale,atob});
  }
  const model = load(valid);
  assert.equal(model.figures.length,8);
  const sample = model.demo();
  for (const figure of model.figures) {
    assert.equal(model.landmarks(sample,figure).centerShoulder[1],.35);
  }
  assert.equal(model.fit(sample).centerShoulder[1],.52);
  for (const offset of [0,4+6,4+26+6,4+26+9,valid.length-1]) {
    const damaged = Buffer.from(valid);
    damaged[offset] = 255;
    if (offset===10) damaged[offset+1] = 255;
    assert.equal(load(damaged).figures.length,0);
  }
  assert.equal(load(valid.subarray(0,-1)).figures.length,0);
  assert.equal(load(Buffer.concat([valid,Buffer.alloc(1)])).figures.length,0);
});

test("all-inferred binding preserves the nose, hides the entire trusted figure and resets on selection", async t => {
  const posePhoto = {async postMessage(index) {
    const row = capture();
    if (index !== 1) for (const [key,p] of Object.entries(row.joints)) {
      if (key !== "nose") Object.assign(p,{confidence:.32,visibility:"unknown"});
    }
    return {...row,count:2,index:index===1 ? 1 : 0,jpeg:"private",allowEstimate:true};
  }};
  const app = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto}}});
  const {document,api,click,frame} = app;
  const get = id => document.getElementById(id);
  await tick();
  assert.match(get("photo-evidence").textContent,/全部关节为推测.*校正/);
  assert.match(get("photo-evidence").textContent,/鼻尖/);
  assert.ok(frame().some(Boolean));
  click("#completion");
  await tick();
  assert.ok(!frame().some(Boolean));
  assert.ok(document.querySelector("#photo-frame img"));
  assert.match(get("photo-evidence").textContent,/全部关节为推测.*已隐藏/);
  const data = await downloadPose(app);
  assert.equal(data.joints.centerHead.visibility,"visible");
  assert.equal(data.joints.centerHead.basis,"inferred");
  click("#completion");
  await tick();
  assert.ok(frame().some(Boolean));
  assert.equal(get("edit").disabled,false);
  get("subject").value = "1";
  await get("subject").onchange();
  await tick();
  assert.ok(api.view.trusted && frame().some(Boolean));
  assert.doesNotMatch(get("photo-evidence").textContent+get("title").textContent,/全部关节为推测/);
});

test("all-inferred trusted view allows marked JSON but requires completion for an image export", async t => {
  const app = await viewer(t);
  const {document,api,click} = app;
  const body = pose.demo();
  api.show(body,{sources:Object.fromEntries(Object.keys(body).map(k=>[k,"inferred"]))});
  assert.match(document.getElementById("title").textContent,/全部关节为推测.*补全/);
  click("#export");
  assert.ok(document.querySelector('[data-export="png"]').disabled);
  assert.ok(document.querySelector('[data-preview="views"]').disabled);
  assert.ok(!document.querySelector('[data-export="json"]').disabled);
  assert.match(document.getElementById("export-formats").textContent,/推测补全/);
  document.getElementById("export-panel").close();
  click("#completion");
  click("#export");
  assert.ok(!document.querySelector('[data-export="png"]').disabled);
  assert.ok(!document.querySelector('[data-preview="views"]').disabled);
  await tick();
});

test("local comparison separates projected gaze from facing and clears hints on subject change", async t => {
  const posePhoto = {async postMessage(index) {
    return {...capture(),count:2,index:index===1 ? 1 : 0,jpeg:"private",
      direction:index===1 ? {} : {turn:"right",gaze:"left"}};
  }};
  const app = await viewer(t,600,600,{webkit:{messageHandlers:{posePhoto}}});
  const get = id => app.document.getElementById(id);
  await tick();
  assert.match(get("photo-status").textContent,/面朝画面右.*视线偏画面左/);
  assert.ok(app.api.view.headTurn > 0);
  const data = await downloadPose(app);
  assert.doesNotMatch(JSON.stringify(data),/gaze|headTurn|direction/);
  get("subject").value="1";
  await get("subject").onchange();
  await tick();
  assert.match(get("photo-status").textContent,/面部朝向未知.*视线未知/);
  assert.ok(!app.api.view.headTurn);
});
