// Offline geometry checks. Only the original mesh and the editable
// reference rig are needed. No photos or inference sessions are used.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const bundled = require("./web/pose-female.js");
const {stylePair} = require("./pose-style-fixture.cjs");
const source = fs.readFileSync(__dirname+"/web/pose-model.js","utf8");
const bytes = (file,fallback)=>file ? fs.readFileSync(file).toString("base64") : fallback;
const pack = bytes(process.env.LUMA_TEST_LMF2,bundled[2]);
const rig = bytes(process.env.LUMA_TEST_EDITABLE_SAM,bundled[3]);
function renderer(...assets) {
  return vm.runInNewContext(source+"\nPoseModel",{PoseFemale:[bundled[0],bundled[1],...assets],atob});
}
const preview = renderer(pack), view = {width:540,height:720,dragging:true};
const faces = {maid:"Maid",lady:"Lady",girl:"Girl"};

test("SAM face keys are stable even when the optional meshes are unavailable",()=>{
  for (const model of [renderer(),preview]) {
    assert.deepEqual({...model.samFaces},faces);
    assert.ok(Object.isFrozen(model.samFaces));
  }
  const {data,projection} = stylePair();
  const raw = renderer().prepareSurface(data,projection);
  assert.equal(raw.canStyle,false);
  assert.equal(raw.style("short","maid"),null);
  raw.clear();
});

test("the preview starts with Maid and a failed swap preserves the active face", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  const raw = preview.prepareSurface(data,projection);
  const original = raw.render(view);
  const first = raw.style("short"), initial = first.render(view);
  const maid = raw.style("short","maid");
  assert.deepEqual(maid.render(view),initial);
  assert.throws(()=>first.render(view));
  for (const id of ["miss","__proto__",null,["maid"]]) {
    assert.equal(raw.style("short",id),null);
    assert.deepEqual(maid.render(view),initial);
  }
  const lady = raw.style("short","lady"), second = lady.render(view);
  assert.throws(()=>maid.render(view));
  const girl = raw.style("short","girl"), third = girl.render(view);
  assert.throws(()=>lady.render(view));
  for (const [a,b] of [[initial,second],[initial,third],[second,third]]) {
    const face = a.subarray(4*view.width*105,4*view.width*172);
    assert.ok(face.some((v,i)=>v!==b[i+4*view.width*105]),"individual features");
    assert.deepEqual(a.subarray(4*view.width*220),b.subarray(4*view.width*220));
  }
  assert.deepEqual(raw.render(view),original);
  raw.clear();
  assert.throws(()=>girl.render(view));
  assert.equal(raw.style("short","maid"),null);
});

test("the editor keeps one body, hair and camera across all three head sculpts", {skip:!(pack && rig)},()=>{
  const model = renderer(pack,rig), input = model.demo();
  const frame = {...view,figure:"sam",hair:"twin",headTurn:.41,yaw:-.46};
  const base = model.render(input,frame);
  const withoutHead = {...frame,hideInferred:{centerHead:"inferred"}};
  const collar = model.render(input,withoutHead);
  const compared = [];
  for (const face of Object.keys(faces)) {
    const next = model.prepare(input,null,"sam","twin",frame.headTurn,face)(frame);
    assert.deepEqual(next,model.render(input,{...frame,face}));
    if (face==="maid") assert.deepEqual(next,base);
    for (const previous of compared) assert.ok(previous.some((v,i)=>next[i]!==v));
    compared.push(next);
    const start = 4*frame.width*Math.floor(frame.height*.34);
    assert.deepEqual(next.subarray(start),base.subarray(start),"unchanged arms and body");
    assert.deepEqual(model.render(input,{...withoutHead,face}),collar);
  }
  assert.throws(()=>model.prepare(input,null,"sam","none",0,"unknown"),/SAM/);
  const legacy = {...frame,figure:"maid",hair:"none"};
  assert.deepEqual(model.render(input,{...legacy,face:"lady"}),model.render(input,legacy));
});
