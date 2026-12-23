const test=require("node:test");
const assert=require("node:assert/strict");
const model=require("./web/pose-model.js");
const {stylePair}=require("./pose-style-fixture.cjs");
const diagonal=Math.hypot(36,24);

// Generate camera rays independently of the renderer. The pelvis is off
// the optical axis, the hips are at different depths and the arm reaches out.
function shot(focal35) {
  const body=model.demo(), width=1000,height=1200;
  const f=Math.hypot(width,height)*focal35/diagonal;
  const eye=f/470, sin=Math.sin(.2), cos=Math.cos(.2);
  const guide={},joints={};
  for (const [name,p] of Object.entries({...body,nose:body.centerHead})) {
    if (!/^(left|right|nose)/.test(name)) continue;
    const x=p[0]*cos-p[2]*sin+.22, y=p[1]+.02, z=eye-p[0]*sin-p[2]*cos;
    const u=.5+f*x/z/width, v=.5-f*y/z/height;
    guide[name]=[u,v,z/eye];
    joints[name]={x:u,y:v,visibility:"visible",confidence:.99};
  }
  return {focal35,width,height,guide,joints};
}

test("EXIF rays fit off-axis bones before letterboxing, focusing or changing viewport",()=>{
  for (const mm of [18,24,50,85,65535]) {
    const item=shot(mm), fit=model.fromPhoto(item);
    assert.equal(fit.guided,true);
    assert.equal(fit.view.focal35,mm);
    assert.ok(Math.abs(fit.view.yaw-.2)<1e-9);
    const frame=model.preparePhotoFrame(fit,item);
    for (const [width,height,focus] of [[320,800,true],[1200,630,false]]) {
      const {photo,view}=frame("neutral",{width,height,focus});
      const c=model.camera({width,height,...view});
      assert.ok(Math.abs(c.distance/(Math.hypot(item.width,item.height)*mm/diagonal/470)-1)<1e-5);
      for (const [k,p] of Object.entries(item.joints)) {
        if (k==="nose") continue;
        const [x,y]=c.project(fit.body[k]);
        assert.ok(Math.hypot(x-photo.left-p.x*photo.width,y-photo.top-p.y*photo.height)<.01,k);
      }
    }
  }
});

test("invalid lens tags never change a legacy guide, or invent observations in the 2D fallback",()=>{
  const item=shot(50);
  for (const guide of [item.guide,undefined]) {
    const old=model.fromPhoto({...item,guide,focal35:undefined});
    for (const focal35 of [0,-1,NaN,Infinity,65536,"50",true,null]) {
      assert.deepEqual(model.fromPhoto({...item,guide,focal35}),old);
    }
    const current=model.fromPhoto({...item,guide});
    assert.equal(current.view.focal35,50);
    assert.deepEqual(current.sources,old.sources);
    assert.deepEqual(current.evidence,old.evidence);
  }
});

test("the native and styled views invert the same source lens and keep the legs registered",()=>{
  const {data,projection}=stylePair();
  const focal35=24;
  const {width,height,guide}=projection;
  for (const key of Object.keys(guide)) {
    const [x,y,z]=guide[key];
    guide[key]=[.5+(x-.5)*focal35/diagonal,.5+(y-.5)*focal35/diagonal,z];
  }
  const plain=model.prepareSurface(data,projection);
  const source=model.prepareSurface(data,{...projection,focal35});
  const frame={width,height};
  const extent=pixels=>{
    let a=height,b=-1;
    for (let i=3;i<pixels.length;i+=4) if(pixels[i]) {
      const y=Math.floor(i/(width*4));
      a=Math.min(a,y); b=Math.max(b,y);
    }
    return b-a;
  };
  const raw=source.render(frame);
  assert.ok(Math.abs(extent(raw)/extent(plain.render(frame))-focal35/diagonal)<.01);
  assert.deepEqual(source.render({...frame,focal35}),raw);
  assert.equal(plain.canStyle,false);
  if (process.env.LUMA_TEST_LMF2 || model.originals) {
    const vm=require("node:vm"), fs=require("node:fs");
    const pack=process.env.LUMA_TEST_LMF2;
    const renderer=pack ? vm.runInNewContext(fs.readFileSync(__dirname+"/web/pose-model.js","utf8")+"\nPoseModel",
      {PoseFemale:[...require("./web/pose-female.js").slice(0,2),fs.readFileSync(pack).toString("base64")],atob}) : model;
    const wrong=renderer.prepareSurface(data,projection);
    assert.equal(wrong.canStyle,false);
    wrong.clear();
    const mesh=renderer.prepareSurface(data,{...projection,focal35});
    const styled=mesh.style("short");
    assert.ok(styled);
    const legs=pixels=>Buffer.from(pixels.subarray(width*(height/2+38)*4));
    for (const lens of [undefined,18,85]) {
      const view={...frame,focal35:lens};
      assert.ok(legs(styled.render(view)).equals(legs(mesh.render(view))));
    }
    mesh.clear();
  }
  source.clear(); plain.clear();
});

test("manual lens on an untagged comparison uses the uncropped source, not the canvas",()=>{
  const item=shot(diagonal);
  delete item.focal35;
  const fit=model.fromPhoto(item), layout=model.preparePhotoFrame(fit,item);
  let previous;
  for (const [width,height,focus] of [[480,640,true],[960,520,false],[960,520,true]]) {
    const {photo,view}=layout("neutral",{width,height,focus});
    assert.equal(view.focal35,undefined);
    assert.equal(model.camera({width,height,...view}).distance,undefined);
    const c=model.camera({width,height,...view,focal35:24});
    const [u,v]=c.project(fit.body.leftWrist);
    const now=[(u-photo.left)/photo.width,(v-photo.top)/photo.height,c.distance];
    if (previous) now.forEach((n,i)=>assert.ok(Math.abs(n-previous[i])<1e-8));
    previous=now;
  }
});

test("a 2D-only photo keeps the estimated bend and fixed lengths on the calibrated observation rays",()=>{
  for (const mm of [18,24,50,85]) {
    const item=shot(mm);
    delete item.guide;
    const {body,view,sources,evidence}=model.fromPhoto(item);
    const camera=model.camera({...item,...view});
    const prior=model.fromPhoto({...item,focal35:undefined});
    assert.deepEqual(sources,prior.sources);
    assert.deepEqual(evidence,prior.evidence);
    const bone=(points,a,b)=>points[b].map((n,i)=>n-points[a][i]);
    for (const side of ["left","right"]) {
      for (const [start,end] of [["Shoulder","Elbow"],["Elbow","Wrist"],["Hip","Knee"],["Knee","Ankle"]]) {
        const a=side+start, b=side+end;
        const prev=bone(prior.body,a,b), next=bone(body,a,b);
        const length=Math.hypot(...prev);
        assert.ok(Math.abs(Math.hypot(...next)-length)<1e-7);
        assert.ok(next.reduce((s,v,i)=>s+v*prev[i],0)>=.79999*length*length);
        const [x,y]=camera.project(body[b]), p=item.joints[b];
        assert.ok(Math.hypot(x-p.x*item.width,y-p.y*item.height)<7,b);
      }
    }
  }
});

test("using the lens preserves clearance of a returning forearm on either side",()=>{
  for (const side of ["left","right"]) {
    const sign=side==="left" ? 1 : -1;
    const joint=(x,y)=>({x,y,confidence:.9,visibility:"visible"});
    const joints={leftShoulder:joint(.625,.26),rightShoulder:joint(.375,.26),root:joint(.5,.78),
      [side+"Elbow"]:joint(.5+sign*.277,.483),[side+"Wrist"]:joint(.5+sign*.069,.526)};
    const item={width:1000,height:1000,joints};
    const prior=model.fromPhoto(item).body;
    for (const mm of [18,24,50,85]) {
      const {body}=model.fromPhoto({...item,focal35:mm});
      for (const key of [side+"Elbow",side+"Wrist"]) {
        assert.ok(body[key][2]>=prior[key][2]-1e-6,key);
      }
    }
  }
});
