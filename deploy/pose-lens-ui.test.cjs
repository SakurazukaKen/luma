// Exercise the Mac controls with a synthetic projection and no files or network.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const {Window} = require("happy-dom");
const {setImmediate: tick} = require("node:timers/promises");
const {editableEditor} = require("./pose-editor-fixture.cjs");
const {stylePair} = require("./pose-style-fixture.cjs");

async function viewer(t,people,editable=true,viewport={width:320,height:240}) {
  const win = new Window({settings:{
    disableJavaScriptFileLoading:true,disableCSSFileLoading:true,handleDisabledFileLoadingAsSuccess:true
  }});
  t.after(async()=>{ await tick(); await win.happyDOM.close(); });
  const {document,ResizeObserver,ImageData,Event} = win;
  const read = name => fs.readFileSync(__dirname+"/web/"+name,"utf8");
  document.write(read("pose.html"));
  const get = id => document.getElementById(id);
  const canvas = document.querySelector("main > canvas");
  let pixels;
  canvas.getContext = () => ({putImageData(image){ pixels = Buffer.from(image.data); }});
  canvas.getBoundingClientRect = () => ({...viewport,x:0,y:0});
  const requests = [], exports = [];
  const handlers = {
    customPoses:{async postMessage() {return {poses:[]};}},
    poseExport:{async postMessage(item) {exports.push(item);return true;}}
  };
  if (people) {
    const {projection,data} = stylePair();
    handlers.posePhoto = {async postMessage(message) {
      requests.push(structuredClone(message));
      if (message === -2 || message.cancelSurface) return true;
      if (message.surface != null) return data;
      const index = Math.max(0,message);
      return {...projection,index,count:people.length,image:document.createElement("canvas"),...people[index]};
    }};
  }
  const context = vm.createContext({window:win,document,ResizeObserver,ImageData,Event,Uint8ClampedArray,
    structuredClone,crypto,URL,Blob,atob,AbortController,devicePixelRatio:1,requestAnimationFrame:setImmediate,
    webkit:{messageHandlers:handlers}});
  for (const tag of document.querySelectorAll("script[src]")) {
    const name = tag.getAttribute("src");
    vm.runInContext(read(name),context);
    if (editable) editableEditor(context,name);
  }
  await tick(); await tick();
  const change = (id,value,event="change") => {
    get(id).value = String(value);
    get(id).dispatchEvent(new Event(event,{bubbles:true}));
  };
  const escape = () => document.activeElement.dispatchEvent(new win.KeyboardEvent("keydown",{key:"Escape",bubbles:true}));
  return {win,document,get,click:id=>get(id).click(),change,escape,requests,exports,image:()=>pixels,
    api:vm.runInContext("PoseViewer",context),model:vm.runInContext("PoseModel",context)};
}

test("manual perspective is a temporary camera control, independent of zoom, pose and presentation shortcuts",async t=>{
  const {get,document,click,change,escape,api,win,exports} = await viewer(t);
  const snapshot = api.snapshot;
  assert.ok(!get("lens-panel").hidden);
  assert.equal(get("lens-reading").textContent,"正交");
  click("in");
  assert.ok(!get("lens-range").closest("[hidden]"));
  change("lens-range",72,"input");
  assert.equal(api.view.focal35,72);
  assert.equal(get("lens-export-note").hidden,false);
  assert.equal(api.view.zoom,1.25);
  assert.equal(get("lens-reading").textContent,"手调 72 mm");
  assert.deepEqual(api.snapshot,snapshot);
  assert.equal(win.localStorage.length,0);
  escape();
  assert.ok(!get("lens-panel").hidden);
  click("export");
  await document.querySelector('[data-export="json"]').onclick();
  assert.ok(exports[0]?.payload);
  assert.doesNotMatch(exports[0].payload,/focal35|lensScale|lensX|lensY/);
  click("independent");
  assert.ok(!("focal35" in api.view));
  assert.equal(get("lens-export-note").hidden,true);
  document.querySelector('[data-focal="85"]').click();
  assert.equal(api.view.focal35,85);
  assert.ok(document.body.classList.contains("presenting"));
  escape();
  assert.ok(!document.body.classList.contains("presenting"));
  assert.equal(document.querySelector("input"),get("lens-range"));
  click("reset");
  assert.ok(!("focal35" in api.view));
});

test("Mac EXIF framing survives manual focal changes, crop and styling without a second image or saved optics",async t=>{
  const {projection}=stylePair();
  for (const point of Object.values(projection.joints)) point.x+=.09;
  for (const ray of Object.values(projection.guide)) ray[0]+=.09;
  const {get,click,change,document,api,model,requests,exports} = await viewer(t,[{focal35:62.5},projection]);
  const aligned = () => get("estimated").getAttribute("aria-pressed");
  const reading = () => get("lens-reading").textContent;
  const optics = () => [api.view.lensScale,api.view.lensX,api.view.lensY];
  assert.equal(api.view.focal35,62.5);
  assert.match(reading(),/EXIF.*62\.5 mm/);
  assert.equal(aligned(),"true");
  const initial = optics();
  assert.ok(initial.every(Number.isFinite));
  change("lens-range",35,"input");
  assert.equal(api.view.focal35,35);
  assert.deepEqual(optics(),initial);
  assert.equal(aligned(),"false");
  click("focus-subject");
  click("overlay");
  change("hair","twin");
  change("face","lady");
  assert.equal(api.view.focal35,35);
  assert.equal(aligned(),"false");
  click("lens-reset");
  assert.equal(api.view.focal35,62.5);
  assert.equal(aligned(),"true");
  const cropped = optics();
  click("whole-body");
  document.querySelector('[data-focal="24"]').click();
  assert.equal(api.view.focal35,24);
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"true");
  click("estimated");
  assert.equal(api.view.focal35,62.5);
  assert.deepEqual(optics(),cropped);
  assert.equal(aligned(),"true");
  click("in");
  change("lens-range",44,"input");
  click("lens-reset");
  assert.equal(aligned(),"false","restoring the lens cannot undo a separate zoom");
  change("lens-range",99,"input");
  click("reset");
  assert.equal(api.view.focal35,62.5);
  click("export");
  await document.querySelector('[data-export="json"]').onclick();
  assert.deepEqual(Object.keys(JSON.parse(exports[0].payload).camera),["yaw","pitch","panX","panY","zoom"]);
  assert.doesNotMatch(exports[0].payload,/focal35|lensScale|lensX|lensY/);
  assert.deepEqual(requests,[-1]);
  change("lens-range",48,"input");
  change("subject",1);
  assert.ok(get("lens-panel").hidden);
  assert.doesNotMatch(reading(),/EXIF|48/);
  assert.deepEqual(optics(),[undefined,undefined,undefined]);
  await tick();
  // The untagged second person has a fresh aperture for manual lenses,
  // even though their initial view remains orthographic.
  const next=model.preparePhotoFrame(model.fromPhoto(projection),projection);
  const {view}=next(api.view.figure,{width:320,height:240});
  assert.deepEqual(optics(),[view.lensScale,view.lensX,view.lensY]);
  assert.notDeepEqual(optics(),initial);
  assert.ok(!("focal35" in api.view));
  assert.match(reading(),/正交/);
});

test("full-body view reframes an off-axis upper crop and restores its lens after a wide angle", async t=>{
  const viewport={width:178,height:430}, {projection}=stylePair();
  for (const [key,ray] of Object.entries(projection.guide)) {
    ray[0]=.665+1.22*(ray[0]-.5);
    ray[1]=.14+2.65*(ray[1]-.18);
    if (ray[1]>=1) delete projection.joints[key];
    else Object.assign(projection.joints[key],{x:ray[0],y:ray[1]});
  }
  const {api,model,click,change,get}=await viewer(t,[{...projection,focal35:35}],true,viewport);
  const original=api.view;
  assert.ok(Number.isFinite(original.lensX) && Math.abs(original.lensX)>.01);
  click("whole-body");
  const whole=api.view;
  assert.deepEqual([whole.lensX,whole.lensY],[0,0]);
  change("lens-range",12,"input");
  assert.equal(api.view.focal35,12);
  assert.equal(get("whole-body").getAttribute("aria-pressed"),"true");
  const cam=model.camera({...viewport,...api.view});
  for (const [k,point] of Object.entries(model.landmarks(api.body,api.view.figure))) {
    const [x,y,z]=cam.project(point);
    assert.ok(z<cam.distance && x>0 && y>0 && x<viewport.width && y<viewport.height,k);
  }
  click("lens-reset");
  assert.ok(Math.abs(api.view.zoom-whole.zoom)<1e-9);
  click("estimated");
  for (const key of ["lensX","lensY","lensScale","focal35","panX","panY","zoom"]) {
    assert.equal(api.view[key],original[key],key);
  }
});

test("the photo mesh owns its source lens and returns the standard editor's previous framing on handoff",async t=>{
  const {get,click,change,api,model,requests,win,image} = await viewer(t,[
    {surfaceAvailable:true,focal35:50},{surfaceAvailable:true,focal35:Infinity}
  ]);
  // A style can be offered without loading any licensed model files.
  const {prepareSurface} = model;
  let rendered;
  model.prepareSurface = (...args) => {
    const mesh = prepareSurface(...args);
    const render = view => { rendered = view; return mesh.render(view); };
    return {render,clear:mesh.clear,canStyle:true,style:()=>({render,clear(){}})};
  };
  const tune = n => change("lens-range",n,"input");
  click("focus-subject");
  click("in");
  tune(35);
  const standard = api.view;
  click("surface");
  await tick(); await tick();
  assert.match(get("lens-reading").textContent,/EXIF.*50 mm/);
  assert.ok(!("focal35" in rendered) && !("lensScale" in rendered));
  const source = image();
  tune(24);
  change("lens-range",24);
  await tick();
  assert.ok(!image().equals(source));
  win.document.querySelector('[data-focal="50"]').click();
  await tick();
  assert.ok(image().equals(source));
  assert.equal(get("estimated").getAttribute("aria-pressed"),"true");
  assert.match(get("lens-reading").textContent,/EXIF.*50 mm/);
  change("lens-range",24,"input");
  change("lens-range",24);
  click("in");
  click("estimated");
  await tick();
  assert.ok(image().equals(source));
  click("whole-body");
  tune(85);
  change("surface-hair","twin");
  change("surface-face","lady");
  click("surface-original");
  await tick();
  assert.ok(rendered.whole && rendered.focal35 === 85);
  assert.equal(get("estimated").getAttribute("aria-pressed"),"false");
  click("surface-original");
  click("surface-edit");
  assert.deepEqual({...api.view},{...standard,face:"lady",hair:"twin"});
  assert.match(get("lens-reading").textContent,/35 mm/);
  assert.deepEqual(requests,[-1,{surface:0},{cancelSurface:true}]);
  change("subject",1);
  await tick();
  click("surface");
  await tick(); await tick();
  assert.match(get("lens-reading").textContent,/估算.*43\.27 mm/);
  tune(24);
  click("estimated");
  await tick();
  assert.ok(!("focal35" in rendered));
  assert.equal(get("estimated").getAttribute("aria-pressed"),"true");
  tune(50);
  win.dispatchEvent(new win.Event("pagehide"));
  assert.ok(get("lens-panel").hidden);
  assert.equal(get("lens-reading").textContent,"正交");
  assert.ok(!("focal35" in api.view));
  assert.equal(api.snapshot,null);
});

test("unusual verified focal lengths stay exact; missing or invalid metadata leaves no lens behind",async t=>{
  const values = [1,65535,0,65536,"35",NaN,null];
  const {click,change,get,api,win,document} = await viewer(t,values.map(focal35=>({focal35})));
  const css = document.createElement("style");
  css.textContent = fs.readFileSync(__dirname+"/web/pose.css","utf8");
  document.head.append(css);
  for (const [width,height] of [[568,320],[320,568]]) {
    win.happyDOM.setViewport({width,height});
    for (const element of [get("lens-panel"),get("lens-range"),get("pan"),document.querySelector("[data-view]").parentNode]) {
      assert.ok(!element.closest("[hidden]"));
      assert.notEqual(win.getComputedStyle(element).display,"none");
    }
  }
  for (const [index,value] of values.entries()) {
    if (index) {
      change("subject",index);
      await tick();
    }
    const exif = index<2;
    assert.equal(api.view.focal35,exif ? value : undefined);
    assert.equal(get("lens-reading").textContent,exif ? "EXIF "+value+" mm" : "正交");
    assert.ok(!get("lens-panel").hidden);
    change("lens-range",50,"input");
    assert.match(get("lens-reading").textContent,/手调.*50 mm/);
    click("lens-reset");
    assert.equal(api.view.focal35,exif ? value : undefined);
  }
});

test("a manual lens changes the real image, drives wrist edits and reaches the single-view PNG renderer",async t=>{
  // Use the built-in fully editable rig when the optional SAM pack is absent.
  const {api,model,click,change,document,win,image,exports} =
    await viewer(t,[{focal35:62.5}],Boolean(process.env.LUMA_TEST_EDITABLE_SAM));
  const canvas = document.querySelector("main > canvas");
  const original = image();
  const tune = async n => {
    change("lens-range",n,"input");
    change("lens-range",n);
    await tick();
  };
  await tune(24);
  assert.ok(!image().equals(original));
  click("in");
  click("estimated");
  await tick();
  assert.ok(image().equals(original));
  await tune(35);
  click("edit");
  change("edit-target","leftWrist");
  const lens = model.camera({...api.view,width:320,height:240});
  const [x,y] = lens.project(api.body.leftWrist);
  const pointer = (type,u,v) => canvas.dispatchEvent(new win.PointerEvent("pointer"+type,{pointerId:1,clientX:u,clientY:v}));
  pointer("down",x,y);
  pointer("move",x-9,y-12);
  pointer("up",x-9,y-12);
  assert.ok(api.snapshot.manual.includes("leftWrist"));
  const [u,v] = lens.project(api.body.leftWrist);
  assert.ok(Math.hypot(u-x+9,v-y+12)<1);
  const {body,sources} = api.snapshot, {figure,hair,headTurn,face} = api.view;
  let png;
  win.HTMLCanvasElement.prototype.getContext = () => ({
    putImageData(frame){png=Buffer.from(frame.data);},fillRect(){},fillText(){}
  });
  win.HTMLCanvasElement.prototype.toDataURL = () => "data:image/png;base64,iVBORw0KGgo=";
  click("export");
  await document.querySelector('[data-export="png"]').onclick();
  assert.equal(exports[0].kind,"png");
  const expected = model.prepare(body,api.view.trusted ? sources : null,figure,hair,headTurn,face);
  assert.ok(png.equals(Buffer.from(expected({...api.view,width:1920,height:1440}))));
  click("pose-undo");
  assert.ok(!api.snapshot.manual.length && api.view.focal35===35);
  click("independent");
  for (const key of ["focal35","lensScale","lensX","lensY"]) assert.ok(!(key in api.view));
});
