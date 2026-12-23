// Exercise the bundled viewer with synthetic poses. Only the platform I/O is replaced.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const {Window} = require("happy-dom");
const {editableEditor} = require("./pose-editor-fixture.cjs");
const {setImmediate: tick} = require("node:timers/promises");

async function viewer(t, {storage, handlers, pack, editable = false, legacy, fetch, url="https://pose.invalid/pose.html"} = {}) {
  const window = new Window({url, settings:{
    disableJavaScriptFileLoading:true, disableCSSFileLoading:true, handleDisabledFileLoadingAsSuccess:true
  }});
  t.after(async () => {
    await tick();
    await window.happyDOM.close();
  });
  if (storage) Object.defineProperty(window,"localStorage",{value:storage});
  const {document, ResizeObserver, Event, ImageData} = window;
  const read = name => fs.readFileSync(__dirname+"/web/"+name,"utf8");
  document.write(read("pose.html"));
  if (legacy==="page") for (const el of document.querySelectorAll("#face,#surface-face")) el.remove();
  const canvas = document.querySelector("canvas");
  canvas.getBoundingClientRect = () => ({width:400,height:360,x:0,y:0});
  let pixels;
  const drawing = {putImageData(image) { pixels = image.data; }, clearRect() { pixels = null; }};
  canvas.getContext = () => drawing;
  const context = vm.createContext({window, document, ResizeObserver, Event, ImageData, Uint8ClampedArray,
    structuredClone, crypto, URL, Blob, atob, devicePixelRatio:1, requestAnimationFrame:setImmediate, fetch,location:window.location,
    webkit:handlers && {messageHandlers:handlers}});
  for (const tag of document.querySelectorAll("script[src]")) {
    const name = tag.getAttribute("src");
    if (editable==="missing" && name==="pose-female.js") continue;
    if (editable==="missing" && name==="pose-model.js") {
      // A failed classic script leaves its lexical declaration uninitialized.
      assert.throws(()=>vm.runInContext(read(name),context));
      continue;
    }
    vm.runInContext(read(name),context);
    if (pack && name === "pose-female.js") vm.runInContext("PoseFemale[2] = "+JSON.stringify(pack),context);
    if (editable === "required" || editable === "missing") document.documentElement.dataset.editableSam = "required";
    else if (editable) editableEditor(context,name,editable==="invalid");
    if (legacy==="renderer" && name==="pose-model.js") vm.runInContext("delete PoseModel.samFaces",context);
  }
  await tick();
  const get = id => document.getElementById(id);
  function choose(id,value) {
    get(id).value = value;
    get(id).dispatchEvent(new Event("change",{bubbles:true}));
  }
  return {window, document, get, choose, click:id => get(id).click(), image:()=>pixels, api:vm.runInContext("PoseViewer",context),
    model:editable==="missing" ? undefined : vm.runInContext("PoseModel",context)};
}

test("a fresh editor and its independent demo share the standard SAM figure and shoulder-length hair", async t => {
  const {get,api,click,choose,document} = await viewer(t,{pack:originalBodies(),editable:true});
  assert.equal(get("title").textContent,"示范动作 · 左手招呼");
  assert.equal(api.view.figure,"sam");
  assert.equal(api.view.hair,"short");
  assert.equal(api.view.yaw,0);
  assert.equal(api.view.pitch,0);
  document.querySelector('[data-view="threeQuarter"]').click();
  assert.notEqual(api.view.yaw,0);
  click("reset");
  assert.equal(api.view.yaw,0);
  assert.equal(api.view.pitch,0);
  assert.equal(get("figure").selectedOptions[0].textContent,"SAM 造型");
  assert.equal(get("hair").selectedOptions[0].textContent,"及肩短发");
  assert.equal(get("figure").options.length,9);
  assert.equal(get("hair").options.length,10);
  assert.ok(Object.values(api.snapshot.sources).every(value=>value==="demo"));
  click("edit");
  click("mirror");
  assert.equal(get("title").textContent,"示范动作 · 镜像");
  click("pose-undo");
  click("edit");
  choose("hair","none");
  assert.equal(get("hair").selectedOptions[0].textContent,"无发");
  click("independent");
  assert.equal(api.view.figure,"sam");
  assert.equal(api.view.hair,"none");
  click("independent");
  choose("figure","lady");
  assert.equal(api.view.figure,"lady");
  assert.equal(get("hair").selectedOptions[0].textContent,"原样");
  choose("figure","sam");
  assert.equal(api.view.hair,"none");
});

test("the Mac standard face changes independently of hair, pose, camera, undo and original figures", async t => {
  const bundle = {pack:originalBodies(),editable:true};
  const handlers = {customPoses:{async postMessage() { return {poses:[]}; }}};
  const {api,click,choose,get} = await viewer(t,{...bundle,handlers});
  const face = get("face");
  assert.ok(face && !face.hidden);
  assert.equal(face.getAttribute("aria-label"),"脸型");
  assert.deepEqual([...face.options].map(option=>option.value),["maid","lady","girl"]);
  assert.equal(face.value,"maid");
  assert.equal(api.view.face,"maid");
  click("edit");
  click("mirror");
  click("in");
  choose("hair","twin");
  const pose = api.snapshot, view = api.view;
  choose("face","lady");
  assert.deepEqual({...api.view},{...view,face:"lady"});
  assert.deepEqual(api.snapshot,pose);
  choose("figure","girl");
  assert.ok(face.hidden);
  assert.equal(api.view.figure,"girl");
  choose("figure","sam");
  assert.equal(api.view.face,"lady");
  choose("face","girl");
  click("pose-undo");
  assert.equal(api.snapshot.mirrored,false);
  assert.equal(api.view.face,"girl");
  assert.equal(api.view.hair,"twin");
  const file = await viewer(t,{...bundle,url:"file:///standalone/pose.html"});
  assert.ok(file.get("face").hidden);
  assert.ok((await viewer(t,{handlers})).get("face").hidden);
});

test("the older Mac page or renderer can still edit hair without a face selector", async t => {
  for (const legacy of ["page","renderer"]) {
    const handlers = {customPoses:{async postMessage() { return {poses:[]}; }}};
    const {api,get,choose} = await viewer(t,{pack:originalBodies(),editable:true,legacy,handlers});
    assert.ok(!get("face") || get("face").hidden);
    choose("hair","twin");
    assert.equal(api.view.hair,"twin");
    assert.equal(api.view.face,undefined);
  }
});

test("a failed Mac face frame leaves the visible pose, draft, saved choice and history intact", async t => {
  const stored = [];
  const handlers = {customPoses:{async postMessage(item) { return item.id ? {id:item.id} : {poses:[]}; }},
    poseHair:{async postMessage(item) { stored.push(structuredClone(item)); return true; }}};
  const {api,click,choose,get,document,image} = await viewer(t,{pack:originalBodies(),editable:true,handlers});
  click("edit");
  click("mirror");
  choose("hair","twin");
  choose("face","lady");
  get("pose-name").value = "动作";
  await tick();
  const pixels = image(), pose = api.snapshot, state = api.view;
  const canvas = document.querySelector("canvas");
  // Resizing the backing store would erase the old image even before the
  // failed write. The layout may have changed since the previous frame.
  const size = [canvas.width,canvas.height];
  canvas.getBoundingClientRect = () => ({width:480,height:360,x:0,y:0});
  const drawing = t.mock.method(canvas.getContext("2d"),"putImageData",()=>{
    throw Error("canvas unavailable");
  });
  choose("face","girl");
  await tick();
  assert.equal(get("face").value,"lady");
  assert.deepEqual(api.view,state);
  assert.deepEqual(api.snapshot,pose);
  assert.deepEqual([canvas.width,canvas.height],size);
  assert.ok(image());
  assert.deepEqual(image(),pixels);
  assert.match(get("pose-status").textContent,/保留/);
  assert.ok(get("error").hidden);
  assert.equal(get("pose-name").value,"动作");
  drawing.mock.restore();
  await get("save-pose").onclick();
  assert.equal(stored[0].face,"lady");
  click("pose-undo");
  assert.ok(!api.snapshot.mirrored);
  assert.equal(api.view.face,"lady");
});

test("a collapsed Mac canvas cannot accept a new face, role or saved version", async t => {
  const roles = {selected:"甲",looks:[{name:"甲",figure:"sam",hair:"bun",face:"maid"},
    {name:"乙",figure:"sam",hair:"waves",face:"lady"},{name:"丙",figure:"sam",hair:"none"},
    {name:"丁",figure:"lady",hair:"twin"}]};
  const handlers = {
    poseLooks:{async postMessage(item) {
      if (!item.looks) return structuredClone(roles);
      Object.assign(roles,structuredClone(item));
      return true;
    }},
    customPoses:{async postMessage(item) { return item.id ? {id:item.id} : {poses:[]}; }},
    poseHair:{async postMessage() { return true; }}
  };
  const {get,api,click,choose,document,image} = await viewer(t,{pack:originalBodies(),editable:true,handlers});
  click("look-toggle");
  click("edit");
  get("pose-name").value = "已保存";
  await get("save-pose").onclick();
  click("mirror");
  get("pose-name").value = "草稿";
  await tick();
  const view = api.view, pose = api.snapshot, before = image();
  const bounds = t.mock.method(document.querySelector("canvas"),"getBoundingClientRect",()=>({width:0,height:360}));
  choose("face","girl");
  assert.equal(get("face").value,"maid");
  for (const name of ["乙","丙","丁"]) {
    choose("character",name);
    await tick();
    assert.equal(get("character").value,"甲");
    assert.equal(roles.selected,"甲");
  }
  click("open-pose");
  assert.match(get("pose-status").textContent,/无法打开/);
  assert.deepEqual(api.view,view);
  assert.deepEqual(api.snapshot,pose);
  assert.equal(get("pose-name").value,"草稿");
  assert.deepEqual(image(),before);
  bounds.mock.restore();
  click("pose-undo");
  assert.equal(api.snapshot.mirrored,false);
  choose("face","girl");
  assert.equal(api.view.face,"girl");
});

test("a deliberately selected original starts unmodified until the user chooses a hairstyle", async t => {
  const {choose,api} = await viewer(t,{pack:originalBodies(),editable:true});
  choose("figure","lady");
  assert.equal(api.view.hair,"none");
  choose("figure","sam");
  assert.equal(api.view.hair,"short");
  choose("hair","waves");
  choose("figure","maid");
  assert.equal(api.view.hair,"waves");
  choose("figure","sam");
  assert.equal(api.view.hair,"waves");
});

test("a cross-body wrist drag uses the standard SAM elbow while keeping the editable hand target", {
  skip:!process.env.LUMA_TEST_EDITABLE_SAM
}, async t => {
  const {api,model,click,choose,document,window} = await viewer(t,{editable:true});
  const canvas = document.querySelector("canvas");
  function drag(x,y,dx,dy) {
    const pointer = (type,clientX,clientY) => canvas.dispatchEvent(new window.PointerEvent("pointer"+type,
      {pointerId:1,clientX,clientY}));
    pointer("down",x,y);
    pointer("move",x+dx,y+dy);
    pointer("up",x+dx,y+dy);
  }
  drag(10,10,.55/.009,.19/.009);
  const lens = model.camera({...api.view,width:400,height:360});
  const [x,y] = lens.project(api.body.rightWrist);
  click("edit");
  choose("edit-target","rightWrist");
  drag(x,y,.37*lens.scale,-.2244*lens.scale);
  assert.ok(api.snapshot.manual.includes("rightWrist"));
  const [u,v] = lens.project(api.body.rightWrist);
  assert.ok(Math.hypot(u-x-.37*lens.scale,v-y+.2244*lens.scale)<1);
  const elbow = model.landmarks(api.body,"sam").rightElbow;
  assert.ok(elbow[0]<-.18 && elbow[2]>.10,elbow.join(", "));
  click("pose-undo");
  assert.deepEqual(api.snapshot.manual,[]);
});

for (const timing of ["quick release","live preview"]) test("Mac preserves the draft, history and export on an unsupported drag · "+timing, {
  skip:!process.env.LUMA_TEST_EDITABLE_SAM
}, async t => {
  const exports = [];
  const {api,model,click,choose,document,window,get,image} = await viewer(t,{editable:true,url:"file:///standalone/pose.html",
    handlers:{customPoses:{async postMessage(){return {poses:[]};}},
      poseExport:{async postMessage(item){exports.push(JSON.parse(item.payload));}}}});
  const errors = [];
  window.addEventListener("error",e=>{errors.push(e.error.message);e.preventDefault();});
  const canvas = document.querySelector("canvas");
  const lens = model.camera({...api.view,width:400,height:360});
  async function drag(dx,dy,hold=false) {
    const [x,y] = lens.project(model.landmarks(api.body,"sam").centerShoulder.map(n=>.72*n));
    const pointer = (type,clientX,clientY) => canvas.dispatchEvent(new window.PointerEvent("pointer"+type,
      {pointerId:1,clientX,clientY}));
    pointer("down",x,y);
    pointer("move",x+dx*lens.scale,y+dy*lens.scale);
    if (hold) {
      await tick();
      assert.ok(get("error").hidden && image());
      assert.match(get("pose-status").textContent,/无法.*调整.*保留/);
    }
    pointer("up",x+dx*lens.scale,y+dy*lens.scale);
  }
  const pose = api.body;
  api.show({...pose,...model.tilt(pose,"centerShoulder",[-.5,.02,0])},
    {evidence:{leftWrist:{visibility:"occluded",confidence:.2}}});
  const initial = api.snapshot;
  click("edit");
  choose("edit-target","centerShoulder");
  click("mirror");
  const tilted = api.snapshot;
  click("restore");
  click("pose-undo");
  await tick();
  const before = image();
  await drag(.5,.5,timing==="live preview");
  await tick();
  assert.deepEqual(errors,[]);
  assert.match(get("pose-status").textContent,/无法.*调整.*保留/);
  assert.ok(get("error").hidden);
  assert.deepEqual(image(),before);
  assert.deepEqual(api.snapshot,tilted);
  assert.ok(!get("pose-redo").disabled);
  click("export");
  await document.querySelector('[data-export="json"]').onclick();
  assert.ok(exports[0].mirrored);
  assert.equal(exports[0].joints.centerShoulder.source,"estimated");
  assert.equal(exports[0].joints.rightWrist.visibility,"occluded");
  click("pose-redo");
  assert.deepEqual(api.snapshot,initial);
  click("pose-undo");
  assert.deepEqual(api.snapshot,tilted);
  click("pose-undo");
  assert.deepEqual(api.snapshot,initial);
  assert.ok(get("pose-undo").disabled);
  await drag(.1,0);
  assert.ok(api.snapshot.manual.includes("centerShoulder"));
  assert.equal(get("pose-status").textContent,"");
});

// Valid in legacy figures. The standard SAM rig rejects this side bend.
function sideBend(snapshot,model,key="body") {
  for (let i=0;i<2;i++) {
    const pose = snapshot[key], [x,y,z] = pose.centerShoulder;
    const changes = model.tilt(pose,"centerShoulder",[x+.5,y-.5,z]);
    snapshot[key] = {...pose,...changes};
    snapshot.manual = Object.keys(changes);
  }
  return {id:crypto.randomUUID().toUpperCase(),name:"旧侧倾",snapshot};
}

test("Mac keeps a repaired pose and its manual sources when SAM cannot restore the initial bend", {
  skip:!process.env.LUMA_TEST_EDITABLE_SAM
}, async t => {
  const poses = [];
  const {api,model,click,get} = await viewer(t,{editable:true,url:"file:///standalone/pose.html",
    handlers:{customPoses:{async postMessage(){return {poses};}}}});
  poses.push(sideBend(api.snapshot,model,"initial"));
  click("edit");
  await tick();
  click("open-pose");
  assert.match(get("pose-status").textContent,/已打开/);
  const repaired = api.snapshot;
  assert.ok(repaired.manual.includes("centerShoulder"));
  click("mirror");
  click("pose-undo");
  click("restore");
  assert.match(get("pose-status").textContent,/无法.*恢复.*保留/);
  assert.deepEqual(api.snapshot,repaired);
  assert.ok(get("pose-undo").disabled && !get("pose-redo").disabled);
  click("pose-redo");
  assert.ok(api.snapshot.mirrored);
});

test("Mac keeps the last renderable look when a legacy pose cannot switch to SAM, including save and reopen", {
  skip:!process.env.LUMA_TEST_EDITABLE_SAM
}, async t => {
  const poses = [], hair = [], errors = [];
  const customPoses = {async postMessage(item) {
    if (!item.id) return structuredClone({poses,hair});
    poses.push(structuredClone(item));
    return {id:item.id};
  }};
  const poseHair = {async postMessage(item) { hair.push(structuredClone(item)); return true; }};
  const {api,model,click,choose,get,window,image} = await viewer(t,{editable:true,url:"file:///standalone/pose.html",
    handlers:{customPoses,poseHair}});
  window.addEventListener("error",e=>{errors.push(e.error.message);e.preventDefault();});
  poses.push(sideBend(api.snapshot,model));
  click("edit");
  await tick();
  click("mirror");
  get("pose-name").value = "未保存草稿";
  const draft = api.snapshot;
  click("open-pose");
  assert.match(get("pose-status").textContent,/无法打开/);
  assert.equal(get("pose-name").value,"未保存草稿");
  assert.deepEqual(api.snapshot,draft);
  assert.ok(!get("pose-undo").disabled);
  choose("figure","lady");
  click("open-pose");
  await tick();
  assert.deepEqual(api.snapshot,poses[0].snapshot);
  const before = image(), view = api.view;
  choose("figure","sam");
  await tick();
  assert.deepEqual(errors,[]);
  assert.match(get("pose-status").textContent,/无法.*切换.*保留/);
  assert.equal(get("figure").value,"lady");
  assert.equal(get("hair").value,"none");
  assert.equal(get("hair").selectedOptions[0].textContent,"原样");
  assert.deepEqual(api.view,view);
  assert.deepEqual(image(),before);
  click("export");
  assert.doesNotMatch(get("export-title").textContent,/SAM/);
  click("export-cancel");
  // An uncommitted control value must never stamp this version as SAM.
  get("figure").value = "sam";
  await get("save-pose").onclick();
  assert.equal(poses.length,2);
  assert.deepEqual(hair,[]);
  click("open-pose");
  assert.match(get("pose-status").textContent,/已打开/);
  assert.equal(get("figure").value,"lady");
  assert.deepEqual(api.snapshot,poses[0].snapshot);
  click("restore");
  const restored = api.snapshot;
  choose("figure","sam");
  click("pose-undo");
  assert.match(get("pose-status").textContent,/无法撤销/);
  assert.deepEqual(api.snapshot,restored);
  assert.ok(!get("pose-undo").disabled && get("pose-redo").disabled);
  choose("figure","lady");
  click("pose-undo");
  assert.deepEqual(api.snapshot,poses[0].snapshot);
  assert.deepEqual(errors,[]);
});

test("Mac rejects an incompatible character without selecting or saving it over a draft look", {
  skip:!process.env.LUMA_TEST_EDITABLE_SAM
}, async t => {
  const poses = [], writes = [];
  const looks = [{name:"春",figure:"lady",hair:"waves"},{name:"夏",figure:"sam",hair:"pony"}];
  const poseLooks = {async postMessage(state) {
    if (!state.looks) return {looks};
    writes.push(structuredClone(state));
    return true;
  }};
  const {api,model,click,choose,get} = await viewer(t,{editable:true,url:"file:///standalone/pose.html",
    handlers:{poseLooks,customPoses:{async postMessage(){return {poses};}}}});
  poses.push(sideBend(api.snapshot,model));
  click("look-toggle");
  choose("character","春");
  click("edit");
  await tick();
  click("open-pose");
  click("edit");
  get("character-name").value = "春草稿";
  choose("character","夏");
  await tick();
  assert.equal(get("character").value,"春");
  assert.equal(get("character-name").value,"春草稿");
  assert.match(get("look-status").textContent,/无法.*保留/);
  assert.equal(writes.length,1);
  assert.equal(api.view.figure,"lady");
  assert.equal(api.view.hair,"waves");
  choose("figure","maid");
  assert.equal(api.view.hair,"waves");
  get("hair").value = "none";
  click("save-look");
  assert.deepEqual(writes.at(-1).looks.at(-1),{name:"春草稿",figure:"maid",hair:"waves"});
});

test("Mac keeps inferred joints hidden when SAM cannot show the completed pose", {
  skip:!process.env.LUMA_TEST_EDITABLE_SAM
}, async t => {
  const {api,model,click,get} = await viewer(t,{editable:true,url:"file:///standalone/pose.html",
    handlers:{customPoses:{async postMessage(){return {poses:[]};}}}});
  const {body} = sideBend(api.snapshot,model).snapshot;
  api.show(body,{sources:Object.fromEntries(Object.keys(body).map(k=>[k,"inferred"]))});
  const before = api.snapshot;
  click("completion");
  assert.ok(api.view.trusted);
  assert.equal(get("completion").getAttribute("aria-pressed"),"false");
  assert.match(get("pose-status").textContent,/无法.*补全/);
  assert.deepEqual(api.snapshot,before);
  click("export");
  assert.ok(get("export-formats").querySelector('[data-export="png"]').disabled);
});

test("a previous character contributes its hair, never its old body, until deliberately selected", async t => {
  const seed = await viewer(t);
  const storage = seed.window.localStorage, key = "luma2.poseLooks.v1";
  const saved = {selected:"春",looks:[{name:"春",figure:"lady",hair:"pony"}]};
  storage.setItem(key,JSON.stringify(saved));
  const bundle = {pack:originalBodies(),editable:true,storage};
  const app = await viewer(t,bundle);
  assert.equal(app.api.view.figure,"sam");
  assert.equal(app.api.view.hair,"pony");
  assert.deepEqual(JSON.parse(storage.getItem(key)),saved);
  app.click("look-toggle");
  assert.equal(app.get("character").value,"");
  app.choose("character","春");
  assert.equal(app.api.view.figure,"lady");
  assert.equal(app.api.view.hair,"pony");
  app.choose("figure","sam");
  app.choose("hair","none");
  app.click("save-look");
  assert.deepEqual(JSON.parse(storage.getItem(key)),{selected:"春",looks:[{name:"春",figure:"sam",hair:"none"}]});
  const next = await viewer(t,bundle);
  assert.equal(next.api.view.figure,"sam");
  assert.equal(next.api.view.hair,"none");
});

test("Mac reference and photo viewers take only a confirmed character's hair into standard SAM", async t => {
  const bundle = {pack:originalBodies(),editable:true};
  const look = {figure:"lady",hair:"none"};
  const poses = {selected:"秋",looks:[{name:"春",...look},{name:"秋",figure:"maid",hair:"twin"}]};
  const poseLooks = {async postMessage(request) {
    if (!request.looks) return poses;
    Object.assign(poses,structuredClone(request));
    return true;
  }};
  const {projection} = require("./pose-style-fixture.cjs").stylePair();
  const posePhoto = {async postMessage(index) {
    return {...projection,character:index===1 ? undefined : "春",count:2,index:Math.max(index,0),jpeg:"synthetic"};
  }};
  const app = await viewer(t,{...bundle,handlers:{poseLooks,posePhoto}});
  assert.equal(app.api.view.figure,"sam");
  assert.equal(app.api.view.hair,"none");
  const poseDemo = {async postMessage() { return {...app.api.snapshot,look}; }};
  const demo = await viewer(t,{...bundle,handlers:{poseLooks,poseDemo}});
  assert.equal(demo.get("independent").textContent,"退出示范");
  assert.equal(demo.api.view.figure,"sam");
  assert.equal(demo.api.view.hair,"none");
  assert.equal(demo.get("photo-frame").firstElementChild,null);
  app.choose("subject","1");
  await tick();
  assert.equal(app.api.view.figure,"sam");
  assert.equal(app.api.view.hair,"short");
  app.click("look-toggle");
  app.get("character-name").value = "夏";
  app.choose("hair","twin");
  app.click("save-look");
  await tick();
  assert.deepEqual(poses.looks.at(-1),{name:"夏",figure:"sam",hair:"twin"});
});

for (const mode of ["invalid","required","missing"]) test("an unavailable required SAM asset blocks the legacy default · "+mode, async t => {
  const requests = [];
  const posePhoto = {async postMessage(value) { requests.push(value); }};
  const {api,get} = await viewer(t,{pack:originalBodies(),editable:mode,handlers:{posePhoto}});
  assert.deepEqual(requests,[]);
  assert.equal(api.snapshot,null);
  assert.ok(!get("stop-comparison").hidden);
  assert.match(get("stop-reason").textContent,/SAM.*资源/);
  for (const id of ["edit","export","independent","save-pose"]) assert.ok(get(id).disabled);
});

test("a confirmed version remembers SAM hair only on this browser without altering the shared pose", async t => {
  const poses = [];
  let offline = true;
  const options = {pack:originalBodies(),editable:true,async fetch(path,request) {
    assert.equal(path,"/api/poses");
    if (!request.body) return Response.json({poses});
    if (offline) throw Error();
    const item = JSON.parse(request.body);
    poses.push(item);
    return Response.json({id:item.id});
  }};
  const app = await viewer(t,options);
  const storage = app.window.localStorage;
  app.click("edit");
  app.get("pose-name").value = "排练";
  app.choose("hair","none");
  await app.get("save-pose").onclick();
  assert.equal(storage.length,0);
  offline = false;
  await app.get("save-pose").onclick();
  assert.equal(poses.length,1);
  assert.doesNotMatch(JSON.stringify(poses),/hair|figure|vertices|faces|jpeg|guide/);
  assert.equal(storage.length,1);
  assert.ok(storage.key(0).startsWith("luma2."));
  assert.doesNotMatch(storage.key(0)+storage.getItem(storage.key(0)),/排练|snapshot|body/);
  const reopened = await viewer(t,{...options,storage});
  assert.equal(reopened.api.view.hair,"short");
  reopened.click("edit");
  await tick();
  reopened.click("open-pose");
  assert.equal(reopened.api.view.figure,"sam");
  assert.equal(reopened.api.view.hair,"none");
  assert.deepEqual(reopened.api.snapshot,poses[0].snapshot);
});

test("Mac restores a version's local face and hair without adding them to the pose or browser storage", async t => {
  const poses = [], hair = [];
  const customPoses = {async postMessage(item) {
    if (!item.id) return structuredClone({poses,hair});
    poses.push(structuredClone(item));
    return {id:item.id};
  }};
  const poseHair = {async postMessage(item) { hair.push(structuredClone(item)); return true; }};
  const options = {pack:originalBodies(),editable:true,handlers:{customPoses,poseHair}};
  const app = await viewer(t,options);
  app.click("edit");
  app.choose("hair","waves");
  app.choose("face","girl");
  app.get("pose-name").value = "挥手";
  await app.get("save-pose").onclick();
  assert.deepEqual(hair,[{id:poses[0].id,hair:"waves",face:"girl"}]);
  assert.doesNotMatch(JSON.stringify(poses),/hair|figure|vertices|face/);
  assert.equal(app.window.localStorage.length,0);
  const reopened = await viewer(t,options);
  reopened.click("edit");
  await tick();
  reopened.click("open-pose");
  assert.equal(reopened.api.view.figure,"sam");
  assert.equal(reopened.api.view.hair,"waves");
  assert.equal(reopened.api.view.face,"girl");
  assert.equal(reopened.api.snapshot.sources.rightWrist,"demo");
  delete hair[0].face;
  const legacy = await viewer(t,options);
  legacy.choose("face","lady");
  legacy.click("edit");
  await tick();
  legacy.click("open-pose");
  assert.equal(legacy.api.view.hair,"waves");
  assert.equal(legacy.api.view.face,"maid");
  assert.equal(legacy.get("face").value,"maid");
});

test("a failed first Mac frame on reopen preserves the comparison, face, draft and undo until retry", async t => {
  const {projection} = require("./pose-style-fixture.cjs").stylePair();
  const requests = [];
  const handlers = {
    posePhoto:{async postMessage(index) {
      requests.push(index);
      return {...projection,count:1,index:0,jpeg:"synthetic"};
    }},
    customPoses:{async postMessage(item) { return item.id ? {id:item.id} : {poses:[]}; }},
    poseHair:{async postMessage() { return true; }}
  };
  const {get,click,choose,api,image,document} = await viewer(t,{pack:originalBodies(),editable:true,handlers});
  click("edit");
  choose("face","girl");
  get("pose-name").value = "已保存";
  await get("save-pose").onclick();
  choose("face","lady");
  click("mirror");
  get("pose-name").value = "草稿";
  await tick();
  const draft = api.snapshot, view = api.view, before = image();
  t.mock.method(document.querySelector("canvas").getContext("2d"),"putImageData",()=>{
    throw Error("failed frame");
  },{times:1});
  click("open-pose");
  await tick();
  assert.match(get("pose-status").textContent,/无法打开/);
  assert.deepEqual(requests,[-1]);
  assert.ok(get("photo-frame").firstElementChild);
  assert.deepEqual(api.view,view);
  assert.deepEqual(api.snapshot,draft);
  assert.deepEqual(image(),before);
  assert.equal(get("pose-name").value,"草稿");
  click("pose-undo");
  assert.equal(api.snapshot.mirrored,false);
  click("open-pose");
  assert.deepEqual(requests,[-1,-2]);
  assert.equal(api.view.face,"girl");
  assert.equal(get("pose-name").value,"已保存");
  assert.equal(get("pose-status").textContent,"已打开");
});

test("Mac role presets carry the standard face into a demo and keep legacy and original presets intact", async t => {
  const old = {name:"早春",figure:"sam",hair:"bun"};
  const saved = {selected:"早春",looks:[old]};
  const handlers = {customPoses:{async postMessage() { return {poses:[]}; }},
    poseLooks:{async postMessage(request) {
      if (!request.looks) return structuredClone(saved);
      Object.assign(saved,structuredClone(request));
      return true;
    }}};
  const options = {pack:originalBodies(),editable:true,handlers};
  const {api,get,choose,click} = await viewer(t,options);
  assert.equal(api.view.face,"maid");
  assert.equal(api.view.hair,"bun");
  click("look-toggle");
  choose("face","lady");
  choose("hair","waves");
  assert.deepEqual(saved.looks,[old]);
  get("character-name").value = "晚秋";
  await get("save-look").onclick();
  const look = {name:"晚秋",figure:"sam",hair:"waves",face:"lady"};
  assert.deepEqual(saved.looks,[old,look]);
  const restored = await viewer(t,options);
  assert.equal(restored.api.view.face,"lady");
  const demo = await viewer(t,{...options,handlers:{...handlers,
    poseDemo:{async postMessage() { return {...api.snapshot,look}; }}}});
  assert.equal(demo.api.view.face,"lady");
  assert.equal(demo.api.view.hair,"waves");
  choose("character","早春");
  assert.equal(api.view.face,"maid");
  choose("figure","maid");
  get("character-name").value = "原版";
  await get("save-look").onclick();
  assert.deepEqual(saved.looks,[old,look,{name:"原版",figure:"maid",hair:"bun"}]);
});

test("Mac writes role changes in order and late acknowledgements cannot select an older draft", async t => {
  const saved = {selected:"甲",looks:[
    {name:"甲",figure:"sam",face:"maid",hair:"bun"},
    {name:"乙",figure:"sam",face:"lady",hair:"none"}
  ]};
  const first = Promise.withResolvers();
  let delay = true;
  const handlers = {customPoses:{async postMessage() { return {poses:[]}; }},
    poseLooks:{async postMessage(item) {
      if (!item.looks) return structuredClone(saved);
      if (delay) {
        delay = false;
        await first.promise;
      }
      Object.assign(saved,structuredClone(item));
      return true;
    }}};
  const {get,choose,click,api} = await viewer(t,{pack:originalBodies(),editable:true,handlers});
  click("look-toggle");
  choose("face","girl");
  const update = get("save-look").onclick();
  choose("character","乙");
  choose("hair","waves");
  const other = get("save-look").onclick();
  choose("face","maid");
  first.resolve();
  await Promise.all([update,other]);
  assert.equal(saved.selected,"乙");
  assert.equal(saved.looks[0].face,"girl");
  assert.equal(saved.looks[1].hair,"waves");
  assert.equal(saved.looks[1].face,"lady");
  assert.equal(get("character").value,"乙");
  assert.equal(api.view.face,"maid");
  assert.match(get("look-status").textContent,/请保存/);
  choose("character","甲");
  assert.equal(api.view.face,"girl");
});

test("a late Mac save after changing the subject never associates the previous hairstyle", async t => {
  const pending = Promise.withResolvers(), hairstyles = [];
  const {projection} = require("./pose-style-fixture.cjs").stylePair();
  const posePhoto = {async postMessage(index) { return {...projection,index:Math.max(0,index),count:2,jpeg:"synthetic"}; }};
  const customPoses = {async postMessage(item) {
    if (!item.id) return {poses:[]};
    await pending.promise;
    return {id:item.id};
  }};
  const poseHair = {async postMessage(row) { hairstyles.push(row); return true; }};
  const app = await viewer(t,{pack:originalBodies(),editable:true,handlers:{customPoses,poseHair,posePhoto}});
  app.click("edit");
  app.choose("hair","waves");
  app.get("pose-name").value = "上一人";
  const save = app.get("save-pose").onclick();
  app.choose("subject","1");
  app.click("discard-subject");
  await tick();
  pending.resolve();
  await save;
  assert.equal(app.get("subject").value,"1");
  assert.equal(app.api.view.hair,"short");
  assert.deepEqual(hairstyles,[]);
});

test("a standalone file can rehearse, edit and export without probing any server or local library", async t => {
  const reads = [];
  const {get,click,choose,api,document} = await viewer(t,{pack:originalBodies(),editable:true,
    url:"file:///standalone/pose.html",fetch:path=>reads.push(path),
    storage:{getItem:key=>reads.push(key),setItem:key=>reads.push(key)}});
  click("edit");
  click("mirror");
  choose("hair","twin");
  assert.equal(api.view.hair,"twin");
  assert.equal(api.snapshot.mirrored,true);
  assert.ok(get("look-toggle").hidden);
  assert.ok(get("save-pose").disabled && get("open-pose").disabled);
  assert.equal(document.querySelector("#pose-name,#saved-poses"),null);
  assert.match(get("edit-guide").textContent,/临时.*可导出/);
  click("export");
  document.querySelector('[data-preview="json"]').click();
  await tick();
  const result = JSON.parse(get("export-content").textContent);
  assert.equal(result.joints.leftWrist.source,"demo");
  assert.deepEqual(reads,[]);
});

test("the file export previews render the edited SAM and chosen hair in every PNG and keep JSON portable", async t => {
  const {window,get,document,choose,click,api,model} = await viewer(t,{pack:originalBodies(),editable:true,
    url:"file:///standalone/pose.html"});
  const tiles = [];
  window.HTMLCanvasElement.prototype.getContext = () => ({putImageData:image=>tiles.push(Buffer.from(image.data))});
  window.HTMLCanvasElement.prototype.toDataURL = () => "data:image/png;base64,iVBORw0KGgo=";
  choose("hair","twin");
  click("edit");
  click("mirror");
  const draft = api.snapshot;
  const render = model.prepare(draft.body,draft.sources,"sam","twin",0);
  for (const format of ["png","transparent","views","json"]) {
    tiles.length = 0;
    click("export");
    assert.match(get("export-title").textContent,/标准 SAM/);
    document.querySelector('[data-preview="'+format+'"]').click();
    await tick();
    assert.ok(!get("export-preview").hidden);
    if (format==="json") {
      const json = get("export-content").textContent;
      assert.doesNotMatch(json,/hair|figure|vertices|faces|jpeg|guide/);
      assert.equal(JSON.parse(json).joints.rightWrist.source,"demo");
    } else {
      assert.equal(tiles.length,format==="views" ? 3 : 1);
      if (format!=="views") {
        const expected = render({...api.view,width:1920,height:1728,
          background:format==="transparent"?"transparent":"dark",ground:format!=="transparent"});
        assert.ok(tiles[0].equals(Buffer.from(expected)),format);
      } else {
        for (const tile of tiles) assert.equal(tile.length,960*1280*4);
        assert.ok(!tiles[0].equals(tiles[1]) && !tiles[0].equals(tiles[2]));
      }
    }
    click("export-cancel");
    await tick();
  }
  assert.deepEqual(api.snapshot,draft);
});

test("Mac PNG exports render the chosen face and portable JSON stays identical across face changes", {
  skip:!process.env.LUMA_TEST_EDITABLE_SAM
}, async t => {
  const output = [], tiles = [];
  const handlers = {customPoses:{async postMessage() { return {poses:[]}; }},
    poseExport:{async postMessage(item) { output.push(item); return true; }}};
  const {api,document,click,choose,window,model} = await viewer(t,{editable:true,handlers});
  window.HTMLCanvasElement.prototype.getContext = () => ({putImageData:image=>tiles.push(Buffer.from(image.data))});
  window.HTMLCanvasElement.prototype.toDataURL = () => "data:image/png;base64,iVBORw0KGgo=";
  async function save(format) {
    tiles.length = 0;
    click("export");
    await document.querySelector('[data-export="'+format+'"]').onclick();
    await tick();
    assert.equal(output.at(-1).kind,format);
    return output.at(-1).payload;
  }
  choose("hair","none");
  const json = await save("json");
  assert.doesNotMatch(json,/hair|face|figure|vertices|guide/);
  choose("face","lady");
  assert.equal(api.view.face,"lady");
  assert.equal(await save("json"),json);
  const {body,sources} = api.snapshot;
  const expected = model.prepare(body,sources,"sam","none",0,"lady");
  for (const format of ["png","transparent"]) {
    await save(format);
    const pixels = expected({...api.view,width:1920,height:1728,
      background:format==="transparent" ? "transparent" : "dark",ground:format!=="transparent"});
    assert.ok(tiles[0].equals(Buffer.from(pixels)),format);
  }
  await save("views");
  const first = tiles[0];
  choose("face","girl");
  await save("views");
  assert.ok(!first.equals(tiles[0]));
});

test("a hairstyle changes independently of the body and survives a temporary switch to neutral", async t => {
  const {api,click,choose,get} = await viewer(t);
  click("edit");
  click("mirror");
  click("in");
  const before = api.snapshot;
  assert.equal(api.view.hair,"short");
  choose("hair","pony");
  assert.equal(api.view.hair,"pony");
  choose("figure","neutral");
  assert.equal(api.view.hair,"none");
  assert.ok(get("hair").disabled);
  choose("figure","female");
  assert.equal(api.view.hair,"pony");
  assert.equal(api.view.zoom,1.25);
  assert.deepEqual(api.snapshot,before);
  click("pose-undo");
  assert.equal(api.snapshot.mirrored,false);
  assert.equal(api.view.hair,"pony");
  await tick();
});

test("save two character looks, switch without losing edits, and reopen on the chosen look", async t => {
  const app = await viewer(t);
  const {api,click,choose,get} = app;
  click("look-toggle");
  get("character-name").value = "凌风";
  choose("hair","long");
  click("save-look");
  await tick();
  get("character-name").value = "白星";
  choose("figure","neutral");
  click("save-look");
  await tick();
  click("edit");
  click("mirror");
  click("in");
  const pose = api.snapshot;
  choose("character","凌风");
  assert.equal(api.view.figure,"female");
  assert.equal(api.view.hair,"long");
  assert.equal(api.view.zoom,1.25);
  assert.deepEqual(api.snapshot,pose);
  const next = await viewer(t,{storage:app.window.localStorage});
  assert.equal(next.api.view.hair,"long");
  next.click("look-toggle");
  assert.equal(next.get("character").value,"凌风");
  next.choose("character","白星");
  assert.equal(next.api.view.figure,"neutral");
  assert.equal(next.api.view.hair,"none");
  assert.equal(next.api.snapshot.mirrored,false);
});

test("update a named look in place and require confirmation before removing it", async t => {
  const {window,get,click,choose} = await viewer(t);
  click("look-toggle");
  get("character-name").value = "  晨星  ";
  click("save-look");
  choose("hair","twin");
  click("save-look");
  assert.equal(get("character").options.length,2);
  const next = await viewer(t,{storage:window.localStorage});
  assert.equal(next.api.view.hair,"twin");
  next.click("look-toggle");
  next.click("delete-look");
  assert.equal(next.get("character").value,"晨星");
  assert.match(next.get("delete-look").textContent,/确认/);
  next.click("delete-look");
  assert.equal(next.get("character").value,"");
  const again = await viewer(t,{storage:window.localStorage});
  again.click("look-toggle");
  assert.equal(again.get("character").options.length,1);
  assert.equal(again.get("character-name").value,"");
  assert.equal(again.api.view.hair,"short");
});

test("private names remain inert text and leave the page during export and independent presentation", async t => {
  const {document,api,get,click,choose} = await viewer(t);
  const name = "星星<img src=x>";
  click("look-toggle");
  get("character-name").value = name;
  choose("hair","twin");
  click("save-look");
  assert.equal(get("character").selectedOptions[0].textContent,name);
  assert.ok(!document.querySelector("img"));
  get("character-name").value = "角色草稿";
  click("export");
  assert.ok(!document.querySelector("#character,#character-name"));
  assert.doesNotMatch(document.body.textContent,/星星|角色草稿/);
  click("export-cancel");
  await tick();
  assert.equal(get("character-name").value,"角色草稿");
  click("independent");
  assert.ok(get("look-toggle").hidden);
  assert.ok(!document.querySelector("#character,input:not(#lens-range)"));
  assert.doesNotMatch(document.body.textContent,/星星|角色草稿/);
  assert.doesNotMatch(JSON.stringify([api.view,api.snapshot]),/星星|角色草稿/);
  assert.equal(api.view.hair,"twin");
  click("independent");
  assert.ok(!document.querySelector("#character,input:not(#lens-range)"));
  click("look-toggle");
  assert.equal(get("character-name").value,"角色草稿");
});

test("a missing body pack and retired hairstyle fall back safely without erasing saved choices", async t => {
  const seed = await viewer(t);
  const storage = seed.window.localStorage;
  const key = "luma2.poseLooks.v1";
  storage.setItem(key,JSON.stringify({selected:"墨",looks:[
    {name:"墨",figure:"lady",hair:"retired"},
    {name:"蓝",figure:"female",hair:"crop"}
  ]}));
  const {get,click,api,choose} = await viewer(t,{storage});
  click("look-toggle");
  assert.deepEqual([...get("figure").options].map(o => o.value),["female","neutral"]);
  assert.equal(api.view.figure,"female");
  assert.equal(api.view.hair,"short");
  assert.match(get("look-status").textContent,/不可用/);
  choose("character","蓝");
  assert.equal(api.view.hair,"crop");
  assert.deepEqual(JSON.parse(storage.getItem(key)).looks[0],{name:"墨",figure:"lady",hair:"retired"});
});

// LMF1 with one triangle and a 32 cm torso per body, no external assets.
function smallBodies() {
  const body = Buffer.alloc(62);
  [3,1,320,160,120,70,180,175,265,250,70,950,950].forEach((n,i) => body.writeUInt16LE(n,2*i));
  for (const offset of [26,36,46]) body.set([0,32,255,0],offset+6);
  body.writeInt16LE(750,36);
  body.writeInt16LE(750,48);
  body.set([0,0,1,0,2,0],56);
  return Buffer.concat([Buffer.from("LMF1"),...Array(8).fill(body)]).toString("base64");
}

test("the available pack adds eight bodies and a short rig accepts a drag at its visible wrist", async t => {
  const {get,api,window,document,choose,click} = await viewer(t,{pack:smallBodies()});
  assert.equal(api.view.figure,"lady");
  assert.deepEqual([...get("figure").options].map(o => o.value),
    ["lady","maid","miss","male","lad","girl","boy","kid","female","neutral"]);
  click("edit");
  document.querySelector("[data-view=front]").click();
  choose("figure","kid");
  choose("hair","crop");
  const canvas = document.querySelector("canvas");
  const point = (type,x,y) => canvas.dispatchEvent(new window.PointerEvent("pointer"+type,
    {clientX:x,clientY:y,pointerId:1}));
  // In this rig the raised wrist projects near (248,98), well below the
  // canonical wrist near (277,50). The saved pose keeps canonical lengths.
  point("down",248,98);
  point("move",236,106);
  point("up",236,106);
  assert.ok(api.snapshot.manual.includes("leftWrist"));
  assert.equal(api.view.yaw,0);
  const edited = api.snapshot;
  assert.equal(edited.body.centerShoulder[1],.52);
  choose("figure","female");
  assert.deepEqual(api.snapshot,edited);
  assert.equal(api.view.hair,"crop");
});

test("a verified subject uses its own look, without carrying a previous subject or private draft forward", async t => {
  const seed = await viewer(t);
  seed.click("look-toggle");
  for (const [name,hair] of [["春","crop"],["秋","long"]]) {
    seed.get("character-name").value = name;
    seed.choose("hair",hair);
    seed.click("save-look");
  }
  const storage = seed.window.localStorage;
  const visible = (x,y) => ({x,y,visibility:"visible",confidence:1});
  const posePhoto = {async postMessage(index) {
    if (index === -2) return;
    if (index === -1) index = 0;
    return {width:800,height:800,count:3,index,character:["春",undefined,"冬"][index],jpeg:"synthetic",
      joints:{leftShoulder:visible(.59,.24),rightShoulder:visible(.41,.24),root:visible(.5,.5)}};
  }};
  const {get,api,click,document} = await viewer(t,{storage,handlers:{posePhoto}});
  assert.equal(api.view.hair,"crop");
  click("look-toggle");
  assert.equal(get("character").value,"春");
  get("character-name").value = "草稿";
  for (const index of [1,2]) {
    get("subject").value = String(index);
    await get("subject").onchange();
    assert.equal(api.view.hair,"short");
    assert.ok(!document.querySelector("#character-name"));
    click("look-toggle");
    assert.equal(get("character-name").value,index === 1 ? "" : "冬");
  }
  assert.doesNotMatch(JSON.stringify([...Object.values(storage)]),/冬|草稿/);
  click("independent");
  click("independent");
  click("look-toggle");
  assert.equal(get("character-name").value,"");
  const next = await viewer(t,{storage});
  assert.equal(next.api.view.hair,"long");
});

test("logging out in the gallery clears open and detached names without recreating browser storage", async t => {
  const {window,get,api,click,choose,document} = await viewer(t);
  click("look-toggle");
  get("character-name").value = "private-role";
  choose("hair","twin");
  click("save-look");
  assert.ok(window.localStorage.key(0).startsWith("luma2."));
  window.localStorage.clear();
  window.dispatchEvent(new window.StorageEvent("storage",{key:"luma2.logout",newValue:"yes"}));
  assert.doesNotMatch(document.body.textContent,/private-role/);
  assert.equal(api.view.hair,"short");
  assert.ok(get("look-toggle").disabled);
  assert.equal(window.localStorage.length,0);
});

test("a malformed local row cannot block valid looks or smuggle unrelated fields through a save", async t => {
  const seed = await viewer(t);
  const storage = seed.window.localStorage;
  const key = "luma2.poseLooks.v1";
  storage.setItem(key,JSON.stringify({selected:"星",looks:[
    null,{name:"星",figure:"female",hair:"long",photo:"unrelated"}
  ]}));
  const {get,click,api} = await viewer(t,{storage});
  assert.equal(api.view.hair,"long");
  click("look-toggle");
  get("character-name").value = "/private";
  click("save-look");
  assert.equal(get("character").options.length,2);
  get("character-name").value = "月";
  click("save-look");
  assert.doesNotMatch(storage.getItem(key),/private|unrelated/);
});

test("a second browser tab preserves new characters and cannot overwrite a changed look from an old form", async t => {
  const first = await viewer(t);
  const storage = first.window.localStorage;
  const other = await viewer(t,{storage});
  function save(app,name,hair) {
    app.get("character-name").value = name;
    app.choose("hair",hair);
    app.click("save-look");
  }
  first.click("look-toggle");
  other.click("look-toggle");
  save(first,"星","long");
  save(other,"月","pony");
  assert.equal(other.get("character").options.length,3);
  other.choose("character","星");
  assert.equal(other.api.view.hair,"long");
  save(first,"星","crop");
  save(other,"星","twin");
  assert.match(other.get("look-status").textContent,/重新选择/);
  const reopened = await viewer(t,{storage});
  reopened.click("look-toggle");
  assert.equal(reopened.get("character").options.length,3);
  assert.equal(reopened.api.view.hair,"crop");
  reopened.choose("character","月");
  assert.equal(reopened.api.view.hair,"pony");
});

function originalBodies(customize) {
  const body = Buffer.alloc(92+3*16+6);
  body.writeUInt16LE(3,0);
  body.writeUInt16LE(1,2);
  [[.08,.8,0],[.08,.43,0],[.08,.07,0],[.13,1.18,0],[.27,1,0],[.4,.86,0],[0,1.38,0]]
    .flat().forEach((n,i) => body.writeInt32LE(Math.round(n*1e6),4+4*i));
  body.writeUInt16LE(900,88);
  body.writeUInt16LE(900,90);
  for (const offset of [92,108,124]) body.set([0,32,255,0],offset+12);
  body.writeInt32LE(75000,108);
  body.writeInt32LE(75000,128);
  body.set([0,0,1,0,2,0],140);
  customize?.(body);
  return Buffer.concat([Buffer.from("LMF2"),...Array(8).fill(body)]).toString("base64");
}

test("the two detached Miss palm pieces follow the correct wrist through mirror and restore", async t => {
  for (const [side,sign,thigh] of [["left",1,6],["right",-1,12]]) {
    // A tiny patch by the bind-pose wrist, with the faulty pelvis/thigh blend.
    const pack = originalBodies(block => {
      for (const [offset,x,y] of [[92,430,850],[108,450,850],[124,430,870]]) {
        block.writeInt32LE(sign*x*1000,offset);
        block.writeInt32LE(y*1000,offset+4);
        block.set([thigh<<4,32,250,5],offset+12);
      }
    });
    const {model,api,click} = await viewer(t,{pack});
    const hidden = {[side+"Wrist"]:"inferred"};
    const other = {[sign===1 ? "rightWrist" : "leftWrist"]:"inferred"};
    const visible = (figure,hideInferred) => [0,Math.PI].some(yaw =>
      model.render(api.snapshot.body,{width:256,height:320,figure,yaw,hideInferred}).some(Boolean));
    click("edit");
    for (const action of ["mirror","restore"]) {
      click(action);
      assert.equal(api.snapshot.mirrored,action==="mirror");
      assert.ok(visible("miss",other));
      assert.ok(!visible("miss",hidden));
      assert.ok(visible("lady",hidden)); // No changes to the same weights in other original IDs.
    }
  }
});

test("an original OBJ pack begins with its own haired figure and no optional hair", async t => {
  const {get,api,choose} = await viewer(t,{pack:originalBodies()});
  assert.deepEqual([...get("figure").options].map(o => o.value),
    ["lady","maid","miss","male","lad","girl","boy","kid"]);
  assert.equal(api.view.hair,"none");
  assert.equal(api.view.figure,"miss");
  assert.equal(get("figure").selectedOptions[0].textContent,"Art_Miss");
  choose("figure","lady");
  assert.equal(api.view.figure,"lady");
  assert.equal(api.view.hair,"none");
  choose("hair","pony");
  assert.equal(api.view.hair,"pony");
  choose("hair","none");
  assert.equal(api.view.hair,"none");
});

test("original looks in the photo editor respect a character and reset for the next person", async t => {
  const poseLooks = {async postMessage() {
    return {selected:"春",looks:[{name:"春",figure:"lady",hair:"none"}]};
  }};
  const at = (x,y) => ({x,y,visibility:"visible",confidence:1});
  const posePhoto = {async postMessage(index) {
    if (index === -2) return;
    return {width:800,height:800,count:2,index:Math.max(index,0),character:index === 1 ? undefined : "春",
      jpeg:"synthetic",joints:{leftShoulder:at(.59,.24),rightShoulder:at(.41,.24),root:at(.5,.5)}};
  }};
  const {get,api} = await viewer(t,{pack:originalBodies(),handlers:{posePhoto,poseLooks}});
  assert.equal(api.view.figure,"lady");
  get("subject").value = "1";
  await get("subject").onchange();
  assert.equal(api.view.figure,"miss");
  assert.equal(api.view.hair,"none");
});

test("only an unambiguous character's valid hairstyle can accompany a verified mesh", async t => {
  const {model}=await viewer(t,{pack:originalBodies()});
  const saved=[{name:"春",figure:"lady",hair:"pony"}];
  assert.equal(model.savedLook(saved,"春").hair,"pony");
  assert.equal(model.savedLook(saved,"秋"),undefined);
  assert.equal(model.savedLook([saved[0],{...saved[0],hair:"short"}],"春"),undefined);
  assert.equal(model.savedLook([{...saved[0],hair:"retired"}],"春"),undefined);
  assert.deepEqual(saved,[{name:"春",figure:"lady",hair:"pony"}]);
});
