const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const {stylePair} = require("./pose-style-fixture.cjs");
const bundled = require("./web/pose-female.js");

// Optional original data, never an executable supplied by the caller.
function renderer(pack) {
  const source = fs.readFileSync(__dirname+"/web/pose-model.js","utf8");
  return vm.runInNewContext(source+"\nPoseModel",{PoseFemale:[bundled[0],bundled[1],pack],atob});
}
const resource = process.env.LUMA_TEST_LMF2;
const model = renderer(resource ? fs.readFileSync(resource).toString("base64") : bundled[2]);
if (resource) assert.ok(model.originals);
const withOriginals = {skip:!model.originals};
const frame = {width:360,height:480};

test("no original style references leaves the exact SAM preview available", () => {
  const {data,projection} = stylePair();
  const raw = renderer().prepareSurface(data,projection);
  assert.equal(raw.canStyle,false);
  assert.equal(raw.style("short"),null);
  assert.ok(raw.render(frame).some(Boolean));
  raw.clear();
});

test("a missing or mismatched guide cannot provide a styled surface", withOriginals, () => {
  const {data,projection} = stylePair();
  const matched = model.prepareSurface(data,projection);
  assert.equal(matched.canStyle,true);
  assert.ok(matched.style("short"));
  matched.clear();
  const wrong = structuredClone(projection.guide);
  [wrong.leftWrist,wrong.rightWrist] = [wrong.rightWrist,wrong.leftWrist];
  for (const guide of [null,wrong]) {
    const raw = model.prepareSurface(data,{...projection,guide});
    assert.equal(raw.canStyle,false);
    assert.equal(raw.style("short"),null);
    assert.ok(raw.render(frame).some(Boolean));
    raw.clear();
  }
});

test("native styling changes local features and releases every replaced view",withOriginals,()=>{
  const {data,projection} = stylePair();
  const raw = model.prepareSurface(data,projection);
  assert.equal(raw.canStyle,true);
  const before = raw.render(frame);
  const mild = raw.style("none"), after = mild.render(frame);
  assert.notDeepEqual(after,before);
  assert.deepEqual(raw.render(frame),before);
  const short = raw.style("short");
  assert.throws(()=>mild.render(frame));
  assert.notDeepEqual(short.render(frame),after);
  assert.deepEqual(raw.render(frame),before);
  raw.clear();
  assert.throws(()=>short.render(frame));
  assert.throws(()=>raw.render(frame));
  assert.equal(raw.canStyle,false);
  assert.equal(raw.style("short"),null);
});

test("corrupt cranial or torso landmarks never invent an orientation",withOriginals,()=>{
  const {data,projection} = stylePair();
  for (const [a,b] of [[225,3111],[2810,225],[2818,2768],[6688,7810],[6644,7854],
                        [5681,7021],[5770,8906]]) {
    const bytes = Buffer.from(data.vertices,"base64");
    bytes.copy(bytes,12*a,12*b,12*b+12);
    const raw = model.prepareSurface({...data,vertices:bytes.toString("base64")},projection);
    assert.equal(raw.canStyle,false,"invalid ring "+a);
    assert.equal(raw.style("short"),null);
    assert.ok(raw.render(frame).some(Boolean));
    raw.clear();
  }
});

test("all hair options stay on one SAM camera in photo and whole-body views",withOriginals,()=>{
  const {data,projection} = stylePair();
  const raw = model.prepareSurface(data,projection);
  const photo = {...frame,photo:{left:-30,top:-22,width:408,height:544}};
  const orbit = {...frame,whole:true,yaw:.96,pitch:-.18};
  const views = [photo,orbit], reference = views.map(view=>raw.render(view));
  const fingerprints = new Set();
  const head = raw.style("none");
  const bald = head.render(frame), unmodified = raw.render(frame);
  const different = (top,bottom) => {
    const a = top*frame.width*4, b = bottom*frame.width*4;
    return bald.subarray(a,b).some((value,i)=>value!==unmodified[a+i]);
  };
  assert.ok(different(45,120),"the face is shaped even with no hair");
  assert.ok(different(155,230),"the torso is shaped independently");
  for (const hair of ["none","crop","short","long","waves","pony","twin","lowPony","bun","doubleBun"]) {
    const style = raw.style(hair);
    assert.ok(style,hair);
    for (const [i,view] of views.entries()) {
      const rgba = style.render(view);
      const native = reference[i];
      assert.deepEqual(raw.render(view),native);
      const start = 4*view.width*Math.floor(view.height*.74);
      assert.ok(native.subarray(start).some(Boolean));
      assert.deepEqual(rgba.subarray(start),native.subarray(start),"stable lower legs and camera for "+hair);
      if (i===1) fingerprints.add(require("node:crypto").createHash("sha256").update(rgba).digest("hex"));
    }
  }
  assert.equal(fingerprints.size,10);
  const last = raw.style("short");
  const active = last.render(frame);
  assert.equal(raw.style("unavailable"),null);
  assert.deepEqual(last.render(frame),active);
  assert.deepEqual(raw.render(photo),reference[0]);
  assert.ok(raw.style("short"));
  assert.throws(()=>last.render(frame));
  raw.clear();
});

test("rotating a close crop past the camera does not zoom the feet when hair crosses it",withOriginals,()=>{
  const {data,projection} = stylePair();
  const bytes = Buffer.from(data.vertices,"base64"), scale = 4.5;
  for (let i=0; i<bytes.length; i+=4) {
    const origin = i%12===8 ? 1 : 0;
    bytes.writeFloatLE(origin+scale*(bytes.readFloatLE(i)-origin),i);
  }
  for (const ray of Object.values(projection.guide)) {
    const z = 1+scale*(ray[2]-1);
    for (let i=0; i<2; i++) ray[i] = .5+scale*(ray[i]-.5)*ray[2]/z;
    ray[2] = z;
  }
  const raw = model.prepareSurface({...data,vertices:bytes.toString("base64")},projection);
  const view = {...frame,pitch:1,photo:{left:60,top:80,width:240,height:320}};
  const feet = layer=>layer.render(view).subarray(4*view.width*330);
  const reference = feet(raw);
  assert.ok(reference.some(Boolean));
  assert.ok(feet(raw.style("short")).every((v,i)=>v===reference[i]));
  raw.clear();
});

test("short layers follow a wider crown even when ears and head angle stay fixed",withOriginals,()=>{
  const {data,projection} = stylePair();
  const view = {width:720,height:960};
  function area(scale) {
    const bytes = Buffer.from(data.vertices,"base64");
    for (let i=700; i<1000; i++) bytes.writeFloatLE(bytes.readFloatLE(12*i)*scale,12*i);
    const mesh = model.prepareSurface({...data,vertices:bytes.toString("base64")},projection);
    const pixels = mesh.style("short").render(view);
    mesh.clear();
    const crown = pixels.subarray(4*view.width*140,4*view.width*162);
    return crown.filter((v,i)=>i%4===3 && v).length;
  }
  assert.ok(area(1.07)>area(.94));
});

test("short locks lift over a higher shoulder without moving the roots",withOriginals,()=>{
  const {data,projection} = stylePair();
  const view = {width:720,height:960,dragging:true,yaw:Math.PI};
  // Keep the shoulder samples for contact but omit their triangles
  // from the drawing. Their movement must not masquerade as a change
  // in the cut when the ends fall below the neckline.
  const faces = Buffer.from(data.faces,"base64");
  for (let i=0; i<faces.length; i+=6) {
    const id = faces.readUInt16LE(i);
    if (id>=5900 && id<6200) faces.copy(faces,i,0,6);
  }
  data.faces = faces.toString("base64");
  function back(raise) {
    const bytes = Buffer.from(data.vertices,"base64");
    for (let i=5900; i<6200; i++) bytes.writeFloatLE(bytes.readFloatLE(12*i+4)-raise,12*i+4);
    const mesh = model.prepareSurface({...data,vertices:bytes.toString("base64")},projection);
    const body = mesh.style("none").render(view);
    const cut = mesh.style("short").render(view);
    mesh.clear();
    return {body,cut};
  }
  const a = back(-.012), b = back(.012);
  assert.deepEqual(a.body,b.body);
  const crown = p=>p.cut.subarray(0,4*view.width*182);
  assert.deepEqual(crown(a),crown(b));
  function hanging({body,cut}) {
    let area = 0;
    for (let i=3; i<cut.length; i+=4) if (cut[i] && !body[i]) area++;
    return area;
  }
  assert.ok(hanging(b)<hanging(a),"the raised shoulder lifts the loose ends");
});

test("the Lady face replaces the SAM face without a second surface underneath",withOriginals,()=>{
  const {data,projection} = stylePair();
  const view = {width:720,height:960,dragging:true};
  function face(bump) {
    const bytes = Buffer.from(data.vertices,"base64");
    bytes.writeFloatLE(1-bump,12*840+8);
    const mesh = model.prepareSurface({...data,vertices:bytes.toString("base64")},projection);
    const raw = mesh.render(view);
    const lady = mesh.style("none","lady").render(view);
    mesh.clear();
    return {raw,lady};
  }
  const a = face(.045), b = face(.092);
  assert.ok(a.raw.some((v,i)=>v!==b.raw[i]));
  assert.ok(a.lady.every((v,i)=>v===b.lady[i]));
  for (const x of [339,381]) {
    const eyes = [];
    for (let y=176; y<197; y++) for (let u=x-10; u<=x+10; u++) {
      const j = (y*view.width+u)*4;
      if (a.lady[j+3]) eyes.push(a.lady[j]);
    }
    assert.ok(eyes.some(v=>v<100),"an authored eye must be visible");
  }
});
