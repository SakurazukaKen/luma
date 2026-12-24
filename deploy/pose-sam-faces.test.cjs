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

test("SAM eyes follow the lens distance but ignore digital zoom and pan", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  const raw = preview.prepareSurface(data,projection);
  const mesh = raw.style("none");
  // This face is above the optical axis. A closer camera requires a
  // steeper downward gaze, even when we pan the eyes to screen centre.
  function glance(frame) {
    const rest = pupils(mesh.render(frame));
    return pupils(mesh.render({...frame,followGaze:true})).map(([x,y],i)=>
      [(x-rest[i][0])/frame.zoom,(y-rest[i][1])/frame.zoom]);
  }
  const lens = {...closeup,panY:1600/240,focal35:85};
  const near = glance(lens), far = glance({...lens,focal35:400});
  const estimate = glance({...lens,focal35:undefined});
  const cropped = glance({...lens,zoom:6,panX:35/500,panY:1220/240});
  for (let eye=0; eye<2; eye++) {
    assert.ok(estimate[eye][1]>near[eye][1] && near[eye][1]>far[eye][1]);
    for (const axis of [0,1]) assert.ok(Math.abs(near[eye][axis]-cropped[eye][axis])<.1);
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
    const following = mesh.render({...frame,followGaze:true});
    // The lid moves with the head. Check the upper, outer strip above
    // the visible left pupil for a dark iris edge cutting through it.
    const [cx,cy] = pupils(following)[0].map(Math.round);
    for (let y=cy-31; y<=cy-26; y++) for (let x=cx-34; x<=cx-12; x++) {
      const i = 4*(y*frame.width+x);
      assert.ok(following[i]>100,face+" eyelid at "+x+","+y);
    }
  }
  raw.clear();
});

// The same synthetic face viewed at 400 mm. At this distance the pupil
// midpoint and the visible span of both pupils tell a glance from a turn.
const portrait = {width:600,height:360,zoom:5,photo:{left:60,top:-140,width:480,height:640},
  focal35:400,panY:968/360};
function gazeOnScreen(image) {
  let left = Infinity, right = -Infinity, count = 0, total = 0;
  for (let j=0; j<image.length; j+=4) {
    if (!image[j+3] || image[j]>=50) continue;
    const x = j/4%portrait.width;
    left = Math.min(left,x);
    right = Math.max(right,x);
    total += Math.floor(j/4/portrait.width);
    count++;
  }
  assert.ok(count>60,"pupils visible");
  return {x:(left+right)/2,y:total/count,span:right-left};
}

test("a three-quarter orbit brings both eyes into view without moving the body", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  const raw = preview.prepareSurface(data,projection);
  const mesh = raw.style("none");
  for (const sign of [-1,1]) {
    const yaw = sign*55*Math.PI/180;
    const frame = {...portrait,yaw};
    const initial = gazeOnScreen(mesh.render(frame));
    const turned = gazeOnScreen(mesh.render({...frame,followGaze:true}));
    assert.ok(turned.span>145,"both pupils face the camera at 55°");
    assert.ok((turned.x-initial.x)*sign>55,"head follows the eyes");
    const full = {...view,whole:true,yaw};
    const before = mesh.render(full), after = mesh.render({...full,followGaze:true});
    assert.deepEqual(after.subarray(4*view.width*235),before.subarray(4*view.width*235));
  }
  raw.clear();
});

test("high and low angles bring the face up and down with the pupils", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  const raw = preview.prepareSurface(data,projection);
  const mesh = raw.style("none");
  for (const sign of [-1,1]) {
    const frame = {...portrait,pitch:sign*30*Math.PI/180,panY:850/360};
    const start = gazeOnScreen(mesh.render(frame));
    const turned = gazeOnScreen(mesh.render({...frame,followGaze:true}));
    const travel = sign*(start.y-turned.y);
    assert.ok(travel>30 && travel<65,"a limited nod at 30°, moved "+travel);
  }
  raw.clear();
});

test("a continuous SAM orbit releases on both sides and retraces the same frames across the back", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  const raw = preview.prepareSurface(data,projection);
  const mesh = raw.style("none");
  const frame = {...portrait,width:300,height:180,zoom:2.5,dragging:true,
    photo:{left:-90,top:-230,width:480,height:640}};
  const path = [0,30,50,55,60,65,70,75,80,85,90,95,100,105,110,115,120,125,130,150,175,
    -175,-130,-100,-75,-55,-30,0];
  const frames = new Map();
  function difference(a,b) {
    let sum = 0;
    for (let i=0; i<a.length; i+=4) sum += Math.abs(a[i]-b[i]);
    return sum/(frame.width*frame.height);
  }
  let last;
  for (const angle of [...path,...path.slice().reverse()]) {
    const camera = {...frame,yaw:angle*Math.PI/180};
    const following = mesh.render({...camera,followGaze:true});
    if (frames.has(angle)) {
      assert.deepEqual(following,frames.get(angle),"no drift at "+angle);
      continue;
    }
    if (Math.abs(angle)>=130) {
      assert.ok(difference(following,mesh.render(camera))===0,"relaxed at "+angle);
    }
    if (angle>=55 && angle<=130) {
      const change = difference(following,last);
      assert.ok(change<11,"no jump in a five-degree step to "+angle+" ("+change+")");
    }
    frames.set(angle,following);
    last = following;
  }
  raw.clear();
});

test("the fringe stays on the turning forehead and clear of both eyes", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  const raw = preview.prepareSurface(data,projection);
  const mesh = raw.style("short");
  for (const yaw of [-.96,.96]) {
    const eyes = gazeOnScreen(mesh.render({...portrait,yaw,followGaze:true}));
    assert.ok(eyes.span>145,"both pupils remain visible through the fringe");
  }
  raw.clear();
});

test("a diagonal nod keeps the base of the neck seated at the original collar", {skip:!pack},()=>{
  const {data,projection} = stylePair();
  // Expose the neck opening by omitting the fixture's torso and limbs.
  const triangles = Buffer.from(data.faces,"base64");
  for (let i=0; i<triangles.length; i+=6) {
    if (triangles.readUInt16LE(i)>=5900) triangles.copy(triangles,i,0,6);
  }
  const raw = preview.prepareSurface({...data,faces:triangles.toString("base64")},projection);
  const mesh = raw.style("none");
  const frame = {...portrait,width:300,height:180,zoom:2.5,panY:735/360,
    photo:{left:-90,top:-230,width:480,height:640},yaw:.96,pitch:-.4,dragging:true};
  const base = mesh.render(frame), following = mesh.render({...frame,followGaze:true});
  for (let y=130; y<140; y++) {
    const edge = p=>p.subarray(y*1200,(y+1)*1200).findLastIndex(v=>v>0)/4;
    assert.ok(Math.abs(edge(base)-edge(following))<5,"collar at row "+y);
  }
  raw.clear();
});

// Rotate just the original cranium around its ear midpoint and update
// the corresponding photo landmark before opening the single SAM preview.
function preturned(degrees) {
  const {data,projection} = stylePair();
  const xyz = Buffer.from(data.vertices,"base64");
  const c = Math.cos(degrees*Math.PI/180), s = Math.sin(degrees*Math.PI/180);
  for (let i=0; i<5681; i++) {
    const x = xyz.readFloatLE(i*12), z = 1-xyz.readFloatLE(i*12+8);
    xyz.writeFloatLE(c*x+s*z,i*12);
    xyz.writeFloatLE(1+s*x-c*z,i*12+8);
  }
  const depth = xyz.readFloatLE(2768*12+8);
  projection.guide.nose = [.5+xyz.readFloatLE(2768*12)*800/480/depth,.5-.235*800/640/depth,depth];
  return preview.prepareSurface({...data,vertices:xyz.toString("base64")},projection);
}

test("an already turned SAM head can look back but cannot twist past its shoulder", {skip:!pack},()=>{
  const raw = preturned(60);
  const mesh = raw.style("none");
  const ahead = gazeOnScreen(mesh.render({...portrait,followGaze:true}));
  assert.ok(ahead.span>145 && Math.abs(ahead.x-300)<35,"looks back towards the front");
  const rear = {...portrait,yaw:115*Math.PI/180};
  const away = gazeOnScreen(mesh.render({...rear,followGaze:true}));
  assert.ok(away.span<135 && away.x<265,"stays in three-quarter view beyond the shoulder");
  assert.deepEqual(mesh.render({...portrait,yaw:-Math.PI/2,followGaze:true}),
    mesh.render({...portrait,yaw:-Math.PI/2}),"released behind the generated head");
  raw.clear();
});

test("a contradictory head and torso direction preserves the original styled pose", {skip:!pack},()=>{
  const raw = preturned(165);
  const mesh = raw.style("short");
  const frame = {...portrait,yaw:2.2};
  const base = mesh.render(frame);
  assert.ok(mesh.render({...frame,followGaze:true}).every((v,i)=>v===base[i]));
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
