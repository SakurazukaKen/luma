// Optional offline check against the original artists' meshes and LMR1.
// No photography or third-party assets are part of this test.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const bundled = require("./web/pose-female.js");
const resource = (file,fallback)=>file ? fs.readFileSync(file).toString("base64") : fallback;
const pack = resource(process.env.LUMA_TEST_LMF2,bundled[2]);
const rig = resource(process.env.LUMA_TEST_EDITABLE_SAM,bundled[3]);
const source = fs.readFileSync(__dirname+"/web/pose-model.js","utf8");
const model = vm.runInNewContext(source+"\nPoseModel",{PoseFemale:[bundled[0],bundled[1],pack,rig],atob});
const installed = {skip:!(pack && rig)};
const frame = {width:840,height:1056,zoom:2,panY:.42,background:"transparent",dragging:true};

function silhouette(pixels,cx,y) {
  const at = x=>pixels[4*(Math.round(y)*frame.width+x)+3]>127;
  let a = Math.round(cx), b = a;
  while (a>0 && at(a)) a--;
  while (b<frame.width-1 && at(b)) b++;
  return b-a-1;
}

function profile(id,yaw=0) {
  const input = model.reference(id), points = model.landmarks(input,id);
  const view = {...frame,yaw}, camera = model.camera(view);
  const pixels = model.prepare(input,null,id,"none")(view);
  const [cx,sy] = camera.project(points.centerShoulder);
  const [,by] = camera.project(points.root), [hx,hy] = camera.project(points.centerHead);
  const torso = by-sy;
  const shoulders = camera.scale*Math.hypot(...points.leftShoulder.map((x,i)=>x-points.rightShoulder[i]));
  let head = 0;
  for (let y=hy-.2*torso; y<hy+.08*torso; y++) head = Math.max(head,silhouette(pixels,hx,y));
  return {ratio:head/shoulders,span:t=>silhouette(pixels,cx,by-t*torso)/torso};
}

test("the head, shoulder line and torso follow the adult Maid proportions",installed,()=>{
  const maid = profile("maid"), sam = profile("sam");
  assert.ok(Math.abs(sam.ratio-maid.ratio)<.012,"bare head / shoulder pivots");
  for (const [level,limit] of [[1,.062],[.71,.065],[.5,.025],[.28,.043],[0,.04]]) {
    assert.ok(Math.abs(sam.span(level)-maid.span(level))<limit,"width at torso fraction "+level);
  }
  const side = profile("sam",Math.PI/2), reference = profile("maid",Math.PI/2);
  for (const level of [.7,.5,.13]) {
    assert.ok(Math.abs(side.span(level)-reference.span(level))<.084,"depth at torso fraction "+level);
  }
});

test("the front contour follows the Maid ribcage from the waist to the collar",installed,()=>{
  // The side silhouette separates anterior relief from back thickness.
  const view = {...frame,yaw:Math.PI/2}, camera = model.camera(view);
  function front(id) {
    const input = model.reference(id), points = model.landmarks(input,id);
    const pixels = model.prepare(input,null,id,"none")(view);
    const [x,y] = camera.project(points.root), [u,v] = camera.project(points.centerShoulder);
    return t=>{
      const cx = Math.round(x+t*(u-x)), py = Math.round(y+t*(v-y));
      let start = cx;
      while (start>0 && pixels[4*(py*view.width+start)+3]>127) start--;
      return (cx-start)/(y-v);
    };
  }
  const maid = front("maid"), sam = front("sam");
  for (const t of [.61,.73,.815,.89,.955]) {
    assert.ok(Math.abs(sam(t)-maid(t))<.036,"front at "+t);
  }
  assert.ok(sam(.815)>sam(.68)+.027,"lower arc");
  assert.ok(sam(.815)>sam(.95)+.055,"upper arc");
});

test("both arms and legs in the raised-hand pose keep Maid's slender profile",installed,()=>{
  const view = {...frame,height:1132,zoom:1.12,panY:0};
  const camera = model.camera(view);
  function crossSections(id) {
    const input = model.demo(), body = model.landmarks(input,id);
    const pixels = model.prepare(input,null,id,"none")(view);
    const torso = camera.scale*Math.hypot(...body.centerShoulder.map((x,i)=>x-body.root[i]));
    const marker = k=>camera.project(body[k]);
    return (a,b)=>{
      const [x,y] = marker(a), [u,v] = marker(b);
      const length = Math.hypot(u-x,v-y);
      // Measure normal to each projected bone, irrespective of arm angle.
      let width = 1;
      for (const sign of [-1,1]) for (let i=sign; Math.abs(i)<torso; i+=sign) {
        const px = Math.round((x+u)/2+i*(v-y)/length);
        const py = Math.round((y+v)/2-i*(u-x)/length);
        if (!(pixels[4*(py*view.width+px)+3]>127)) break;
        width++;
      }
      assert.ok(width>10 && width<torso/2,a+" should be visible and separate");
      return width/torso;
    };
  }
  const sam = crossSections("sam"), maid = crossSections("maid");
  for (const side of ["left","right"]) {
    for (const [a,b] of [["Shoulder","Elbow"],["Elbow","Wrist"],["Hip","Knee"],["Knee","Ankle"]]) {
      const delta = sam(side+a,side+b)-maid(side+a,side+b);
      assert.ok(Math.abs(delta)<.03,side+a+" width compared with Maid");
    }
  }
});
