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

// Enlarge the eyes on the synthetic SAM photo. The darkest pixels at the
// centre of each eye belong to the pupil on all three bundled sculpts.
const closeup = {width:500,height:240,zoom:8,photo:{left:10,top:-200,width:480,height:640},
  focal35:400,panY:1540/240};
function pupils(image) {
  return [0,250].map(start=>{
    let n = 0, x = 0, y = 0;
    for (let j=50; j<190; j++) for (let i=start; i<start+250; i++) {
      const offset = 4*(j*closeup.width+i);
      if (image[offset+3]===255 && image[offset]<50) { n++; x+=i; y+=j; }
    }
    assert.ok(n>30,"visible pupil");
    return [x/n,y/n];
  });
}

test("SAM gaze moves both pupils towards small horizontal and vertical orbits on every face", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  const raw = preview.prepareSurface(data,projection);
  for (const face of Object.keys(faces)) {
    const mesh = raw.style("none",face);
    for (const [yaw,pitch] of [[-.16,0],[.16,0],[0,-.16],[0,.16]]) {
      const frame = {...closeup,yaw,pitch};
      const base = mesh.render(frame), initial = pupils(base);
      const following = pupils(mesh.render({...frame,followGaze:true}));
      for (const [i,[x,y]] of following.entries()) {
        const delta = yaw ? (x-initial[i][0])*Math.sign(yaw) : (initial[i][1]-y)*Math.sign(pitch);
        assert.ok(delta>3,face+" eye "+i+" moved "+delta);
      }
      assert.deepEqual(mesh.render(frame),base);
    }
  }
  raw.clear();
});

test("the catchlight stays behind Lady's upper eyelid on a diagonal orbit", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  const raw = preview.prepareSurface(data,projection);
  const mesh = raw.style("none","lady");
  const frame = {...closeup,yaw:.16,pitch:.136};
  const baseline = mesh.render(frame), following = mesh.render({...frame,followGaze:true});
  // At this angle the right-hand eyelid covers the area directly above
  // the outer edge of the pupil. White highlights must disappear behind it.
  for (let y=95; y<=103; y++) for (let x=360; x<=378; x++) {
    const i = 4*(y*frame.width+x);
    if (baseline[i]<130) assert.ok(following[i]<200,"eyelid at "+x+","+y);
  }
  raw.clear();
});

test("a downward glance keeps the trailing iris behind the upper lid", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  const raw = preview.prepareSurface(data,projection);
  for (const face of ["maid","girl"]) {
    const mesh = raw.style("none",face);
    const frame = {...closeup,yaw:.31,pitch:-.2};
    const baseline = mesh.render(frame), following = mesh.render({...frame,followGaze:true});
    for (let y=65; y<=75; y++) for (let x=58; x<=78; x++) {
      const i = 4*(y*frame.width+x);
      if (baseline[i]>140) assert.ok(following[i]>100,face+" eyelid at "+x+","+y);
    }
  }
  raw.clear();
});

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
