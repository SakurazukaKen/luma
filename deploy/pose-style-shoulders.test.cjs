// Optional offline geometry checks using the original static body and rig.
// Coordinates below are fractions of shoulder half-span in the editor.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const bundled = require("./web/pose-female.js");
const bytes = (path,fallback)=>path ? fs.readFileSync(path).toString("base64") : fallback;
const pack = bytes(process.env.LUMA_TEST_LMF2,bundled[2]);
const rig = bytes(process.env.LUMA_TEST_EDITABLE_SAM,bundled[3]);
const installed = {skip:!(pack && rig)};
const source = fs.readFileSync(__dirname+"/web/pose-model.js","utf8");
const model = vm.runInNewContext(source+"\nPoseModel",{PoseFemale:[bundled[0],bundled[1],pack,rig],atob});

function outline(input,yaw=0,figure="sam",face="maid") {
  const points = model.landmarks(input,figure);
  const half = Math.hypot(...points.leftShoulder.map((v,i)=>v-points.rightShoulder[i]))/2;
  const width = 800, height = 420, scale = 200/half;
  const view = {width,height,yaw,background:"transparent",dragging:true,
    zoom:scale/model.camera({width,height}).scale,panY:points.centerShoulder[1]*scale/height};
  const pixels = model.prepare(input,null,figure,"none",0,face)(view);
  const [cx,cy] = model.camera(view).project(points.centerShoulder);
  const at = (x,y)=>pixels[4*(y*width+x)+3]>127;
  return {
    top(u) {
      const x = Math.round(cx+u*200);
      let y = Math.round(cy);
      while (y<height && !at(x,y)) y++;
      while (y>0 && at(x,y-1)) y--;
      return (cy-y)/200;
    },
    under(u) {
      const x = Math.round(cx+u*200);
      let y = Math.round(cy);
      while (y<height && at(x,y)) y++;
      return (y-cy)/200;
    },
    edge(h,sign=1) {
      assert.ok(sign===1 || sign===-1);
      const y = Math.round(cy-h*200);
      let x = Math.round(cx);
      while (x>=0 && x<width && at(x,y)) x+=sign;
      return sign*(x-cx)/200;
    }
  };
}

test("turning the SAM to profile shows a continuous nape on each head sculpt",installed,()=>{
  const pose = model.reference("sam");
  for (const face of Object.keys(model.samFaces)) {
    const side = outline(pose,Math.PI/2,"sam",face);
    // The neck must not pinch inside both the back and the skull at the seam.
    const limit = Math.min(side.edge(.41),side.edge(.61))-.02;
    for (const h of [.46,.49,.52,.55,.58]) {
      assert.ok(side.edge(h)>=limit,face+" nape at "+h);
    }
  }
});

test("relaxed shoulders follow the Maid slope and round off into each arm",installed,()=>{
  const pose = model.reference("sam");
  const reference = outline(pose,0,"maid");
  const sam = outline(pose);
  for (const sign of [1,-1]) {
    for (const u of [.32,.58,.72,.84,.94,1.04,1.14]) {
      assert.ok(Math.abs(sam.top(sign*u)-reference.top(sign*u))<.065,"shoulder at "+sign*u);
    }
    // No isolated, almost vertical ledge before the arm slopes away.
    const outer = [.91,1,1.09,1.18,1.27].map(u=>sam.top(sign*u));
    for (let i=1; i<outer.length-1; i++) {
      assert.ok(Math.abs(outer[i-1]-2*outer[i]+outer[i+1])<.07,"shoulder cap "+i);
    }
  }
});

test("a lifted arm opens at the shoulder without stretching the upper ribs into the arm",installed,()=>{
  const pose = model.demo();
  const reference = outline(pose,0,"maid"), sam = outline(pose);
  // Compare at the shoulder pivot. Farther down the arm the organic
  // crease and the original artist's sharper underarm diverge.
  assert.ok(Math.abs(sam.under(1)-reference.under(1))<.055,"underarm depth");
  assert.ok(sam.under(.90)-sam.under(1.18)<.185,"underarm joins upper ribs");
  assert.ok(sam.under(1.4)>.33,"retain the upper arm");
});

test("in profile the neck rises out of the collar instead of a straight diagonal to the chin",installed,()=>{
  const side = outline(model.reference("sam"),-Math.PI/2);
  const lower = side.edge(.17)-side.edge(.35);
  const upper = side.edge(.35)-side.edge(.53);
  assert.ok(lower>upper+.035,"the collar slopes inward faster than the throat");
  assert.ok(side.edge(.53)>.09,"the throat meets the chin");
});

test("with arms lowered each deltoid rounds into the upper arm",installed,()=>{
  const pose = model.reference("sam");
  for (const sign of [1,-1]) {
    const side = sign>0 ? "left" : "right";
    const [x,y,z] = pose[side+"Shoulder"];
    pose[side+"Elbow"] = [x+sign*.038,y-.30,z];
    pose[side+"Wrist"] = [x+sign*.060,y-.58,z+.061];
  }
  const down = outline(model.fit(pose));
  for (const sign of [1,-1]) {
    assert.ok(down.edge(0,sign)<down.edge(-.22,sign),"no ledge at the shoulder");
    assert.ok(down.edge(-.22,sign)>1.13,"preserve arm volume");
  }
});

test("lifting the arm keeps the projected clavicle and upper arm connected through rotation",installed,()=>{
  const pose = model.reference("sam"), [x,y,z] = pose.leftShoulder;
  pose.leftElbow = [x+.15,y+.257,z+.03];
  pose.leftWrist = [x+.11,y+.537,z+.07];
  const input = model.fit(pose), points = model.landmarks(input,"sam");
  const render = model.prepare(input,null,"sam","none");
  for (const yaw of [0,.8,Math.PI]) {
    const view = {width:450,height:640,yaw,dragging:true,background:"transparent"};
    const project = model.camera(view).project;
    const pixels = render(view);
    for (const side of ["left","right"]) {
      const shoulder = points[side+"Shoulder"];
      for (const other of [points.centerShoulder,points[side+"Elbow"]]) {
        for (let i=0; i<=12; i++) {
          const v = shoulder.map((a,k)=>a+(other[k]-a)*i/12);
          const [u,w] = project(v).map(Math.round);
          assert.ok(pixels[4*(w*view.width+u)+3]>127,side+" shoulder chain at yaw "+yaw);
        }
      }
    }
  }
  assert.deepEqual(model.landmarks(input,"sam"),points);
});
