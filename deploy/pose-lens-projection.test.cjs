const test = require("node:test");
const assert = require("node:assert/strict");
const model = require("./web/pose-model.js");
const diagonal = Math.hypot(36,24);
const frame = {width:320,height:240};
const almost = (x,y) => assert.ok(Math.abs(x-y)<1e-9,x+" != "+y);

test("the camera keeps the pivot and digital zoom independent of the focal length",()=>{
  const view={...frame,panX:.13,panY:-.09};
  const old=model.camera(view);
  for (const focal35 of [undefined,0,-1,65536,NaN,Infinity,"24"]) {
    assert.deepEqual(model.camera({...view,focal35}).project([.2,.3,.4]),old.project([.2,.3,.4]));
  }
  for (const focal35 of [20,85,65535]) {
    const lens=model.camera({...view,focal35});
    const z=400*focal35/diagonal/old.scale;
    almost(lens.distance,z);
    for (const depth of [-.4,0,.4]) {
      const [x,y,d]=lens.project([.2,.3,depth]);
      almost(d,depth);
      almost(x,320*.63+.2*old.scale*z/(z-depth));
      almost(y,240*.41-.3*old.scale*z/(z-depth));
      const large=model.camera({...view,focal35,zoom:2.5});
      almost(large.distance,z);
      almost(large.project([.2,.3,depth])[0]-320*.63,2.5*(x-320*.63));
    }
  }
});

test("off-axis photo crops and an orbit use the same projection for rendering and picking",()=>{
  const view={...frame,yaw:.46,pitch:-.18,zoom:1.7,panX:-.16,panY:.12,
    lensScale:1.23,lensX:-.16,lensY:.09,focal35:28};
  const camera=model.camera(view);
  const xyz=[.21,-.04,.34], [a,b,z]=camera.rotate(xyz);
  const [x,y,d]=camera.project(xyz), distance=view.lensScale*28/diagonal;
  const sx=320*.34+.16*camera.scale, sy=240*.62-.09*camera.scale;
  almost(x,sx+camera.scale*(a-.16)*distance/(distance-z));
  almost(y,sy+camera.scale*(-b+.09)*distance/(distance-z));
  const scaled=model.camera({...view,width:640,height:480}).project(xyz);
  almost(scaled[0],x*2); almost(scaled[1],y*2);
  const dragged=camera.unproject([x+15,y-6,d]);
  const after=camera.project(dragged);
  almost(after[0],x+15); almost(after[1],y-6); almost(after[2],d);
  camera.unproject([x,y,d]).forEach((n,i)=>almost(n,xyz[i]));
});

// A few triangles, with unused LOD slots at the median. No model or photo.
function surface(points,faces=[0,1,2]) {
  const xyz=new Float32Array(18439*3), triangles=new Uint16Array(36874*3);
  for (let i=2; i<xyz.length; i+=3) xyz[i]=1;
  points.forEach((p,i)=>xyz.set(p,3*i));
  triangles.set(faces);
  for (let i=faces.length; i<triangles.length; i+=3) triangles.set([100,101,102],i);
  const encode=a=>Buffer.from(a.buffer).toString("base64");
  return model.prepareSurface({...frame,format:"mhr-lod1-v1",vertices:encode(xyz),faces:encode(triangles)},
    frame);
}
const alpha=(image,x,y,width=frame.width)=>image[(y*width+x)*4+3];

test("the native lens moves the eye while preserving its reference plane",()=>{
  const mesh=surface([[-.2,.16,1],[.2,.16,1],[.12,-.16,.8],[0,0,1.2]]);
  const normal=mesh.render(frame);
  const wide=mesh.render({...frame,focal35:diagonal/2});
  const tele=mesh.render({...frame,focal35:diagonal*2});
  for (const pixels of [normal,wide,tele]) {
    assert.equal(alpha(pixels,85,182),255);
    assert.equal(alpha(pixels,76,182),0);
  }
  assert.equal(alpha(wide,237,20),255);
  assert.equal(alpha(normal,237,20),0);
  assert.equal(alpha(normal,220,47),255);
  assert.equal(alpha(tele,220,47),0);
  assert.deepEqual(mesh.render(frame),normal);
  assert.deepEqual(mesh.render({...frame,focal35:diagonal}),normal);
  const fit=(focal35)=>mesh.render({...frame,whole:true,focal35});
  assert.ok(!Buffer.from(fit(20)).equals(Buffer.from(fit(100))));
  mesh.clear();
});

test("a triangle crossing the eye is clipped, including in the fast drag path",()=>{
  const mesh=surface([[-.11,.13,1],[.11,.13,1],[0,-.09,.6],[0,0,1.4]]);
  for (const dragging of [false,true]) {
    const pixels=mesh.render({...frame,focal35:diagonal/4,dragging});
    assert.equal(alpha(pixels,160,15),255);
    assert.equal(alpha(pixels,160,180),0);
    assert.equal(alpha(pixels,20,160),0);
  }
  mesh.clear();
});

test("the perspective floor recedes even at zero pitch and stays bounded at near crossings",()=>{
  const view={...frame,ground:true,focal35:18};
  const scene=model.prepare(model.demo(),null,"neutral");
  const mask=scene({...view,ground:false});
  const floor=scene(view);
  const extraRows=new Set();
  for (let y=0;y<frame.height;y++) for (let x=0;x<frame.width;x++) {
    if (!alpha(mask,x,y) && alpha(floor,x,y)) extraRows.add(y);
  }
  assert.ok(extraRows.size>20);
  const wide=scene({...view,focal35:4,pitch:.6,yaw:.7});
  assert.equal(wide.length,frame.width*frame.height*4);
});

test("projected editing landmarks and pixels agree on a forward hand",()=>{
  const body={...model.demo(),leftElbow:[.22,.48,.28],leftWrist:[.26,.49,.53]};
  const pose=model.landmarks(body,"neutral");
  const render=model.prepare(body,null,"neutral");
  const frame={width:400,height:520};
  const root=render(frame);
  for (const focal35 of [19,85]) {
    const view={...frame,focal35,yaw:-.12,pitch:.06};
    const pixels=render(view), [u,v]=model.camera(view).project(pose.leftWrist);
    assert.ok(alpha(pixels,Math.round(u),Math.round(v),view.width)>128);
    assert.ok(!Buffer.from(pixels).equals(Buffer.from(root)));
  }
  assert.deepEqual(render(frame),root);
});

test("unused geometry outside the view does not move contact shadows on a perspective triangle",()=>{
  const vertices=[[-.04,.08,1],[.16,.08,1],[.06,-.08,.84],[.06,0,1.16]];
  const clean=surface(vertices);
  const wider=surface([...vertices,[-1.4,.1,1]]);
  const view={...frame,focal35:18};
  assert.ok(Buffer.from(clean.render(view)).equals(Buffer.from(wider.render(view))));
  clean.clear();
  wider.clear();
});

test("perspective depth keeps an inclined foreground face in front regardless of draw order",()=>{
  const points=[[-.04,.06,.8],[.08,.06,.8],[0,-.06,.89],[-.06,.09,1.2],[.12,.09,1.2],[0,-.09,1.2]];
  const layers=[[0,1,2],[3,4,5],[0,1,2,3,4,5],[3,4,5,0,1,2]].map(faces=>surface(points,faces));
  for (const focal35 of [18,85]) {
    const view={...frame,focal35,dragging:true};
    const [front,rear,forward,reversed]=layers.map(layer=>layer.render(view));
    const pixel=(frame.width*120+160)*4;
    assert.notEqual(front[pixel],rear[pixel]);
    assert.equal(forward[pixel],front[pixel]);
    assert.deepEqual(forward,reversed);
  }
  for (const layer of layers) layer.clear();
});
