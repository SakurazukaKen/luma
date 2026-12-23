const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const bundled = require("./web/pose-female.js");
const source = fs.readFileSync(__dirname+"/web/pose-model.js","utf8");
const data = file => file && fs.readFileSync(file).toString("base64");
const originals = data(process.env.LUMA_TEST_LMF2);
const rig = data(process.env.LUMA_TEST_EDITABLE_SAM);
function renderer(...resources) {
  return vm.runInNewContext(source+"\nPoseModel",{PoseFemale:[bundled[0],bundled[1],...resources],atob});
}
const model = renderer(originals,rig);
const installed = {skip:!(originals && rig)};

test("the editable SAM and short hair become the default alongside all eight original options",installed,()=>{
  assert.equal(model.editableSAM,true);
  assert.equal(model.editableSAMInvalid,false);
  assert.equal(model.defaultFigure,"sam");
  assert.equal(model.defaultHair,"short");
  assert.equal(model.originalName("sam"),"SAM 造型");
  assert.deepEqual([...model.figures],["sam","lady","maid","miss","male","lad","girl","boy","kid"]);
  assert.equal(model.savedLook([{name:"星",figure:"sam",hair:"none"}],"星").figure,"sam");
});

test("a requested SAM figure never silently renders another body when its rig is unavailable",()=>{
  const old = renderer();
  assert.equal(old.editableSAM,false);
  assert.equal(old.editableSAMInvalid,false);
  assert.equal(old.defaultFigure,"female");
  assert.equal(old.defaultHair,"short");
  assert.throws(()=>old.prepare(old.demo(),null,"sam","short"),/SAM/);
  assert.throws(()=>old.landmarks(old.demo(),"sam"),/SAM/);
  const bad = renderer(originals,"LMR1");
  assert.equal(bad.editableSAMInvalid,true);
  assert.equal(bad.figures.includes("sam"),false);
});

test("a corrupt body or missing Lady reference cannot advertise a styled SAM",installed,()=>{
  const old = renderer(originals);
  assert.equal(old.defaultFigure,"miss");
  assert.equal(old.defaultHair,"none");
  assert.equal(old.editableSAMInvalid,false);
  const corrupt = Buffer.from(rig,"base64");
  corrupt[100000] ^= 1;
  for (const m of [renderer(originals,corrupt.toString("base64")),renderer(null,rig)]) {
    assert.equal(m.editableSAMInvalid,true);
    assert.equal(m.editableSAM,false);
    assert.equal(m.figures.includes("sam"),false);
    assert.throws(()=>m.render(m.demo(),{figure:"sam",width:96,height:128}),/SAM/);
  }
});

test("editing landmarks use MHR bind pivots through a canonical pose round trip",installed,()=>{
  const canonical = model.reference("sam");
  const markers = model.landmarks(canonical,"sam");
  // Inverse bind translations independently converted to cm in world space.
  const expected = {
    Hip:[8.205,90.558,.533],Knee:[13.211,48.952,-1.890],Ankle:[18,7.389,-6.188],
    Shoulder:[17.586,141.940,-3.216],Elbow:[34.790,122.923,-1.853],Wrist:[53.986,111.331,13.185]
  };
  for (const [side,sign] of [["left",1],["right",-1]]) {
    for (const [name,[x,y,z]] of Object.entries(expected)) {
      const [a,b,c] = markers[side+name];
      assert.ok(Math.hypot(100*a-sign*x,100*b+90.558-y,100*c+.533-z)<.003,side+name);
    }
  }
  assert.ok(Math.abs(canonical.leftShoulder[0]-.18)<1e-8);
  assert.ok(Math.abs(canonical.leftHip[0]-.105)<1e-8);
});

const view = {width:480,height:640,background:"transparent"};
function covered(pixels,frame,x,y,r=2) {
  for (let j=Math.floor(y-r); j<=y+r; j++) for (let i=Math.floor(x-r); i<=x+r; i++) {
    if (pixels[(j*frame.width+i)*4+3]>128) return true;
  }
  return false;
}

test("the standalone demo projects the editable skeleton with Maid eyes, hands and planted feet",installed,()=>{
  const body = model.demo();
  const pixels = model.render(body,view);
  const expected = model.prepare(body,null,"sam","short",0,"maid")(view);
  assert.deepEqual(pixels,expected);
  const camera = model.camera(view), points = model.landmarks(body,"sam");
  for (const [name,p] of Object.entries(points)) {
    const [x,y] = camera.project(p);
    assert.ok(covered(pixels,view,x,y),name);
  }
  assert.equal(pixels[3],0);
  assert.notDeepEqual(pixels,model.render(body,{...view,figure:"female",hair:"short"}));
  const [cx,cy] = camera.project(points.centerHead);
  let lines = 0;
  for (let y=Math.round(cy)-12; y<=cy+12; y++) for (let x=Math.round(cx)-24; x<=cx+24; x++) {
    const i=4*(y*view.width+x);
    if (pixels[i+3]===255 && pixels[i]<90) lines++;
  }
  assert.ok(lines>10,"dark outlines of the Maid eyes");
});

test("the MHR rest pose retains the original five fingertips in both side and front projections",installed,()=>{
  const pose = model.reference("sam");
  const rest = model.prepare(pose,null,"sam","none");
  // Centres of the five distal MHR skin patches, cm in the unposed LOD.
  const tips = [[63.11,100.97,16.65],[64.55,100.81,19.54],[64.76,101.77,22.64],
    [62.83,103.13,24.32],[52.37,106.70,24.92]];
  for (const yaw of [0,Math.PI/2]) {
    const frame={width:900,height:1152,yaw};
    const pixels=rest(frame), camera=model.camera(frame);
    for (const [x,y,z] of tips) {
      const [u,v] = camera.project([x/100,y/100-.905581,z/100-.005326]);
      assert.ok(covered(pixels,frame,u,v,1),"fingertip "+x+" at yaw "+yaw);
    }
  }
});

test("trusted views hide inferred chains and their shadows without depending on hidden poses",installed,()=>{
  const body = model.demo();
  const frame = {...view,ground:true,pitch:.15,figure:"sam",hair:"short"};
  const hidden = {centerHead:"inferred",leftWrist:"inferred",rightKnee:"inferred"};
  const pixels = model.render(body,{...frame,hideInferred:hidden});
  const points = model.landmarks(body,"sam"), camera = model.camera(frame);
  for (const key of ["leftWrist","rightKnee","rightAnkle","centerHead"]) {
    const [x,y] = camera.project(points[key]);
    assert.ok(!covered(pixels,frame,x,y),key);
  }
  for (const key of ["rightWrist","leftElbow","leftKnee","leftAnkle","centerShoulder"]) {
    const [x,y] = camera.project(points[key]);
    assert.ok(covered(pixels,frame,x,y),key);
  }
  const scrambled = {...body,leftWrist:[-.1,.4,.4],centerHead:[-.06,.55,.4],
    rightKnee:[-.6,.6,-.1],rightAnkle:[-.4,.1,-.6]};
  const after = model.render(scrambled,{...frame,hideInferred:hidden,headTurn:-.7,hair:"twin"});
  assert.deepEqual(after,pixels);
});

test("all hairstyles and no hair share one editable camera and the same visible legs",installed,()=>{
  const body = model.demo();
  const view = {width:256,height:384,dragging:true};
  assert.ok(Object.isFrozen(model.hairStyles));
  const options = Object.keys(model.hairStyles);
  assert.deepEqual(options,["none","crop","short","long","waves","pony","twin","lowPony","bun","doubleBun"]);
  const outputs = new Set();
  let legs;
  for (const hair of options) {
    const pixels = model.render(body,{...view,hair});
    const lower = pixels.subarray(4*view.width*260);
    legs ??= lower;
    assert.ok(legs.some(Boolean));
    assert.deepEqual(lower,legs,hair);
    outputs.add(require("node:crypto").createHash("sha256").update(pixels).digest("hex"));
  }
  assert.equal(outputs.size,10);
});

test("the waving demo separates both thumbs from the palms and the low hand from the thigh",installed,()=>{
  const frame = {width:800,height:1020};
  const body = model.demo(), points = model.landmarks(body,"sam"), pixels = model.render(body,frame);
  const camera = model.camera(frame);
  const at = (key,dx,dy) => {
    const [x,y] = camera.project(points[key]);
    return covered(pixels,frame,x+dx*camera.scale,y-dy*camera.scale,1);
  };
  // A raised hand should show its thumb to the inside of the index.
  const extent = Array.from({length:8},(_,i)=>.025+.01*i);
  assert.ok(extent.some(d=>at("leftWrist",-.065,d)),"raised thumb reads in silhouette");
  assert.ok(extent.every(d=>!at("rightWrist",.075,-d)),"resting hand clears thigh");
});

test("the neutral editor head looks level and local head turns leave wrists and feet in place",installed,()=>{
  const body = model.reference("sam");
  assert.ok(Math.abs(body.centerHead[2]-body.centerShoulder[2])<1e-6,"ear depth is not head pitch");
  const frame = {width:360,height:480,dragging:true};
  const a = model.render(body,{...frame,headTurn:.5});
  const b = model.render(body,{...frame,headTurn:-.5});
  const start = 4*frame.width*165;
  assert.notDeepEqual(a.subarray(0,start),b.subarray(0,start));
  assert.deepEqual(a.subarray(start),b.subarray(start));
});

test("a SAM cross-body reach clears the chest while retaining the same wrist and continuous drag",installed,()=>{
  const base = model.demo();
  const target = [.1,.26,.3];
  const old = model.reach(base,"rightWrist",target);
  assert.deepEqual(model.reach(base,"rightWrist",target,"lady"),old);
  const next = model.reach(base,"rightWrist",target,"sam");
  assert.deepEqual(next.rightWrist,old.rightWrist);
  const elbow = model.landmarks({...base,...next},"sam").rightElbow;
  assert.ok(elbow[2]>.205 || elbow[0]<-.205, "the bent elbow must remain outside the torso");
  const distance = (a,b)=>Math.hypot(...a.map((v,i)=>v-b[i]));
  let prev;
  for (let n=0;n<=120;n++) {
    const drag = base.rightWrist.map((v,i)=>v+(target[i]-v)*n/120);
    const edited = model.reach(base,"rightWrist",drag,"sam");
    assert.deepEqual(edited.rightWrist,model.reach(base,"rightWrist",drag).rightWrist);
    assert.ok(Math.abs(distance(edited.rightElbow,base.rightShoulder)-.3)<1e-8);
    assert.ok(Math.abs(distance(edited.rightElbow,edited.rightWrist)-.26)<1e-8);
    const p = model.landmarks({...base,...edited},"sam");
    if (prev) {
      assert.ok(distance(p.rightWrist,prev.rightWrist)<.009,"adjacent wrist at "+n);
      assert.ok(distance(p.rightElbow,prev.rightElbow)<.024,"adjacent elbow at "+n);
    }
    prev = p;
  }
  const noContact=[-.35,.18,.22];
  assert.deepEqual(model.reach(base,"rightWrist",noContact,"sam"),model.reach(base,"rightWrist",noContact));
});

test("a drag starting from an already crossed arm has no first-frame jump",installed,()=>{
  const base = model.demo();
  const crossed = {...base,...model.reach(base,"rightWrist",[.10,.26,.30])};
  const shifted = crossed.rightWrist.map(v=>v+.001);
  const edit = model.reach(crossed,"rightWrist",shifted,"sam");
  const step = Math.hypot(...edit.rightElbow.map((v,i)=>v-crossed.rightElbow[i]));
  assert.ok(step<.005,"1 mm movement must not re-pose the elbow by "+step+" m");
});

test("mirror, camera orbit and a ground-free export keep hands and feet on the same projected joints",installed,()=>{
  const base = model.demo();
  const mirrored = Object.fromEntries(Object.entries(base).map(([key,[x,y,z]])=>[
    key.replace(/^(left|right)/,s=>s==="left" ? "right" : "left"),[-x,y,z]]));
  const right = model.reach(base,"rightWrist",[.1,.26,.3],"sam");
  const left = model.reach(mirrored,"leftWrist",[-.1,.26,.3],"sam");
  for (const part of ["Wrist","Elbow"]) {
    const [x,y,z] = right["right"+part];
    assert.deepEqual([...left["left"+part]],[-x,y,z]);
  }
  const p = model.landmarks(mirrored,"sam");
  const draw = model.prepare(mirrored,null,"sam","short");
  const exportPixels = draw(view);
  for (const preset of ["front","back","left","right","threeQuarter","top"]) {
    const frame = {...view,...model.presets[preset],dragging:true};
    const pixels = draw(frame);
    for (const key of ["leftWrist","rightWrist","leftAnkle","rightAnkle"]) {
      const [x,y] = model.camera(frame).project(p[key]);
      assert.ok(covered(pixels,frame,x,y),preset+" "+key);
    }
  }
  assert.deepEqual(draw(view),exportPixels);
  const grid = draw({...view,ground:true});
  const y = Math.floor((exportPixels.findLastIndex(x=>x>0)/4)/view.width);
  const floor = pixels=>[-1,0,1].some(d=>pixels[4*((y+d)*view.width+view.width/2)+3]>0);
  assert.ok(floor(grid),"floor meets the lowest sole");
  assert.ok(!floor(exportPixels),"transparent export omits the floor");
});

test("an ordinary comparison uses its own SAM camera on the observed wrists and ankles",installed,()=>{
  const {projection} = require("./pose-style-fixture.cjs").stylePair();
  const fit = model.fromPhoto(projection);
  assert.ok(fit.views.has("sam"));
  const draw = model.prepare(fit.body,fit.sources,"sam","short",fit.headTurn);
  const frame = model.preparePhotoFrame(fit,projection);
  for (const focus of [false,true]) {
    const {photo,view:settings} = frame("sam",{...view,focus});
    const pixels = draw({...view,...settings});
    const camera = model.camera({...view,...settings});
    const points = model.landmarks(fit.body,"sam");
    for (const key of ["leftWrist","rightWrist","leftAnkle","rightAnkle"]) {
      const {x,y} = projection.joints[key];
      const [u,v] = camera.project(points[key]);
      assert.ok(Math.hypot(u-photo.left-x*photo.width,v-photo.top-y*photo.height)<.025*photo.height,key);
      assert.ok(covered(pixels,view,u,v),key);
    }
  }
});
