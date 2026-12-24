const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const {Window} = require("happy-dom");
const {editableEditor} = require("./pose-editor-fixture.cjs");
const {setImmediate: tick} = require("node:timers/promises");

const pack = process.env.LUMA_TEST_LMF2 && fs.readFileSync(process.env.LUMA_TEST_LMF2).toString("base64");
if (pack) require("./web/pose-female.js")[2] = pack;
const model = require("./web/pose-model.js");
if (pack) assert.ok(model.originals);

const frame = {width:320,height:240};
const encoded = data => Buffer.from(data.buffer).toString("base64");

// A smooth ellipsoid with the LOD 1 vertex and triangle counts. No personal
// data, reference topology or model assets are required for these checks.
function ellipsoid() {
  const vertices = [0,0,.4], faces = [];
  const n = 179;
  for (let row=1; row<=103; row++) {
    const angle = row*Math.PI/104;
    for (let i=0; i<n; i++) {
      const lon = i*2*Math.PI/n;
      vertices.push(.3*Math.sin(angle)*Math.cos(lon),.15*Math.sin(angle)*Math.sin(lon),1-.6*Math.cos(angle));
      const a = 1+(row-1)*n+i, b = 1+(row-1)*n+(i+1)%n;
      if (row === 1) faces.push(0,b,a);
      else faces.push(a-n,b-n,a,b-n,b,a);
      if (row === 103) faces.push(a,b,18438);
    }
  }
  vertices.push(0,0,1.6);
  return {format:"mhr-lod1-v1",...frame,vertices:encoded(new Float32Array(vertices)),faces:encoded(new Uint16Array(faces))};
}
const sample = ellipsoid();
const alpha = (image,x,y,width=frame.width) => image[4*(y*width+x)+3];

// Exercise real styling when the renderer and its synthetic body fixture
// are installed together. The standard distribution still tests the UI.
const realStyle = model.originals && fs.existsSync(__dirname+"/pose-style-fixture.cjs");
const subject = realStyle ? require("./pose-style-fixture.cjs").stylePair() : {data:sample,projection:projection()};

// Exercise the public renderer contract without a private LMF2 pack. Tint
// the synthetic ellipsoid so the two canvases are easy to distinguish.
function offerStyles(t,renderer,available=()=>true) {
  const {prepareSurface} = renderer;
  t.mock.method(renderer,"prepareSurface",(...args) => {
    const native = prepareSurface(...args);
    let layer;
    return {render:native.render,canStyle:true,
      style(hair,face) {
        const result = available(hair,face);
        if (!result) return null;
        layer?.clear();
        layer = prepareSurface(...args);
        const {render,clear} = layer;
        return {clear,render(view) {
          if (result==="draw-error") throw Error("style could not be drawn");
          const pixels = render(view);
          for (let i=1; i<pixels.length; i+=4) pixels[i] >>= 1;
          return pixels;
        }};
      },
      clear() { layer?.clear(); native.clear(); }
    };
  });
}

test("only an explicitly cached Mac photo reports a local mesh read and retry", async t => {
  const win = new Window();
  t.after(()=>win.happyDOM.close());
  async function messages(samOnly,surfaceCached) {
    const result = [];
    const preview = model.surfacePreview(win.document.createElement("button"),{...frame,surfaceCached},{
      samOnly, request:async()=>null, change:message=>result.push(message)
    });
    await preview.start();
    preview.dispose();
    return result;
  }
  assert.deepEqual(await messages(true,true),["正在读取本机网格…","本机网格读取失败，请重试。"]);
  assert.deepEqual(await messages(true),["正在生成 SAM 网格…","SAM 网格生成失败，请重试。"]);
  assert.equal((await messages(false,true))[0],"正在生成原生网格…");
});

test("a live SAM preview starts styled, reuses its original and styled renderers, and revokes both on exit", async t => {
  if (!realStyle) offerStyles(t,model);
  const win = new Window(), create = tag => win.document.createElement(tag);
  const button = create("button"), originalButton = create("button"), hairSelect = create("select");
  const preview = model.surfacePreview(button,subject.projection,{request:async()=>subject.data,change(){},originalButton,hairSelect});
  t.after(()=>{ preview.dispose(); return win.happyDOM.close(); });
  await preview.start();
  assert.equal(hairSelect.value,"short");
  assert.deepEqual([...hairSelect.options].map(o=>o.value),
    ["none","crop","short","long","waves","pony","twin","lowPony","bun","doubleBun"]);
  assert.equal(originalButton.textContent,"查看原始 SAM");
  assert.ok(!originalButton.hidden && !hairSelect.hidden);
  const styled = preview.mesh;
  originalButton.click();
  const original = preview.mesh;
  assert.notEqual(styled,original);
  assert.equal(originalButton.textContent,"返回造型");
  assert.ok(hairSelect.hidden);
  originalButton.click();
  assert.equal(preview.mesh,styled);
  originalButton.click();
  assert.equal(preview.mesh,original);
  button.click();
  assert.throws(()=>styled.render(frame));
  assert.throws(()=>original.render(frame));
  assert.ok(originalButton.hidden && hairSelect.hidden);
  assert.equal(hairSelect.options.length,0);
  assert.equal(originalButton.onclick,null);
  assert.equal(hairSelect.onchange,null);
});

test("a failed hairstyle leaves the original visible and can be retried locally without a second request", async t => {
  offerStyles(t,model,hair => {
    if (hair==="long") throw Error("unavailable");
    return hair!=="short";
  });
  const win = new Window(), create = tag => win.document.createElement(tag);
  const button = create("button"), originalButton = create("button"), hairSelect = create("select");
  let message, requests = 0;
  const preview = model.surfacePreview(button,projection(),{originalButton,hairSelect,
    request:async()=>{ requests++; return sample; },change(text){ message = text; }});
  t.after(()=>{ preview.dispose(); return win.happyDOM.close(); });
  const choose = hair => {
    hairSelect.value = hair;
    hairSelect.dispatchEvent(new win.Event("change"));
  };
  await preview.start();
  const original = preview.mesh;
  assert.match(message,/造型不可用.*原始 SAM/);
  assert.ok(originalButton.hidden && !hairSelect.hidden);
  choose("none");
  assert.match(message,/SAM 造型/);
  const styled = preview.mesh;
  assert.notEqual(styled,original);
  choose("long");
  assert.equal(preview.mesh,original);
  assert.ok(original.render(frame).some(Boolean));
  assert.throws(()=>styled.render(frame));
  assert.ok(originalButton.hidden && !hairSelect.hidden);
  choose("bun");
  assert.ok(!originalButton.hidden && !hairSelect.hidden);
  assert.ok(preview.styled);
  assert.equal(requests,1);
});

test("the native surface uses upright photo perspective, including an offset crop", () => {
  const surface = model.prepareSurface(sample,frame);
  const image = surface.render(frame);
  // Tangents from the camera meet the ellipsoid at z = .64. Their image
  // radii are 150 and 75 px, exceeding the orthographic radii of 120 and 60.
  assert.equal(alpha(image,307,120),255);
  assert.equal(alpha(image,312,120),0);
  assert.equal(alpha(image,160,48),255);
  assert.equal(alpha(image,160,43),0);
  const cropped = surface.render({...frame,photo:{left:-190,top:-30,width:640,height:480}});
  assert.equal(alpha(cropped,130,64),255);
  assert.equal(alpha(cropped,130,58),0);
});

test("a stale frame, unrecognized wire record or unsafe geometry cannot become a preview", () => {
  const badCoord = (i,value) => {
    const bytes = Buffer.from(sample.vertices,"base64");
    bytes.writeFloatLE(value,i*4);
    return {vertices:bytes.toString("base64")};
  };
  const badIndex = Buffer.from(sample.faces,"base64");
  badIndex.writeUInt16LE(18439,badIndex.length-2);
  for (const fields of [{format:"mhr-lod2"}, {width:240}, {height:320}, {name:"unknown"},
    {vertices:sample.vertices.slice(4)}, {faces:sample.faces+"\n"}, {faces:badIndex.toString("base64")},
    badCoord(0,NaN), badCoord(1,-17), badCoord(2,0), badCoord(2,Infinity), badCoord(2,-.5)]) {
    assert.throws(() => model.prepareSurface({...sample,...fields},frame));
  }
  for (const width of [0,1.1,2561]) {
    assert.throws(() => model.prepareSurface({...sample,width},{...frame,width}));
  }
});

test("the lit front surface occludes its back regardless of triangle order", () => {
  const reversed = Buffer.from(sample.faces,"base64");
  new Uint16Array(reversed.buffer,reversed.byteOffset,reversed.byteLength/2).reverse();
  const image = model.prepareSurface(sample,frame).render(frame);
  const other = model.prepareSurface({...sample,faces:reversed.toString("base64")},frame).render(frame);
  const intensity = (x,y) => image[4*(y*frame.width+x)];
  assert.ok(intensity(95,85)>intensity(225,155)+30);
  assert.ok(image.filter((v,i) => i%4===3 && v>0 && v<255).length>100);
  assert.ok(image.every((v,i) => Math.abs(v-other[i])<=1));
});

test("orbit turns the same geometry, whole-body view fits the uncropped shape and reset restores the photo", () => {
  const surface = model.prepareSurface(sample,frame);
  const photo = surface.render(frame);
  const side = surface.render({...frame,yaw:Math.PI/2,dragging:true});
  assert.equal(alpha(side,317,120),255);
  assert.equal(alpha(side,160,48),0);
  const top = surface.render({...frame,pitch:Math.PI/2,whole:true});
  assert.equal(alpha(top,160,15),255);
  assert.equal(alpha(top,160,6),0);
  assert.equal(alpha(top,90,120),0);
  assert.deepEqual(surface.render(frame),photo);
});

test("clearing the preview revokes even a pending frame callback without changing the source", () => {
  const surface = model.prepareSurface(Object.freeze({...sample}),frame);
  const queued = surface.render;
  surface.clear();
  surface.clear();
  assert.throws(() => queued(frame));
  assert.ok(model.prepareSurface(sample,frame).render(frame).some(Boolean));
});

function projection() {
  const guide = {nose:[.55,.14,.94],leftShoulder:[.68,.38,.99],rightShoulder:[.32,.38,1.01],
    leftElbow:[.75,.64,.97],rightElbow:[.25,.65,.95],leftWrist:[.73,.90,.92],rightWrist:[.45,.6,.86],
    leftHip:[.60,1.02,.99],rightHip:[.40,1.02,1.01],leftKnee:[.61,1.42,.95],rightKnee:[.38,1.46,.95],
    leftAnkle:[.61,1.95,1.01],rightAnkle:[.39,1.95,1.02]};
  const joints = Object.fromEntries(Object.entries(guide).filter(([,p])=>p[1]<1)
    .map(([key,[x,y]])=>[key,{x,y,visibility:"visible",confidence:.9}]));
  return {...frame,guide,joints,allowEstimate:true};
}
function croppedSubject() {
  // A saved subject with four independent observations but no left
  // shoulder. Its guide is complete and the two-sided OBJ fit isn't.
  const {joints:{nose,rightShoulder,rightElbow,rightWrist},guide} = projection();
  return {...frame,guide,joints:{nose,rightShoulder,rightElbow,rightWrist},allowEstimate:false};
}

const read = name => fs.readFileSync(__dirname+"/web/"+name,"utf8");
async function editor(t,platform,editable=false) {
  const win = new Window({settings:{
    disableJavaScriptFileLoading:true,disableCSSFileLoading:true,handleDisabledFileLoadingAsSuccess:true
  }});
  t.after(async () => { await tick(); await win.happyDOM.close(); });
  const {document,ResizeObserver,ImageData,Event} = win;
  document.write(read("pose.html"));
  let pixels;
  const canvas = document.querySelector("main > canvas");
  const drawing = {putImageData: image => { pixels = Buffer.from(image.data); }};
  canvas.getContext = () => drawing;
  canvas.getBoundingClientRect = () => ({...frame,x:0,y:0});
  document.querySelector("main").getBoundingClientRect = canvas.getBoundingClientRect;
  const ctx = vm.createContext({window:win,document,ResizeObserver,ImageData,Event,Uint8ClampedArray,
    structuredClone,crypto,URL,Blob,atob,AbortController,devicePixelRatio:1,requestAnimationFrame:setImmediate,
    ...(typeof platform === "function" ? platform(win) : platform)});
  for (const script of document.querySelectorAll("script[src]")) {
    const name = script.getAttribute("src");
    vm.runInContext(read(name),ctx);
    if (pack && name === "pose-female.js") vm.runInContext("PoseFemale",ctx)[2] = pack;
    if (editable) editableEditor(ctx,name);
  }
  await tick();
  await tick();
  const get = id => document.getElementById(id);
  const change = (id,value) => {
    get(id).value = value;
    get(id).dispatchEvent(new Event("change",{bubbles:true}));
  };
  return {win,document,get,canvas,change,click:id=>get(id).click(),image:()=>pixels,
    viewer:vm.runInContext("PoseViewer",ctx),renderer:vm.runInContext("PoseModel",ctx)};
}
async function mac(t, load=async()=>sample, people=[{surfaceAvailable:true}],poseLooks,editable=false) {
  const requests = [], saved = [];
  const posePhoto = {async postMessage(message) {
    requests.push(structuredClone(message));
    if (message.cancelSurface) return true;
    if (message.surface != null) return load(message.surface);
    const index = Math.max(0,message);
    return {...projection(),count:people.length,index,jpeg:"synthetic",...people[index]};
  }};
  const customPoses = {async postMessage(item) {
    if (item.snapshot) saved.push(item);
    return {poses:[],id:item.id};
  }};
  return {...await editor(t,{webkit:{messageHandlers:{posePhoto,customPoses,poseLooks}}},editable),requests,saved};
}

async function singleSAM(t,{data=sample,projection:photo=projection()}={}) {
  const messages = [];
  const posePhotoSAM = {async postMessage(value) {
    messages.push(structuredClone(value));
    if (value.cancelSurface) return true;
    if (value.surface === 0) return data;
    if (value !== -1) throw Error("unexpected single-photo request");
    return {...photo,index:0,count:1,jpeg:"synthetic",surfaceAvailable:true,surfacePreferred:true};
  }};
  return {...await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}}),messages};
}

test("Mac SAM-only opens a single photo straight into its mesh without a demo or editor", async t => {
  const result = Promise.withResolvers();
  const {get,viewer,canvas,document,image,click,messages} = await singleSAM(t,{data:result.promise});
  const onlyMesh = () => {
    assert.equal(viewer.snapshot,null);
    assert.equal(viewer.body,null);
    for (const id of ["title","look-toggle","figure","hair","face","surface","surface-original","surface-edit",
      "hide-figure","edit","editor","independent","completion","export"]) assert.ok(get(id).hidden,id);
  };
  assert.deepEqual(messages,[-1,{surface:0}]);
  onlyMesh();
  assert.ok(canvas.hidden && !image());
  assert.match(get("surface-status").textContent,/正在生成/);
  result.resolve(sample);
  await until(()=>image());
  onlyMesh();
  assert.ok(!canvas.hidden && !get("photo-frame").hidden && get("photo-frame").firstElementChild);
  assert.equal(document.querySelector("main").dataset.comparison,"pair");
  click("overlay");
  await tick();
  assert.equal(alpha(image(),307,120),255);
  assert.equal(alpha(image(),312,120),0);
  assert.deepEqual(messages,[-1,{surface:0}]);
});

test("Mac SAM-only requires an explicit selection, including for the first person in a group", async t => {
  const messages = [];
  const posePhotoSAM = {async postMessage(value) {
    messages.push(structuredClone(value));
    if (value.surface != null) return sample;
    return {...projection(),index:Math.max(0,value),count:2,jpeg:"synthetic",surfaceAvailable:true,
      surfacePreferred:value>=0};
  }};
  const {get,canvas,image,change,document,win} = await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}});
  assert.deepEqual(messages,[-1]);
  assert.ok(canvas.hidden && !image() && !get("subject").hidden);
  const original = get("photo-frame").firstElementChild;
  assert.ok(original && !document.querySelector("main").hidden);
  assert.match(original.src,/synthetic$/);
  assert.equal(get("subject").value,"");
  assert.match(get("surface-status").textContent,/选择/);
  change("subject","0");
  assert.equal(get("photo-frame").firstElementChild,original);
  await until(()=>image());
  assert.equal(get("photo-frame").firstElementChild,original);
  assert.deepEqual(messages,[-1,0,{surface:0}]);
  assert.equal(get("subject").value,"0");
  assert.ok(!canvas.hidden);
  change("subject","1");
  assert.ok(canvas.hidden && !canvas.width);
  await until(()=>!canvas.hidden && canvas.width);
  assert.deepEqual(messages,[-1,0,{surface:0},1,{surface:1}]);
  win.dispatchEvent(new win.Event("pagehide"));
  assert.deepEqual(messages.at(-1),{cancelSurface:true});
});

test("Mac SAM-only discards slow meshes and stale selections when switching or closing", async t => {
  const messages = [], slowMesh = Promise.withResolvers(), slowChoice = Promise.withResolvers();
  const selected = index => ({...projection(),index,count:3,jpeg:"image-"+index,
    surfaceAvailable:true,surfacePreferred:true});
  const posePhotoSAM = {async postMessage(value) {
    messages.push(structuredClone(value));
    if (value.cancelSurface) return true;
    if (value.surface === 2) return slowMesh.promise;
    if (value.surface != null) return sample;
    if (value === 1) return slowChoice.promise;
    return selected(value===-1 ? 2 : value);
  }};
  const {get,canvas,image,change,win,viewer} = await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}});
  assert.deepEqual(messages,[-1,{surface:2}]);
  change("subject","1");
  change("subject","0");
  await until(()=>image());
  assert.deepEqual(messages,[-1,{surface:2},{cancelSurface:true},1,0,{surface:0}]);
  const frame = image();
  slowMesh.resolve(sample);
  slowChoice.resolve(selected(1));
  await tick();
  await tick();
  assert.equal(get("subject").value,"0");
  assert.equal(get("photo-frame").childElementCount,1);
  assert.match(get("photo-frame").firstElementChild.src,/image-0$/);
  assert.ok(image().equals(frame));
  assert.equal(messages.length,6);
  change("subject","2");
  assert.ok(canvas.hidden && !canvas.width);
  assert.match(get("photo-frame").firstElementChild.src,/image-0$/);
  assert.equal(get("photo-frame").style.width,"");
  win.dispatchEvent(new win.Event("pagehide"));
  await tick();
  await tick();
  assert.deepEqual(messages.slice(6),[2,{cancelSurface:true}]);
  assert.ok(!canvas.width && !get("photo-frame").childElementCount && !get("subject").options.length);
  assert.equal(viewer.snapshot,null);
});

test("Mac SAM-only explains a failed mesh and retries through the bridge without leaving an image or a pose", async t => {
  const messages = [];
  let attempt = 0;
  const posePhotoSAM = {async postMessage(value) {
    messages.push(structuredClone(value));
    if (value.cancelSurface) return true;
    if (value.surface != null) return ++attempt === 1 ? null : sample;
    return {...projection(),index:0,count:1,jpeg:"synthetic",surfaceAvailable:true,surfacePreferred:true};
  }};
  const {get,canvas,viewer,image,click} = await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}});
  assert.match(get("surface-status").textContent,/SAM 网格生成失败/);
  assert.ok(canvas.hidden && !canvas.width && !image() && !get("photo-frame").childElementCount);
  assert.equal(viewer.snapshot,null);
  assert.ok(!get("surface").hidden && get("surface").textContent==="重试");
  click("surface");
  click("surface");
  await until(()=>image());
  assert.ok(!canvas.hidden && get("surface").hidden);
  assert.deepEqual(messages,[-1,{surface:0},{cancelSurface:true},-1,{surface:0}]);
});

test("Mac SAM-only rechecks resources and permissions before retrying a mesh", async t => {
  const messages = [];
  const posePhotoSAM = {async postMessage(value) {
    messages.push(structuredClone(value));
    if (value.surface === 0) return sample;
    const response = {...projection(),index:0,count:1,jpeg:"synthetic"};
    if (messages.length === 1) return {...response,surfaceUnavailable:"resources"};
    if (messages.length === 2) throw Error("授权已变化");
    return {...response,surfaceAvailable:true,surfacePreferred:true};
  }};
  const {get,canvas,viewer,image,click} = await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}});
  for (const reason of [/本机.*资源/,/核对.*画面.*重试/]) {
    assert.match(get("surface-status").textContent,reason);
    assert.ok(canvas.hidden && !image() && !get("surface").hidden && !get("photo-frame").childElementCount);
    assert.equal(viewer.snapshot,null);
    click("surface");
    await tick();
  }
  await until(()=>image());
  assert.deepEqual(messages,[-1,-1,-1,{surface:0}]);
});

test("Mac SAM-only prompts a fresh recognition when the single stored choice lacks a valid guide", async t => {
  const {guide,...photo} = projection();
  for (const availability of [{surfaceUnavailable:"guide"},{surfaceAvailable:true,guide:null}]) {
    const choice = {...photo,index:0,count:1,jpeg:"synthetic",...availability};
    const messages = [];
    const posePhotoSAM = {async postMessage(value) {
      messages.push(structuredClone(value));
      return choice;
    }};
    const {get,canvas,image,click} = await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}});
    assert.match(get("surface-status").textContent,/失败.*三维引导.*关闭.*重新识别/);
    assert.ok(get("surface").hidden && get("subject").hidden && canvas.hidden && !image());
    assert.ok(!get("photo-frame").childElementCount);
    click("surface");
    await tick();
    assert.deepEqual(messages,[-1]);
  }
});

test("Mac SAM-only lets the user choose another person when the current guide is missing", async t => {
  const {guide,...photo} = projection();
  const choices = [{...photo,surfaceUnavailable:"guide"},{...photo,guide,surfaceAvailable:true,surfacePreferred:true}];
  const messages = [];
  let revoked = false;
  const posePhotoSAM = {async postMessage(value) {
    messages.push(structuredClone(value));
    if (value.cancelSurface) return true;
    if (revoked) throw Error("授权已变化");
    if (value.surface === 1) return sample;
    const index = Math.max(0,value);
    return {...choices[index],index,count:choices.length,jpeg:"synthetic"};
  }};
  const {get,canvas,image,change,click,document} = await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}});
  const main = document.querySelector("main"), picture = get("photo-frame"), original = picture.firstElementChild;
  function canChooseAgain() {
    assert.match(get("surface-status").textContent,/失败.*三维引导.*选择其他人物/);
    assert.ok(!get("subject").hidden && !get("subject").disabled && get("surface").hidden);
    assert.ok(canvas.hidden && !canvas.width && !main.hidden);
    assert.equal(picture.firstElementChild,original);
    assert.equal(picture.style.width,"");
    assert.equal(original.style.width,"");
  }
  change("subject","0");
  await tick();
  canChooseAgain();
  click("surface");
  await tick();
  assert.deepEqual(messages,[-1,0]);
  change("subject","1");
  await until(()=>image());
  assert.ok(!canvas.hidden && get("surface").hidden);
  assert.deepEqual(messages,[-1,0,1,{surface:1}]);
  click("focus-subject");
  await tick();
  assert.ok(picture.style.width && original.style.width);
  change("subject","0");
  await tick();
  canChooseAgain();
  revoked = true;
  change("subject","1");
  await tick();
  assert.ok(main.hidden && !picture.firstElementChild && !canvas.width);
  assert.match(get("surface-status").textContent,/核对.*画面.*重试/);
  assert.doesNotMatch(get("surface-status").textContent,/授权|变化/);
  assert.deepEqual(messages,[-1,0,1,{surface:1},0,1]);
});

test("SAM gaze starts off in each Mac window and is available only on the styled preview", {skip:!realStyle}, async t => {
  const {get,click,messages} = await singleSAM(t,subject);
  const toggle = get("surface-gaze");
  assert.ok(toggle && !toggle.hidden && toggle.closest("#surface-style-tools"));
  assert.equal(toggle.textContent,"目光跟随");
  assert.equal(toggle.getAttribute("aria-pressed"),"false");
  click("surface-gaze");
  await tick();
  assert.equal(toggle.getAttribute("aria-pressed"),"true");
  const other = await singleSAM(t,subject);
  assert.equal(other.get("surface-gaze").getAttribute("aria-pressed"),"false");
  assert.deepEqual(messages,[-1,{surface:0}]);
  const raw = await singleSAM(t);
  assert.ok(raw.get("surface-gaze").hidden);
});

test("Mac SAM gaze redraws the same eyes at the chosen lens and restores the exact frame", {skip:!realStyle}, async t => {
  const {get,canvas,win,image,click,viewer,change,messages,document} = await singleSAM(t,subject);
  change("surface-face","lady");
  change("surface-hair","twin");
  document.querySelector('[data-focal="85"]').click();
  canvas.dispatchEvent(new win.KeyboardEvent("keydown",{key:"ArrowRight"}));
  await tick();
  const base = image(), camera = viewer.view;
  assert.equal(camera.focal35,85);
  for (let i=0; i<2; i++) {
    click("surface-gaze");
    await tick();
    assert.ok(!image().equals(base));
    assert.deepEqual(image().subarray(frame.width*90*4),base.subarray(frame.width*90*4));
    click("surface-gaze");
    await tick();
    assert.ok(image().equals(base));
    assert.deepEqual(viewer.view,camera);
    assert.equal(get("surface-face").value,"lady");
    assert.equal(get("surface-hair").value,"twin");
  }
  assert.deepEqual(messages,[-1,{surface:0}]);
});

test("Mac SAM gaze keeps the orbit, crop and lens through whole-body framing and styling", {skip:!realStyle}, async t=>{
  const {get,win,click,canvas,image,change,document,messages} = await singleSAM(t,subject);
  const key = (key,shiftKey=false) => canvas.dispatchEvent(new win.KeyboardEvent("keydown",{key,shiftKey}));
  click("focus-subject");
  click("overlay");
  document.querySelector('[data-focal="85"]').click();
  key("ArrowRight");
  await tick();
  const angled = image();
  click("surface-gaze");
  await tick();
  const following = image();
  assert.ok(!following.equals(angled));
  click("whole-body");
  await tick();
  assert.ok(!image().equals(following));
  click("whole-body");
  click("overlay");
  await tick();
  assert.ok(image().equals(following),"same camera on return");
  click("focus-subject");
  await tick();
  click("focus-subject");
  await tick();
  assert.ok(image().equals(following),"the focus crop does not turn the camera");
  click("whole-body");
  click("overlay");
  await tick();
  assert.ok(image().equals(following),"overlay retains the chosen angle");
  click("surface-gaze");
  await tick();
  assert.ok(image().equals(angled));
  key("+");
  key("ArrowDown",true);
  change("surface-face","girl");
  change("surface-hair","pony");
  await tick();
  const styled = image();
  click("surface-gaze");
  change("surface-face","maid");
  change("surface-hair","short");
  await tick();
  change("surface-face","girl");
  change("surface-hair","pony");
  await tick();
  assert.ok(!image().equals(styled));
  assert.equal(get("surface-gaze").getAttribute("aria-pressed"),"true");
  click("surface-gaze");
  await tick();
  assert.ok(image().equals(styled));
  assert.equal(get("lens-reading").textContent,"手调 85 mm");
  assert.equal(get("focus-subject").getAttribute("aria-pressed"),"true");
  assert.deepEqual(messages,[-1,{surface:0}]);
});

test("Mac SAM gaze uses the next person's own pose even after a late mesh", {skip:!realStyle}, async t=>{
  const other = require("./pose-style-fixture.cjs").stylePair(.12);
  const late = Promise.withResolvers(), loads = [];
  const posePhotoSAM = {async postMessage(value) {
    if (value.cancelSurface) return true;
    if (value.surface != null) {
      loads.push(value.surface);
      if (loads.length===3) return late.promise;
      return value.surface ? other.data : subject.data;
    }
    const index = Math.max(0,value);
    return {...(index ? other : subject).projection,index,count:2,jpeg:"synthetic",
      surfaceAvailable:true,surfacePreferred:true};
  }};
  const {change,get,click,canvas,image,win} = await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}});
  click("surface-gaze");
  await tick();
  const first = image();
  canvas.dispatchEvent(new win.KeyboardEvent("keydown",{key:"ArrowLeft"}));
  change("subject","1");
  await until(()=>canvas.width);
  const second = image();
  assert.ok(!first.equals(second),"two distinct subjects");
  assert.equal(get("surface-gaze").getAttribute("aria-pressed"),"true");
  change("subject","0");
  await until(()=>loads.length===3);
  change("subject","1");
  await until(()=>canvas.width);
  late.resolve(subject.data);
  await tick();
  assert.ok(image().equals(second));
  click("surface-gaze");
  await tick();
  const fresh = await singleSAM(t,other);
  assert.ok(image().equals(fresh.image()));
  fresh.click("surface-gaze");
  await tick();
  assert.ok(second.equals(fresh.image()));
  assert.deepEqual(loads,[0,1,0,1]);
});

test("Mac SAM-only keeps the temporary appearance on the same mesh, with no original or editor switch", async t => {
  const {get,viewer,image,click,win,change,messages} = await singleSAM(t,subject);
  const first = image();
  assert.ok(first);
  assert.equal(get("surface-style-tools").hidden,!realStyle);
  if (realStyle) {
    assert.equal(get("surface-face").value,"maid");
    assert.equal(get("surface-hair").value,"short");
  }
  for (const id of ["surface","surface-original","surface-edit","edit","independent","hide-figure","export"]) click(id);
  await tick();
  assert.ok(image().equals(first));
  assert.equal(viewer.snapshot,null);
  assert.ok(!get("export-panel").open && get("editor").hidden);
  if (realStyle) {
    change("surface-face","lady");
    change("surface-hair","twin");
    await tick();
    const chosen = image();
    assert.ok(!chosen.equals(first));
    change("surface-face","bogus");
    await tick();
    assert.equal(get("surface-face").value,"lady");
    assert.equal(get("surface-hair").value,"twin");
    assert.ok(image().equals(chosen));
  }
  assert.deepEqual(messages,[-1,{surface:0}]);
  win.dispatchEvent(new win.Event("pagehide"));
  assert.equal(get("surface-face").options.length,0);
  assert.equal(get("surface-hair").options.length,0);
  assert.deepEqual(messages,[-1,{surface:0},{cancelSurface:true}]);
});

test("Mac SAM-only accepts just the confirmed subject's valid face and hair, then forgets them on a switch", async t => {
  const looks = [{figure:"neutral",face:"girl",hair:"bun"},{figure:"sam",face:"toString",hair:"long"},
    {figure:"sam",face:"lady",hair:"unknown"},undefined];
  const messages = [];
  const posePhotoSAM = {async postMessage(value) {
    messages.push(structuredClone(value));
    if (value.cancelSurface) return true;
    if (value.surface != null) return subject.data;
    const index = Math.max(value,0);
    return {...subject.projection,index,count:looks.length,jpeg:"synthetic",surfaceAvailable:true,
      surfacePreferred:true,look:looks[index]};
  }};
  const {get,canvas,change,viewer} = await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}});
  for (const [i,[face,hair]] of [["girl","bun"],["maid","long"],["lady","short"],["maid","short"]].entries()) {
    if (i) change("subject",String(i));
    await until(()=>!canvas.hidden && canvas.width);
    assert.equal(get("surface-face").value,realStyle ? face : "");
    assert.equal(get("surface-hair").value,realStyle ? hair : "");
    assert.equal(viewer.snapshot,null);
  }
  assert.deepEqual(messages.filter(value=>value.surface!=null).map(value=>value.surface),[0,1,2,3]);
});

test("Mac SAM-only separates appearance from comparison and keeps rotation, zoom, framing and reset on one mesh", async t => {
  const {get,viewer,image,click,canvas,document,messages} = await singleSAM(t,subject);
  assert.ok(get("surface-style-tools").closest("header"));
  assert.equal(get("estimated").textContent,"原片构图");
  assert.match(get("surface-status").textContent,/推测/);
  const first = image();
  document.querySelector('[data-view="left"]').click();
  click("in");
  await tick();
  assert.ok(!first.equals(image()) && viewer.view.zoom>1);
  click("whole-body");
  await tick();
  assert.equal(canvas.style.clipPath,"");
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"true");
  click("overlay");
  assert.ok(!get("overlay-tools").hidden);
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"false");
  click("pair");
  click("reset");
  await tick();
  assert.ok(image().equals(first));
  assert.deepEqual(messages,[-1,{surface:0}]);
});

test("Mac SAM-only clears a failed photo, ignores old image events and never waits for the editor rig", async t => {
  const messages = [];
  const posePhotoSAM = {async postMessage(value) {
    messages.push(structuredClone(value));
    if (value.cancelSurface) return true;
    return value.surface != null ? sample : {...projection(),index:0,count:1,jpeg:"synthetic",
      surfaceAvailable:true,surfacePreferred:true};
  }};
  const {get,win,canvas,click} = await editor(t,win => {
    win.document.documentElement.dataset.editableSam = "required";
    return {webkit:{messageHandlers:{posePhotoSAM}}};
  });
  const previous = get("photo-frame").firstElementChild;
  assert.ok(previous && canvas.width);
  previous.dispatchEvent(new win.Event("error"));
  assert.match(get("surface-status").textContent,/无法显示原片/);
  assert.ok(!canvas.width && !get("photo-frame").childElementCount && !get("surface").hidden);
  assert.deepEqual(messages,[-1,{surface:0},{cancelSurface:true}]);
  click("surface");
  await until(()=>!canvas.hidden && canvas.width);
  previous.dispatchEvent(new win.Event("error"));
  assert.ok(!canvas.hidden && canvas.width && get("surface").hidden);
});

test("Mac SAM-only rolls back a failed look frame and reports a failed redraw instead of silently switching", async t => {
  const {get,image,change,canvas,click} = await singleSAM(t,subject);
  const first = image(), context = canvas.getContext("2d"), draw = context.putImageData;
  function interruptFrame() {
    context.putImageData = () => {
      context.putImageData = draw;
      throw Error("canvas interrupted");
    };
  }
  if (realStyle) {
    interruptFrame();
    change("surface-face","lady");
    await tick();
    await tick();
    assert.equal(get("surface-face").value,"maid");
    assert.ok(image().equals(first));
    assert.match(get("surface-status").textContent,/保留上次造型/);
  }
  interruptFrame();
  click("in");
  await tick();
  await tick();
  assert.ok(!canvas.width && canvas.hidden && !get("surface").hidden);
  assert.match(get("surface-status").textContent,/无法绘制网格/);
  click("surface");
  await until(()=>!canvas.hidden && canvas.width);
  assert.ok(image().equals(first));
});

test("Mac SAM-only distinguishes a failed request from an invalid mesh and cancels pending work on close", async t => {
  const late = Promise.withResolvers();
  let requests = 0, cancels = 0;
  const posePhotoSAM = {async postMessage(value) {
    if (value.cancelSurface) { cancels++; return true; }
    if (value === -1) return {...projection(),index:0,count:1,jpeg:"synthetic",
      surfaceAvailable:true,surfacePreferred:true};
    requests++;
    if (requests === 1) throw Error("授权已变化");
    if (requests === 2) return {...sample,width:120};
    return late.promise;
  }};
  const {get,canvas,image,click,win} = await editor(t,{webkit:{messageHandlers:{posePhotoSAM}}});
  assert.match(get("surface-status").textContent,/网格请求.*重试/);
  assert.doesNotMatch(get("surface-status").textContent,/授权|变化/);
  click("surface");
  await tick();
  assert.match(get("surface-status").textContent,/网格校验失败/);
  click("surface");
  await tick();
  assert.match(get("surface-status").textContent,/正在生成/);
  win.dispatchEvent(new win.Event("pagehide"));
  late.resolve(sample);
  await tick();
  await tick();
  assert.equal(requests,3);
  assert.equal(cancels,3);
  assert.ok(!canvas.width && !image() && !get("photo-frame").childElementCount && get("surface").hidden);
});

test("Mac SAM-only camera controls ignore pending frames and support drag, pinch, wheel and keyboard", async t => {
  const mesh = Promise.withResolvers();
  const {win,get,canvas,viewer,image,click} = await singleSAM(t,{data:mesh.promise});
  const errors = [];
  win.addEventListener("error",e=>errors.push(e.message));
  click("reset");
  click("whole-body");
  assert.ok(canvas.hidden && !image());
  assert.deepEqual(errors,[]);
  mesh.resolve(sample);
  await until(()=>image());
  const first = image();
  const pointer = (action,pointerId,clientX,clientY) => canvas.dispatchEvent(
    new win.PointerEvent("pointer"+action,{pointerId,clientX,clientY}));
  const key = (key,shiftKey=false) => canvas.dispatchEvent(new win.KeyboardEvent("keydown",{key,shiftKey}));
  pointer("down",1,25,80);
  pointer("move",1,65,95);
  assert.ok(viewer.view.yaw<0 && viewer.view.pitch>0);
  pointer("down",2,200,95);
  pointer("move",2,230,95);
  pointer("up",1,65,95);
  pointer("up",2,230,95);
  assert.ok(viewer.view.panX>0 && viewer.view.zoom>1);
  const zoom = viewer.view.zoom;
  canvas.dispatchEvent(new win.WheelEvent("wheel",{deltaY:100}));
  assert.ok(viewer.view.zoom<zoom);
  key("ArrowDown",true);
  assert.ok(viewer.view.panY>0);
  await tick();
  assert.ok(!image().equals(first));
  key("0");
  await tick();
  assert.ok(image().equals(first));
  assert.ok(get("editor").hidden && !viewer.snapshot);
  assert.deepEqual(errors,[]);
});

test("Mac SAM-only shows the verified lens on arrival, adjusts the same mesh, and restores original framing", async t => {
  const {get,win,image,click,viewer,document,messages} = await singleSAM(t,{projection:{...projection(),focal35:62.5}});
  assert.ok(!get("lens-panel").hidden);
  assert.equal(get("lens-reading").textContent,"EXIF 62.5 mm");
  assert.equal(get("lens-reset").textContent,"恢复 EXIF");
  assert.equal(get("estimated").textContent,"原片构图");
  const first = image();
  const slider = get("lens-range");
  assert.ok(!slider.disabled && !slider.closest("[hidden]"));
  assert.deepEqual([slider.min,slider.max],["12","200"]);
  assert.deepEqual([...document.querySelectorAll("[data-focal]")].map(el=>el.dataset.focal),["24","35","50","85","135"]);
  slider.value = "24";
  for (const type of ["input","change"]) slider.dispatchEvent(new win.Event(type,{bubbles:true}));
  await tick();
  assert.equal(viewer.view.focal35,24);
  assert.equal(get("lens-reading").textContent,"手调 24 mm");
  assert.equal(get("estimated").getAttribute("aria-pressed"),"false");
  assert.ok(!first.equals(image()));
  click("lens-reset");
  await tick();
  assert.equal(get("lens-reading").textContent,"EXIF 62.5 mm");
  assert.ok(first.equals(image()));
  document.querySelector('[data-focal="85"]').click();
  assert.equal(viewer.view.focal35,85);
  click("in");
  click("estimated");
  await tick();
  assert.ok(first.equals(image()));
  assert.equal(get("estimated").getAttribute("aria-pressed"),"true");
  assert.deepEqual(messages,[-1,{surface:0}]);
});

test("Mac SAM-only uses the displayed estimate to frame the whole mesh and restore its lens without EXIF", async t => {
  const {get,click,image,document,messages} = await singleSAM(t);
  const mesh = model.prepareSurface(sample,frame);
  t.after(()=>mesh.clear());
  const render = options => Buffer.from(mesh.render({...frame,background:"dark",...options}));
  assert.ok(image().equals(render({})));
  const estimated = render({whole:true,focal35:Math.hypot(36,24)});
  assert.ok(!estimated.equals(render({whole:true})), "the ellipsoid distinguishes the two camera distances");
  click("whole-body");
  await tick();
  assert.equal(get("lens-reading").textContent,"估算 43.27 mm");
  assert.ok(image().equals(estimated), "whole-body rendering must use the lens shown in the controls");
  document.querySelector('[data-focal="135"]').click();
  await tick();
  assert.ok(image().equals(render({whole:true,focal35:135})));
  click("lens-reset");
  await tick();
  assert.ok(image().equals(estimated));
  click("estimated");
  await tick();
  assert.ok(image().equals(render({})));
  assert.deepEqual(messages,[-1,{surface:0}]);
});

test("Mac SAM-only original composition restores the whole photograph after focusing on a person", async t => {
  const {get,click,image,document,messages} = await singleSAM(t);
  const original = image(), picture = get("photo-frame");
  const width = picture.style.width;
  click("focus-subject");
  await tick();
  assert.notEqual(picture.style.width,width);
  assert.ok(!image().equals(original));
  assert.equal(get("estimated").getAttribute("aria-pressed"),"false");
  document.querySelector('[data-focal="24"]').click();
  click("in");
  click("estimated");
  await tick();
  assert.equal(get("focus-subject").getAttribute("aria-pressed"),"false");
  assert.equal(get("estimated").getAttribute("aria-pressed"),"true");
  assert.equal(picture.style.width,width);
  assert.ok(image().equals(original));
  assert.deepEqual(messages,[-1,{surface:0}]);
});

test("Mac SAM-only hides and clears the lens during loading, failure, selection changes and teardown", async t => {
  const first = Promise.withResolvers();
  let second = 0;
  const posePhotoSAM = {async postMessage(value) {
    if (value.cancelSurface) return true;
    if (value.surface===0) return first.promise;
    if (value.surface===1) return ++second===1 ? null : sample;
    return {...projection(),index:Math.max(0,value),count:2,jpeg:"synthetic",
      surfaceAvailable:true,surfacePreferred:true,focal35:value===1 ? 0 : 85};
  }};
  const messageHandlers = {posePhotoSAM};
  const {get,win,image,viewer,click,change,document} = await editor(t,{webkit:{messageHandlers}});
  function noLens() {
    assert.ok(get("lens-panel").hidden);
    assert.ok(!("focal35" in viewer.view));
    assert.doesNotMatch(get("lens-reading").textContent,/EXIF|手调/);
  }
  noLens();
  click("estimated");
  noLens();
  first.resolve(sample);
  await until(()=>image());
  assert.equal(get("lens-reading").textContent,"EXIF 85 mm");
  document.querySelector('[data-focal="35"]').click();
  change("subject","1");
  noLens();
  await until(()=>!get("surface").hidden);
  noLens();
  click("surface");
  await until(()=>!get("lens-panel").hidden);
  assert.equal(get("lens-reading").textContent,"估算 43.27 mm");
  assert.equal(get("lens-reset").textContent,"恢复估算");
  document.querySelector('[data-focal="135"]').click();
  click("lens-reset");
  assert.equal(get("lens-reading").textContent,"估算 43.27 mm");
  document.querySelector('[data-focal="50"]').click();
  delete messageHandlers.posePhotoSAM;
  win.dispatchEvent(new win.Event("pagehide"));
  noLens();
});

test("Mac SAM-only keeps the lens and navigation together through Escape, styling and cropping", async t => {
  const {data,projection} = require("./pose-style-fixture.cjs").stylePair();
  const focal35 = 50;
  for (const p of Object.values(projection.guide)) {
    for (const axis of [0,1]) p[axis]=.5+(p[axis]-.5)*focal35/Math.hypot(36,24);
  }
  const {get,win,image,viewer,click,change,document,messages} = await singleSAM(t,{data,projection:{...projection,focal35}});
  const css = document.createElement("style");
  css.textContent = read("pose.css");
  document.head.append(css);
  win.happyDOM.setViewport({width:680,height:480});
  const first = image();
  assert.equal(get("surface-style-tools").hidden,!realStyle);
  for (const control of document.querySelectorAll("footer button, footer input, footer output")) {
    assert.ok(!control.closest("[hidden]"));
    assert.notEqual(win.getComputedStyle(control).display,"none");
  }
  document.querySelector('[data-focal="24"]').click();
  get("lens-range").dispatchEvent(new win.KeyboardEvent("keydown",{key:"Escape",bubbles:true}));
  assert.ok(!get("lens-panel").hidden);
  click("focus-subject");
  click("overlay");
  click("whole-body");
  if (realStyle) {
    change("surface-hair","twin");
    change("surface-face","lady");
  }
  await tick();
  assert.ok(!first.equals(image()) && viewer.view.focal35===24);
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"true");
  document.querySelector('[data-focal="50"]').click();
  assert.equal(get("lens-reading").textContent,"EXIF 50 mm");
  assert.ok(!("focal35" in viewer.view));
  click("reset");
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"false");
  assert.equal(get("surface-hair").value,realStyle ? "twin" : "");
  assert.equal(get("surface-face").value,realStyle ? "lady" : "");
  assert.equal(viewer.snapshot,null);
  assert.deepEqual(messages,[-1,{surface:0}]);
});

test("editing a temporary preview releases the mesh and keeps the standard pose, draft, edits and latest hair", async t => {
  const {get,click,change,viewer,renderer,requests,saved} = await mac(t,async()=>subject.data,
    [{...subject.projection,surfaceAvailable:true}],undefined,true);
  if (!realStyle) offerStyles(t,renderer);
  click("edit");
  change("hair","waves");
  click("mirror");
  get("pose-name").value = "动作";
  const draft = viewer.snapshot;
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.equal(get("surface-hair").value,"waves");
  assert.equal(viewer.snapshot,null);
  assert.ok(!get("surface-edit").hidden);
  change("surface-hair","none");
  click("surface-edit");
  await tick();
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true}]);
  assert.ok(get("surface-edit").hidden && get("surface-hair").options.length===0);
  assert.ok(!get("editor").hidden && !get("export").disabled);
  assert.equal(get("pose-name").value,"动作");
  assert.equal(viewer.view.figure,"sam");
  assert.equal(viewer.view.hair,"none");
  assert.match(get("surface-status").textContent,/标准 SAM.*网格已清除/);
  assert.deepEqual(viewer.snapshot,draft);
  await get("save-pose").onclick();
  assert.deepEqual(saved[0].snapshot,draft);
  assert.doesNotMatch(JSON.stringify(saved),/vertices|faces|character|jpeg|guide/);
  click("pose-undo");
  assert.ok(!viewer.snapshot.mirrored);
});

test("a Mac preview changes face without another request or save, can be discarded or transferred with hair", async t => {
  const {get,click,change,image,viewer,renderer,requests,saved} = await mac(t,async()=>subject.data,
    [{...subject.projection,surfaceAvailable:true}],undefined,true);
  if (!realStyle) offerStyles(t,renderer);
  const face = get("surface-face");
  assert.ok(face && face.hidden);
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.ok(!face.hidden);
  assert.equal(face.value,"maid");
  assert.deepEqual([...face.options].map(o=>o.value),["maid","lady","girl"]);
  click("in");
  const before = viewer.view;
  change("surface-face","lady");
  change("surface-hair","twin");
  await tick();
  const styled = image();
  assert.deepEqual(viewer.view,before);
  click("surface-original");
  await tick();
  assert.ok(face.hidden && !image().equals(styled));
  click("surface-original");
  await tick();
  assert.ok(!face.hidden && image().equals(styled));
  assert.equal(face.value,"lady");
  assert.deepEqual(requests,[-1,{surface:0}]);
  click("surface");
  assert.equal(viewer.view.face,"maid");
  assert.equal(viewer.view.hair,"short");
  assert.ok(face.hidden && !face.options.length && !face.onchange);
  change("face","girl");
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.equal(face.value,"girl");
  change("surface-face","lady");
  change("surface-hair","twin");
  click("surface-edit");
  assert.equal(viewer.view.face,"lady");
  assert.equal(get("face").value,"lady");
  assert.equal(viewer.view.hair,"twin");
  assert.deepEqual(saved,[]);
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true},{surface:0},{cancelSurface:true}]);
});

test("a failed Mac role update stays visible for retry but never follows another subject or save", async t => {
  const first = {name:"甲",figure:"sam",face:"maid",hair:"bun"};
  const saved = {selected:"甲",looks:[first,{name:"乙",figure:"sam",face:"lady",hair:"none"}]};
  let fail = true;
  const poseLooks = {async postMessage(item) {
    if (!item.looks) return structuredClone(saved);
    if (fail) return false;
    Object.assign(saved,structuredClone(item));
    return true;
  }};
  const people = ["甲","乙"].map(character=>({...subject.projection,character,surfaceAvailable:true}));
  const {get,click,change,viewer} = await mac(t,async()=>subject.data,people,poseLooks,true);
  click("look-toggle");
  change("face","girl");
  change("hair","twin");
  await get("save-look").onclick();
  assert.match(get("look-status").textContent,/无法保存|未保存/);
  assert.equal(viewer.view.face,"girl");
  assert.equal(get("character").value,"甲");
  change("subject","1");
  await tick();
  assert.equal(viewer.view.face,"lady");
  change("subject","0");
  await tick();
  assert.equal(viewer.view.face,"maid");
  assert.equal(viewer.view.hair,"bun");
  fail = false;
  click("look-toggle");
  change("character","乙");
  await tick();
  assert.equal(saved.selected,"乙");
  assert.deepEqual(saved.looks[0],first);
  change("hair","waves");
  await get("save-look").onclick();
  click("delete-look");
  await get("delete-look").onclick();
  assert.deepEqual(saved.looks,[first]);
});

test("Mac subjects inherit only their own selected face and editing uses the accepted preview", async t => {
  const looks = [{name:"甲",figure:"sam",hair:"bun",face:"girl"},{name:"乙",figure:"sam",hair:"waves"}];
  const writes = [];
  const poseLooks = {async postMessage(item) {
    if (item.looks) writes.push(structuredClone(item));
    return {looks,selected:"乙"};
  }};
  const people = ["甲","乙",undefined].map(character=>({...subject.projection,character,surfaceAvailable:true}));
  const {get,click,change,requests,saved,renderer,viewer} = await mac(t,async()=>subject.data,people,poseLooks,true);
  if (!realStyle) offerStyles(t,renderer);
  assert.equal(viewer.view.face,"girl");
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.equal(get("surface-face").value,"girl");
  assert.equal(get("surface-hair").value,"bun");
  change("surface-face","lady");
  await tick();
  get("surface-face").value = "maid"; // A pending control has not changed the rendered layer.
  get("surface-hair").value = "twin";
  click("surface-edit");
  assert.equal(viewer.view.face,"lady");
  assert.equal(viewer.view.hair,"bun");
  for (const [i,hair] of [[1,"waves"],[2,"short"]]) {
    change("subject",String(i));
    await tick();
    assert.equal(viewer.view.face,"maid");
    assert.equal(viewer.view.hair,hair);
    click("surface");
    await until(()=>get("surface").textContent==="退出网格预览");
    assert.equal(get("surface-face").value,"maid");
    change("surface-face","girl");
  }
  assert.deepEqual(requests.filter(v=>v.surface!=null),[{surface:0},{surface:1},{surface:2}]);
  assert.deepEqual(saved,[]);
  assert.deepEqual(writes,[]);
});

test("immediate Mac editing cannot take a pending face and hair whose preview fails to draw", async t => {
  const {get,click,change,requests,renderer,viewer} = await mac(t,async()=>sample,
    [{surfaceAvailable:true}],undefined,true);
  offerStyles(t,renderer,(_,face)=>face==="girl" ? "draw-error" : true);
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  change("surface-face","lady");
  change("surface-hair","bun");
  await tick();
  change("surface-face","girl");
  change("surface-hair","twin");
  click("surface-edit");
  await tick();
  assert.equal(viewer.snapshot,null);
  assert.equal(get("surface-face").value,"lady");
  assert.equal(get("surface-hair").value,"bun");
  assert.match(get("surface-status").textContent,/保留.*造型/);
  click("surface-original");
  await tick();
  click("surface-edit");
  assert.equal(viewer.view.face,"lady");
  assert.equal(viewer.view.hair,"bun");
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true}]);
});

test("Mac keeps the temporary face when the standard editor cannot draw its first frame", async t => {
  const {get,click,change,image,canvas,requests,renderer,viewer} = await mac(t,async()=>subject.data,
    [{...subject.projection,surfaceAvailable:true}],undefined,true);
  if (!realStyle) offerStyles(t,renderer);
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  change("surface-face","lady");
  await tick();
  const before = image();
  const drawing = t.mock.method(canvas.getContext("2d"),"putImageData",()=>{ throw Error("frame failed"); });
  click("surface-edit");
  await tick();
  await tick();
  assert.deepEqual(requests,[-1,{surface:0}]);
  assert.equal(viewer.snapshot,null);
  assert.match(get("surface-status").textContent,/无法.*保留临时网格/);
  assert.ok(!get("surface-face").hidden && image().equals(before));
  drawing.mock.restore();
  click("surface-edit");
  await tick();
  assert.equal(viewer.view.face,"lady");
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true}]);
});

test("a zero-height Mac editor retains the mesh, draft and undo for a later transfer", async t => {
  const {get,click,change,image,canvas,requests,renderer,viewer} = await mac(t,async()=>subject.data,
    [{...subject.projection,surfaceAvailable:true}],undefined,true);
  if (!realStyle) offerStyles(t,renderer);
  click("edit");
  click("mirror");
  get("pose-name").value = "草稿";
  const draft = viewer.snapshot;
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  change("surface-face","lady");
  await tick();
  const before = image();
  const bounds = t.mock.method(canvas,"getBoundingClientRect",()=>({width:320,height:0}));
  click("surface-edit");
  await tick();
  assert.deepEqual(requests,[-1,{surface:0}]);
  assert.equal(viewer.snapshot,null);
  assert.match(get("surface-status").textContent,/保留临时网格/);
  assert.ok(image().equals(before));
  assert.equal(get("surface-face").value,"lady");
  bounds.mock.restore();
  click("surface-edit");
  assert.equal(viewer.view.face,"lady");
  assert.deepEqual(viewer.snapshot,draft);
  assert.equal(get("pose-name").value,"草稿");
  click("pose-undo");
  assert.equal(viewer.snapshot.mirrored,false);
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true}]);
});

test("a rejected or undrawable Mac face retains the last visible styling and the original preview", async t => {
  const {get,click,change,image,requests,renderer,viewer} = await mac(t,async()=>sample,
    [{surfaceAvailable:true}],undefined,true);
  offerStyles(t,renderer,(_,face)=>face==="girl" ? "draw-error" : face!=="lady");
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  change("surface-hair","twin");
  await tick();
  const last = image();
  for (const face of ["lady","girl"]) {
    change("surface-face",face);
    await tick();
    await tick();
    assert.match(get("surface-status").textContent,/保留.*造型/);
    assert.equal(get("surface-face").value,"maid");
    assert.equal(get("surface-hair").value,"twin");
    assert.ok(!get("surface-original").hidden && last.equals(image()));
  }
  click("surface-original");
  await tick();
  assert.ok(!last.equals(image()));
  click("surface-edit");
  assert.equal(viewer.view.face,"maid");
  assert.equal(viewer.view.hair,"twin");
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true}]);
});

test("a mesh without an editable fit stays a temporary photo preview with a clear reason", async t => {
  const {get,click,viewer,requests} = await mac(t,async()=>sample,
    [{...croppedSubject(),surfaceAvailable:true}],undefined,true);
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.ok(get("surface-edit").hidden);
  assert.match(get("surface-status").textContent,/无可靠动作/);
  click("surface-edit");
  assert.equal(viewer.snapshot,null);
  assert.deepEqual(requests,[-1,{surface:0}]);
  click("surface");
  assert.equal(viewer.snapshot,null);
  assert.ok(get("edit").disabled && get("export").disabled);
});

// Rotate the synthetic upper body about the hips in both the image rays
// and the matching mesh, keeping all observations in the frame.
function tiltedSubject(angle) {
  const {data,projection} = require("./pose-style-fixture.cjs").stylePair();
  const {width,height,guide,joints} = projection;
  const rad = angle*Math.PI/180, c = Math.cos(rad), s = Math.sin(rad);
  const rotate = (x,y) => [x*c+(y+.018)*s,(y+.018)*c-x*s-.018];
  const buffer = Buffer.from(data.vertices,"base64");
  const points = new Float32Array(buffer.buffer,buffer.byteOffset,buffer.length/4);
  for (let i=0;i<points.length;i+=3) {
    if (points[i+1]>=.018) continue;
    const [x,y] = rotate(points[i],-points[i+1]);
    points[i] = x;
    points[i+1] = -y;
  }
  data.vertices = buffer.toString("base64");
  for (const [key,[u,v,z]] of Object.entries(guide)) {
    if (!/(nose|Shoulder|Elbow|Wrist)$/.test(key)) continue;
    const [x,y] = rotate((u-.5)*width*z/800,(.5-v)*height*z/800);
    joints[key].x = .5+x*800/width/z;
    joints[key].y = .5-y*800/height/z;
    guide[key] = [joints[key].x,joints[key].y,z];
  }
  return {data,projection};
}

test("Mac opens a verified native mesh even when the standard SAM rig cannot reproduce the lean", {
  skip:!process.env.LUMA_TEST_EDITABLE_SAM
}, async t => {
  const bent = tiltedSubject(88), ordinary = tiltedSubject(45);
  const people = [bent,ordinary].map(({projection})=>({...projection,surfaceAvailable:true,surfacePreferred:true}));
  const {requests,get,click,change,canvas,image,viewer} = await mac(t,
    async i=>[bent,ordinary][i].data,people,undefined,true);
  await tick();
  assert.deepEqual(requests,[-1,{surface:0}]);
  assert.ok(!canvas.hidden && image().some(Boolean));
  assert.match(get("surface-status").textContent,/原片网格.*无可靠动作/);
  assert.doesNotMatch(get("photo-status").textContent,/无法定位/);
  assert.ok(get("surface-edit").hidden && get("edit").disabled && get("export").disabled);
  click("surface");
  assert.ok(canvas.hidden && get("photo-frame").firstElementChild);
  assert.equal(viewer.snapshot,null);
  assert.ok(get("edit").disabled && get("export").disabled && get("independent").disabled);
  assert.ok(get("save-pose").disabled && !get("surface").disabled);
  change("subject","1");
  await tick();
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true},1,{surface:1}]);
  assert.ok(!get("surface-edit").hidden);
  click("surface-edit");
  assert.ok(viewer.snapshot && !get("editor").hidden);
});

test("a failed editable fit never grants Mac permission to generate a mesh or reuse the last one", {
  skip:!process.env.LUMA_TEST_EDITABLE_SAM
}, async t => {
  const {projection} = tiltedSubject(88);
  const {requests,get,click,change,canvas,viewer} = await mac(t,async()=>null,[
    {...projection,surfaceAvailable:true},
    {...projection,surfacePreferred:true,surfaceAvailable:false,surfaceUnavailable:"resources"}
  ],undefined,true);
  assert.deepEqual(requests,[-1]);
  assert.ok(canvas.hidden && get("save-pose").disabled && !get("surface").disabled);
  click("surface");
  await tick();
  assert.match(get("surface-status").textContent,/无法生成网格.*保留原片/);
  assert.equal(viewer.snapshot,null);
  change("subject","1");
  await tick();
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true},1]);
  assert.ok(canvas.hidden && get("surface").hidden && !get("photo-frame").firstElementChild);
  assert.match(get("surface-status").textContent,/资源不可用/);
  assert.match(get("photo-status").textContent,/无法显示此动作/);
  assert.ok(get("edit").disabled && get("export").disabled && get("save-pose").disabled);
});

test("Mac keeps manual generation compatible with an older bridge and preserves the editable pose", async t => {
  const {get,click,requests,saved,image,viewer} = await mac(t);
  assert.deepEqual(requests,[-1]);
  assert.ok(!get("surface").hidden);
  assert.match(get("surface").title,/本机.*整张照片.*仅为选中人物生成网格/);
  click("overlay");
  click("edit");
  click("mirror");
  get("pose-name").value = "草稿";
  const draft = viewer.snapshot;
  await tick();
  const original = image();
  click("surface");
  assert.ok(get("export").disabled && get("edit").disabled);
  await tick();
  await tick();
  assert.deepEqual(requests,[-1,{surface:0}]);
  assert.match(get("surface-status").textContent,/造型不可用，已保留原始 SAM.*全部.*推测/);
  assert.equal(get("surface").textContent,"退出网格预览");
  assert.ok(get("surface-original").hidden && get("surface-hair").hidden);
  assert.equal(get("surface-hair").options.length,0);
  assert.equal(viewer.snapshot,null);
  assert.equal(alpha(image(),307,120),255);
  assert.equal(alpha(image(),312,120),0);
  assert.ok(get("editor").hidden && get("save-pose").disabled && get("independent").disabled);
  click("save-pose");
  click("export");
  assert.deepEqual(saved,[]);
  assert.ok(!get("export-panel").open);
  click("surface");
  await tick();
  assert.deepEqual(requests.at(-1),{cancelSurface:true});
  assert.deepEqual(viewer.snapshot,draft);
  assert.ok(image().equals(original));
  assert.ok(!get("edit").disabled && !get("export").disabled && !get("surface").disabled);
  click("edit");
  assert.equal(get("pose-name").value,"草稿");
  click("pose-undo");
  assert.equal(viewer.snapshot.mirrored,false);
});

test("Mac honors a character's explicit no-hair choice without saving temporary styles or losing the orbit", async t => {
  const storage = [], poseLooks = {async postMessage(message) {
    storage.push(structuredClone(message));
    return {selected:"春",looks:[{name:"春",figure:model.defaultFigure,hair:"none"}]};
  }};
  const {get,click,change,image,requests,viewer,renderer} = await mac(t,async()=>subject.data,[
    {...subject.projection,surfaceAvailable:true,character:"春"},{...subject.projection,surfaceAvailable:true,surfacePreferred:true}
  ],poseLooks);
  if (!realStyle) offerStyles(t,renderer);
  const draft = viewer.snapshot;
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.equal(get("surface-hair").value,"none");
  assert.equal(get("surface-hair").getAttribute("aria-label"),"预览发型");
  assert.match(get("surface-status").textContent,/SAM 造型.*推测.*临时/);
  assert.equal(viewer.snapshot,null);
  assert.ok(get("edit").disabled && get("export").disabled);
  click("whole-body");
  click("in");
  change("surface-hair","twin");
  await tick();
  const styled = image(), view = viewer.view;
  click("surface-original");
  await tick();
  assert.ok(!styled.equals(image()));
  assert.match(get("surface-status").textContent,/原始 SAM/);
  click("surface-original");
  await tick();
  assert.ok(styled.equals(image()));
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"true");
  assert.deepEqual(viewer.view,view);
  assert.equal(get("surface-hair").value,"twin");
  assert.deepEqual(requests,[-1,{surface:0}]);
  click("surface");
  assert.equal(get("hair").value,"none");
  assert.equal(get("surface-hair").options.length,0);
  assert.deepEqual(viewer.snapshot,draft);
  change("subject","1");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.equal(get("surface-hair").value,"short");
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true},1,{surface:1}]);
  assert.deepEqual(storage,[{}]);
});

test("the editor uses the subject's saved hair across temporary figure and character changes", async t => {
  const writes = [], figure = model.originals ? "lady" : "female";
  const looks = [{name:"春",figure,hair:"pony"},{name:"秋",figure,hair:"none"},
    {name:"夏",figure:"neutral",hair:"none"},{name:"冬",figure:"female",hair:"pony"}];
  const poseLooks = {async postMessage(message) {
    if (!message.looks) return {selected:"秋",looks};
    writes.push(structuredClone(message));
    return true;
  }};
  const people = ["春","秋","夏","冬",undefined].map(character=>({...subject.projection,surfaceAvailable:true,character}));
  const {get,click,change,viewer,requests,renderer} = await mac(t,async()=>subject.data,people,poseLooks);
  if (!realStyle) offerStyles(t,renderer);
  async function preview(hair) {
    click("surface");
    await until(()=>get("surface").textContent==="退出网格预览");
    assert.equal(get("surface-hair").value,hair);
    if (hair==="none") assert.equal(get("surface-hair").selectedOptions[0].textContent,"无发");
    change("surface-hair","twin");
    click("surface");
  }
  change("hair","waves");
  const other = model.originals ? "maid" : "neutral";
  change("figure",other);
  await preview("pony");
  assert.equal(viewer.view.figure,other);
  assert.deepEqual(writes,[]);
  click("look-toggle");
  change("character","秋");
  await preview("pony");
  assert.equal(viewer.view.hair,"none");
  for (const [index,hair] of [["1","none"],["2","none"],["3","pony"],["4","short"]]) {
    change("subject",index);
    await tick();
    await preview(hair);
    if (model.originals && index!=="1") {
      assert.equal(viewer.view.figure,model.defaultFigure);
      assert.equal(get("hair").selectedOptions[0].textContent,"原样");
    }
  }
  assert.deepEqual(writes,[{selected:"秋",looks}]);
  assert.deepEqual(requests.filter(x=>x.surface!=null).map(x=>x.surface),[0,0,1,2,3,4]);
});

test("the editor ignores ambiguous, unavailable or unsaved looks when styling the current subject", async t => {
  const figure = model.defaultFigure;
  const looks = [
    {name:"春",figure,hair:"none"},{name:"春",figure,hair:"long"},
    {name:"夏",figure:"retired",hair:"twin"},{name:"秋",figure,hair:"retired"}
  ];
  const poseLooks = {async postMessage(message) {
    return message.looks ? false : {selected:"春",looks};
  }};
  const people = ["春","夏","秋","冬"].map(character=>({...subject.projection,surfaceAvailable:true,character}));
  const {get,click,change,renderer} = await mac(t,async()=>subject.data,people,poseLooks);
  if (!realStyle) offerStyles(t,renderer);
  for (const [index,{character}] of people.entries()) {
    if (index) { change("subject",String(index)); await tick(); }
    if (character==="冬") {
      click("look-toggle");
      change("hair","waves");
      click("save-look");
      await tick();
      assert.match(get("look-status").textContent,/无法保存/);
    }
    click("surface");
    await until(()=>get("surface").textContent==="退出网格预览");
    assert.equal(get("surface-hair").value,"short",character);
    click("surface");
  }
});

test("Mac recovers from a failed style draw and forgets temporary hair between previews of the same subject", async t => {
  const {get,click,change,image,requests,viewer,renderer} = await mac(t);
  offerStyles(t,renderer,hair=>hair==="pony" ? "draw-error" : true);
  change("hair","waves");
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  const picker = get("surface-hair");
  assert.equal(picker.value,"short");
  const lateToggle = get("surface-original").onclick, lateChange = picker.onchange;
  change("surface-hair","pony");
  await tick();
  await tick();
  assert.match(get("surface-status").textContent,/造型不可用.*原始 SAM/);
  assert.ok(!picker.hidden && get("surface-original").hidden);
  assert.equal(alpha(image(),307,120),255);
  change("surface-hair","bun");
  assert.match(get("surface-status").textContent,/SAM 造型/);
  click("surface");
  assert.equal(viewer.view.hair,"waves");
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  lateToggle();
  assert.ok(!picker.hidden);
  assert.equal(picker.value,"short");
  click("surface-original");
  lateChange();
  assert.ok(picker.hidden);
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true},{surface:0}]);
});

test("an explicitly preferred local surface loads once, can be cancelled and never replaces a later subject", async t => {
  const pending = Promise.withResolvers();
  const person = {surfaceAvailable:true,surfacePreferred:true};
  const {requests,click,get,viewer,change,image} = await mac(t,i=>i===0 ? pending.promise : sample,[person,person]);
  assert.deepEqual(requests,[-1,{surface:0}]);
  assert.ok(image().some(Boolean) && get("export").disabled);
  assert.match(get("surface").textContent,/取消生成/);
  click("surface");
  assert.ok(viewer.snapshot && !get("export").disabled);
  change("subject","1");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true},1,{surface:1}]);
  pending.resolve(null);
  await tick();
  assert.match(get("surface-status").textContent,/原始 SAM.*推测/);
  assert.ok(get("surface-original").hidden && get("surface-hair").hidden);
  click("surface");
  await tick();
  assert.equal(requests.length,6);
  assert.ok(viewer.snapshot && !get("export").disabled);
});

test("a failed preferred preview returns to the ordinary pose without retry or extra consent", async t => {
  const {requests,get,viewer} = await mac(t,async()=>null,[{surfaceAvailable:true,surfacePreferred:true}]);
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true}]);
  assert.match(get("surface-status").textContent,/保留素体/);
  assert.ok(viewer.snapshot && !get("export").disabled && !get("surface").disabled);
});

function swipe(win,canvas) {
  for (const [type,x] of [["pointerdown",160],["pointermove",80],["pointerup",80]]) {
    canvas.dispatchEvent(new win.PointerEvent(type,{bubbles:true,button:0,pointerId:7,clientX:x,clientY:100}));
  }
}

test("a mesh can be turned and zoomed over the original, viewed whole and reset to exact alignment", async t => {
  const {win,canvas,document,get,click,image} = await mac(t);
  click("surface");
  click("overlay");
  await tick();
  await tick();
  assert.equal(document.querySelector("main").dataset.comparison,"overlay");
  const aligned = image();
  assert.ok(canvas.style.clipPath && get("estimated").getAttribute("aria-pressed")==="true");
  swipe(win,canvas);
  await tick();
  assert.ok(!image().equals(aligned));
  click("reset");
  await tick();
  assert.ok(image().equals(aligned));
  click("out");
  await tick();
  assert.equal(alpha(image(),300,120),0);
  click("whole-body");
  await tick();
  assert.equal(canvas.style.clipPath,"");
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"true");
  click("overlay");
  await tick();
  assert.ok(image().equals(aligned));
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"false");
});

test("the compact Mac controls stay together at a fixed width when comparing original and styled SAM", async t => {
  const {win,get,document,click,renderer} = await mac(t);
  offerStyles(t,renderer);
  win.happyDOM.setViewport({width:320,height:568});
  const style = document.createElement("style");
  style.textContent = read("pose.css");
  document.head.append(style);
  const group = get("surface-original").closest('[role="group"]');
  assert.ok(group && group.hidden && group.contains(get("surface-hair")));
  click("surface");
  await until(()=>!group.hidden);
  const width = () => win.getComputedStyle(group).width;
  const styled = width();
  assert.ok(styled && styled!=="auto");
  click("surface-original");
  assert.equal(width(),styled);
  assert.ok(get("surface-hair").hidden);
  click("surface");
  assert.ok(group.hidden);
});

test("a narrow portrait comparison stacks the photo above the figure only when it fits better", async t => {
  const {win,canvas,document,get,click} = await mac(t);
  const style = document.createElement("style");
  style.textContent = read("pose.css");
  document.head.append(style);
  const main = document.querySelector("main"), photo = get("photo-frame");
  let width = 390, height = 569;
  Object.defineProperties(main,{clientWidth:{get:()=>width},clientHeight:{get:()=>height}});
  click("pair");
  assert.equal(win.getComputedStyle(canvas).width,"100%");
  assert.equal(win.getComputedStyle(canvas).height,"50%");
  assert.equal(win.getComputedStyle(photo).top,"25%");
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.equal(win.getComputedStyle(canvas).height,"50%");
  click("overlay");
  assert.equal(win.getComputedStyle(canvas).height,"100%");
  assert.equal(win.getComputedStyle(photo).top,"50%");
  click("pair");
  click("hide-figure");
  assert.equal(win.getComputedStyle(photo).top,"50%");
  width = 844;
  height = 240;
  click("hide-figure");
  assert.equal(win.getComputedStyle(canvas).width,"50%");
  assert.equal(win.getComputedStyle(photo).left,"25%");
});

test("leaving the mesh restores whole-body framing, focus and the edited pose even in a collapsed viewport", async t => {
  const {win,canvas,document,get,click,viewer} = await mac(t);
  click("edit");
  click("mirror");
  click("focus-subject");
  click("whole-body");
  click("in");
  click("pan");
  swipe(win,canvas);
  await tick();
  const draft = viewer.snapshot, view = viewer.view, zoom = get("zoom").textContent;
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  click("overlay");
  click("focus-subject");
  click("reset");
  click("hide-figure");
  canvas.getBoundingClientRect = () => ({width:0,height:0});
  click("surface");
  assert.equal(document.querySelector("main").dataset.comparison,"pair");
  assert.equal(get("pair").getAttribute("aria-pressed"),"true");
  assert.equal(get("overlay").getAttribute("aria-pressed"),"false");
  assert.ok(get("overlay-tools").hidden && !canvas.hidden);
  assert.equal(canvas.width,0);
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"true");
  assert.equal(get("estimated").getAttribute("aria-pressed"),"false");
  assert.equal(get("focus-subject").getAttribute("aria-pressed"),"true");
  assert.equal(get("focus-subject").textContent,"查看全图");
  assert.equal(get("pan").getAttribute("aria-pressed"),"true");
  assert.equal(get("zoom").textContent,zoom);
  assert.deepEqual(viewer.view,view);
  assert.deepEqual(viewer.snapshot,draft);
});

test("the background chosen during preview also applies to the restored pose and export view", async t => {
  const {get,click,change,viewer} = await mac(t);
  const original = viewer.view;
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  change("background","light");
  click("surface");
  assert.equal(get("background").value,"light");
  assert.equal(viewer.view.background,"light");
  assert.deepEqual({...viewer.view},{...original,background:"light"});
});

test("Mac cancellation, changing subjects and closing discard pending replies even when a new preview has started", async t => {
  const pending = [];
  const {win,get,change,click,viewer,requests,canvas} = await mac(t,() => {
    const next = Promise.withResolvers();
    pending.push(next);
    return next.promise;
  },[{surfaceAvailable:true},{surfaceAvailable:true}]);
  click("surface");
  assert.match(get("surface").textContent,/取消/);
  click("surface");
  assert.ok(viewer.snapshot);
  click("surface");
  change("subject","1");
  await tick();
  click("surface");
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true},{surface:0},{cancelSurface:true},1,{surface:1}]);
  pending[0].resolve(sample);
  pending[1].resolve(null);
  await tick();
  assert.match(get("surface").textContent,/取消/);
  win.dispatchEvent(new win.Event("pagehide"));
  assert.deepEqual(requests.at(-1),{cancelSurface:true});
  pending[2].resolve(sample);
  await tick();
  await tick();
  assert.equal(canvas.width,0);
  assert.equal(viewer.snapshot,null);
  assert.ok(get("surface").hidden && !get("photo-frame").firstElementChild);
});

test("Mac reports a missing SAM guide for the first person in a group without choosing another", async t => {
  const {get,click,viewer,requests} = await mac(t,undefined,[
    {guide:null,surfaceUnavailable:"guide"},{surfaceAvailable:true,surfacePreferred:true}
  ]);
  assert.match(get("surface-status").textContent,/原生网格生成失败.*三维引导/);
  assert.ok(!get("comparison").hidden && get("surface").hidden);
  assert.ok(viewer.snapshot && !get("edit").disabled);
  click("independent");
  assert.equal(get("surface-status").textContent,"");
  assert.deepEqual(requests,[-1,-2]);
});

test("Mac reports unavailable mesh resources for the chosen subject even if the ordinary pose cannot fit", async t => {
  const missing = {surfaceUnavailable:"resources"};
  const {get,change,viewer,requests} = await mac(t,undefined,[
    missing,{guide:null},{...croppedSubject(),...missing},{surfaceAvailable:true,surfacePreferred:true}
  ]);
  assert.match(get("surface-status").textContent,/原生网格生成失败.*本机网格资源不可用/);
  assert.deepEqual(requests,[-1]);
  change("subject","1");
  await tick();
  assert.equal(get("surface-status").textContent,"");
  for (const index of ["0","2"]) {
    change("subject",index);
    await tick();
    assert.match(get("surface-status").textContent,/原生网格生成失败.*本机网格资源不可用/);
    assert.ok(get("surface").hidden && !get("subject").disabled);
    assert.equal(Boolean(viewer.snapshot),index==="0");
  }
  change("subject","3");
  assert.equal(get("surface-status").textContent,"");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.doesNotMatch(get("surface-status").textContent,/失败/);
  assert.deepEqual(requests,[-1,1,0,2,3,{surface:3}]);
});

test("a verified guide can preview even without an OBJ fit, but neither a missing guide nor a missing local asset can", async t => {
  const {get,change,click,viewer,requests,image,canvas} = await mac(t,async()=>sample,
    [{surfaceAvailable:true,...croppedSubject()},{surfaceAvailable:true,guide:null},{surfaceAvailable:false}]);
  assert.ok(get("photo-frame").firstElementChild && canvas.hidden);
  assert.ok(!get("surface").hidden && !get("surface").disabled);
  assert.ok(!viewer.snapshot && get("export").disabled);
  click("surface");
  await tick();
  await tick();
  assert.ok(!canvas.hidden && image().some(Boolean));
  assert.equal(get("surface").textContent,"退出网格预览");
  assert.match(get("surface").title,/恢复原片/);
  click("surface");
  assert.ok(canvas.hidden && !viewer.snapshot);
  for (const index of ["1","2"]) {
    change("subject",index);
    await tick();
    assert.ok(get("surface").hidden);
    click("surface");
    assert.ok(viewer.snapshot && !get("export").disabled);
  }
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true},1,2]);
});

const choices = [{number:1,choice:"b".repeat(64)},{number:3,choice:"c".repeat(64)}];
const binding = "a".repeat(64), revision = "51";
function service(reply, photo=projection(), windows) {
  const requests = [];
  async function fetch(url,options) {
    const body = options.body && JSON.parse(options.body);
    if (url === "/api/selection" && body.active === true && Object.keys(body).length === 1)
      return Response.json({state:"ok", remaining:120});
    requests.push({url,options,body});
    if (url === "/api/pose-surface") return reply(body,options);
    if (url === "/api/poses" && !body) return Response.json({poses:[]});
    if (url === "/api/analysis") return Response.json(windows ? windows.status(body) :
      {state:"ok",eligible:1,completed:1,profile:"pose/v4"});
    if (url.startsWith("/api/people/")) return Response.json({people:[],cos:[],...windows?.saved,detected:windows?.choices || choices,
      poseProfile:windows?.poseProfile,
      policy:await windows?.peoplePolicy});
    if (url !== "/api/pose-comparison") throw Error("unexpected request");
    if (!body.choice) return new Response(null,{status:204});
    const form = new FormData();
    const person = Array.isArray(photo) ? photo[choices.findIndex(row=>row.choice===body.choice)] : photo;
    form.append("projection",JSON.stringify(person));
    if (!person.photoUnavailable) form.append("photo",new Blob(["synthetic"],{type:"image/jpeg"}),"frame.jpg");
    return new Response(form,{headers:{"X-Luma-Binding":binding}});
  }
  return {requests,fetch,surfaces:()=>requests.filter(r=>r.url==="/api/pose-surface")};
}
async function until(ready) {
  for (let i=0; i<100; i++) {
    if (ready()) return;
    await tick();
  }
  assert.fail("no UI response");
}
function verifyPost({options,body},index) {
  assert.deepEqual(body,{revision,binding,choice:choices[index].choice});
  assert.equal(options.method,"POST");
  assert.equal(options.cache,"no-store");
  assert.equal(options.redirect,"error");
  assert.equal(options.headers["Content-Type"],"application/json");
  assert.ok(options.signal);
}
async function webEditor(t,reply,photo,menu={revision,choices,index:1},editable=false,ready) {
  const io = service(reply,photo);
  const page = await editor(t,win => {
    const location = new URL("https://luma.invalid/static/pose.html#compare");
    win.happyDOM.setURL(location.href);
    // The gallery and its child window can share the canvas prototype in
    // happy-dom. Keep both 2D methods available while the gallery redraws.
    win.HTMLCanvasElement.prototype.getContext = () => ({drawImage(){},putImageData(){}});
    const gallery = {location,postMessage(message,origin) {
      if (message==="luma-editor-ready") return ready?.();
      assert.equal(message,"luma-comparison");
      win.dispatchEvent(new win.MessageEvent("message",{source:gallery,origin,data:menu}));
    }};
    Object.defineProperty(win,"opener",{value:gallery,writable:true});
    return {location,fetch:io.fetch,createImageBitmap:async()=>({...frame,...photo,close(){}}),
      addEventListener:win.addEventListener.bind(win),removeEventListener:win.removeEventListener.bind(win),
      setTimeout:win.setTimeout.bind(win),clearTimeout:win.clearTimeout.bind(win)};
  },editable);
  await until(()=>page.get("photo-frame").firstElementChild);
  t.after(()=>page.win.dispatchEvent(new page.win.Event("pagehide")));
  return {...page,...io};
}

test("the Web editor uses only the handed-off choice and binding and verifies again before displaying", async t => {
  const {get,click,surfaces,requests,win,canvas,viewer,renderer} = await webEditor(t,()=>Response.json(subject.data),
    {...subject.projection,surfacePreferred:true,surfaceAvailable:true});
  if (!realStyle) offerStyles(t,renderer);
  assert.equal(surfaces().length,0);
  assert.match(get("surface").textContent,/用 Windows 生成原生网格.*发送整图/);
  assert.match(get("surface").title,/Windows.*整张原片.*同框人物.*仅为选中人物生成网格/);
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  verifyPost(surfaces()[0],1);
  assert.deepEqual(requests.at(-1).body,{revision,binding});
  assert.equal(requests.at(-1).url,"/api/pose-comparison");
  assert.equal(viewer.snapshot,null);
  assert.ok(get("export").disabled);
  assert.ok(!get("surface-hair").hidden);
  click("surface-original");
  assert.equal(surfaces().length,1);
  win.dispatchEvent(new win.Event("offline"));
  assert.equal(canvas.width,0);
  assert.equal(get("surface-hair").options.length,0);
  assert.ok(get("surface-original").hidden && get("surface-hair").hidden);
  assert.ok(get("surface").hidden && !get("stop-comparison").hidden);
  assert.ok(!get("photo-frame").firstElementChild);
});

test("the same-origin v4 handoff explains missing guidance when switching people without transferring consent", async t => {
  const photo = projection(), menu = {revision,choices,index:0,isSamV4:true};
  const {get,click,change,surfaces} = await webEditor(t,()=>Response.json(sample),photo,menu);
  assert.ok(!get("surface").hidden);
  const guide = photo.guide;
  delete photo.guide;
  change("subject","1");
  await until(()=>!get("subject").disabled);
  assert.ok(get("surface").hidden && get("photo-frame").firstElementChild);
  assert.match(get("surface-status").textContent,/原生网格生成失败.*缺少此人的三维引导/);
  photo.guide = guide;
  change("subject","0");
  await until(()=>!get("surface").hidden);
  assert.equal(get("surface-status").textContent,"");
  assert.equal(surfaces().length,0);
  click("surface");
  verifyPost(surfaces()[0],0);
});

test("legacy Web handoffs without a version do not imply a SAM failure", async t => {
  const {get,surfaces} = await webEditor(t,undefined,{...projection(),guide:null});
  assert.ok(get("surface").hidden);
  assert.equal(get("surface-status").textContent,"");
  assert.equal(surfaces().length,0);
});

test("an annotation handoff uses the chosen projection to explain a missing v4 guide", async t => {
  const photo = projection();
  const {get,change,surfaces} = await webEditor(t,undefined,photo);
  assert.ok(!get("surface").hidden);
  delete photo.guide;
  photo.surfaceUnavailable = "guide";
  change("subject","0");
  await until(()=>!get("subject").disabled);
  assert.match(get("surface-status").textContent,/原生网格生成失败.*缺少此人的三维引导/);
  assert.ok(get("surface").hidden && get("photo-frame").firstElementChild);
  assert.equal(surfaces().length,0);
});

test("Web distinguishes a worker input or inference failure from an unavailable node", async t => {
  let reason;
  const {get,click,viewer} = await webEditor(t,()=>new Response(null,{
    status:503,headers:{"X-Luma-Surface-Error":reason}
  }));
  const original = viewer.snapshot;
  for (const [code,detail] of [["decode",/解码/],["digest",/校验/],["size",/过大/],["encode",/生成失败/],
                                ["private error",/没有可用的 Windows 节点/]]) {
    reason = code;
    click("surface");
    await until(()=>!get("export").disabled);
    assert.match(get("surface-status").textContent,detail);
    assert.deepEqual(viewer.snapshot,original);
  }
});

test("Web can retry cancelled, unavailable and timed-out meshes; expired authorization clears the comparison", async t => {
  let result = Promise.withResolvers();
  const {win,get,click,surfaces,viewer,canvas} = await webEditor(t,()=>result.promise);
  const original = viewer.snapshot;
  click("surface");
  click("surface");
  assert.ok(surfaces()[0].options.signal.aborted);
  result.resolve(Response.json(sample));
  await tick();
  assert.deepEqual(viewer.snapshot,original);
  for (const [status,pattern] of [[422,/匹配/],[503,/Windows 节点/],[504,/超时/]]) {
    result = Promise.withResolvers();
    click("surface");
    result.resolve(new Response(null,{status}));
    await until(()=>pattern.test(get("surface-status").textContent));
    assert.deepEqual(viewer.snapshot,original);
    assert.ok(!get("export").disabled && get("photo-frame").firstElementChild);
  }
  let timeout;
  const set = win.setTimeout.bind(win);
  win.setTimeout = (fn,ms,...args) => {
    if (ms===125000) timeout = fn;
    return set(fn,ms,...args);
  };
  result = Promise.withResolvers();
  click("surface");
  timeout();
  assert.ok(surfaces().at(-1).options.signal.aborted);
  assert.match(get("surface-status").textContent,/超时/);
  click("surface");
  result.resolve(new Response(null,{status:409}));
  await until(()=>!get("stop-comparison").hidden);
  assert.ok(!get("photo-frame").firstElementChild && !viewer.snapshot);
  assert.equal(canvas.width,0);
});

async function gallery(t,reply=()=>Response.json(sample),photo,windows,renderer=model) {
  const io = service(reply,photo,windows);
  const win = new Window({url:"https://luma.invalid/",settings:{
    disableJavaScriptFileLoading:true,disableCSSFileLoading:true,handleDisabledFileLoadingAsSuccess:true
  }});
  global.document = win.document;
  win.WebSocket = undefined;
  const {IDBFactory} = require("fake-indexeddb");
  global.indexedDB = new IDBFactory();
  global.PoseModel = renderer;
  document.write(read("index.html"));
  const get = id => document.getElementById("white-"+id);
  const select = index => get("choices").children[index].click();
  const items = ["A.JPG","B.JPG"].map((name,i)=>({
    name,revision:String(51+i),rating:{stars:0,base:[]},files:[],photo:Buffer.alloc(32,i).toString("base64")
  }));
  let pixels;
  win.HTMLCanvasElement.prototype.getContext = () => ({
    drawImage(){},putImageData(image){ pixels = Buffer.from(image.data); }
  });
  win.HTMLCanvasElement.prototype.getBoundingClientRect = () => ({...frame,x:0,y:0});
  win.createImageBitmap = async blob=>{
    if (!blob) throw Error("no image");
    // All choices refer to the same upright photograph.
    return {...frame,...(Array.isArray(photo) ? photo[0] : photo),close(){}};
  };
  win.requestAnimationFrame = setImmediate;
  win.cancelAnimationFrame = clearImmediate;
  if (windows) {
    const wait = win.setTimeout.bind(win);
    win.setTimeout = (fn,ms,...args) => ms===1200 ? setImmediate(fn,...args) : wait(fn,ms,...args);
  }
  const prior = global.fetch;
  global.fetch = (url,options) => url.startsWith("/api/photos") ?
    Response.json({count:items.length,items,online:true}) : io.fetch(url,options);
  t.after(async()=>{
    win.dispatchEvent(new win.Event("pagehide"));
    await win.happyDOM.close();
    global.fetch = prior;
    delete global.document;
    delete global.indexedDB;
    delete global.PoseModel;
  });
  await import("./web/gallery.js?surface="+crypto.randomUUID());
  await until(()=>document.querySelector("#frames button"));
  document.querySelector("#frames button").click();
  document.getElementById("white").click();
  await until(()=>!get("preview").hidden || !get("surface").hidden || !get("enqueue3d").hidden ||
    get("choices").children.length > 1 || /失败|无法定位|授权或画面/.test(get("status").textContent));
  return {...io,win,get,select,click:id=>get(id).click(),image:()=>pixels};
}

const samProfile = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4";
function windowsAnalysis(count=1,overrides={},submission={queued3d:true}) {
  let submitted = false;
  return {choices:choices.slice(0,count),peoplePolicy:"7",poseProfile:samProfile,status({action}) {
    const base = {state:"ok",eligible:1,profile:"pose/v1",policy:"7"};
    if (action==="start3d") {
      submitted = true;
      return {...base,completed:0,missing:0,waiting:1,pose3d:{state:"waiting",online:true},...submission};
    }
    return {...base,...submitted ?
      {completed:1,missing:0,pose3d:{state:"completed",online:true},...overrides} :
      {completed:0,missing:1,canStart3d:true}};
  }};
}

const macWorker = "11111111-1111-4111-8111-111111111111";
const gpuWorker = "22222222-2222-4222-8222-222222222222";
function samDispatch(count=1,change={}) {
  let request;
  return {
    choices:choices.slice(0,count),peoplePolicy:"7",poseProfile:samProfile,
    status(body) {
      if (body.action!=="status") request=body;
      const state = !request ? "missing" : body===request ? "waiting" : "completed";
      const task = {revision,state,target:request?.target ?? null,device:state==="completed" ? request.target || macWorker : null};
      return {state:"ok",eligible:1,profile:"pose/Vision-body1-sRGB2560-v1",policy:"7",
        completed:+(state==="completed"),missing:+!request,dispatchProfile:samProfile,
        dispatchNodes:[
          {id:macWorker,name:"书房 Mac",backend:"mac",online:true,compatible:true,surface:true},
          {id:gpuWorker,name:"工作站",backend:"cuda",online:true,compatible:true,surface:true}
        ],
        tasks:[task], ...(request ? {pose3d:{state,online:true}} : {canStart3d:true}),
        ...(state==="waiting" ? {queued3d:true} : state==="completed" ? change : {})};
    }
  };
}
for (const target of [macWorker,null]) {
  test("one approved photo routes both v4 and its new single-person mesh · "+(target?"Mac":"automatic"), async t => {
    const {win,get,click,requests,surfaces}=await gallery(t,undefined,{...projection(),surfaceCached:false},samDispatch());
    assert.ok(!get("routing").hidden);
    if (target) {
      get("target").value=target;
      get("target").dispatchEvent(new win.Event("change"));
    }
    click("enqueue3d");
    assert.match(get("3d-scope").textContent,target?/指定.*书房 Mac.*整张原片/:/自动.*整张原片/);
    assert.ok(get("target").disabled);
    click("submit3d");
    await until(()=>!get("preview").hidden);
    assert.deepEqual(requests.filter(r=>r.url==="/api/analysis").map(r=>r.body),[
      {action:"status",module:"pose",revisions:[revision]},
      {action:"start3d",module:"pose",revisions:[revision],profile:"pose/Vision-body1-sRGB2560-v1",policy:"7",target},
      {action:"status",module:"pose",revisions:[revision]}
    ]);
    assert.deepEqual(surfaces().map(s=>s.body),[{revision,binding,choice:choices[0].choice,target}]);
    assert.ok(get("routing").hidden);
  });
}

test("a changed SAM assignment cancels automatic mesh transfer until the recipient is explicitly confirmed", async t => {
  const flow = samDispatch(1,{tasks:[{revision,state:"completed",target:gpuWorker,device:gpuWorker}]});
  const {win,get,click,surfaces} = await gallery(t,undefined,{...projection(),surfaceCached:false},flow);
  get("target").value=macWorker;
  click("enqueue3d");
  click("submit3d");
  await until(()=>!get("surface").hidden || !get("preview").hidden);
  assert.equal(surfaces().length,0);
  assert.equal(get("target").value,gpuWorker);
  assert.match(get("status").textContent,/工作站.*整张原片.*同框/);
  get("target").value=macWorker;
  get("target").dispatchEvent(new win.Event("change"));
  assert.match(get("status").textContent,/书房 Mac.*整张原片/);
  click("surface");
  await until(()=>!get("preview").hidden);
  assert.deepEqual(surfaces().map(s=>s.body),[{revision,binding,choice:choices[0].choice,target:macWorker}]);
});

test("missing meshes for different people require separate consent and a cached mesh never includes a target", async t => {
  const flow=samDispatch(2);
  flow.status({action:"start3d",target:macWorker});
  const photo={...projection(),surfaceCached:false};
  const {win,get,click,select,surfaces}=await gallery(t,undefined,photo,flow);
  select(0);
  await until(()=>!get("surface").hidden);
  assert.equal(get("target").value,macWorker);
  get("target").value=gpuWorker;
  get("target").dispatchEvent(new win.Event("change"));
  select(1);
  await until(()=>!get("surface").hidden);
  assert.equal(surfaces().length,0);
  assert.equal(get("target").value,macWorker);
  get("target").value="";
  get("target").dispatchEvent(new win.Event("change"));
  click("surface");
  await until(()=>!get("preview").hidden);
  photo.surfaceCached=true;
  select(0);
  await until(()=>!get("preview").hidden);
  assert.ok(get("routing").hidden);
  assert.deepEqual(surfaces().map(s=>s.body),[
    {revision,binding,choice:choices[1].choice,target:null},
    {revision,binding,choice:choices[0].choice,cachedOnly:true}
  ]);
});

test("a paused named node never silently redirects mesh generation to another computer", async t => {
  const flow = samDispatch(1,{dispatchNodes:[
    {id:macWorker,name:"书房 Mac",online:true,compatible:true,pressure:"editing",surface:true},
    {id:gpuWorker,name:"工作站",online:true,compatible:true,surface:true}
  ]});
  flow.status({action:"start3d",target:macWorker});
  const {get,click,surfaces}=await gallery(t,undefined,{...projection(),surfaceCached:false},flow);
  assert.ok(get("surface").disabled);
  assert.match(get("status").textContent,/指定.*重新选择/);
  click("surface");
  assert.equal(surfaces().length,0);
});

test("a saved SAM mesh opens inline with the verified binding and no Windows permission", async t => {
  const flow = windowsAnalysis(1,{pose3d:{state:"completed",online:false}});
  flow.status({action:"start3d"});
  const {get,surfaces,requests,image} = await gallery(t,undefined,{...projection(),surfaceCached:true},flow);
  assert.deepEqual(surfaces().map(r=>r.body),[{revision,binding,choice:choices[0].choice,cachedOnly:true}]);
  assert.equal(surfaces()[0].options.cache,"no-store");
  assert.deepEqual(requests.at(-1).body,{revision,binding});
  assert.ok(image().some(Boolean));
  assert.ok(get("surface").hidden && get("enqueue3d").hidden);
  assert.ok(!get("surface-tools").hidden);
  assert.ok(!get("open") && !get("estimate") && !get("surface-original"));
});

test("a synced RAW-only mesh needs no decoded photograph, overlay or Windows node", async t => {
  const flow = windowsAnalysis(1,{unsupported:1,pose3d:{state:"completed",online:false}});
  flow.status({action:"start3d"});
  const {get,surfaces,image} = await gallery(t,undefined,{...projection(),photoUnavailable:true,surfaceCached:true},flow);
  assert.ok(get("photo").hidden && get("overlay").hidden && get("pair").hidden);
  assert.match(get("surface-status").textContent,/原片/);
  assert.ok(image().some(Boolean));
  assert.deepEqual(surfaces().map(r=>r.body),[{revision,binding,choice:choices[0].choice,cachedOnly:true}]);
});

test("a group waits for a choice, discards a delayed mesh on switch, and clears its photo on close", async t => {
  const flow = windowsAnalysis(2,{pose3d:{state:"completed",online:false}});
  flow.status({action:"start3d"});
  const late = Promise.withResolvers();
  const {get,requests,surfaces,select,click,image} = await gallery(t,body=>body.choice===choices[0].choice ?
    late.promise : Response.json(sample),{...projection(),surfaceCached:true},flow);
  assert.ok(!requests.some(r=>r.body?.choice));
  assert.match(get("status").textContent,/请选择人物/);
  assert.ok(get("preview").hidden);
  select(0);
  await until(()=>surfaces().length===1);
  select(1);
  assert.ok(surfaces()[0].options.signal.aborted);
  await until(()=>!get("preview").hidden);
  assert.deepEqual(surfaces().map(r=>r.body),choices.map(({choice})=>({choice,revision,binding,cachedOnly:true})));
  const shown = image();
  late.resolve(Response.json({}));
  await tick();
  assert.equal(image(),shown);
  assert.equal(get("choices").children[1].getAttribute("aria-pressed"),"true");
  click("close");
  assert.equal(get("figure").width,0);
  assert.equal(get("photo").width,0);
  assert.ok(get("surface").hidden && get("preview").hidden);
});

for (const [version,poseProfile] of [
  ["v1","pose/Vision-body1-sRGB2560-v1"],
  ["v2","pose/Vision-body1-padded-sRGB2560-v2"],
  ["v3","pose/YOLOX-tiny-RTMPose-m-RGB2560-v3"],
  ["empty v4",samProfile]
]) test("a completed Windows job never substitutes a subject or resends the photo · "+version, async t => {
  const flow = {...windowsAnalysis(poseProfile===samProfile ? 0 : 1),poseProfile};
  const {get,click,requests} = await gallery(t,undefined,{...projection(),guide:undefined},flow);
  click("enqueue3d");
  click("submit3d");
  await until(()=>get("status").textContent.includes("失败"));
  assert.match(get("status").textContent,/三维分析失败.*未检出可用/);
  assert.equal(get("3d-status").textContent,"");
  assert.ok(get("preview").hidden && !get("open") && !get("choices").children.length);
  assert.ok(!get("enqueue") && get("enqueue3d").hidden);
  assert.deepEqual(requests.map(r=>r.body?.action || r.url),["status","start3d","status","/api/people/51?pose=1"]);
});

for (const saved of [true,false]) test("an unversioned menu cannot stand in for a SAM result · saved="+saved, async t => {
  const flow = {...windowsAnalysis(),poseProfile:undefined};
  if (saved) flow.status({action:"start3d"});
  const {get,click,requests} = await gallery(t,undefined,projection(),flow);
  if (!saved) {
    click("enqueue3d");
    click("submit3d");
    await until(()=>get("status").textContent.includes("失败"));
  }
  assert.match(get("status").textContent,/三维分析失败.*核对结果版本/);
  assert.ok(get("preview").hidden && !get("open") && !get("choices").children.length);
  assert.deepEqual(requests.map(r=>r.body?.action || r.url),["status",...saved?[]:["start3d","status"],"/api/people/51?pose=1"]);
});

for (const blocked of [{held:1},{schedule:{paused:true}},{pose3d:{state:"completed",online:false}}]) {
  test("a missing mesh never offers generation when unavailable · "+JSON.stringify(blocked), async t => {
    const flow = windowsAnalysis(1,blocked);
    flow.status({action:"start3d"});
    const {get,surfaces} = await gallery(t,undefined,{...projection(),surfaceCached:false},flow);
    assert.ok(get("surface").hidden && get("preview").hidden);
    assert.match(get("status").textContent,/失败.*(暂停|Windows)/);
    assert.equal(surfaces().length,0);
  });
}

for (const reason of ["guide","mac"]) test("a missing "+reason+" surface never sends the selected subject to Windows", async t => {
  const flow = windowsAnalysis(2);
  const photo = {...projection(),surfaceCached:false,surfaceUnavailable:reason};
  if (reason==="guide") delete photo.guide;
  const {get,click,select,requests,surfaces,image} = await gallery(t,undefined,photo,flow);
  click("enqueue3d");
  click("submit3d");
  await until(()=>get("choices").children.length===2);
  select(0);
  await until(()=>get("status").textContent.includes("失败"));
  assert.match(get("status").textContent,reason==="guide" ? /三维引导/ : /Mac/);
  assert.ok(!image() && get("preview").hidden && get("surface").hidden);
  assert.deepEqual(requests.filter(r=>r.body?.choice).map(r=>r.body.choice),[choices[0].choice]);
  delete photo.surfaceUnavailable;
  photo.guide = projection().guide;
  photo.surfaceCached = true;
  select(1);
  await until(()=>!get("preview").hidden);
  assert.deepEqual(surfaces().map(r=>r.body),[{choice:choices[1].choice,binding,revision,cachedOnly:true}]);
});

test("a gallery requiring the new resources reports a stale renderer instead of showing the old body", async t => {
  const {win,get,click,surfaces} = await gallery(t,undefined,projection(),windowsAnalysis());
  win.document.documentElement.dataset.editableSam = "required";
  click("enqueue3d");
  click("submit3d");
  await until(()=>!get("preview").hidden || get("status").textContent.includes("资源"));
  assert.ok(get("preview").hidden && !get("open"));
  assert.match(get("status").textContent,/SAM.*资源/);
  assert.equal(surfaces().length,0);
});

test("the same mesh defaults to Maid, keeps the subject's saved hair, and forgets temporary changes on switch", async t => {
  const flow = {...windowsAnalysis(2),saved:{
    people:[{id:"a",person:{role:"primary",cos:{character:"x"}}}],
    cos:[{id:"x",type:"角色",name:"春"}],comparison:{a:choices[0].choice}
  }};
  flow.status({action:"start3d"});
  if (!realStyle) offerStyles(t,model);
  const {win,get,click,select,surfaces,image} = await gallery(t,()=>Response.json(subject.data),
    {...subject.projection,surfaceCached:true},flow);
  const key = "luma2.poseLooks.v1";
  const saved = JSON.stringify({selected:"春",looks:[{name:"春",figure:"neutral",hair:"pony"}]});
  win.localStorage.setItem(key,saved);
  const change = (picker,value) => {
    picker.value = value;
    picker.dispatchEvent(new win.Event("change"));
  };
  select(0);
  await until(()=>!get("preview").hidden);
  const hair = get("surface-hair"), face = get("surface-face");
  assert.ok(!get("style-tools").hidden && !hair.hidden && !face.hidden);
  assert.equal(face.value,"maid");
  assert.deepEqual([...face.options].map(o=>o.value),["maid","lady","girl"]);
  assert.equal(hair.value,"pony");
  assert.equal(hair.options.length,10);
  assert.ok(!get("figure-select") && !get("open") && !get("surface-original"));
  const before = image();
  change(face,"lady");
  change(hair,"waves");
  assert.equal(face.value,"lady");
  assert.equal(hair.value,"waves");
  if (realStyle) assert.ok(!before.equals(image()));
  assert.equal(surfaces().length,1);
  select(1);
  assert.equal(face.options.length,0);
  assert.equal(hair.options.length,0);
  await until(()=>!get("preview").hidden);
  assert.equal(face.value,"maid");
  assert.equal(hair.value,"short");
  assert.equal(surfaces().length,2);
  click("close");
  assert.equal(hair.options.length,0);
  assert.equal(face.onchange,null);
  assert.equal(win.localStorage.getItem(key),saved);
});

test("one explicit Windows confirmation covers analysis and the current single-person mesh", async t => {
  const {get,click,surfaces,requests} = await gallery(t,undefined,{...projection(),surfaceCached:false},windowsAnalysis());
  click("enqueue3d");
  assert.match(get("confirm3d").textContent,/整张原片.*同框人物/);
  assert.match(get("confirm3d").textContent,/再次.*整张原片.*网格/);
  assert.match(get("submit3d").textContent,/分析并预览/);
  click("cancel3d");
  click("submit3d");
  assert.equal(surfaces().length,0);
  click("enqueue3d");
  click("submit3d");
  click("submit3d");
  await until(()=>!get("preview").hidden);
  assert.equal(surfaces().length,1);
  verifyPost(surfaces()[0],0);
  assert.deepEqual(requests.filter(r=>r.url==="/api/analysis").map(r=>r.body.action),["status","start3d","status"]);
  assert.ok(get("surface").hidden && !get("open"));
  click("refresh");
  await until(()=>!get("surface").hidden);
  assert.equal(surfaces().length,1);
});

for (const action of ["close","select","hide"]) {
  test("automatic transfer can still be revoked during photo decode · "+action, async t => {
    const {win,get,click,select,surfaces} = await gallery(t,undefined,{...projection(),surfaceCached:false},windowsAnalysis());
    const decode = Promise.withResolvers();
    let decoding = false;
    win.createImageBitmap = () => { decoding = true; return decode.promise; };
    click("enqueue3d");
    click("submit3d");
    await until(()=>decoding);
    if (action==="hide") {
      Object.defineProperty(document,"hidden",{value:true,configurable:true});
      document.dispatchEvent(new win.Event("visibilitychange"));
      Object.defineProperty(document,"hidden",{value:false});
    } else if (action==="select") select(0);
    else click("close");
    let released = false;
    decode.resolve({...frame,close(){ released=true; }});
    await until(()=>action==="select" ? !get("surface").hidden : released);
    assert.equal(surfaces().length,0);
    if (action==="select") {
      click("surface");
      assert.equal(surfaces().length,1);
    }
  });
}

for (const policy of ["8",undefined]) {
  test("a delayed people menu with "+(policy ? "a new" : "no")+" policy requires a manual transfer", async t => {
    const menu = Promise.withResolvers();
    const flow = {...windowsAnalysis(),peoplePolicy:menu.promise};
    const {get,click,surfaces,requests} = await gallery(t,undefined,{...projection(),surfaceCached:false},flow);
    click("enqueue3d");
    click("submit3d");
    await until(()=>requests.some(r=>r.url==="/api/people/51?pose=1"));
    menu.resolve(policy);
    await until(()=>!get("surface").hidden);
    assert.equal(surfaces().length,0);
    assert.deepEqual(requests.filter(r=>r.url==="/api/analysis").map(r=>r.body.action),["status","start3d","status"]);
    click("surface");
    verifyPost(surfaces()[0],0);
  });
}

for (const reason of ["multiple","changed policy","changed profile","held"]) {
  test("no implicit second Windows transfer when "+reason, async t => {
    const flow = windowsAnalysis(reason==="multiple" ? 2 : 1,
      reason==="changed policy" ? {policy:"8"} : reason==="changed profile" ? {profile:"pose/v2"} :
      reason==="held" ? {held:true} : {});
    const {get,click,select,surfaces} = await gallery(t,undefined,{...projection(),surfaceCached:false},flow);
    click("enqueue3d");
    click("submit3d");
    if (reason==="multiple") {
      await until(()=>get("choices").children.length===2);
      select(1);
    }
    await until(()=>!get("surface").hidden || get("status").textContent.includes("暂停"));
    assert.equal(surfaces().length,0);
  });
}

for (const [reason,submission] of [
  ["an already completed duplicate", {waiting:0,completed:1,pose3d:{state:"completed",online:true}}],
  ["a concurrent page's active job", {waiting:0,active:1,pose3d:{state:"active",online:true}}],
  ["a waiting job or an older server", {}],
  ["a non-boolean receipt", {queued3d:1}],
  ["a receipt without a pending job", {queued3d:true,waiting:0,completed:1,pose3d:{state:"completed",online:true}}]
]) test("manual transfer only for "+reason, async t => {
  const flow = windowsAnalysis(1,{},submission);
  const {get,click,surfaces} = await gallery(t,undefined,{...projection(),surfaceCached:false},flow);
  click("enqueue3d");
  click("submit3d");
  await until(()=>!get("surface").hidden);
  assert.equal(surfaces().length,0);
  click("surface");
  verifyPost(surfaces()[0],0);
});

test("a revoked binding before mesh dispatch cannot authorize a second Windows transfer", async t => {
  const {get,click,surfaces} = await gallery(t,undefined,{...projection(),surfaceCached:false},windowsAnalysis());
  const send = global.fetch;
  global.fetch = (url,options) => url==="/api/pose-comparison" && JSON.parse(options.body).binding ?
    new Response(null,{status:409}) : send(url,options);
  click("enqueue3d");
  click("submit3d");
  await until(()=>get("status").textContent.includes("授权"));
  assert.ok(get("preview").hidden && get("surface").hidden);
  assert.equal(surfaces().length,0);
});

for (const action of ["start3d","enqueue3d","close"]) {
  test("the queued Windows preview is scoped to the confirmed visible photo · "+action, async t => {
    const status = {state:"ok",profile:"pose/v1",policy:"22",eligible:1,completed:action==="enqueue3d" ? 1 : 0,
      ...(action==="enqueue3d" ? {pose3d:{state:"available",online:true}} : {missing:1,canStart3d:true})};
    const windows = {choices:choices.slice(0,1),peoplePolicy:status.policy,poseProfile:samProfile,
      status:({action})=>action==="status" ? status : {...status,queued3d:true}};
    const {win,get,click,surfaces,requests} = await gallery(t,undefined,{...projection(),surfaceCached:false},windows);
    let poll;
    const set = win.setTimeout.bind(win);
    win.setTimeout = (fn,delay,...args) => {
      if (delay===1200) { poll = fn; return 0; }
      return set(fn,delay,...args);
    };
    click("enqueue3d");
    Object.assign(status,{missing:0,pose3d:{state:"waiting",online:true}});
    click("submit3d");
    await until(()=>poll);
    const submitted = requests.filter(r=>r.url==="/api/analysis").at(-1);
    assert.equal(submitted.body.action,action==="close" ? "start3d" : action);
    assert.equal(surfaces().length,0);
    if (action==="close") click("close");
    Object.assign(status,{completed:1,pose3d:{state:"completed",online:true}});
    poll();
    if (action==="close") {
      document.getElementById("white").click();
      await until(()=>!get("surface").hidden);
      assert.equal(surfaces().length,0);
    } else {
      await until(()=>!get("preview").hidden);
      assert.equal(surfaces().length,1);
      verifyPost(surfaces()[0],0);
    }
  });
}

for (const [status,reason,expected] of [
  [404,null,/读取失败/],[400,null,/读取失败/],[503,"digest",/校验失败/],
  [503,"decode",/解码失败/],[503,null,/失败.*Windows/],[504,null,/超时/],[409,null,/授权/]
]) test("SAM failure does not recover through an older model or transmit again · "+status+" "+reason, async t => {
  const cached = [400,404,409].includes(status);
  const flow = windowsAnalysis();
  flow.status({action:"start3d"});
  const {get,surfaces,click,image} = await gallery(t,()=>new Response(null,{status,
    headers:reason ? {"X-Luma-Surface-Error":reason} : {}}),{...projection(),surfaceCached:cached},flow);
  if (!cached) click("surface");
  await until(()=>expected.test(get("status").textContent));
  assert.ok(!image() && get("preview").hidden && get("surface").hidden);
  assert.equal(surfaces().length,1);
  assert.equal(surfaces()[0].body.cachedOnly,cached ? true : undefined);
  assert.ok(!get("open") && !get("estimate"));
});

for (const pointerType of ["mouse","touch"]) test("inline Web SAM gaze with "+pointerType+" restores the same view without a transfer", {skip:!realStyle}, async t=>{
  const flow = windowsAnalysis();
  flow.status({action:"start3d"});
  const {win,get,image,surfaces,requests} = await gallery(t,()=>Response.json(subject.data),
    {...subject.projection,surfaceCached:true},flow);
  const toggle = get("surface-gaze");
  assert.ok(toggle && !toggle.hidden && toggle.closest("#white-controls"));
  assert.equal(toggle.textContent,"目光跟随");
  assert.equal(toggle.getAttribute("aria-pressed"),"false");
  const transfers = () => requests.filter(r=>r.url!=="/api/pose-comparison" || r.body.choice);
  const initial = transfers();
  const orbit = (type,clientX)=>get("figure").dispatchEvent(new win.PointerEvent("pointer"+type,
    {pointerType,pointerId:1,clientX,clientY:80,button:0,bubbles:true}));
  orbit("down",170);
  orbit("move",150);
  orbit("up",150);
  await tick();
  const base = image();
  toggle.click();
  await tick();
  assert.equal(toggle.getAttribute("aria-pressed"),"true");
  assert.ok(!image().equals(base));
  toggle.click();
  await tick();
  assert.ok(image().equals(base));
  assert.deepEqual(transfers(),initial);
  assert.equal(surfaces().length,1);
});

test("Web SAM gaze returns from whole-body framing to the same focused lens and style", {skip:!realStyle}, async t=>{
  const flow = windowsAnalysis();
  flow.status({action:"start3d"});
  const {get,win,click,image,requests} = await gallery(t,()=>Response.json(subject.data),
    {...subject.projection,surfaceCached:true},flow);
  const transfers = () => requests.filter(r=>r.url!=="/api/pose-comparison" || r.body.choice);
  const initial = transfers();
  click("surface-gaze");
  const original = image();
  click("surface-gaze");
  click("focus");
  get("figure").dispatchEvent(new win.KeyboardEvent("keydown",{key:"ArrowRight",bubbles:true}));
  get("lens").querySelector('[data-focal="85"]').click();
  for (const [id,value] of [["surface-face","lady"],["surface-hair","twin"]]) {
    get(id).value = value;
    get(id).dispatchEvent(new win.Event("change"));
  }
  await tick();
  const base = image();
  click("surface-gaze");
  const focused = image();
  assert.ok(!focused.equals(base));
  click("surface-whole");
  assert.ok(!image().equals(focused));
  click("surface-whole");
  assert.equal(get("lens-reading").textContent,"手调 85 mm");
  assert.equal(get("focus").getAttribute("aria-pressed"),"true");
  assert.ok(image().equals(focused));
  click("focus");
  click("focus");
  assert.ok(image().equals(focused),"the focus crop does not turn the camera");
  click("surface-whole");
  click("overlay");
  assert.ok(image().equals(focused),"overlay retains the chosen angle");
  click("surface-gaze");
  assert.ok(image().equals(base));
  click("surface-gaze");
  for (const [id,value] of [["surface-face","maid"],["surface-hair","short"]]) {
    get(id).value = value;
    get(id).dispatchEvent(new win.Event("change"));
  }
  get("figure").dispatchEvent(new win.KeyboardEvent("keydown",{key:"0",bubbles:true}));
  assert.ok(image().equals(original),"reset follows the original camera with the new look");
  assert.equal(get("lens-reading").textContent,"估算 43.27 mm");
  assert.deepEqual(transfers(),initial);
});

test("Web SAM gaze follows the new person across a delayed reply and resets on close", {skip:!realStyle}, async t=>{
  const flow = windowsAnalysis(2);
  flow.status({action:"start3d"});
  const people = [subject,require("./pose-style-fixture.cjs").stylePair(-.12)];
  const projections = people.map(({projection})=>({...projection,surfaceCached:true}));
  const late = Promise.withResolvers();
  const {get,click,image,select,surfaces,win} = await gallery(t,({choice})=>{
    if (surfaces().length===3) return late.promise;
    return Response.json(people[choices.findIndex(row=>row.choice===choice)].data);
  },projections,flow);
  const show = async index => {
    select(index);
    await until(()=>!get("preview").hidden);
    return image();
  };
  await show(0);
  click("surface-gaze");
  const first = image();
  get("figure").dispatchEvent(new win.KeyboardEvent("keydown",{key:"ArrowLeft",bubbles:true}));
  await tick();
  const second = await show(1);
  assert.ok(!first.equals(second),"two distinct subjects");
  assert.equal(get("surface-gaze").getAttribute("aria-pressed"),"true");
  select(0);
  await until(()=>surfaces().length===3);
  assert.ok(get("preview").hidden && !get("figure").width);
  await show(1);
  late.resolve(Response.json(subject.data));
  await tick();
  assert.ok(image().equals(second));
  click("close");
  document.getElementById("white").click();
  await until(()=>get("choices").children.length===2);
  const fresh = await show(1);
  assert.equal(get("surface-gaze").getAttribute("aria-pressed"),"false");
  assert.ok(!fresh.equals(second));
  click("surface-gaze");
  assert.ok(image().equals(second));
  assert.deepEqual(surfaces().map(r=>r.body.choice),[0,1,0,1,1].map(i=>choices[i].choice));
});

test("closing and reopening the Web SAM panel starts a fresh gaze setting", {skip:!realStyle}, async t=>{
  const flow = windowsAnalysis();
  flow.status({action:"start3d"});
  const {get,click,image} = await gallery(t,()=>Response.json(subject.data),{...subject.projection,surfaceCached:true},flow);
  const first = image();
  click("surface-gaze");
  click("close");
  assert.ok(get("preview").hidden);
  document.getElementById("white").click();
  await until(()=>!get("preview").hidden);
  assert.equal(get("surface-gaze").getAttribute("aria-pressed"),"false");
  assert.ok(image().equals(first));
});

test("turning, overlay, focus and whole-body framing all use the selected SAM mesh", async t => {
  const flow = windowsAnalysis();
  flow.status({action:"start3d"});
  const {win,get,click,image,surfaces} = await gallery(t,undefined,{...croppedSubject(),surfaceCached:true},flow);
  const aligned = image();
  click("overlay");
  assert.equal(get("preview").dataset.mode,"overlay");
  assert.ok(!get("opacity-row").hidden);
  swipe(win,get("figure"));
  await tick();
  assert.equal(get("name").textContent,"A.JPG");
  assert.ok(!image().equals(aligned));
  click("surface-reset");
  assert.ok(image().equals(aligned));
  click("focus");
  assert.ok(!image().equals(aligned));
  click("surface-whole");
  assert.equal(get("preview").dataset.mode,"pair");
  assert.equal(get("figure").style.clipPath,"");
  click("surface-reset");
  assert.equal(get("focus").getAttribute("aria-pressed"),"false");
  assert.ok(image().equals(aligned));
  assert.equal(surfaces().length,1);
});

for (const focal35 of [62.5,undefined]) test("inline perspective edits only the current camera · "+(focal35 ?? "estimated"), async t => {
  const flow = windowsAnalysis();
  flow.status({action:"start3d"});
  const {win,get,click,surfaces,image} = await gallery(t,undefined,{...projection(),surfaceCached:true,focal35},flow);
  const original = image(), lens = get("lens-range");
  const expected = focal35 ? "EXIF 62.5 mm" : "估算 43.27 mm";
  assert.equal(get("lens-reading").textContent,expected);
  assert.deepEqual([lens.min,lens.max],["12","200"]);
  assert.deepEqual([...get("lens").querySelectorAll("[data-focal]")].map(o=>o.dataset.focal),["24","35","50","85","135"]);
  click("overlay");
  lens.value = "24";
  for (const type of ["input","change"]) lens.dispatchEvent(new win.Event(type,{bubbles:true}));
  await tick();
  assert.equal(get("lens-reading").textContent,"手调 24 mm");
  assert.ok(!original.equals(image()));
  click("focus");
  assert.equal(get("lens-reading").textContent,"手调 24 mm");
  click("lens-reset");
  assert.equal(get("focus").getAttribute("aria-pressed"),"true");
  assert.equal(get("lens-reading").textContent,expected);
  click("surface-whole");
  const full = image();
  get("lens").querySelector('[data-focal="85"]').click();
  await tick();
  assert.ok(!full.equals(image()));
  click("surface-reset");
  await tick();
  assert.equal(get("lens-reading").textContent,expected);
  assert.ok(original.equals(image()));
  assert.equal(surfaces().length,1);
  click("close");
  assert.equal(get("lens-reading").textContent,"");
  assert.ok(get("lens").hidden);
});

test("removing the native bridge during page teardown cannot leave an image or an exportable pose behind", async t => {
  const posePhoto = {postMessage(message) {
    if (message.cancelSurface) throw Error("window closed");
    if (message.surface===0) return Promise.resolve(sample);
    return Promise.resolve({...projection(),count:1,index:0,surfaceAvailable:true,jpeg:"synthetic"});
  }};
  const {get,win,canvas,viewer,click} = await editor(t,{webkit:{messageHandlers:{posePhoto}}});
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  win.dispatchEvent(new win.Event("pagehide"));
  assert.ok(!get("photo-frame").firstElementChild);
  assert.equal(canvas.width,0);
  assert.equal(viewer.snapshot,null);
});

test("the temporary renderer rejects unnormalized depth and empty geometry", () => {
  const bytes = Buffer.from(sample.vertices,"base64");
  const scaled = new Float32Array(bytes.buffer,bytes.byteOffset,bytes.byteLength/4);
  assert.throws(()=>model.prepareSurface({...sample,vertices:encoded(scaled.map(n=>n*2))},frame));
  for (let i=0; i<scaled.length; i++) scaled[i] = i%3===2 ? 1 : 0;
  assert.throws(()=>model.prepareSurface({...sample,vertices:encoded(scaled)},frame));
  assert.throws(()=>model.prepareSurface({...sample,faces:encoded(new Uint16Array(36874*3))},frame));
});

test("a corrupted guide never opens a saved mesh or offers a replacement job", async t => {
  const {guide} = projection(), flow = windowsAnalysis();
  flow.status({action:"start3d"});
  const {get,surfaces,image} = await gallery(t,undefined,
    {...projection(),surfaceCached:true,guide:{...guide,nose:[.5,.3,16]}},flow);
  assert.ok(!image());
  assert.match(get("status").textContent,/失败.*三维引导/);
  assert.ok(get("surface").hidden);
  get("surface").click();
  assert.equal(surfaces().length,0);
});

test("the photo aperture clips the actual preview buffer during both rotation and still viewing", () => {
  const surface = model.prepareSurface(sample,frame);
  const crop = {...frame,clip:{left:100,top:20,width:120,height:200}};
  for (const dragging of [false,true]) {
    const pixels = surface.render({...crop,dragging,yaw:.3});
    assert.equal(alpha(pixels,99,120),0);
    assert.equal(alpha(pixels,100,120),255);
    assert.equal(alpha(pixels,219,120),255);
    assert.equal(alpha(pixels,220,120),0);
  }
  const whole = surface.render({...crop,whole:true});
  assert.equal(alpha(whole,99,120),255);
});

test("photo-space presets describe camera rotation; the mesh canvas does not offer Save Image", async t => {
  const {win,document,canvas,click,get} = await mac(t);
  const menu = () => canvas.dispatchEvent(new win.MouseEvent("contextmenu",{bubbles:true,cancelable:true}));
  const front = document.querySelector('[data-view="front"]');
  assert.ok(menu());
  click("surface");
  await until(()=>get("surface").textContent==="退出网格预览");
  assert.equal(menu(),false);
  assert.notEqual(front.textContent,"正面");
  click("surface");
  assert.equal(front.textContent,"正面");
  assert.ok(menu());
});
