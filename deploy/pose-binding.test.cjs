const test = require("node:test");
const assert = require("node:assert/strict");
const pose = require("./web/pose-model.js");

const delta = (a,b) => a.map((v,i) => v-b[i]);
const cross = ([x,y,z],[u,v,w]) => [y*w-z*v,z*u-x*w,x*v-y*u];
const dot = (a,b) => a.reduce((s,v,i) => s+v*b[i],0);
function front(body) {
  const axis = cross(delta(body.leftShoulder,body.rightShoulder),body.centerShoulder);
  return axis.map(x => x/Math.hypot(...axis));
}
function photo(points) {
  const joints = {};
  for (const [name,[x,y,confidence=.9]] of Object.entries(points)) {
    joints[name] = {x,y,confidence,visibility:confidence>=.7 ? "visible" : "unknown"};
  }
  return {width:1000,height:1000,joints,allowEstimate:true};
}

test("a cropped profile faces the observed nose on either side without exchanging shoulders", () => {
  for (const sign of [1,-1]) {
    const row = photo({nose:[.5+sign*.09,.15],leftShoulder:[.535,.44,.5],
      rightShoulder:[.465,.46],rightElbow:[.45,.84,.6]});
    const {body,view,evidence,sources} = pose.fromPhoto(row);
    const cam = pose.camera({...row,...view});
    assert.ok(cam.rotate(front(body))[0]*sign > .8);
    assert.ok(cam.rotate(front(body))[2]>0);
    for (const key of ["leftShoulder","rightShoulder"]) {
      const [u,v] = cam.project(body[key]), p = row.joints[key];
      assert.ok(Math.hypot(u-1000*p.x,v-1000*p.y)<1);
    }
    assert.equal(evidence.centerHead.depth,"uncertain");
    assert.equal(sources.leftShoulder,"inferred");
    assert.equal(sources.root,"inferred");
  }
});

test("a visible arm returning across the chest stays in front while retaining its image points", () => {
  const row = photo({nose:[.5,.08],leftShoulder:[.62,.26],rightShoulder:[.38,.26],
    root:[.5,.78],rightElbow:[.27,.50],rightWrist:[.44,.54]});
  const {body,view,evidence} = pose.fromPhoto(row);
  const cam = pose.camera({...row,...view});
  assert.ok(dot(delta(body.rightWrist,body.centerShoulder),front(body)) > .08);
  for (const key of ["rightElbow","rightWrist"]) {
    const p = row.joints[key], [x,y] = cam.project(body[key]);
    assert.ok(Math.hypot(x-1000*p.x,y-1000*p.y)<1);
    assert.equal(evidence[key].depth,"uncertain");
  }
  row.joints.rightWrist.visibility="occluded";
  const unknown = pose.fromPhoto(row);
  assert.equal(unknown.evidence.rightWrist.visibility,"occluded");
  assert.equal(unknown.sources.rightWrist,"inferred");
  assert.notDeepEqual(unknown.body.rightElbow,body.rightElbow);
});

test("a weak torso does not erase measured evidence or certify dependent limbs", () => {
  const row = photo({nose:[.5,.11],leftShoulder:[.64,.28,.6],rightShoulder:[.36,.28,.58],
    root:[.5,.7,.34],leftElbow:[.66,.48],leftWrist:[.62,.64],rightElbow:[.33,.5,.55]});
  const {sources,evidence} = pose.fromPhoto(row);
  for (const k of ["centerHead","leftElbow","leftWrist"]) {
    assert.equal(evidence[k].visibility,"visible");
    assert.equal(evidence[k].confidence,.9);
    assert.equal(evidence[k].depth,"uncertain");
    assert.equal(sources[k],"inferred");
  }
  assert.equal(evidence.rightElbow.visibility,"unknown");
  assert.equal(evidence.rightWrist.visibility,"missing");
  assert.equal(pose.visibleParts(sources)("leftWrist"),false);
});

test("a returning forearm clears the waist along the segment on both anatomical sides", () => {
  for (const sign of [1,-1]) {
    const side = sign===1 ? "right" : "left";
    const row = photo({nose:[.5,.1],leftShoulder:[.625,.26],rightShoulder:[.375,.26],
      root:[.5,.78],[side+"Elbow"]:[.5-sign*.277,.483],[side+"Wrist"]:[.5-sign*.069,.526]});
    const {body,view,evidence} = pose.fromPhoto(row);
    const camera = pose.camera({...row,...view});
    const arm = [side+"Elbow",side+"Wrist"];
    const [e,w] = arm.map(k=>body[k]);
    for (const t of [.55,.7,.85,1]) {
      const point = e.map((v,i)=>v+t*(w[i]-v));
      assert.ok(dot(delta(point,body.centerShoulder),front(body)) >= .15);
    }
    for (const key of arm) {
      const [x,y] = camera.project(body[key]), p = row.joints[key];
      assert.ok(Math.hypot(x-1000*p.x,y-1000*p.y)<(key===arm[0] ? 24 : 1));
      assert.equal(evidence[key].depth,"uncertain");
    }
    assert.ok(Math.abs(Math.hypot(...delta(e,w))-.26)<1e-6);
    assert.ok(Math.abs(Math.hypot(...delta(e,body[side+"Shoulder"]))-.30)<1e-6);
  }
});

test("local head turn rotates the head and hair without moving joints or using gaze as yaw", () => {
  const row = photo({nose:[.5,.1],leftShoulder:[.68,.25],rightShoulder:[.32,.25],root:[.5,.77]});
  const normal = pose.fromPhoto(row);
  const right = pose.fromPhoto({...row,direction:{turn:"right",gaze:"left"}});
  const left = pose.fromPhoto({...row,direction:{turn:"left",gaze:"left"}});
  assert.ok(right.headTurn > 0 && left.headTurn < 0);
  assert.deepEqual(right.body,normal.body);
  assert.deepEqual(right.view,normal.view);
  assert.equal(pose.fromPhoto({...row,direction:{gaze:"right"}}).headTurn,0);
  const render = fit => Buffer.from(pose.render(fit.body,
    {width:320,height:440,figure:"female",hair:"bun",headTurn:fit.headTurn}));
  assert.ok(!render(right).equals(render(left)));
  assert.ok(render(normal).equals(render(pose.fromPhoto({...row,direction:{gaze:"left"}}))));
});

// Coordinate-only contract checks. Accuracy and rendering are measured on
// checksum-verified photographs by Benchmarks/Pose/grade_hmr.py.
function guidedCrop() {
  const guide={
    nose:[.55,.14,.94],leftShoulder:[.68,.38,.99],rightShoulder:[.32,.38,1.01],
    leftElbow:[.75,.64,.97],rightElbow:[.25,.65,.95],
    leftWrist:[.73,.90,.92],rightWrist:[.45,.6,.86],
    leftHip:[.60,1.02,.99],rightHip:[.40,1.02,1.01],
    leftKnee:[.61,1.42,.95],rightKnee:[.38,1.46,.95],
    leftAnkle:[.61,1.95,1.01],rightAnkle:[.39,1.95,1.02]
  };
  const joints=Object.fromEntries(Object.entries(guide).filter(([,p])=>p[1]<1)
    .map(([key,[x,y]])=>[key,[x,y,key==="rightElbow" ? .5 : .9]]));
  return {...photo(joints),guide};
}

// The bundled face's midline tip is 29 mm below the skull pivot and
// 109 mm in front of it. Test the surface, not the centre of the head.
function projectedTip(row,fit) {
  const {body,headTurn}=fit;
  const normalize=a=>a.map(v=>v/Math.hypot(...a));
  const up=normalize(delta(body.centerHead,body.centerShoulder));
  const forward=normalize(cross(delta(body.leftShoulder,body.rightShoulder),up));
  const side=cross(up,forward);
  const tip=body.centerHead.map((v,i)=>v-.029*up[i]+.109*(
    Math.cos(headTurn)*forward[i]+Math.sin(headTurn)*side[i]));
  return pose.camera({...row,...fit.view}).project(tip).slice(0,2);
}

test("v4 fits a visible nose on the face without moving the camera, shoulders or limbs", () => {
  const row=guidedCrop();
  const ref=pose.fromPhoto(row);
  for (const x of [.51,.59]) {
    row.joints.nose.x=x;
    row.joints.nose.y=.19;
    const fit=pose.fromPhoto(row);
    const tip=projectedTip(row,fit);
    assert.ok(Math.hypot(tip[0]-1000*x,tip[1]-190)<20,`nose projected at ${tip}`);
    assert.equal(fit.sources.centerHead,"original");
    assert.equal(fit.evidence.centerHead.depth,"uncertain");
    assert.deepEqual(fit.view,ref.view);
    for (const k of Object.keys(ref.body)) {
      if (k!=="centerHead") assert.deepEqual(fit.body[k],ref.body[k]);
    }
    assert.ok(Math.abs(Math.hypot(...delta(fit.body.centerHead,fit.body.centerShoulder))-.195)<1e-8);
  }
});

test("a guide alone estimates a face, without promoting missing or weak nose evidence", () => {
  const row=guidedCrop();
  delete row.joints.nose;
  row.direction={turn:"right"};
  const missing=pose.fromPhoto(row);
  assert.equal(missing.evidence.centerHead.visibility,"missing");
  assert.equal(missing.sources.centerHead,"inferred");
  assert.equal(missing.headTurn,0);
  const [x,y]=projectedTip(row,missing);
  assert.ok(Math.hypot(x-550,y-140)<60);
  row.joints.nose={x:.5,y:.24,confidence:.55,visibility:"unknown"};
  const weak=pose.fromPhoto(row);
  assert.deepEqual(weak.body,missing.body);
  assert.equal(weak.evidence.centerHead.confidence,.55);
  assert.equal(weak.sources.centerHead,"inferred");
  assert.equal(weak.headTurn,0);
});

test("a guided turn keeps the nose in place and gaze cannot rotate the mesh", () => {
  const row=guidedCrop();
  Object.assign(row.joints.nose,{x:.54,y:.19});
  for (const turn of ["left","right"]) {
    const fit=pose.fromPhoto({...row,direction:{turn}});
    assert.equal(Math.sign(fit.headTurn),turn==="left" ? -1 : 1);
    const [x,y]=projectedTip(row,fit);
    assert.ok(Math.hypot(x-540,y-190)<12);
    assert.deepEqual(fit,pose.fromPhoto({...row,direction:{turn,gaze:"right"}}));
  }
});

test("v4 retains a measured wrist without certifying the weak elbow or the absent hips", () => {
  const row=guidedCrop(), original=structuredClone(row);
  const fit=pose.fromPhoto(row);
  assert.equal(fit.guided,true);
  assert.equal(fit.upperOnly,true);
  assert.equal(fit.sources.rightWrist,"inferred");
  assert.equal(fit.evidence.rightWrist.visibility,"visible");
  assert.equal(fit.evidence.rightElbow.confidence,.5);
  assert.equal(fit.sources.leftWrist,"original");
  assert.equal(fit.sources.root,"inferred");
  assert.equal(fit.evidence.leftHip.visibility,"missing");
  assert.ok(Object.values(fit.evidence).every(p=>p.depth==="uncertain"));
  const cam=pose.camera({...row,...fit.view});
  assert.ok(cam.project(fit.body.rightWrist)[2]>cam.project(fit.body.rightElbow)[2]);
  for (const key of ["Shoulder","Elbow","Wrist","Hip","Knee","Ankle"]) {
    const length=(body,a,b)=>Math.hypot(...delta(body[a],body[b]));
    const base=pose.demo();
    const start={Shoulder:"centerShoulder",Elbow:"leftShoulder",Wrist:"leftElbow",
      Hip:"root",Knee:"leftHip",Ankle:"leftKnee"}[key];
    assert.ok(Math.abs(length(base,"left"+key,start)-length(fit.body,"left"+key,start))<1e-8);
  }
  assert.deepEqual(row,original);
});

test("a guide without a measured torso anchor cannot admit a crop", () => {
  const row=guidedCrop();
  delete row.joints.leftShoulder;
  delete row.joints.rightShoulder;
  assert.throws(()=>pose.fromPhoto(row),/无法定位/);
});

test("insufficient or corrupted guide falls back to the same legacy projection", () => {
  const row=guidedCrop();
  const legacy=pose.fromPhoto({...row,guide:undefined});
  for (const point of [[0,.2,0],[.2,1,NaN],[.1,.2]]) {
    assert.deepEqual(pose.fromPhoto({...row,guide:{...row.guide,nose:point}}),legacy);
  }
  for (const p of Object.values(row.joints)) {
    p.confidence=.5;
    p.visibility="unknown";
  }
  const weak=pose.fromPhoto(row);
  assert.equal(weak.guided,true);
  assert.ok(Object.values(weak.sources).every(p=>p==="inferred"));
  assert.throws(()=>pose.fromPhoto({...row,allowEstimate:false}),/无法定位/);
});

test("a cropped SAM comparison uses the captured guide independently of editor head turn", () => {
  const projection={...guidedCrop(),direction:{turn:"right"}};
  assert.ok(pose.fromPhoto(projection).headTurn>0);
  const view={width:320,height:240,focus:true};
  const frame=pose.surfaceFrame(projection)(null,view);
  const opposite=pose.surfaceFrame({...projection,direction:{turn:"left"},joints:{}})(null,view);
  assert.deepEqual(frame,opposite);
  assert.ok(frame.photo.width>frame.clip.width || frame.photo.height>frame.clip.height);
  assert.equal(pose.surfaceFrame({...projection,guide:undefined}),undefined);
});
