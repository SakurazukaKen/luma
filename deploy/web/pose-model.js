// Shared by the bundled Mac window, the PWA and headless exports. Metres,
// subject's left/right, +Y up, +Z towards a front camera. Never retain inputs.
const PoseModel = (() => {
  const add = (a, b) => a.map((v, i) => v + b[i]);
  const sub = (a, b) => a.map((v, i) => v - b[i]);
  const mul = (a, k) => a.map(v => v * k);
  const dot = (a, b) => a[0]*b[0] + a[1]*b[1] + a[2]*b[2];
  const cross = ([x,y,z], [u,v,w]) => [y*w-z*v, z*u-x*w, x*v-y*u];
  function unit(a) {
    const length = Math.hypot(...a);
    if (!(length > 1e-8 && Number.isFinite(length))) throw Error("无法确定白模方向");
    return mul(a, 1 / length);
  }
  const lengths = {torso:.52, head:.195, shoulder:.18, hip:.105, elbow:.30, wrist:.26, knee:.425, ankle:.42, sole:.077};
  const shapes = new Map();
  function shapeFor(figure) {
    if (figure!=="sam") return shapes.get(figure);
    const rig = editableRig();
    if (!rig) throw Error("SAM 造型资源不可用");
    return rig;
  }
  function landmarks(points,figure=data[3]===undefined ? undefined : "sam") {
    return retarget(points,shapeFor(figure)?.rig || lengths);
  }
  const sides = [["left", 1], ["right", -1]];
  function fit(points) { return retarget(points,lengths); }
  function retarget(points,rig) {
    function direction(from, to) {
      const pair = [points[from], points[to]];
      if (!pair.every(p => Array.isArray(p) && p.length === 3 && p.every(Number.isFinite))) {
        throw Error("缺少有效三维关节");
      }
      return unit(sub(pair[1], pair[0]));
    }
    const up = direction("root", "centerShoulder");
    const across = direction("rightShoulder", "leftShoulder");
    const hips = direction("rightHip", "leftHip");
    const neck = mul(up, rig.torso);
    const head = direction("centerShoulder", "centerHead");
    const body = {root: [0,0,0], centerShoulder: neck, centerHead: add(neck, mul(head, rig.head))};
    for (const [side, sign] of sides) {
      body[side + "Shoulder"] = add(neck, mul(across, sign * rig.shoulder));
      body[side + "Hip"] = mul(hips, sign * rig.hip);
      function extend(start, end, length) {
        body[side + end] = add(body[side + start], mul(direction(side + start, side + end), length));
      }
      extend("Shoulder", "Elbow", rig.elbow);
      extend("Elbow", "Wrist", rig.wrist);
      extend("Hip", "Knee", rig.knee);
      extend("Knee", "Ankle", rig.ankle);
    }
    return body;
  }

  // A wrist in front of the centre plane can still put the forearm
  // inside the waist. Keep the wrist on its image ray. Clearance is
  // linear along a segment, so its minimum is at one of the endpoints.
  function clearForearm(origin, elbow, wrist, neck, front, ray) {
    const clearance = (e,w) => Math.min(dot(sub(e,neck),front),dot(sub(w,neck),front));
    const a = sub(elbow,origin), b = sub(wrist,elbow);
    const az = dot(a,ray), bz = dot(b,ray);
    const margin = .15; // canonical torso depth plus forearm radius, in metres
    let gap = clearance(elbow,wrist);
    if (az <= .02 || bz <= .02 || gap >= margin) return [elbow,wrist];

    // Gradient of the two positive depth roots with respect to projected
    // elbow position. Its camera-depth component is zero.
    const gradient = sub(mul(b,1/bz),mul(a,1/az));
    if (Math.hypot(...gradient) < .01) return [elbow,wrist];
    const step = mul(unit(gradient),.002);
    let upper = sub(a,mul(ray,az)), lower = sub(b,mul(ray,bz));
    // Bound projected elbow drift to 2 cm on the canonical rig.
    for (let i=0;i<10 && gap<margin;i++) {
      upper = add(upper,step);
      lower = sub(lower,step);
      const u = lengths.elbow**2-dot(upper,upper), v = lengths.wrist**2-dot(lower,lower);
      if (u<=0 || v<=0) break;
      const e = add(origin,add(upper,mul(ray,Math.sqrt(u))));
      const w = add(e,add(lower,mul(ray,Math.sqrt(v))));
      const next = clearance(e,w);
      if (next <= gap) break;
      gap = next;
      elbow = e;
      wrist = w;
    }
    return [elbow,wrist];
  }

  function observations(joints) {
    const evidence = {}, sources = {};
    function record(name, usable, point=joints[name]) {
      sources[name] = usable ? "original" : "inferred";
      // A wrist can be observed even if its elbow must be inferred.
      const observed = point?.visibility === "visible" && point.confidence >= .7 &&
        point.confidence <= 1 && [point.x,point.y].every(v => Number.isFinite(v) && v >= 0 && v <= 1);
      evidence[name] = {depth:"uncertain",visibility:usable || observed ? "visible" :
        !point ? "missing" : point.visibility === "occluded" ? "occluded" : "unknown"};
      if (Number.isFinite(point?.confidence)) evidence[name].confidence = point.confidence;
    }
    return {evidence,sources,record};
  }

  function faceTurn(turn,yaw) {
    if (!["left","center","right"].includes(turn)) return 0;
    const target = turn==="right" ? .52 : turn==="left" ? -.52 : 0;
    // Do not rotate an already matching profile back to 30 degrees.
    if (target && target*yaw < 0 && Math.abs(yaw)>=Math.abs(target)) return 0;
    return Math.max(-.9,Math.min(.9,target+yaw));
  }

  const filmDiagonal = Math.hypot(36,24);
  const validFocal35 = f => Number.isFinite(f) && f>=1 && f<=65535;
  function cameraFocal(width,height,focal35) {
    const diagonal = Math.hypot(width,height);
    return validFocal35(focal35) ? diagonal*(focal35/filmDiagonal) : diagonal;
  }

  // Store the span and offsets in model space, before the display
  // crops or letterboxes the image. A zoom must not change its lens.
  function lensBasis(view,width,height) {
    const scale = camera({width,height,zoom:view.zoom}).scale;
    return {...view,lensScale:Math.hypot(width,height)/scale,
      lensX:view.panX*width/scale,lensY:view.panY*height/scale};
  }
  function photoLens(view,width,height,focal35) {
    return validFocal35(focal35) ? lensBasis({...view,focal35},width,height) : view;
  }

  // Solve one scale and two translations with fixed bone lengths. Give
  // observed landmarks priority over the model's projected rays.
  function align(body,yaw,targets,width,height,focal35) {
    const lens = camera({width,height,yaw});
    const f = focal35 ? cameraFocal(width,height,focal35) : Infinity;
    let weight=0, x=0, y=0, u=0, v=0, variance=0, covariance=0;
    for (const [key,[a,b,w]] of Object.entries(targets)) {
      // For a pinhole, (a-cx) = scale * (X + tx + (a-cx)*Z/f).
      // Move that known depth term into the regressor on each axis.
      const [px,py,z] = lens.rotate(body[key]);
      const i = px + (a-width/2)*z/f, j = py - (b-height/2)*z/f;
      weight+=w; x+=w*i; y+=w*j; u+=w*a; v+=w*b;
      variance+=w*(i*i+j*j);
      covariance+=w*(i*a-j*b);
    }
    const scale = (covariance-(x*u-y*v)/weight)/(variance-(x*x+y*y)/weight);
    if (!(scale>=12 && Number.isFinite(scale))) return null;
    // A measured target cannot be behind this camera. Avoid reversing
    // a limb when the specified lens contradicts the estimated depths.
    if (focal35 && Object.keys(targets).some(k => lens.rotate(body[k])[2]>=f/scale)) return null;
    return photoLens({yaw,pitch:0,zoom:scale/lens.scale,panX:(u-scale*x)/weight/width-.5,
      panY:(v+scale*y)/weight/height-.5},width,height,focal35);
  }

  // The guide ends on the face. The rigid head rotates about the shoulder
  // midpoint, so fit its nose after the rest of the camera-space rig is fixed.
  function fitHead(body,rig,lens,ray,{u,v,observed,turn}) {
    const neck=body.centerShoulder, up=unit(neck);
    if (Math.hypot(...ray)<1e-6) return up;
    const across=unit(sub(body.leftShoulder,body.rightShoulder));
    const [side,,front]=frame(up,across);
    const [x,y]=lens.project(neck);
    const dx=(u-x)/lens.scale, dy=(y-v)/lens.scale;
    // Approximate midline landmark in the head frame, in metres. Keep one
    // pose across figures, with each mesh's own neck length and bind frame.
    const rise=rig.head-.025, reach=.105;
    const prior=mul(unit(ray),Math.hypot(rise,reach));
    let best=Infinity, lean=0, bend=0, result=up;
    function consider(roll,pitch) {
      if (Math.abs(roll)>.8 || Math.abs(pitch)>1) return;
      const pitched=add(mul(up,Math.cos(pitch)),mul(front,Math.sin(pitch)));
      const axis=add(mul(side,Math.sin(roll)),mul(pitched,Math.cos(roll)));
      const facing=headFrame(axis,across,front,turn)[2];
      const tip=add(mul(axis,rise),mul(facing,reach));
      const d=sub(tip,prior);
      // The 3D prior disambiguates the depth branches. Prefer a smaller
      // rotation when several angles project onto the same image point.
      let ex=tip[0]-dx, ey=tip[1]-dy;
      if (lens.lens) {
        const [tx,ty]=lens.project(add(neck,tip));
        ex=(tx-u)/lens.scale; ey=(v-ty)/lens.scale;
      }
      const loss=ex**2+ey**2+(observed ? .05 : .3)*dot(d,d)
        +.0003*(roll**2+pitch**2);
      if (loss<best) { best=loss; lean=roll; bend=pitch; result=axis; }
    }
    // Search both branches before refining a bounded neighbourhood.
    for (let i=-2;i<=2;i++) for (let j=-2;j<=2;j++) consider(i*.4,j*.5);
    for (let step=.25;step>=1/256;step/=2) {
      const a=lean, b=bend;
      for (let i=-1;i<=1;i++) for (let j=-1;j<=1;j++) consider(a+i*step,b+j*step);
    }
    return result;
  }

  // Alternate camera fitting and fixed-length rotations. Each rotation
  // moves an entire chain. A spring to the initial direction retains the
  // guide's depth sign even for nearly straight or foreshortened limbs.
  function bindGuide(points,targets,width,height,nose,focal35) {
    const rig=shapes.get("lady")?.rig || lengths;
    const base=retarget(points,rig);
    const toMetres=rig.torso/Math.hypot(...sub(points.centerShoulder,points.root));
    const body={...base};
    const arms=sides.map(([s])=>[s+"Shoulder",s+"Elbow",s+"Wrist"]);
    const legs=sides.map(([s])=>[s+"Hip",s+"Knee",s+"Ankle"]);
    for (let pass=0;pass<20;pass++) {
      const view=align(body,0,targets,width,height,focal35);
      if (!view) return null;
      const lens=camera({width,height,...view});
      function rotate(parent,chain,opposite=[]) {
        const key=chain[0], rest=sub(base[key],base[parent]);
        const vector=sub(body[key],body[parent]);
        let dx=0, dy=0, dz=0, total=0;
        for (const [keys,sign] of [[chain,1],[opposite,-1]]) {
          for (const k of keys) {
            if (!targets[k]) continue;
            const [u,v,w]=targets[k], [x,y,z]=lens.project(body[k]);
            const shrink=focal35 ? 1-z/lens.distance : 1;
            dx+=sign*w*(u-x)*shrink/lens.scale;
            dy+=sign*w*(y-v)*shrink/lens.scale;
            dz+=sign*w*((points[k][2]-points.root[2])*toMetres-body[k][2]);
            total+=w;
          }
        }
        // Minimise weighted XY error + a 3D direction prior on a sphere.
        // The multiplier is the positive root of ||(W+mu I)^-1 b||=length.
        const prior=.05;
        const x=vector[0]*total+dx+rest[0]*prior;
        const y=vector[1]*total+dy+rest[1]*prior;
        // Regularise accumulated depth error as well as local rotations.
        // Keep the same near/far branch for each bone.
        const depthWeight=.05, sign=Math.sign(rest[2]);
        const z=rest[2]*prior+sign*depthWeight*Math.max(0,sign*(vector[2]*total+dz));
        total*=1-depthWeight;
        const radius=Math.hypot(...rest);
        let lo=0, hi=Math.hypot(x,y,z)/radius;
        for (let i=0;i<18;i++) {
          const mu=(lo+hi)/2;
          if ((x*x+y*y)/(total+mu)**2+(z/mu)**2>radius*radius) lo=mu;
          else hi=mu;
        }
        let next=mul(unit([x/(total+hi),y/(total+hi),z/hi]),radius);
        // Extreme proportion mismatches must not fold or reverse a limb
        // just to reach one noisy wrist/ankle observation.
        const cosine=dot(next,rest)/(radius*radius);
        if (cosine<.8) {
          const tangent=sub(next,mul(rest,cosine));
          next=Math.hypot(...tangent)<1e-8 ? rest : add(mul(rest,.8),mul(unit(tangent),.6*radius));
        }
        const shift=sub(next,vector);
        for (const k of chain) body[k]=add(body[k],shift);
        for (const k of opposite) body[k]=sub(body[k],shift);
      }
      rotate("root",["centerShoulder",...arms.flat()]);
      rotate("centerShoulder",...arms);
      rotate("root",...legs);
      for (const [a,b,c] of [...arms,...legs]) {
        rotate(a,[b,c]);
        rotate(b,[c]);
      }
    }
    const view=align(body,0,targets,width,height,focal35);
    if (!view) return null;
    const ray=sub(points.nose,points.centerShoulder);
    const axis=fitHead(body,rig,camera({width,height,...view}),ray,nose);
    body.centerHead=add(body.centerShoulder,mul(axis,rig.head));
    return body;
  }

  const guideKeys = sides.flatMap(([s]) => ["Shoulder","Elbow","Wrist","Hip","Knee","Ankle"].map(k=>s+k)).concat("nose");
  function validGuide(guide) {
    if (!guide) return false;
    for (const name of guideKeys) {
      const ray = guide[name];
      if (!Array.isArray(ray) || ray.length!==3 || !ray.every(Number.isFinite)) return false;
      const [u,v,r] = ray;
      if (u< -3 || u>4 || v< -3 || v>4 || r<.1 || r>6) return false;
    }
    return Math.abs(guide.leftHip[2]+guide.rightHip[2]-2)<=1e-5;
  }

  // v4 contains relative camera rays, not measured 3D joints. Invert the
  // pinhole projection before retargeting so front/back and left/right
  // survive the conversion to the existing fixed-length, +Z-forward rig.
  function guidedPose({width,height,joints,direction,guide,allowEstimate,focal35}) {
    if (!validGuide(guide)) return null;
    const f = cameraFocal(width,height,focal35), points = {}, targets = {}, known = new Set();
    const anchors = Object.values(joints).filter(p=>p?.confidence>=.4 && p.confidence<=1 &&
      [p.x,p.y].every(n=>Number.isFinite(n) && n>=0 && n<=1));
    if (anchors.length < 4) return null;
    const extent = axis => {
      const values = anchors.map(p=>p[axis]);
      return Math.max(...values)-Math.min(...values);
    };
    const span = Math.max(width*extent("x"),height*extent("y"));
    if (span<8) return null;
    let support = 0, torsoAnchor = false;
    for (const name of guideKeys) {
      const [u,v,r] = guide[name];
      const p = joints[name], x=u*width, y=v*height;
      const match = anchors.includes(p) && Math.hypot(x-p.x*width,y-p.y*height)<=.15*span;
      if (match) support++;
      const torso = /Hip|Shoulder/.test(name);
      if (match && torso) torsoAnchor=true;
      const visible = match && p.visibility==="visible" && p.confidence>=.7;
      if (visible) known.add(name);
      const blend = visible ? .8 : match ? .45 : 0;
      const a = match ? x+(p.x*width-x)*blend : x;
      const b = match ? y+(p.y*height-y)*blend : y;
      points[name]=[(x-width/2)*r,(height/2-y)*r,(1-r)*f];
      const weight = torso ? 3 : 1;
      if (name!=="nose") targets[name]=[a,b,weight*(visible ? 1 : match ? .5 : .08)];
    }
    if (!torsoAnchor || support<4 || support<.7*anchors.length) return null;
    const both = k => known.has("left"+k) && known.has("right"+k);
    const estimatedTorso = !both("Hip") || !both("Shoulder");
    if (estimatedTorso && !allowEstimate) return null;
    const mid = key => mul(add(points["left"+key],points["right"+key]),.5);
    points.root=mid("Hip");
    points.centerShoulder=mid("Shoulder");
    const across=sub(points.leftShoulder,points.rightShoulder);
    const up=sub(points.centerShoulder,points.root);
    if (Math.hypot(...up)<6 || Math.hypot(...cross(across,up))<.2*dot(up,up)) return null;
    points.centerHead=add(points.centerShoulder,up);
    const yaw = Math.atan2(across[2],across[0]);
    const c = Math.cos(yaw), s = Math.sin(yaw);
    const local = ([x,y,z]) => [x*c+z*s,y,z*c-x*s];
    const observed=known.has("nose");
    const headTurn=observed && c>0 ? faceTurn(direction?.turn,yaw) : 0;
    const nose={observed,turn:headTurn,u:(observed ? joints.nose.x : guide.nose[0])*width,
      v:(observed ? joints.nose.y : guide.nose[1])*height};
    let body;
    try {
      const bound=bindGuide(points,targets,width,height,nose,focal35);
      if (!bound) return null;
      body=fit(Object.fromEntries(Object.entries(bound).map(([k,p])=>[k,local(p)])));
    }
    catch { return null; }
    const view=align(body,yaw,targets,width,height,focal35);
    if (!view) return null;
    // Each original figure has different limb/torso ratios. Fit its own
    // camera and discard all targets when returning to the editor.
    const views=new Map();
    for (const id of figures()) views.set(id,align(landmarks(body,id),yaw,targets,width,height,focal35));
    const {evidence,sources,record}=observations(joints);
    record("root",both("Hip"),null);
    record("centerShoulder",both("Shoulder"),null);
    record("centerHead",both("Shoulder") && known.has("nose"),joints.nose);
    for (const [side] of sides) {
      record(side+"Shoulder",known.has(side+"Shoulder"));
      record(side+"Hip",both("Hip"));
      for (const [start,end] of [["Shoulder","Elbow"],["Elbow","Wrist"],["Hip","Knee"],["Knee","Ankle"]]) {
        record(side+end,known.has(side+end) && sources[side+start]==="original");
      }
    }
    const upperOnly = !joints.leftHip && !joints.rightHip;
    return {body,view,views,sources,evidence,estimatedTorso,upperOnly,headTurn,guided:true};
  }

  // A 2D endpoint constrains a ray, not a fixed XY. Intersect that
  // ray with a sphere about its parent, keeping the original bone
  // length and choosing the solution closest to the existing bend.
  function liftToRay(lens,start,rest,[u,v]) {
    const z=lens.rotate(start)[2], limit=lens.distance-lens.near;
    if (z>=limit) return rest;
    const q=lens.unproject([u,-v,z]);
    const ray=unit(sub(q,lens.unproject([u,-v,z-1])));
    const delta=sub(q,start), closest=sub(delta,mul(ray,dot(delta,ray)));
    const length=Math.hypot(...rest), gap=Math.hypot(...closest);
    const sign=dot(rest,ray)<0 ? -1 : 1;
    // When the ray misses the sphere the nearest point can improve an
    // overextended observation without stretching the limb or flipping it.
    const next=gap>length ? mul(closest,length/gap) :
      add(closest,mul(ray,sign*Math.sqrt(length*length-gap*gap)));
    if (dot(next,rest)<.8*length*length || lens.rotate(add(start,next))[2]>=limit) return rest;
    return next;
  }

  // Weak perspective. Estimate scale from the torso, and yaw from shoulder
  // foreshortening. One frame cannot tell which shoulder is nearer. Choose
  // one solution consistently and never claim measured depth.
  function fromPhoto({width,height,joints,direction,allowEstimate=false,guide,focal35}) {
    if (!validFocal35(focal35)) focal35=undefined;
    const unavailable = () => { throw Error("无法定位此人，请核对人物框、双肩及髋部"); };
    if (!(width > 0 && height > 0 && Number.isFinite(width+height)) || !joints) unavailable();
    if (guide) {
      const fitted=guidedPose({width,height,joints,direction,guide,allowEstimate,focal35});
      if (fitted) return fitted;
    }
    const reliable = key => joints[key]?.visibility === "visible" && joints[key].confidence >= .7;
    const pixel = key => {
      const p = joints[key];
      const valid = v => Number.isFinite(v) && v >= 0 && v <= 1;
      const weak = allowEstimate && ["unknown","visible"].includes(p?.visibility) && p.confidence >= .1;
      return (reliable(key) || weak) && valid(p.confidence) && valid(p.x) && valid(p.y)
        ? [p.x*width,-p.y*height,0] : null;
    };
    const mid = (a,b) => a && b && mul(add(a,b),.5);
    const left = pixel("leftShoulder"), right = pixel("rightShoulder");
    const neck = mid(left,right);
    const hips = mid(pixel("leftHip"),pixel("rightHip"));
    const shouldersKnown = reliable("leftShoulder") && reliable("rightShoulder");
    const hipsKnown = hips && reliable("leftHip") && reliable("rightHip");
    const root = pixel("root");
    let waist = hipsKnown ? hips : root && reliable("root") ? root : hips || root;
    if (!neck) unavailable();
    const span = sub(left,right);
    const upperOnly = !waist;
    let cropBasis;
    if (upperOnly) {
      // Only for an explicit close-up review. Extrapolate the camera
      // anchor perpendicular to the shoulders, never a measured joint.
      const [x,y] = span, width = Math.hypot(...span);
      const support = ["nose","leftElbow","rightElbow"].filter(key => {
        const p = pixel(key);
        if (!p || (key === "nose" && p[1] <= neck[1])) return false;
        const d = Math.hypot(...sub(p,neck));
        return d > width*.1 && d < width*1.8;
      });
      if (!allowEstimate || ["leftKnee","rightKnee","leftAnkle","rightAnkle"].some(pixel)) unavailable();
      // For a profile the shoulders overlap. Scale from the nose instead
      // when an upper arm corroborates the size of the visible head.
      const nose = pixel("nose");
      const head = nose && reliable("nose") && Math.hypot(...sub(nose,neck));
      if (head >= Math.max(12,width) && Math.abs(x) >= .08*head && nose[1]-neck[1] > .6*head &&
          sides.every(([s]) => joints[s+"Shoulder"].confidence >= .3) && sides.some(([s]) => {
            const p = pixel(s+"Elbow");
            if (!p || joints[s+"Elbow"].confidence < .3) return false;
            const arm = Math.hypot(...sub(p,pixel(s+"Shoulder")));
            return arm > .5*head && arm < 2.6*head;
          })) {
        cropBasis = "nose";
        waist = add(neck,[0,-head*lengths.torso/lengths.head,0]);
      } else {
        if (width < 12 || Math.abs(x) < .5*width || support.length < 2) unavailable();
        cropBasis = "shoulders";
        waist = add(neck,mul([y,-x,0],Math.sign(x)*lengths.torso/(2*lengths.shoulder)));
      }
      if (-waist[1] < .9*height) unavailable();
    }
    const up = sub(neck,waist);
    const scale = Math.hypot(...up)/.52;
    const horizontal = cross(span,unit(up))[2];
    if (scale < 12 || Math.abs(horizontal) < 1) unavailable();
    // Only an explicit single-photo request may use weak geometry. Require
    // a non-degenerate torso supported by other detected body landmarks.
    const estimatedTorso = !shouldersKnown || !(hipsKnown || (root && reliable("root")));
    if (estimatedTorso && !upperOnly) {
      const torso = Math.hypot(...up);
      const support = ["nose","leftElbow","rightElbow","leftKnee","rightKnee"].filter(key => {
        const p = pixel(key);
        if (!p) return false;
        const distance = Math.hypot(...sub(p,key.endsWith("Knee") ? waist : neck));
        return distance > .04*torso && distance < 1.5*torso;
      });
      if (support.length < 2 || Math.abs(horizontal) < .08*torso || Math.hypot(...span) > 1.6*torso) unavailable();
    }
    // A narrow shoulder line admits two depth solutions. A reliably
    // displaced nose can disambiguate the facing direction in profile.
    // Resolve in torso axes so a lean alone cannot reverse the figure.
    const nose = pixel("nose");
    const offset = nose && sub(nose,neck);
    const profile = nose && Math.abs(horizontal) < .18*scale && reliable("nose") &&
      sides.every(([side]) => joints[side+"Shoulder"].confidence >= .3) &&
      dot(offset,unit(up)) > .08*scale;
    const depthSide = profile && cross(offset,unit(up))[2] > .035*scale ? -1 : 1;
    const yaw = depthSide*Math.acos(Math.min(1,Math.max(-1,horizontal/(.36*scale))));
    const view = photoLens({yaw,pitch:0,panX:waist[0]/width-.5,panY:-waist[1]/height-.5,
      zoom:scale / camera({width,height}).scale},width,height,focal35);
    const c = Math.cos(yaw), s = Math.sin(yaw);
    const local = ([x,y,z]) => [x*c+z*s,y,z*c-x*s];
    const {evidence,sources,record}=observations(joints);
    const lens = focal35 ? camera({width,height,...view}) : null;
    function lift(delta,length,sign) {
      const [x,y] = mul(delta,1/scale);
      const z = sign*Math.sqrt(Math.max(0,length*length-x*x-y*y));
      return mul(unit(local([x,y,z])),length);
    }
    const shoulder = local(mul(unit(up),.52));
    const body = {root:[0,0,0],centerShoulder:shoulder};
    record("root",hipsKnown || (root && reliable("root")),hipsKnown ? null : joints.root);
    record("centerShoulder",shouldersKnown,null);
    const head = nose && Math.hypot(...sub(nose,neck)) > 1;
    body.centerHead = add(shoulder,head ? mul(unit(local(sub(nose,neck))),.195) : mul(unit(shoulder),.195));
    record("centerHead",head && reliable("nose") && shouldersKnown,joints.nose);

    const across = lift(span,.36,depthSide);
    const pelvic = hips && Math.hypot(...sub(pixel("leftHip"),pixel("rightHip"))) > 1
      ? lift(sub(pixel("leftHip"),pixel("rightHip")),.21,depthSide) : null;
    for (const [side,sign] of sides) {
      body[side+"Shoulder"] = add(shoulder,mul(across,sign/2));
      body[side+"Hip"] = mul(pelvic || mul(unit(across),.21),sign/2);
      record(side+"Shoulder",reliable(side+"Shoulder"));
      record(side+"Hip",pelvic && hipsKnown);
      function extend(start,end,length,bend) {
        const a = pixel(side+start), b = pixel(side+end);
        const available = a && b && Math.hypot(...sub(b,a)) > 1;
        const known = available && reliable(side+end) && sources[side+start] === "original";
        // A neutral extension if no reliable endpoints, never the demo.
        const direction = known || (allowEstimate && available)
          ? lift(sub(b,a),length,bend*Math.sign(horizontal)) : [0,-length,0];
        body[side+end] = add(body[side+start],direction);
        record(side+end,known);
      }
      extend("Shoulder","Elbow",lengths.elbow,-1);
      extend("Elbow","Wrist",lengths.wrist,1);
      // A visible forearm returning over the chest can pass through the
      // torso with the default backward elbow. Try the other depth branch
      // only for an inward bend, without changing either image endpoint.
      let protect;
      const elbow = side+"Elbow", wrist = side+"Wrist";
      if (shouldersKnown && sources[wrist] === "original" && horizontal > .12*scale) {
        const hand = sub(pixel(wrist),neck), arm = sub(pixel(elbow),neck);
        const vertical = -dot(hand,unit(up))/Math.hypot(...up);
        const lateral = v => sign*cross(v,unit(up))[2]/horizontal;
        if (vertical > 0 && vertical < .75 && Math.abs(lateral(hand)) < .5 &&
            lateral(arm) > .5 && lateral(arm)-lateral(hand) > .25) {
          const front = unit(cross(across,shoulder));
          protect = front;
          const depth = dot(sub(body[wrist],shoulder),front);
          const shift = local([0,0,-2*dot(sub(body[elbow],body[side+"Shoulder"]),[s,0,c])]);
          const alternative = depth + dot(shift,front);
          if (depth < .08 && alternative >= .08 && alternative < .35) {
            [body[elbow],body[wrist]] = clearForearm(body[side+"Shoulder"],
              add(body[elbow],shift),add(body[wrist],shift),shoulder,front,[s,0,c]);
          }
        }
      }
      extend("Hip","Knee",lengths.knee,1);
      extend("Knee","Ankle",lengths.ankle,-1);
      function refine(a,b,c,front) {
        if (!lens || sources[b]!=="original") return;
        const mid=add(body[a],liftToRay(lens,body[a],sub(body[b],body[a]),pixel(b)));
        const rest=sub(body[c],body[b]);
        const end=add(mid,sources[c]==="original" ? liftToRay(lens,mid,rest,pixel(c)) : rest);
        function worse(key,next) {
          if (sources[key]!=="original") return false;
          const [u,v]=pixel(key);
          const error=p=>{ const [x,y]=lens.project(p); return Math.hypot(x-u,y+v); };
          return error(next)>error(body[key])+1e-6;
        }
        if (worse(b,mid) || worse(c,end)) return;
        // Don't undo an earlier clearance correction on the inward
        // forearm solely to get a better image-space match.
        if (front && (dot(sub(mid,body[b]),front)<-1e-6 || dot(sub(end,body[c]),front)<-1e-6)) return;
        body[b]=mid;
        body[c]=end;
      }
      refine(side+"Shoulder",elbow,wrist,protect);
      refine(side+"Hip",side+"Knee",side+"Ankle");
    }
    // Coarse image-relative face direction is optional. Turn the mesh
    // about the neck axis without changing the head landmark or camera.
    const headTurn = head && reliable("nose") && horizontal > 0 ? faceTurn(direction?.turn,yaw) : 0;
    return {body:fit(body),view,sources,evidence,estimatedTorso,upperOnly,cropBasis,headTurn};
  }

  // Retain only a bounding rectangle for the selected projection. Gallery
  // and comparison windows use the same aspect, aperture and camera.
  function aperture(fw,fh,width,height,left,top,w,h) {
    const factor = Math.min(width/w,height/h);
    const clip = {left:Math.max(0,(width-w*factor)/2),top:Math.max(0,(height-h*factor)/2),
      width:w*factor,height:h*factor};
    const photo = {left:clip.left-left*factor,top:clip.top-top*factor,width:fw*factor,height:fh*factor};
    return {clip,photo,factor};
  }

  // A verified source can have a guide yet lack the observed limb lengths
  // required for retargeting. Allow a photo-only comparison in that case.
  function surfaceFrame({width:fw,height:fh,guide}) {
    if (!validGuide(guide)) return;
    const rays = guideKeys.map(name=>guide[name]);
    const bounds = axis => {
      const points = rays.map(p=>p[axis]);
      const lo = Math.min(...points), hi = Math.max(...points), pad = .18*(hi-lo);
      const start = Math.max(0,lo-pad), end = Math.min(1,hi+pad);
      return end>start ? [start,end-start] : [0,1];
    };
    const [x,w] = bounds(0), [y,h] = bounds(1);
    return (_, {width,height,focus}) => focus
      ? aperture(fw,fh,width,height,x*fw,y*fh,w*fw,h*fh)
      : aperture(fw,fh,width,height,0,0,fw,fh);
  }

  function preparePhotoFrame({body,view,views,sources,upperOnly,cropBasis},
                             {width:fw,height:fh,joints,subjectBox,allowEstimate}) {
    const frame = {width:fw,height:fh};
    let l=fw, r=0, t=fh, b=0;
    function include(x,y) {
      l=Math.min(l,x); r=Math.max(r,x);
      t=Math.min(t,y); b=Math.max(b,y);
    }
    for (const {x,y,visibility,confidence} of Object.values(joints)) {
      if (((visibility === "visible" && confidence >= .7) ||
          (allowEstimate && visibility === "unknown" && confidence >= .1)) &&
          x >= 0 && x <= 1 && y >= 0 && y <= 1) include(x*fw,y*fh);
    }
    if (Array.isArray(subjectBox) && subjectBox.length === 4 &&
        subjectBox.every(n => Number.isFinite(n) && n >= 0 && n <= 1)) {
      include(subjectBox[0]*fw,subjectBox[1]*fh);
      include(subjectBox[2]*fw,subjectBox[3]*fh);
    }
    function length(points) {
      if (cropBasis === "nose") return Math.hypot(...sub(points.centerHead,points.centerShoulder));
      if (upperOnly) return Math.hypot(...sub(points.leftShoulder,points.rightShoulder));
      return Math.hypot(...points.centerShoulder);
    }
    const [sx,sy] = camera({...frame,...view}).project(body.centerShoulder);
    return (figure,{width,height,focus=false}) => {
      // Preserve the original proportions of this particular mesh. Lock
      // the observed torso or, for a close-up, the shoulder line.
      const model = landmarks(body,figure);
      const aligned=views?.get(figure);
      const zoom = aligned?.zoom ?? view.zoom * length(body)/length(model);
      const [u,v] = camera({...frame,...view,zoom}).project(model.centerShoulder);
      const cx = aligned ? (.5+aligned.panX)*fw : (.5+view.panX)*fw + (sx-u);
      const cy = aligned ? (.5+aligned.panY)*fh : (.5+view.panY)*fh + (sy-v);
      // A later manual lens still needs this source frame's span and
      // optical centre, even when the initial projection is orthographic.
      const registered = lensBasis({...view,zoom,panX:cx/fw-.5,panY:cy/fh-.5},fw,fh);
      const c = camera({...frame,...registered});
      const [x,y] = c.project(upperOnly ? model.centerShoulder : model.root);
      // Include both the observed hand and a fixed-length limb reaching
      // towards it. Missing limbs cannot enlarge the selected region.
      const points = Object.keys(model).filter(k => sources[k] === "original").map(k => c.project(model[k]));
      points.push([l,t],[r,b]);
      function bounds(axis, center, limit) {
        if (!focus) return [0,limit];
        const radius = Math.max(...points.map(p => Math.abs(p[axis]-center))) + .24*c.scale;
        const start = Math.max(0,center-radius);
        return [start,Math.min(limit,center+radius)-start];
      }
      const [left,w] = bounds(0,x,fw), [top,h] = bounds(1,y,fh);
      const {clip,photo,factor} = aperture(fw,fh,width,height,left,top,w,h);
      return {clip,photo,view:{...registered,ground:false,zoom:c.scale*factor/camera({width,height}).scale,
        panX:(cx-left-w/2)*factor/width,panY:(cy-top-h/2)*factor/height}};
    };
  }
  const photoFrame = (fitted,response,figure,viewport) => preparePhotoFrame(fitted,response)(figure,viewport);

  function demo() {
    return fit({
      root: [0,0,0], centerShoulder: [0,.52,0], centerHead: [.03,.715,.02],
      leftShoulder: [.18,.52,0], leftElbow: [.45,.49,.08], leftWrist: [.42,.74,.16],
      rightShoulder: [-.18,.52,0], rightElbow: [-.32,.26,-.03], rightWrist: [-.32,.03,.11],
      leftHip: [.105,0,0], leftKnee: [.16,-.42,.075], leftAnkle: [.22,-.84,-.005],
      rightHip: [-.105,0,0], rightKnee: [-.16,-.42,.10], rightAnkle: [-.22,-.84,.14]
    });
  }

  // Closed elliptical cross sections along each anatomical axis. The last
  // column offsets the centre in depth (jaw, arch of the foot, calf, etc.).
  function surface(body, draw, visible, headTurn) {
    const {root, centerShoulder: neck, centerHead: head} = body;
    const up = unit(neck);
    const across = unit(sub(body.leftShoulder, body.rightShoulder));
    const forward = unit(cross(across, up));
    function loft(origin, y, facing, profile, count = 24, relief, bend) {
      const transverse = cross(y, facing);
      const x = unit(Math.hypot(...transverse) < .001 ? cross(y, across) : transverse);

      const rings = profile.map(([h, width, depth, offset=0]) => {
        // Carry the profile around the knee, distributing the bend across
        // several rings so that the patella and shin form one surface.
        const delta = bend ? h - bend.at : -1;
        const t = Math.min(1,Math.max(0, .5 + delta/.15));
        const axis = t ? unit(add(mul(y,1-t),mul(bend.to,t))) : y;
        const z = unit(cross(x,axis));
        const sideAxis = cross(axis,z);
        const center = delta > 0 ? add(bend.point,mul(bend.to,delta)) : add(origin,mul(y,h));
        return Array.from({length: count}, (_, i) => {
          const angle = 2*Math.PI*i/count;
          const side = width*Math.sin(angle);
          const front = depth*Math.cos(angle);
          const bump = front > 0 && relief ? relief(side, h) : 0;
          return add(add(center, mul(sideAxis, side)), mul(z, offset + front + bump));
        });
      });
      const last = rings.length - 1;
      const vertices = rings.map((ring, j) => ring.map((point, i) => {
        const tangent = sub(ring[(i+1)%count], ring[(i+count-1)%count]);
        const length = sub(rings[Math.min(last,j+1)][i], rings[Math.max(0,j-1)][i]);
        const normal = j === 0 ? mul(y, -1) : j === last ? bend?.to ?? y : unit(cross(tangent, length));
        return {point, normal};
      }));
      draw(vertices);
    }
    loft(root, up, forward, [
      [-.087,0,0], [-.068,.104,.072], [-.03,.149,.101,-.012], [.034,.169,.117,-.012],
      [.088,.16,.113], [.158,.132,.1,.005], [.21,.128,.094], [.265,.139,.101],
      [.356,.165,.117], [.416,.177,.12,.004], [.473,.194,.105], [.513,.206,.09],
      [.546,.186,.078], [.561,.128,.069], [.582,.072,.059], [.596,0,0]
    ], 40);
    const headUp = unit(sub(head, neck));
    if (visible("centerHead")) loft(neck, headUp, forward, [[0,0,0],[.026,.073,.063],[.08,.055,.057],[.152,.059,.06],[.17,0,0]]);
    // Sculpt simple orbital hollows, bridge of the nose and lips in the face.
    function face(x, y) {
      const hill = (a,b,w,h) => Math.exp(-(((Math.abs(x)-a)/w)**2 + ((y-b)/h)**2));
      return .021*hill(0,-.038,.013,.016) + .012*hill(0,-.01,.011,.034)
        - .011*hill(.033,-.012,.021,.012) + .005*hill(.033,.006,.023,.009)
        + .006*hill(.007,-.061,.018,.006) - .002*hill(.009,-.066,.016,.003);
    }
    const facing = headTurn ? headFrame(headUp,across,forward,headTurn)[2] : forward;
    if (visible("centerHead")) loft(head, headUp, facing, [
      [-.112,0,0,.053],[-.107,.026,.03,.052],[-.094,.045,.058,.03],[-.077,.059,.072,.017],
      ...Array.from({length:24}, (_, i) => {
        const t = i/23;
        return [-.075 + .1*t, .063 + .02*Math.sin(t*1.6), .078 + .025*Math.sin(t*1.6), .012-.019*t];
      }),
      [.055,.081,.099,-.01],[.078,.071,.088,-.013],[.099,.054,.068,-.015],
      [.113,.035,.043,-.015],[.12,0,0,-.015]
    ], 64, face);
    for (const [side, sign] of sides) {
      if (visible("centerHead")) loft(add(head,mul(unit(cross(headUp,facing)),sign*.08)),headUp,facing,
        [[-.046,0,0],[-.036,.01,.014],[-.007,.015,.018],[.009,.009,.013],[.016,0,0]],12);
      const direction = (a,b) => unit(sub(body[side+b], body[side+a]));
      const arm = direction("Elbow","Wrist");
      const wrist = body[side+"Wrist"];
      if (visible(side+"Elbow")) loft(body[side+"Shoulder"], direction("Shoulder","Elbow"), forward, [
        [-.064,0,0],[-.046,.048,.054],[-.015,.069,.075],[.03,.073,.078],
        [.083,.063,.068],[.158,.054,.061],[.221,.048,.054],[.275,.043,.046],
        [.301,.043,.043],[.33,.03,.03],[.341,0,0]
      ]);
      if (visible(side+"Wrist")) {
        loft(body[side+"Elbow"], arm, forward, [
          [-.042,0,0],[-.029,.031,.032],[0,.043,.043],[.055,.047,.05],
          [.098,.042,.047],[.18,.032,.034],[.238,.028,.024],[.26,.03,.023],[.28,0,0]
        ]);
        const raised = dot(arm,up) > .2;
        const natural = add(forward,mul(across,-sign*(raised ? -.55 : 2)));
        const palm = Math.abs(dot(arm,unit(natural))) > .95 ? up : natural;
        const span = unit(cross(arm,palm));
        loft(wrist, arm, palm, [
          [-.016,0,0],[0,.029,.022],[.033,.038,.024],[.078,.04,.019],[.093,.035,.016],[.103,0,0]
        ]);
        for (const [i, length] of [.078,.085,.08,.062].entries()) {
          const shift = (i-1.5)*sign;
          const start = add(add(wrist,mul(arm,.084)),mul(span,shift*.018));
          loft(start,unit(add(arm,mul(span,shift*.057))),palm,
            [[-.009,0,0],[0,.011,.013],[length*.46,.009,.011],[length*.62,.01,.011,.001],
             [length-.008,.008,.009,.005],[length-.003,.007,.007,.006],[length,0,0,.007]],12);
        }
        loft(add(add(wrist,mul(arm,.026)),mul(span,-sign*.026)),unit(add(arm,mul(span,-sign*.73))),palm,
          [[-.009,0,0],[.01,.017,.019],[.041,.013,.014],[.065,.011,.012,.011],[.07,.008,.009,.012],[.074,0,0,.012]],12);

      }
      if (!visible(side+"Knee")) continue;
      const shin = visible(side+"Ankle");
      loft(body[side+"Hip"],direction("Hip","Knee"),forward,[
        [-.079,0,0],[-.046,.063,.084],[.019,.085,.107],[.092,.088,.103],
        [.175,.084,.095],[.263,.073,.084],[.334,.059,.067],[.371,.055,.06],
        [.406,.054,.06,.003],[.425,.053,.06,.003],
        ...(shin ? [[.455,.051,.057],
        [.49,.052,.06,-.005],[.538,.057,.067,-.013],[.574,.058,.069,-.015],
        [.632,.052,.061,-.013],[.71,.039,.049,-.007],[.773,.031,.041,-.005],
        [.814,.03,.04,-.004],[.84,.035,.042],[.866,.031,.036],[.882,0,0]] : [[.447,.04,.04],[.463,0,0]])
      ], 28, null, shin && {at:.425, point:body[side+"Knee"], to:direction("Knee","Ankle")});
      if (shin) loft(body[side+"Ankle"], unit(add(forward,mul(across,sign*.13))),mul(up,-1),[
        [-.061,0,0,.04],[-.044,.029,.036,.039],[0,.038,.054,.022],[.047,.039,.045,.03],
        [.105,.046,.036,.041],[.153,.049,.031,.046],[.18,.038,.025,.052],[.2,0,0,.056]
      ]);
    }
  }

  const data = typeof module !== "undefined" ? require("./pose-female.js") : PoseFemale;
  const decode = text => Uint8Array.fromBase64 ? Uint8Array.fromBase64(text)
    : Uint8Array.from(atob(text), c => c.charCodeAt(0));

  // Optional offline resources have no text fields, paths, commands or
  // metadata. Validate the complete group before making any size available.
  function readShapes(bytes) {
    const view = new DataView(bytes.buffer);
    const original = view.getUint32(0) === 0x4c4d4632; // LMF2
    if (!original && view.getUint32(0) !== 0x4c4d4631) throw Error("白模版本不符");
    let offset = 4;
    const read = () => {
      const value = view.getUint16(offset,true);
      offset += 2;
      return value;
    };
    const result = new Map();
    for (const id of ["lady","maid","miss","male","lad","girl","boy","kid"]) {
      const count = read(), triangles = read();
      if (!count || count>12000 || !triangles || triangles>24000) throw Error("白模网格不符");
      let rig = {}, bind, origin;
      if (original) {
        // Coordinates in the source file are exact to one micrometre.
        const marker = () => [0,1,2].map(() => {
          const value = view.getInt32(offset,true);
          offset += 4;
          if (Math.abs(value)>2500000) throw Error("关节位置无效");
          return value/1e6;
        });
        const hip = marker(), knee = marker(), ankle = marker();
        const shoulder = marker(), elbow = marker(), wrist = marker(), head = marker();
        origin = [0,hip[1],hip[2]];
        const neck = [0,shoulder[1],shoulder[2]];
        const distance = (a,b) => Math.hypot(...sub(a,b));
        rig = {torso:distance(origin,neck),head:distance(neck,head),
          shoulder:shoulder[0],hip:hip[0],elbow:distance(shoulder,elbow),wrist:distance(elbow,wrist),
          knee:distance(hip,knee),ankle:distance(knee,ankle),sole:ankle[1],
          headScale:read()/1000,headWidth:read()/1000};
        bind = {root:[0,0,0],centerShoulder:sub(neck,origin),centerHead:sub(head,origin)};
        for (const [side,sign] of sides) {
          for (const [key,[x,y,z]] of Object.entries({Shoulder:shoulder,Elbow:elbow,Wrist:wrist,Hip:hip,Knee:knee,Ankle:ankle})) {
            bind[side+key] = sub([x*sign,y,z],origin);
          }
        }
      } else {
        for (const key of [...Object.keys(lengths),"headScale","headWidth"]) rig[key] = read()/1000;
      }
      if (!Object.values(rig).every(n => n>=.03 && n<=1.2)) throw Error("白模比例不符");
      if (original) rig.bind = motions(bind,()=>true,rig,true).transforms;
      const stride = original ? 16 : 10;
      const points = new DataView(bytes.buffer,offset,count*stride);
      offset += count*stride;
      for (let i=0;i<count*stride;i+=stride) {
        if (original) {
          for (let k=i;k<i+12;k+=4) if (Math.abs(points.getInt32(k,true))>2500000) throw Error("白模坐标不符");
        }
        const weights = i+stride-4;
        const pair = points.getUint8(weights), detail = points.getUint8(weights+1);
        if ((pair & 15) > 14 || (pair >> 4) > 14 || (detail & 15) > 14 || (detail >> 4) !== 2 ||
            points.getUint8(weights+2)+points.getUint8(weights+3)>255) throw Error("白模权重不符");
        // LMF2 Art_Miss has two detached palm patches weighted to the pelvis
        // and thigh. Only remap that blend within 6 cm of the same-side wrist.
        // This buffer is the decoded runtime copy. No XYZ or face data changes.
        const thigh = pair >> 4;
        if (original && id==="miss" && (pair & 15)===0 && (thigh===6 || thigh===12)) {
          const wrist = thigh===6 ? bind.leftWrist : bind.rightWrist;
          const delta = wrist.map((v,k) => points.getInt32(i+4*k,true)/1e6-origin[k]-v);
          if (Math.hypot(...delta) < .06) {
            points.setUint8(weights,thigh===6 ? 5 : 11);
            points.setUint8(weights+2,255);
            points.setUint8(weights+3,0);
          }
        }
      }
      const faces = new Uint16Array(triangles*4);
      for (let i=0;i<faces.length;i+=4) {
        const a = read(), b = read(), c = read();
        if (Math.max(a,b,c)>=count || a===b || b===c || a===c) throw Error("白模索引不符");
        faces[i] = a;
        faces[i+1] = b;
        faces[i+2] = faces[i+3] = c;
      }
      result.set(id,{rig,points,faces,bind,origin,angular:["male","lad","boy"].includes(id)});
    }
    if (offset!==view.byteLength) throw Error("白模长度不符");
    return result;
  }
  if (data[2] && data[2].length < 4194304) {
    try {
      for (const [id,shape] of readShapes(decode(data[2]))) shapes.set(id,shape);
    } catch {
      // A partial or damaged optional resource must never override the
      // independently packaged default and neutral figures.
    }
  }

  const samFaces = Object.freeze({maid:"Maid",lady:"Lady",girl:"Girl"});
  const hairStyles = Object.freeze({none:"无发",crop:"露耳短发",short:"及肩短发",long:"长直发",waves:"长波浪",
    pony:"高马尾",twin:"双马尾",lowPony:"低马尾",bun:"高盘发",doubleBun:"双丸子"});
  const validHair = hair => typeof hair === "string" && Object.hasOwn(hairStyles,hair);

  // Original sculpted hair. Coordinates are in decimetres relative to the
  // head. Sweep tapered elliptical locks along smooth cubic centre lines.
  const tied = ["pony","twin","lowPony","bun","doubleBun"];
  function tiedHair(style) {
    const vertices = [], faces = [];
    if (!tied.includes(style)) return {vertices,faces};
    if (style==="bun" || style==="doubleBun") {
      // Twist shallow flutes around a flattened coil. Its lower rings
      // intersect the hair cap; no changes to scalp or face vertices.
      const pair = style==="doubleBun", steps = 48, bands = 22;
      for (const side of pair ? [-1,1] : [0]) {
        for (let i=0;i<=bands;i++) {
          const t = i*Math.PI/bands;
          const base = vertices.length;
          for (let j=0;j<steps;j++) {
            const a = j*2*Math.PI/steps;
            const strand = Math.cos(8*a+4*t);
            const r = (pair ? .38 : .54)*Math.sin(t)*(1+.056*strand);
            vertices.push([side*.91+r*Math.cos(a),(pair ? 1.02 : 1.35)-.43*Math.cos(t),
              (pair ? -.22 : -.52)+r*Math.sin(a),strand<-.7 ? 13 : 0]);
            if (i) {
              const l=base+j, h=base+(j+1)%steps;
              faces.push(l-steps,l,h,h-steps);
            }
          }
        }
      }
      return {vertices,faces};
    }
    const twin = style==="twin", low = style==="lowPony";
    const rows = 24, cols = 10;
    for (const side of twin ? [1,-1] : [1]) {
      const count = twin ? 7 : 10;
      for (let j=0;j<count;j++) {
        const phase = j*2*Math.PI/count;
        const a = Math.sin(phase), b = Math.cos(phase);
        const x = twin ? .82 : 0, y = twin ? .30 : .76, z = twin ? -.68 : -.96;
        const len = (twin ? 3.55 : 4.07)+.44*Math.sin(2*phase+.6)+.31*b;
        const path = [
          [x*.94,y-.05,z+.23,.052],
          [x+.09*a,y,z,.101],
          [x+(twin ? .31 : .07)+.19*a,y+.11+.073*b,z-.365,.216],
          [x+(twin ? .52 : .21)+.27*a,y-.34,z-.70+.264*b,.237],
          [x+(twin ? .51 : .31)+.288*a,y-.45*len,z-.86+.24*b,.208],
          [x+(twin ? .54 : .39)+.28*a,y-.78*len,z-.85+.22*b,.151],
          [x+(twin ? .59 : .51)+.30*a,y-.94*len,z-.97+.29*b,.07],
          [x+(twin ? .63 : .57)+.319*a,y-len,z-1.21+.46*b,0]
        ];
        if (low) {
          // Tie at the nape and let the tail turn away from the neck.
          for (const [i,p] of path.entries()) {
            const t = i/(path.length-1);
            p[0] = p[0]*.82-.38*t;
            p[1] = -.52+(p[1]-y)*.76;
            p[2] = -.96+(p[2]-z)*.56-.25*Math.sin(t*Math.PI);
          }
        }
        function curve(t) {
          const u = Math.min(1,Math.max(0,t))*(path.length-1);
          const k = Math.min(path.length-2,Math.floor(u)), v = u-k;
          const [p,q,r,s] = [path[Math.max(k-1,0)],path[k],path[k+1],path[Math.min(k+2,path.length-1)]];
          return q.map((n,i) => n+.5*v*(r[i]-p[i]+v*(2*p[i]-5*n+4*r[i]-s[i]+v*(-p[i]+3*n-3*r[i]+s[i]))));
        }
        for (let i=0;i<rows;i++) {
          const t = i/(rows-1);
          const [cx,cy,cz,w] = curve(t);
          const tangent = unit(sub(curve(t+.002),curve(t-.002)).slice(0,3));
          const along = unit(cross(tangent,[1,0,0]));
          const normal = cross(along,tangent);
          const base = vertices.length;
          for (let k=0;k<cols;k++) {
            const angle = 2*Math.PI*k/cols;
            const offset = add(mul(along,w*Math.sin(angle)),mul(normal,w*.86*Math.cos(angle)));
            vertices.push([side*(cx+offset[0]),cy+offset[1],cz+offset[2],j%4===0 ? 13 : 0]);
            if (!i) continue;
            const l = base+k, r = base+(k+1)%cols;
            if (side===1) faces.push(l-cols,r-cols,r,l);
            else faces.push(r-cols,l-cols,l,r);
          }
        }
      }
    }
    return {vertices,faces};
  }

  function styleHair(style,x,y,z) {
    const back = Math.min(1,Math.max(0,(.55-z)*1.7));
    if (style==="waves" && y<.09) {
      const k = (.09-y)*(.04+.96*back);
      const wave = Math.sin(13*k+1.8*x*x);
      return [x*(1+k*(.34+.24*wave)), y-2.13*k, z-k*(.76+.28*wave)];
    }
    if (style==="long" && y<.09) {
      const f = Math.max(0,.09-y);
      const k = f*(.04+.96*back);
      return [x*(1+.173*k), y-2.62*k, z-.58*k-.22*Math.sin(2*k)];
    }
    if (style==="crop" || tied.includes(style)) {
      const f = Math.max(0,.43-y);
      const ear = Math.min(1,Math.abs(x)*1.54);
      const nape = Math.max(0,Math.min(1,-z*1.34));
      const lift = style==="crop" ? .26+.275*ear : .12+.256*ear;
      const lifted = f*lift*(1-.75*nape);
      return [x*(1-.072*f),y+lifted,z*(1-.047*f)+.091*f*back];
    }
    return [x,y,z];
  }

  const originals = Boolean(shapes.get("lady")?.bind);
  function reference(id=data[3]===undefined ? undefined : "sam") {
    const shape = shapeFor(id);
    if (!shape?.bind) return demo();
    const reference = fit(shape.bind);
    // MHR ears are anterior to the shoulder plane by 66 mm. An editable
    // head stores the crown axis, not the line to the anatomical ear.
    if (id==="sam") reference.centerHead = add(reference.centerShoulder,[0,lengths.head,0]);
    return reference;
  }
  let femaleAsset, selected;
  // Opt-in overlays copy only the hair vertices. In particular no face,
  // scalp substitute or body surface is attached when opening an OBJ.
  function withHair(shape,hair) {
    if (hair==="none" || !validHair(hair)) return shape;
    if (selected?.shape===shape && selected.hair===hair) return selected;
    const layer = mannequin(null,hair), first = 17256;
    const start = shape.points.byteLength/16;
    const points = new DataView(new ArrayBuffer((start+layer.points.byteLength/10-first)*16));
    new Uint8Array(points.buffer).set(new Uint8Array(shape.points.buffer,shape.points.byteOffset,shape.points.byteLength));
    const origin = add(shape.bind.centerHead,shape.origin);
    for (let i=first*10,j=start*16; i<layer.points.byteLength; i+=10,j+=16) {
      for (let axis=0;axis<3;axis++) {
        const offset = layer.points.getInt16(i+axis*2,true)/30000 - [0,.715,0][axis];
        const scale = axis===0 ? shape.rig.headWidth : shape.rig.headScale;
        points.setInt32(j+axis*4,Math.round((origin[axis]+offset*scale)*1e6),true);
      }
      points.setUint32(j+12,layer.points.getUint32(i+6,true),true);
    }
    const faces = new Uint16Array(shape.faces.length+layer.faces.length);
    faces.set(shape.faces);
    let n = shape.faces.length;
    for (let i=0;i<layer.faces.length;i+=4) {
      if (layer.faces[i]<first) continue;
      for (let k=0;k<4;k++) faces[n++] = start+layer.faces[i+k]-first;
    }
    return selected = {shape,hair,points,faces:faces.subarray(0,n)};
  }

  function mannequin(shape, hair=shape?.bind ? "none" : "short") {
    if (shape?.bind) return withHair(shape,hair);
    if (!femaleAsset) {
      femaleAsset = {points:new DataView(decode(data[0]).buffer),faces:new Uint16Array(decode(data[1]).buffer)};
    }
    if (!shape && hair==="short") return femaleAsset;
    if (selected && selected.shape===shape && selected.hair===hair) return selected;
    // The head, eyes, fringe and short bob are shared by all sizes.
    const source = femaleAsset.points;
    const start = shape ? 9611 : 0;
    const end = hair==="none" ? 17256 : source.byteLength/10;
    const bodyCount = shape ? shape.points.byteLength/10 : 0;
    const extra = tiedHair(hair);
    const length = bodyCount+end-start+extra.vertices.length;
    const points = new DataView(new ArrayBuffer(length*10));
    const bytes = new Uint8Array(points.buffer);
    if (shape) bytes.set(new Uint8Array(shape.points.buffer,shape.points.byteOffset,shape.points.byteLength));
    bytes.set(new Uint8Array(source.buffer,start*10,(end-start)*10),bodyCount*10);
    const rig = shape?.rig || lengths;
    const scale = rig.headScale || 1, width = rig.headWidth || 1;
    const headOrigin = rig.torso+rig.head+.009;
    function place(i,x,y,z) {
      points.setInt16(i,Math.round(x*width*3000),true);
      points.setInt16(i+2,Math.round(y*scale*3000+headOrigin*30000),true);
      points.setInt16(i+4,Math.round((z+.07)*scale*3000),true);
    }
    for (let v=9611;v<end;v++) {
      const i = (v+bodyCount-start)*10;
      const x = points.getInt16(i,true)/3000;
      const y = points.getInt16(i+2,true)/3000-7.24;
      const z = points.getInt16(i+4,true)/3000-.07;
      if (v>=17256) place(i,...styleHair(hair,x,y,z));
      else if (shape?.angular) {
        const lower = Math.min(1,Math.max(0,-y-.24));
        const eyes = y>-.25 && y<.25 && z>.55 ? .76 : 1;
        const tone = points.getUint8(i+7)>>4;
        const raised = tone===4 && y>.04 ? .04 : 0;
        place(i,x*(1+.18*lower),tone===14 ? y : (y+.08)*eyes-.08-raised,z);
      } else place(i,x,y,z);
    }
    const from = bodyCount+end-start;
    extra.vertices.forEach(([x,y,z,tone],index) => {
      const i = (from+index)*10;
      place(i,x,y,z);
      points.setUint8(i+6,2);
      points.setUint8(i+7,16*tone);
      points.setUint8(i+8,255);
    });
    const faces = new Uint16Array((shape?.faces.length || 0)+femaleAsset.faces.length+extra.faces.length);
    let n = 0;
    if (shape) { faces.set(shape.faces); n += shape.faces.length; }
    for (let i=0;i<femaleAsset.faces.length;i+=4) {
      const id = femaleAsset.faces[i];
      if (id<start || id>=end) continue;
      for (let j=0;j<4;j++) faces[n++] = femaleAsset.faces[i+j]+bodyCount-start;
    }
    for (const index of extra.faces) faces[n++] = from+index;
    selected = {shape,hair,points,faces:faces.subarray(0,n)};
    return selected;
  }

  // A frame from a segment direction and a transverse axis. A straight
  // elbow or a segment pointing at the camera needs a fallback for roll.
  function frame(direction, ...poles) {
    const y = unit(direction);
    for (const pole of [...poles,[1,0,0],[0,0,1]]) {
      const x = sub(pole,mul(y,dot(pole,y)));
      if (dot(x,x) > .00001) {
        const side = unit(x);
        return [side,y,cross(side,y)];
      }
    }
  }

  // A rigid motion as a dual quaternion, with scalar components first.
  // Blend rotations as well as positions to preserve volume at bends.
  function motion(origin, rest, target, basis) {
    const r = basis[0].map((_,i) => rest[0].map((_,j) =>
      basis[0][i]*rest[0][j]+basis[1][i]*rest[1][j]+basis[2][i]*rest[2][j]));
    const [[a,b,c],[d,e,f],[g,h,i]] = r;
    const candidates = [
      [1+a+e+i,h-f,c-g,d-b], [h-f,1+a-e-i,b+d,c+g],
      [c-g,b+d,1-a+e-i,f+h], [d-b,c+g,f+h,1-a-e+i]
    ];
    const q = candidates.reduce((best,v,k) => v[k]>best.weight ? {v,weight:v[k]} : best,{weight:0}).v;
    const [w,x,y,z] = mul(q,1/Math.hypot(...q));
    const [u,v,s] = mul(sub(target,r.map(axis => dot(origin,axis))),.5);
    return [w,x,y,z,-u*x-v*y-s*z,u*w+v*z-s*y,v*w+s*x-u*z,s*w+u*y-v*x];
  }

  function headFrame(axis,across,front,angle) {
    const axes = frame(axis,across,front);
    if (!angle) return axes;
    const [x,y,z] = axes;
    const side = add(mul(x,Math.cos(angle)),mul(z,-Math.sin(angle)));
    return [side,y,cross(side,y)];
  }

  function motions(body, visible, rig, capture=false, headTurn=0) {
    // Use exactly the same joint frames at binding and at playback. Applying
    // the bind pose thus maps each untouched OBJ vertex back to itself.
    let index = 0;
    function place(origin,rest,target,basis) {
      if (capture) return [target,basis];
      const source = rig.bind?.[index++];
      return source ? motion(...source,target,basis) : motion(origin,rest,target,basis);
    }
    const {root,centerShoulder:neck,centerHead:head} = body;
    const up = unit(neck);
    const across = unit(sub(body.leftShoulder, body.rightShoulder));
    const front = unit(cross(across,up));
    const hips = unit(sub(body.leftHip,body.rightHip));
    const rest = [[1,0,0],[0,1,0],[0,0,1]];
    const down = frame([0,-1,0],[-1,0,0]);
    const transforms = [
      place(root,rest,root,frame(up,hips,across)),
      place([0,rig.torso,0],rest,neck,frame(up,across)),
      place([0,rig.torso,0],rest,neck,headFrame(sub(head,neck),across,front,headTurn))
    ];
    const caps = [null,null,visible("centerHead") ? null : add(neck,mul(up,.089))];
    for (const [side,s] of sides) {
      const joint = name => body[side+name];
      const shoulder = joint("Shoulder"), elbow = joint("Elbow"), wrist = joint("Wrist");
      const hip = joint("Hip"), knee = joint("Knee"), ankle = joint("Ankle");
      const arm = unit(sub(elbow,shoulder)), forearm = unit(sub(wrist,elbow));
      const axis = unit([s,-1,0]);
      const armRest = frame(axis,cross(axis,rest[2]));
      const extended = add([rig.shoulder*s,rig.torso,0],mul(axis,rig.elbow));
      const lift = Math.min(1,Math.max(0,(dot(forearm,up)+.18)*1.15));
      const palm = add(mul(front,s*(.23+.77*lift)),mul(across,lift-1));
      const bend = visible(side+"Wrist") ? cross(arm,forearm) : [0,0,0];
      const grip = frame(forearm,palm,bend,cross(forearm,front));
      const leg = sub(knee,hip), shin = sub(ankle,knee);
      transforms.push(
        place([s*rig.shoulder,rig.torso,0],armRest,shoulder,frame(arm,add(cross(arm,front),mul(bend,.72)),across)),
        place(extended,armRest,elbow,grip),
        place(add(extended,mul(axis,rig.wrist)),armRest,wrist,grip),
        place([s*rig.hip,0,0],down,hip,frame(leg,mul(hips,-1),front)),
        place([s*rig.hip,-rig.knee,0],down,knee,frame(shin,mul(hips,-1),front)),
        place([s*rig.hip,-rig.knee-rig.ankle,0],rest,ankle,frame([0,1,0],hips,across))
      );
      const armCap = !visible(side+"Elbow") ? add(shoulder,mul(across,s*.043)) : null;
      const legCap = !visible(side+"Knee") ? sub(hip,mul(up,.107)) : null;
      const handCap = armCap || (!visible(side+"Wrist") ? add(elbow,mul(arm,.034)) : null);
      const footCap = legCap || (!visible(side+"Ankle") ? add(knee,mul(unit(leg),.049)) : null);
      caps.push(armCap,handCap,handCap,legCap,footCap,footCap);
    }
    return {transforms,caps};
  }

  function skin(body, visible, shape, hair, headTurn) {
    const {points,faces} = mannequin(shape,hair);
    const rig = shape?.rig || lengths;
    const {transforms,caps} = motions(body,visible,rig,false,headTurn);
    const stride = shape?.bind ? 16 : 10;
    const mesh = new Array(points.byteLength/stride);
    const mixed = new Float64Array(8);
    // Choose quaternion signs relative to the first visible influence.
    // This keeps each blend on the short arc and avoids cancelling it.
    function blend(main,index,weight) {
      if (!weight || caps[index]) return;
      const v = transforms[index];
      if (main[0]*v[0]+main[1]*v[1]+main[2]*v[2]+main[3]*v[3]<0) weight *= -1;
      for (let k=0;k<8;k++) mixed[k] += v[k]*weight;
    }
    for (let i=0; i<points.byteLength; i+=stride) {
      // 3 signed coordinates, three 4-bit joint indices, 4-bit finish,
      // and two normalized weights. The third weight is the remainder.
      const weights = i+stride-4;
      const pair = points.getUint8(weights), detail = points.getUint8(weights+1);
      const joint = pair & 15;
      const tone = detail>>4;
      const secondJoint = pair>>4, lastJoint = detail&15;
      const first = points.getUint8(weights+2), second = points.getUint8(weights+3);
      const cap = caps[joint] || caps[secondJoint] || caps[lastJoint];
      const weight = cap ? (caps[joint] ? first : 0) + (caps[secondJoint] ? second : 0)
        + (caps[lastJoint] ? 255-first-second : 0) : 0;
      let point = cap, seam = -.12, fabric = 1;
      if (weight < 205) {
        let a,b,c;
        if (shape?.bind) {
          a = points.getInt32(i,true)/1e6;
          b = points.getInt32(i+4,true)/1e6-shape.origin[1];
          c = points.getInt32(i+8,true)/1e6-shape.origin[2];
          seam = .1;
        } else {
          a = points.getInt16(i,true)/30000;
          b = points.getInt16(i+2,true)/30000;
          c = points.getInt16(i+4,true)/30000;
          const side = Math.abs(a);
          seam = side > rig.shoulder+.065 ? (side-rig.shoulder-b+rig.torso)*Math.SQRT1_2-rig.elbow-rig.wrist+.054
            : b<0 ? -b-rig.knee-rig.ankle+.07 : b-.493-5.9*a*a+.136*c;
        }
        const main = transforms[!caps[joint] ? joint : !caps[secondJoint] ? secondJoint : lastJoint];
        let q = main;
        if (first < 255) {
          q = mixed;
          for (let k=0;k<8;k++) q[k] = main[k]*(caps[joint] ? 0 : first);
          blend(main,secondJoint,second);
          blend(main,lastJoint,255-first-second);
        }
        const w=q[0], x=q[1], y=q[2], z=q[3], r=q[4], u=q[5], v=q[6], t=q[7];
        const scale = 2/(w*w+x*x+y*y+z*z);
        const dx = y*c-z*b, dy = z*a-x*c, dz = x*b-y*a;
        point = [
          a+scale*(w*(dx+u)-r*x+y*(dz+t)-z*(dy+v)),
          b+scale*(w*(dy+v)-r*y+z*(dx+u)-x*(dz+t)),
          c+scale*(w*(dz+t)-r*z+x*(dy+v)-y*(dx+u))
        ];
        if (weight > 42) {
          // Taper the final rings towards the last visible joint. A
          // hidden child contributes no rotation, position or shadow.
          const f = (weight-42)/163;
          for (let j=0;j<3;j++) point[j] += (cap[j]-point[j])*f*f;
        }
      }
      mesh[i/stride] = {point,normal:[0,0,0],tone,seam,fabric};
    }
    // Rebuild smooth normals from the deformed quads, including the
    // closed ends of any limbs hidden in trusted mode.
    for (let i=0;i<faces.length;i+=4) {
      const a = mesh[faces[i]].point, b = mesh[faces[i+1]].point;
      const c = mesh[faces[i+2]].point, d = mesh[faces[i+3]].point;
      const dx = c[0]-a[0], dy = c[1]-a[1], dz = c[2]-a[2];
      const ex = d[0]-b[0], ey = d[1]-b[1], ez = d[2]-b[2];
      const x = dy*ez-dz*ey, y = dz*ex-dx*ez, z = dx*ey-dy*ex;
      for (let j=i;j<i+(faces[i+2]===faces[i+3] ? 3 : 4);j++) {
        const normal = mesh[faces[j]].normal;
        normal[0] += x;
        normal[1] += y;
        normal[2] += z;
      }
    }
    for (const {normal} of mesh) {
      const length = Math.sqrt(dot(normal,normal)) || 1;
      for (let j=0;j<3;j++) normal[j] /= length;
    }
    return {mesh,faces,sole:rig.sole};
  }

  const presets = {
    front: {yaw:0, pitch:0}, back: {yaw:Math.PI, pitch:0},
    left: {yaw:Math.PI/2, pitch:0}, right: {yaw:-Math.PI/2, pitch:0},
    top: {yaw:0, pitch:Math.PI/2}, threeQuarter: {yaw:.55, pitch:.19}
  };

  // Distance is measured to the pivot plane. Work in that plane's
  // screen pixels so pan and digital zoom never move the eye.
  function perspectiveLens(distance,cx,cy) {
    const near = Math.min(.01,distance*.01);
    return {distance,near,cx,cy,ratio:z=>distance/Math.max(near,distance-z)};
  }

  function camera({width,height,yaw=0,pitch=0,zoom=1,panX=0,panY=0,
                   focal35,lensScale,lensX=0,lensY=0}) {
    const x = [Math.cos(yaw), 0, -Math.sin(yaw)];
    const z = [Math.sin(yaw)*Math.cos(pitch), Math.sin(pitch), Math.cos(yaw)*Math.cos(pitch)];
    const y = cross(z,x);
    const base = Math.min(width / 1.6, height / 2.04);
    const scale = base * zoom;
    const cx = width*(.5+panX), cy = height*(.5+panY);
    const rotate = p => [dot(x,p),dot(y,p),dot(z,p)];
    const flat = p => [cx+dot(x,p)*scale,cy-dot(y,p)*scale,dot(z,p)];
    const lift = ([u,v,d]) => add(add(mul(x,(u-cx)/scale),mul(y,(cy-v)/scale)),mul(z,d));
    if (!validFocal35(focal35)) return {scale,rotate,project:flat,unproject:lift};

    // Photo views carry their uncropped diagonal and principal-point
    // offset in model metres. A canvas resize must not change perspective.
    const distance = Number.isFinite(lensScale) && lensScale>0
      ? lensScale*(focal35/filmDiagonal) : cameraFocal(width,height,focal35)/base;
    const lens = perspectiveLens(distance,cx-lensX*scale,cy-lensY*scale);
    function project(p) {
      const [u,v,d] = flat(p), k = lens.ratio(d);
      return [lens.cx+(u-lens.cx)*k,lens.cy+(v-lens.cy)*k,d];
    }
    function unproject([u,v,d]) {
      const k = lens.ratio(d);
      return lift([lens.cx+(u-lens.cx)/k,lens.cy+(v-lens.cy)/k,d]);
    }
    return {scale,rotate,flat,project,unproject,lens,distance,near:lens.near};
  }

  function backdrop(rgba, ankles, view, sole=.077) {
    const {width, height, ground, background} = view;
    const transparent = !background || background === "transparent";
    const light = background === "light";
    if (!transparent) {
      // One native fill, using the platform's byte order.
      const pixel = Uint8Array.from(light ? [207,210,214,255] : [30,32,37,255]);
      new Uint32Array(rgba.buffer).fill(new Uint32Array(pixel.buffer)[0]);
    }
    if (!ground) return;
    const {scale,project,lens} = camera(view);
    const floor = (ankles.length ? Math.min(...ankles.map(p => p[1])) : -.845) - sole;
    function ink(x,y,strength,value) {
      if (x<0 || y<0 || x>=width || y>=height) return;
      const i = (y*width+x)*4;
      const alpha = strength + (1-strength)*rgba[i+3]/255;
      if (!alpha) return;
      for (let k=0; k<3; k++) rgba[i+k] += (value-rgba[i+k])*strength/alpha;
      rgba[i+3] = alpha*255;
    }
    // Project the grid lines themselves, avoiding a per-pixel ray cast.
    function line([x,y,z],[u,v,w]) {
      const steps = Math.ceil(Math.max(Math.abs(u-x),Math.abs(v-y)));
      let first = 0, end = steps;
      if (lens) {
        // Lines close to the eye may extend far outside the canvas.
        for (const [a,d,size] of [[x,u-x,width],[y,v-y,height]]) {
          if (!d) continue;
          const lo = (-1-a)*steps/d, hi = (size-a)*steps/d;
          first = Math.max(first,Math.floor(Math.min(lo,hi)));
          end = Math.min(end,Math.ceil(Math.max(lo,hi)));
        }
      }
      for (let j=first; j<end; j++) {
        const t = j/steps;
        const a = x+(u-x)*t, b = y+(v-y)*t;
        const f = Math.floor(a), g = Math.floor(b);
        const dx = a-f, dy = b-g;
        const fraction = lens ? t*(lens.distance-z)/(lens.distance-w+t*(w-z)) : t;
        const strength = fraction*(1-fraction)*1.36;
        const color = light ? 74 : 176;
        ink(f,g,strength*(1-dx)*(1-dy),color);
        ink(f+1,g,strength*dx*(1-dy),color);
        ink(f,g+1,strength*(1-dx)*dy,color);
        ink(f+1,g+1,strength*dx*dy,color);
      }
    }
    function grid(a,b) {
      let p = project(a), q = project(b);
      if (lens) {
        const limit = lens.distance-lens.near;
        if (p[2]>limit && q[2]>limit) return;
        if (p[2]>limit || q[2]>limit) {
          const cut = project(add(a,mul(sub(b,a),(limit-p[2])/(q[2]-p[2]))));
          if (p[2]>limit) p = cut;
          else q = cut;
        }
      }
      line(p,q);
    }
    const tilt = Math.abs(Math.sin(view.pitch || 0));
    if (!lens && tilt < .012) {
      const [x,y] = project([0,floor,0]);
      line([x-scale,y],[x+scale,y]);
      return;
    }
    for (let i=-4; i<=4; i++) {
      const extent = Math.sqrt(1-(.2*i)**2);
      grid([.2*i,floor,-extent],[.2*i,floor,extent]);
      grid([-extent,floor,.2*i],[extent,floor,.2*i]);
    }
    for (const [ax,ay,az] of ankles) {
      const [cx,cy,z] = project([ax,floor,az+.05]);
      const radius = scale*.25;
      const strength = .56*Math.exp(-10*(ay-floor-sole));
      if (lens) {
        // Invert the floor homography once per scan line. A round foot
        // shadow narrows with depth, including at zero camera pitch.
        const pitch = view.pitch || 0, depth = lens.distance-z, f = scale*lens.distance;
        if (depth<lens.near) continue;
        const sin = Math.sin(pitch), cos = Math.cos(pitch);
        for (let y=0; y<height; y++) {
          const dz = (y-cy)*depth/(f*sin+(y-lens.cy)*cos);
          const w = depth-dz*cos;
          if (!(Math.abs(dz)<.25 && w>=lens.near)) continue;
          const mid = lens.cx+(cx-lens.cx)*depth/w, r = .25*f/w;
          for (let x=Math.max(0,Math.ceil(mid-r)); x<=Math.min(mid+r,width-1); x++) {
            const d = ((x-mid)/r)**2+(dz/.25)**2;
            if (d<1) ink(x,y,strength*(1-d)**4,0);
          }
        }
        continue;
      }
      for (let y=Math.max(0,Math.ceil(cy-radius*tilt)); y<=Math.min(cy+radius*tilt,height-1); y++) {
        const dy = (y-cy)/(radius*tilt);
        for (let x=Math.max(0,Math.ceil(cx-radius)); x<=Math.min(cx+radius,width-1); x++) {
          const d = ((x-cx)/radius)**2+dy*dy;
          if (d<1) ink(x,y,strength*(1-d)**4,0);
        }
      }
    }
  }

  // Short-range ambient occlusion at joints and overlaps. Distant surfaces
  // (e.g. a hand held well out in front) should not darken the torso.
  function contact(rgba, depth, width, scale) {
    const d = Math.max(1,Math.round(.017*scale));
    const stride = width*d;
    const offsets = [-d,d,-stride,stride,stride+d,stride-d,-stride+d,-stride-d];
    for (let i=0; i<depth.length; i++) {
      if (depth[i] === -Infinity || i%width < d || i%width >= width-d) continue;
      let shadow = 0;
      for (const offset of offsets) {
        const gap = depth[i+offset]-depth[i];
        if (gap > .014 && gap < .18) shadow += Math.min(1,(gap-.014)*36,(.18-gap)*10);
      }
      for (let k=0; k<3; k++) rgba[4*i+k] *= 1-.045*shadow;
    }
  }

  function visibleParts(sources) {
    const hidden = new Set();
    if (sources?.centerHead === "inferred") hidden.add("centerHead");
    for (const [side] of sides) {
      for (const chain of [["Shoulder","Elbow","Wrist"],["Hip","Knee","Ankle"]]) {
        let missing = false;
        for (const part of chain) {
          missing ||= sources?.[side+part] === "inferred";
          if (missing) hidden.add(side+part);
        }
      }
    }
    return key => !hidden.has(key);
  }

  // Camera motion does not change the mesh. Keep it only as long as the
  // caller retains the prepared render function for this pose.
  function prepare(points, hideInferred, figure=data[3]===undefined ? undefined : "sam", hair, headTurn=0, face="maid") {
    const body = landmarks(points,figure);
    const visible = visibleParts(hideInferred);
    const ankles = ["leftAnkle","rightAnkle"].filter(visible).map(key => body[key]);
    if (figure==="sam") return prepareEditable(body,visible,hair,headTurn,ankles,face);
    if (figure !== "neutral") {
      const model = skin(body,visible,shapes.get(figure),hair,headTurn);
      return view => rasterize(ankles, [], view, model);
    }
    const surfaces = [];
    surface(body, rings => surfaces.push(rings), visible,headTurn);
    return view => rasterize(ankles, surfaces, view);
  }

  // Light from the upper left. Gather near occluders in the depth field
  // and soften the result with a constant-cost summed-area lookup.
  const contactStep = scale => Math.max(1,Math.round(.024*scale));
  function softContact(depth,width,height,scale) {
    const stride = width/2+1;
    const sum = new Uint32Array(stride*(height/2+1));
    const step = contactStep(scale), row = width*step;
    const offsets = [-step-row,-step,-row,-row+step,-2*row-step,-row-2*step,step,row];
    for (let y=0; y<height; y+=2) {
      let line = 0, j = (1+y/2)*stride+1;
      for (let x=0; x<width; x+=2,j++) {
        const i = y*width+x, z = depth[i];
        if (z !== -Infinity && x>=2*step && x<width-step) {
          for (const offset of offsets) {
            const d = depth[i+offset]-z;
            if (d>.006 && d<.18) line += Math.min(32,(d-.006)*1750,(.18-d)*520);
          }
        }
        sum[j] = sum[j-stride]+line;
      }
    }
    const radius = Math.max(1,Math.round(.009*scale));
    const energy = .28/(256*(2*radius+1)**2);
    return (u,v) => {
      const x = Math.max(0,u-radius), right = Math.min(width/2,u+radius+1);
      const top = Math.max(0,v-radius)*stride, bottom = Math.min(height/2,v+radius+1)*stride;
      return 1-energy*(sum[bottom+right]-sum[top+right]-sum[bottom+x]+sum[top+x]);
    };
  }

  // Supersample only the projected model, keeping floor and backdrop at
  // native size. Resolve coverage into straight alpha for transparent PNGs.
  function coverage(points, view, clipped, margin) {
    // A crossing edge can project beyond both endpoint bounds.
    let x = clipped ? 0 : view.width, y = clipped ? 0 : view.height;
    let right = clipped ? view.width : 0, bottom = clipped ? view.height : 0;
    if (!clipped) for (const p of points) {
      if (p.x < x) x = p.x;
      if (p.y < y) y = p.y;
      if (p.x > right) right = p.x;
      if (p.y > bottom) bottom = p.y;
    }
    // Keep the horizontal shadow samples inside the layer even when
    // a hairstyle changes its bounds or crosses the near plane.
    x = Math.max(0,Math.floor(x)-margin);
    y = Math.max(0,Math.floor(y));
    const width = 2*Math.max(0,Math.min(view.width,Math.ceil(right)+1+margin)-x);
    const height = 2*Math.max(0,Math.min(view.height,Math.ceil(bottom)+1)-y);
    for (const p of points) {
      p.x = 2*(p.x-x)+.5;
      p.y = 2*(p.y-y)+.5;
    }
    const light = new Uint8ClampedArray(width*height);
    function composite(output,depth,scale) {
      const attenuation = softContact(depth,width,height,scale);
      for (let v=0; v<height; v+=2) for (let u=0; u<width; u+=2) {
        const i = v*width+u;
        const a = light[i], b = light[i+1], c = light[i+width], d = light[i+width+1];
        if (!(a || b || c || d)) continue;
        const sum = (a+b+c+d)*attenuation(u/2,v/2);
        const n = (a>0)+(b>0)+(c>0)+(d>0);
        const j = 4*((y+v/2)*view.width+x+u/2);
        const base = (4-n)*output[j+3]/255;
        const opacity = (n+base);
        output[j] = (sum+base*output[j])/opacity;
        output[j+1] = (sum+n+base*output[j+1])/opacity;
        output[j+2] = (sum+3*n+base*output[j+2])/opacity;
        output[j+3] = opacity*255/4;
      }
    }
    return {width,height,light,composite};
  }

  function readSurface(data, width, height) {
    const valid = n => Number.isInteger(n) && n>0 && n<=2560;
    // Both fixed byte counts are multiples of three, so canonical Base64
    // has no trailing "=". Reject extra data before any large allocation.
    const matches = (text, bytes) => typeof text === "string" && text.length === bytes/3*4 &&
      !/[^A-Za-z0-9+/]/.test(text);
    const count = 18439;
    if (data?.format !== "mhr-lod1-v1" || Object.keys(data).length !== 5 ||
        !valid(width) || !valid(height) || width !== data.width || height !== data.height ||
        !matches(data.vertices,count*12) || !matches(data.faces,36874*6)) throw Error("网格版本或画面不符");
    const xyz = new Float32Array(decode(data.vertices).buffer);
    const v = new DataView(xyz.buffer);
    let nearer = 0, farther = 0;
    for (let i=0; i<xyz.length; i++) {
      const p = xyz[i] = v.getFloat32(i*4,true);
      if (!Number.isFinite(p) || Math.abs(p)>16 || i%3===2 && p<=0) throw Error("网格坐标无效");
      if (i%3===2 && p<1-1e-5) nearer++;
      if (i%3===2 && p>1+1e-5) farther++;
    }
    if (Math.max(nearer,farther)>count/2) throw Error("网格深度未归一化");
    const triangles = new Uint16Array(decode(data.faces).buffer);
    const f = new DataView(triangles.buffer);
    for (let i=0; i<triangles.length; i++) {
      if ((triangles[i] = f.getUint16(i*2,true))>=count) throw Error("网格索引无效");
    }
    for (let i=0; i<triangles.length; i+=3) {
      const a = triangles[i], b = triangles[i+1], c = triangles[i+2];
      if (a===b || b===c || a===c) throw Error("网格三角面无效");
    }
    return {xyz,triangles};
  }

  function surfaceNormals(xyz,faces) {
    const normals = new Float32Array(xyz.length);
    for (let i=0; i<faces.length; i+=3) {
      const a = 3*faces[i], b = 3*faces[i+1], c = 3*faces[i+2];
      const x = xyz[b]-xyz[a], y = xyz[b+1]-xyz[a+1], z = xyz[b+2]-xyz[a+2];
      const u = xyz[c]-xyz[a], v = xyz[c+1]-xyz[a+1], w = xyz[c+2]-xyz[a+2];
      for (const j of [a,b,c]) {
        normals[j] += y*w-z*v;
        normals[j+1] += z*u-x*w;
        normals[j+2] += x*v-y*u;
      }
    }
    for (let i=0; i<normals.length; i+=3) {
      const length = Math.hypot(normals[i],normals[i+1],normals[i+2]) || 1;
      normals[i] /= length;
      normals[i+1] /= length;
      normals[i+2] /= length;
    }
    return normals;
  }

  // LOD 1 anatomical rings in subject-left then subject-right order.
  // Opposing surface samples approximate the rotation centre even when
  // two limbs overlap on screen. Never search by proximity in the photo.
  const rings = {
    Shoulder:[[6355,6800,6882,6857],[8000,7414,8020,8055]],
    Elbow:[[8364,8370,8344,8323],[13536,13542,13517,13496]],
    Wrist:[[8906,9017,8893,8835],[14190,14064,14001,14077]],
    Hip:[[5840,6544,6307,5828],[7683,6969,6981,7462]],
    Knee:[[11628,11607,11619,11590],[16815,16792,16796,16741]],
    Ankle:[[12220,12212,12262,12250],[17383,17375,17447,17435]]
  };

  const trunkStart = 5681, limbStart = 8093;
  const skullIds = {ears:[225,3111],nose:2768,crown:2810,rear:2818};
  const waistIds = {sides:[6688,7810],front:5707,back:5859};
  const sternumIds = {tip:5683,inner:5685};
  const ribIds = {sides:[6644,7854],front:5699,back:5757};
  // LOD 1 in body winding order, starting at the suprasternal notch.
  const neckBase = [trunkStart,...Array.from({length:17},(_,i)=>7021+i),6932,
    ...Array.from({length:19},(_,i)=>5770+i)];
  const surfacePoint = (xyz,i)=>[xyz[i*3],-xyz[i*3+1],-xyz[i*3+2]];

  function surfacePose(xyz,guide,{width:w,height:h,focal35}) {
    if (!originals || !validGuide(guide)) return null;
    const vertex = i=>surfacePoint(xyz,i);
    const mean = ids => mul(ids.map(vertex).reduce(add),1/ids.length);
    const points = {nose:vertex(skullIds.nose),centerHead:mean(skullIds.ears)};
    for (const [key,pair] of Object.entries(rings)) {
      points["left"+key] = mean(pair[0]);
      points["right"+key] = mean(pair[1]);
    }
    points.root = mul(add(points.leftHip,points.rightHip),.5);
    points.centerShoulder = mul(add(points.leftShoulder,points.rightShoulder),.5);
    const torso = Math.hypot(...sub(points.centerShoulder,points.root));
    // The guide uses hip-relative Z, the surface uses median-relative Z.
    // Require agreement in 3D before styling this selection.
    const f = cameraFocal(w,h,focal35);
    let total = 0;
    for (const name of guideKeys) {
      const [u,v,r] = guide[name];
      const ray = mul([(u-.5)*w/f,(.5-v)*h/f,-1],-points.root[2]*r);
      const error = Math.hypot(...sub(points[name],ray));
      if (!(error<.14*torso)) return null;
      total += error;
    }
    if (total>.06*torso*guideKeys.length) return null;
    return stylePose(xyz,points,torso);
  }

  function stylePose(xyz,points,torso) {
    const vertex = i=>surfacePoint(xyz,i);
    // The crown and ear line follow the posed cranium. Guard against a
    // degenerate or mirrored frame before moving even a single vertex.
    const center = points.centerHead, up = sub(vertex(skullIds.crown),center);
    const across = sub(...skullIds.ears.map(vertex)), front = sub(points.nose,center);
    const radius = Math.hypot(...across)/2, height = Math.hypot(...up);
    if (!(radius>.07*torso && radius<.3*torso && height>radius*.8 && height<radius*2)) return null;
    if (Math.abs(dot(unit(up),unit(across)))>.6) return null;
    const axes = frame(up,unit(across));
    const fwd = dot(axes[2],front), rear = dot(axes[2],sub(center,vertex(skullIds.rear)));
    if (!(fwd>radius && fwd<radius*2.2 && rear>.45*radius && rear<radius*2)) return null;
    for (let i=0; i<neckBase.length; i++) {
      const a = vertex(neckBase[i]), b = vertex(neckBase[(i+1)%neckBase.length]);
      const edge = Math.hypot(...sub(a,b));
      if (!(edge>radius*1e-5 && edge<radius) || Math.hypot(...sub(a,points.centerShoulder))>torso*.55) return null;
    }
    const trunk = torsoPose(xyz,points,torso);
    if (!trunk) return null;
    // Ear span alone underestimates some crowns. Fit the upper cap to
    // the actual scalp, leaving room for the facets between samples.
    let cap = 1;
    for (let i=0; i<trunkStart; i++) {
      const p = sub(vertex(i),center), y = dot(p,axes[1])/height;
      if (y<.4 || y>1.04) continue;
      const z = dot(p,axes[2]);
      const reach = Math.hypot(dot(p,axes[0])/(1.065*radius),z/(z>0 ? .94*fwd : 1.16*rear));
      cap = Math.max(cap,reach/Math.sqrt(.976**2-((y-.04)/1.055)**2));
    }
    // Size the head and hair together from Maid's head-to-shoulder
    // ratio. Keep the ear midpoint, measured axes and camera unchanged.
    const target = styleReferences().headRatio*limit(trunk.width,.304*torso,.37*torso);
    const gain = limit(target/(radius*limit(.755*height/radius,1,1.09)),1,1.275);
    return {center,axes,radius:radius*gain,height:height*gain,fwd:fwd*gain,rear:rear*gain,
      cap:Math.min(cap,1.13),...trunk};
  }

  function torsoPose(xyz,points,torso) {
    const vertex = i=>surfacePoint(xyz,i);
    const waist = sub(...waistIds.sides.map(vertex)), ribs = sub(...ribIds.sides.map(vertex));
    const spine = sub(points.centerShoulder,points.root);
    for (const axis of [waist,ribs]) {
      const d = Math.hypot(...axis);
      if (!(d>.26*torso && d<1.32*torso) || Math.abs(dot(unit(spine),unit(axis)))>.72) return null;
    }
    if (dot(waist,ribs)<=0) return null;
    const width = Math.hypot(...sub(points.leftShoulder,points.rightShoulder))/2;
    if (!(width>.15*torso && width<.7*torso)) return null;
    const basis = frame(spine,unit(waist)), chestAxes = frame(spine,unit(ribs));
    const shoulders = points.centerShoulder;
    const contour = ids=>ids.map(i=>dot(sub(vertex(i),shoulders),chestAxes[2])/torso);
    return {root:points.root,shoulders,width,torso,basis,chestAxes,
      chest:contour([5801,ribIds.front,waistIds.front]),back:contour([5759,ribIds.back,waistIds.back])};
  }

  // Boundary counts and separate eye components of each original LMF2
  // sculpt. Only unposed geometry is shared between previews.
  const faceTopology = {
    maid:{rim:56,neck:16,eye:[56],brow:28,iris:41},
    lady:{rim:48,neck:18,eye:[56],brow:22,iris:41},
    girl:{rim:38,neck:18,eye:[62,57],brow:28,iris:61}
  };
  const facesByName = new Map();

  // Maid has a separate nape panel under the jaw. Close the two side
  // seams from temple to temple and keep the uninterrupted upper ring
  // for the common scalp. No original face or ear triangles are removed.
  function joinMaid(points,faces,links,rim,neck,loops) {
    const back = loops.find(q=>q.length===40);
    if (!back) throw Error("后颈资源不符");
    const nape = new Set(neck);
    for (const j of nape) for (const k of links[j]) nape.add(k);
    for (const j of nape) {
      const p = points[j];
      p[2] -= .155*fade(.17,-.23,p[1])*fade(-.31,.03,p[2]);
    }
    function temples(ring,height) {
      return [-1,1].map(side=>{
        const outer = ring.filter(i=>side*points[i][0]>.8 && points[i][1]<height);
        return outer.reduce((a,b)=>points[a][1]>points[b][1] ? a : b);
      });
    }
    function arc(ring,a,b) {
      const i = ring.indexOf(a), j = ring.indexOf(b);
      return ring.concat(ring).slice(i,j+1+(i>j ? ring.length : 0));
    }
    const [left,right] = temples(rim,.5), [l,r] = temples(back,1);
    const a = arc(rim,left,right), b = arc(back,r,l).reverse();
    // Settle the small return at the root of each ear before stitching.
    const edge = a.map(i=>points[i]);
    for (let k=1; k+1<a.length; k++) {
      if (Math.abs(edge[k][0])>.78 && Math.abs(edge[k][1])<.24) {
        points[a[k]] = add(mul(edge[k],.63),mul(add(edge[k-1],edge[k+1]),.185));
      }
    }
    const distance = (x,y)=>Math.hypot(...sub(points[x],points[y]));
    let i = 0, j = 0;
    while (i+1<a.length || j+1<b.length) {
      const x = a[i], y = b[j];
      if (j+1===b.length || (i+1<a.length && distance(a[i+1],y)<distance(x,b[j+1]))) {
        faces.push(a[++i],x,y);
      } else faces.push(x,y,b[++j]);
    }
    return arc(rim,right,left).concat(arc(back,l,r));
  }

  function faceReference(id) {
    if (facesByName.has(id)) return facesByName.get(id);
    const shape = shapes.get(id), spec = faceTopology[id];
    const map = new Map(), points = [], faces = [], edges = new Map();
    const {points:buffer} = shape;
    for (let i=0; i<buffer.byteLength; i+=16) {
      if ((buffer.getUint8(i+12)&15)!==2 || buffer.getUint8(i+14)!==255) continue;
      map.set(i/16,points.length);
      points.push(sub(bindPoint(shape,i),shape.bind.centerHead));
    }
    const r = Math.max(...points.map(p=>Math.abs(p[0])));
    if (!(r>.05 && r<.12)) throw Error("脸型资源不符");
    const ears = points.filter(p=>Math.abs(p[0])>.96*r);
    const center = mul(ears.reduce(add),1/ears.length);
    const links = points.map(()=>[]);
    for (let i=0; i<shape.faces.length; i+=4) {
      const a = map.get(shape.faces[i]), b = map.get(shape.faces[i+1]), c = map.get(shape.faces[i+2]);
      if ([a,b,c].includes(undefined)) continue;
      faces.push(a,b,c);
      for (const [u,v] of [[a,b],[b,c],[c,a]]) {
        links[u].push(v);
        links[v].push(u);
        const key = Math.min(u,v)*65536+Math.max(u,v);
        if (!edges.delete(key)) edges.set(key,[u,v]);
      }
    }
    const tones = points.map(()=>0);
    // No colour channel is stored in the sculpt. Preserve the pupil,
    // brow, iris, lashes and highlights within each eye region.
    const toneByVertexCount = {
      [spec.iris]:(y,x,i)=>id==="girl" && links[i].length===40 ? 23 : 66+62*fade(.006,-.011,y),
      [spec.brow]:()=>118,
      // Girl's separate disc is a catchlight. The pupil is the centre
      // of the iris fan. Maid also has a smaller second catchlight.
      21:()=>id==="girl" ? 250 : 36, 25:()=>255,
      13:(_,x)=>id==="maid" && Math.abs(x)<.65*r ? 255 : 84, 19:()=>211, 17:()=>71
    };
    const irises = [-1,1].map(side=>({side,vertices:[]}));
    const seen = new Set();
    for (let start=0; start<points.length; start++) {
      if (seen.has(start)) continue;
      const part = [start];
      seen.add(start);
      for (const j of part) for (const k of links[j]) if (!seen.has(k)) {
        seen.add(k);
        part.push(k);
      }
      const [x,y] = mul(part.map(j=>points[j]).reduce(add),1/part.length);
      if (Math.abs(x)<r*.2 || Math.abs(y)>r*.35) continue;
      const tone = toneByVertexCount[part.length];
      if (tone) for (const j of part) tones[j] = tone(points[j][1],x,j);
      // Keep the pupil and catchlights attached to the sculpt's iris.
      // The outer 13-vertex fans on Maid and Lady are fixed lashes.
      const eye = irises[x>0 ? 1 : 0];
      if (part.length===spec.iris) eye.iris = part;
      if (part.length===spec.iris || [21,25,19].includes(part.length) ||
          (part.length===13 && id==="maid" && Math.abs(x)<.65*r)) eye.vertices.push(...part);
    }
    // A few eyelid faces have reversed winding. Trace each open
    // seam by its undirected edges instead of assuming a common normal.
    const boundary = new Set(edges.values()), loops = [];
    const incident = points.map(()=>[]);
    for (const edge of boundary) for (const j of edge) incident[j].push(edge);
    for (const first of boundary) {
      const ring = first.slice();
      boundary.delete(first);
      for (;;) {
        const i = ring[ring.length-1];
        const next = incident[i].find(edge=>boundary.has(edge));
        if (!next) break;
        boundary.delete(next);
        const j = next[0]===i ? next[1] : next[0];
        if (j===ring[0]) { loops.push(ring); break; }
        ring.push(j);
      }
    }
    // The front edge of Maid has the same vertex count as an eyelid.
    // Only the hairline reaches the forehead above the ears.
    let rim = loops.find(q=>q.length===spec.rim && q.some(i=>points[i][1]>.7*r));
    const neck = loops.find(q=>q.length===spec.neck);
    const eyes = loops.filter(q=>q!==rim && spec.eye.includes(q.length));
    if (!rim || !neck || eyes.length!==2) throw Error("脸缘资源不符");
    for (const eye of eyes) {
      const border = new Set(eye.flatMap(j=>links[j]));
      for (const j of eye) tones[j] = points[j][1]<-.003 ? 145 : 105;
      for (const j of border) if (links[j].every(i=>border.has(i))) tones[j] = 78;
    }
    const local = points.map(p=>mul(sub(p,center),1/r));
    // The open neck on Girl extends below the other ear-relative
    // necklines. Seat it above the shared collar without moving the
    // cranium, adding height to the face or changing the pose.
    const lift = Math.max(0,-.97-neck.reduce((s,i)=>s+local[i][1],0)/neck.length);
    if (lift) {
      for (const p of local) p[1] += lift*fade(1.09,.36,p[1]);
      // Remove the two return folds at the unfinished neckline only.
      const edge = neck.map(i=>local[i]), n = edge.length;
      neck.forEach((i,k)=>{
        local[i] = mul(add(add(edge[(k+n-1)%n],edge[(k+1)%n]),edge[k]),1/3);
      });
    }
    if (id==="maid") rim = joinMaid(local,faces,links,rim,neck,loops);
    const art = {points:local,faces,tones,rim,neck,irises};
    facesByName.set(id,art);
    return art;
  }

  function bindPoint(shape,offset) {
    return shape.origin.map((v,k)=>shape.points.getInt32(offset+k*4,true)/1e6-v);
  }

  // Fractions along each unposed Maid bone. Use the same two cuts on
  // each SAM limb so a bent elbow or a change in camera cannot set its
  // thickness. LMF2 primary influences 3/4 and 6/7 are the left limbs.
  const sections = [
    {bone:3,from:"Shoulder",to:"Elbow",cuts:[.46,.82],ranges:[[8093,8374],[13266,13553]]},
    {bone:4,from:"Elbow",to:"Wrist",cuts:[.21,.64],ranges:[[8374,8788],[13553,13960]]},
    {bone:6,from:"Hip",to:"Knee",cuts:[.31,.79],ranges:[[11234,11630],[16407,16824]]},
    {bone:7,from:"Knee",to:"Ankle",cuts:[.27,.55],ranges:[[11630,12180],[16824,17350]]}
  ];

  // RMS radius about the section's own axis. The skin can be offset
  // from the bone, and the two meshes do not share vertex numbering.
  function limbRadius(points,a,b,cut) {
    const axis = sub(b,a), length = dot(axis,axis);
    if (!length) return 0;
    let n = 0, sum = 0, center = [0,0,0];
    for (const p of points) {
      const v = sub(p,a), t = dot(v,axis)/length;
      if (Math.abs(t-cut)>.115) continue;
      const r = sub(v,mul(axis,t));
      sum += dot(r,r);
      center = add(center,r);
      n++;
    }
    return n<8 ? 0 : Math.sqrt(Math.max(0,sum/n-dot(center,center)/(n*n)));
  }

  // Sample the artist's front and back triangles between the waist
  // and collar. The shared table contains only unposed, normalized
  // relief above this chord. Its units are fractions of torso length.
  function chestRelief(maid) {
    const rows = 26, cols = 13, samplesPerTorso = 50, length = maid.rig.torso;
    const grid = Array.from({length:rows+1},()=>Array.from({length:cols+1},()=>[-Infinity,Infinity]));
    const patch = Array.from({length:maid.points.byteLength/16},(_,i)=>{
      if ((maid.points.getUint8(16*i+12)&15)!==1) return null;
      const [x,y,z] = bindPoint(maid,16*i);
      return [x/length*samplesPerTorso,(y/length-.49)*samplesPerTorso,z/length];
    });
    for (let i=0; i<maid.faces.length; i+=4) {
      const a = patch[maid.faces[i]], b = patch[maid.faces[i+1]], c = patch[maid.faces[i+2]];
      if (!a || !b || !c) continue;
      const u = sub(b,a), v = sub(c,a), det = u[0]*v[1]-u[1]*v[0];
      if (Math.abs(det)<1e-8) continue;
      const first = k=>Math.max(0,Math.ceil(Math.min(a[k],b[k],c[k])));
      const last = k=>Math.min(k ? rows : cols,Math.max(a[k],b[k],c[k]));
      for (let y=first(1); y<=last(1); y++) for (let x=first(0); x<=last(0); x++) {
        const f = ((x-a[0])*v[1]-(y-a[1])*v[0])/det;
        const g = ((y-a[1])*u[0]-(x-a[0])*u[1])/det;
        if (f<0 || g<0 || f+g>1) continue;
        const cell = grid[y][x], d = a[2]+f*u[2]+g*v[2];
        cell[0] = Math.max(cell[0],d);
        cell[1] = Math.min(cell[1],d);
      }
    }
    const lo = grid[0][0][0], hi = grid[rows][0][0];
    for (const row of grid) for (let i=0; i<=cols; i++) {
      if (!Number.isFinite(row[i][0])) {
        if (!i) throw Error("缺少胸廓截面");
        row[i] = row[i-1];
      }
    }
    const sample = (x,t,back)=>{
      const u = limit(x*samplesPerTorso,0,cols), v = limit(t*rows,0,rows);
      const i = Math.min(Math.floor(v),rows-1), j = Math.min(Math.floor(u),cols-1);
      const k = back ? 1 : 0;
      const at = row=>row[j][k]+(u-j)*(row[j+1][k]-row[j][k]);
      return (1-v+i)*at(grid[i])+(v-i)*at(grid[i+1])-lo-t*(hi-lo);
    };
    return {sample,slope:(lo-hi)*samplesPerTorso/rows};
  }

  let proportions;
  function styleReferences() {
    if (proportions) return proportions;
    // Only the unposed, authored reference is reusable between people.
    const maid = shapes.get("maid"), groups = Array.from({length:8},()=>[]);
    for (let i=0; i<maid.points.byteLength; i+=16) {
      const bone = maid.points.getUint8(i+12)&15;
      if (groups[bone]) groups[bone].push(bindPoint(maid,i));
    }
    const length = maid.rig.torso, torso = groups[0].concat(groups[1]);
    const headRatio = Math.max(...groups[2].map(p=>Math.abs(p[0])))/maid.rig.shoulder;
    const section = t=>{
      const band = torso.filter(p=>Math.abs(p[1]/length-t)<.032);
      const x = band.map(p=>p[0]), z = band.map(p=>p[2]);
      return [(Math.max(...x)-Math.min(...x))/length,(Math.max(...z)-Math.min(...z))/length];
    };
    const profile = [.18,.5,.711,.801].map(section);
    const limbs = sections.map(({bone,from,to,cuts})=>{
      const a = maid.bind["left"+from], b = maid.bind["left"+to];
      return {length:Math.hypot(...sub(b,a))/length, radius:cuts.map(t=>limbRadius(groups[bone],a,b,t)/length)};
    });
    if (!(headRatio>.4 && headRatio<.8) || !profile.flat().every(x=>x>.2 && x<.91) ||
        profile[1][0]>=profile[2][0] || !limbs.every(p=>p.radius.every(r=>r>.03 && r<.25))) {
      throw Error("无法测量原始造型");
    }
    faceReference("maid");
    return proportions = {headRatio,profile,limbs,relief:chestRelief(maid)};
  }

  function bridge(a,b,faces) {
    let i = 0, j = 0;
    while (i<a.length || j<b.length) {
      const x = a[i%a.length], y = b[j%b.length];
      if ((i+1)*b.length <= (j+1)*a.length) faces.push(a[++i%a.length],x,y);
      else faces.push(x,y,b[++j%b.length]);
    }
  }

  function poseFace(out,pose,art) {
    const {center,axes,radius:r,height,fwd,rear} = pose;
    const faces = art.faces.slice();
    let next = 0;
    function point(v) {
      out[3*next] = v[0];
      out[3*next+1] = -v[1];
      out[3*next+2] = -v[2];
      return next++;
    }
    const place = p=>add(center,axesVector(axes,...p));
    const scale = r*limit(.755*height/r,1,1.09);
    const crown = .14*height, rise = height-crown;
    function seat(p) {
      const [x,y,z] = p;
      const v = mul(p,scale);
      const occiput = fade(.02,-.35,z)*fade(-.86,-.18,y);
      v[1] -= .16*height*occiput;
      const back = -.91*rear*Math.sqrt(Math.max(.08,1-(v[0]/r)**2-(v[1]/height)**2));
      v[2] += Math.min(0,back-v[2])*occiput;
      const round = fade(.35,1,y);
      if (round) {
        const length = Math.hypot(v[0]/(.981*r),(v[1]-crown)/rise,v[2]/(.872*fwd));
        const k = 1+round*(1/length-1);
        return [v[0]*k,crown+(v[1]-crown)*k,v[2]*k];
      }
      return v;
    }
    for (const p of art.points) point(place(seat(p)));

    // Continue the open brow / ear / nape boundary over a rounded
    // cranium, in the same orientation used for the hair parting.
    const pole = [0,.6,-.8];
    const skull = ([x,y,z])=>place([x*.981*r,crown+y*rise,z*(z>0 ? .872*fwd : rear)]);
    const front = art.rim.reduce((a,b)=>art.points[b][1]>art.points[a][1]?b:a);
    const paths = art.rim.map((j,k)=>{
      const [x,y,z] = seat(art.points[j]);
      const q = [x/(.981*r),(y-crown)/rise,z/(z>0 ? .872*fwd : rear)];
      const dir = unit(q), arc = Math.acos(limit(dot(pole,dir),-1,1));
      const side = unit(sub(dir,mul(pole,dot(dir,pole))));
      const phi = (art.rim.indexOf(front)-k)*2*Math.PI/art.rim.length;
      const even = [Math.sin(phi),.8*Math.cos(phi),.6*Math.cos(phi)];
      return t=>{
        const a = .27*fade(0,.75,t);
        const radial = unit(add(mul(side,1-a),mul(even,a)));
        const angle = arc*(1-t), size = 1+(Math.hypot(...q)-1)*fade(.68,0,t);
        return skull(add(mul(pole,size*Math.cos(angle)),mul(radial,size*Math.sin(angle))));
      };
    });
    let last = art.rim;
    for (let i=1; i<14; i++) {
      const ring = paths.map(sample=>point(sample(i/14)));
      bridge(last,ring,faces);
      last = ring;
    }
    const top = point(skull(pole));
    for (let j=0; j<last.length; j++) faces.push(last[(j+1)%last.length],last[j],top);

    // Smooth only the join into the scalp, away from the facial features.
    const smooth = new Float32Array(next), sum = new Float32Array(next*3);
    const count = new Uint16Array(next);
    for (let i=0; i<next; i++) {
      if (i>=art.points.length) smooth[i] = .37;
      else {
        const [x,y,z] = art.points[i];
        const nape = fade(-.04,-.36,z)*fade(-.96,-.62,y)*fade(.97,.71,Math.abs(x));
        smooth[i] = Math.max(.56*fade(.26,.69,y),.7*nape);
      }
    }
    for (const i of art.rim) smooth[i] = Math.max(smooth[i],.095);
    for (const i of art.neck) smooth[i] = 0;
    for (let step=0; step<4; step++) {
      sum.fill(0); count.fill(0);
      for (let j=0; j<faces.length; j++) {
        const i = faces[j], other = faces[j%3===2 ? j-2 : j+1];
        if (!smooth[i]) continue;
        count[i]++;
        for (let k=0; k<3; k++) sum[3*i+k] += out[3*other+k];
      }
      for (let i=0; i<next; i++) if (count[i]) {
        for (let j=3*i; j<3*i+3; j++) out[j] += smooth[i]*(sum[j]/count[i]-out[j]);
      }
    }

    // Follow the shortest cyclic correspondence at the neck so a
    // turning head never winds a fixed correspondence around the spine.
    const lower = neckBase, upper = art.neck.slice().reverse();
    const length = upper.length;
    const vertex = i=>surfacePoint(out,i);
    let best = Infinity, start = 0;
    for (let k=0; k<length; k++) {
      let distance = 0;
      for (let j=0; j<length; j++) {
        const d = sub(vertex(lower[Math.round(j*lower.length/length)]),vertex(upper[(j+k)%length]));
        distance += dot(d,d);
      }
      if (distance<best) { best=distance;start=k; }
    }
    const end = upper.map((_,i)=>upper[(i+start)%length]);
    // Interpolate along the actual path from collar to jaw. The lower
    // ring inclines sharply toward the nape. Easing its centre and radius
    // separately folds the short back edge over itself.
    const mix = (a,b,t)=>add(mul(a,1-t),mul(b,t));
    const mean = ids=>mul(ids.map(vertex).reduce(add),1/ids.length);
    const lo = mean(lower), hi = mean(upper);
    const [across,up,forward] = pose.chestAxes;
    // As the head tilts, ease off the curve before the inside of
    // the bridge can double back on itself.
    const taper = fade(.66,.91,dot(up,pose.axes[1]));
    const nod = fade(.3,.68,dot(forward,pose.axes[1]));
    const neckPaths = lower.map((i,k)=>{
      const u = k*length/lower.length, a = Math.floor(u), f = u-a;
      const start = vertex(i);
      const target = mix(vertex(end[a]),vertex(end[(a+1)%length]),f);
      // Taper the sides and the throat first, leaving a straighter
      // neck below the jaw. A deep nod exposes the arc of the nape.
      const radial = sub(start,lo), chord = sub(target,start);
      const span = Math.hypot(...chord);
      const x = limit(dot(sub(sub(target,hi),radial),across),-span,span);
      const front = fade(0,.11*pose.torso,dot(radial,forward));
      const z = front*dot(chord,forward);
      const bow = add(mul(across,.45*x),mul(forward,.48*z));
      const nape = nod*fade(.01*pose.torso,-.075*pose.torso,dot(radial,forward));
      const arc = mul(sub(up,forward),.44*nape*Math.max(0,dot(chord,forward)));
      const bend = add(mul(bow,taper),arc);
      return t=>point(add(mix(start,target,t),mul(bend,t*(1-t))));
    });
    const neckStart = next;
    last = lower;
    for (let j=1; j<5; j++) {
      const ring = neckPaths.map(sample=>sample(j/5));
      bridge(last,ring,faces);
      last = ring;
    }
    bridge(last,end,faces);
    if (next>trunkStart) throw Error("脸型过大");
    while (next<trunkStart) point(center);
    return {faces,neckStart};
  }

  const fade = (a,b,x) => {
    const t = Math.max(0,Math.min(1,(x-a)/(b-a)));
    return t*t*(3-2*t);
  };
  const limit = (x,lo,hi) => Math.max(lo,Math.min(hi,x));
  const axesVector = (axes,x,y,z) => add(add(mul(axes[0],x),mul(axes[1],y)),mul(axes[2],z));

  // Re-express the reference relief in the person's own thoracic
  // frame. Both the chord endpoints and rotation track the pose.
  function sculptChest(delta,xyz,torso) {
    const {sample,slope} = styleReferences().relief;
    const vertex = i=>surfacePoint(xyz,i);
    const shifted = i=>{
      const j = 3*i;
      return [xyz[j]+delta[j],-xyz[j+1]+delta[j+1],-xyz[j+2]+delta[j+2]];
    };
    // The notch follows the rotating neck in LMR1. Continue the
    // midline from the last two stable sternum samples instead.
    const tip = vertex(sternumIds.tip), top = add(tip,sub(tip,vertex(sternumIds.inner)));
    const bottom = shifted(waistIds.front), chord = sub(top,bottom);
    if (dot(chord,chord)<.06*torso*torso) return;
    const [side,axis,normal] = frame(chord,sub(...ribIds.sides.map(vertex)));
    const up = unit(add(axis,mul(normal,slope)));
    const outward = cross(side,up);
    const forward = sub(outward,mul(up,.085));
    const span = dot(chord,up);
    // Do less when the chest is compressed by a strong forward bend.
    const clearance = fade(.305,.512,span/torso)*fade(.8,.66,span/torso);
    if (!clearance) return;
    for (let i=trunkStart; i<limbStart; i++) {
      const p = sub(shifted(i),bottom), t = dot(p,up)/span;
      if (t<0 || t>1) continue;
      const rel = sub(p,mul(chord,t)), u = Math.abs(dot(rel,side))/torso, z = dot(rel,outward)/torso;
      const back = z<-.2;
      const inset = .073*fade(.57,1,t);
      const front = fade(.312-inset,.172-inset,u)*fade(-.154,-.027,z);
      const rear = fade(.268,.12,u)*fade(-.223,-.33,z)*fade(.16,.65,t);
      const amount = (back ? rear : front)*fade(.027,.296,t)*fade(1,.815,t);
      if (!amount) continue;
      const target = sample(u,t,back);
      // Compensate for the two smoothing passes at the midline. Leave
      // more of the existing surface at the lower ribs and shoulder.
      const contrast = back ? 0 : Math.max(0,sample(.12,t,false)-target)*fade(.115,.012,u);
      const lower = fade(.634,.338,t)*fade(.017,.139,u);
      const blend = back ? 1 : .84+.16*fade(.39,.59,t)-.75*lower;
      const offset = blend*limit(target-.29*contrast-z,-.047,back ? .064 : .119);
      const direction = back ? outward : forward;
      for (let k=0; k<3; k++) delta[3*i+k] += direction[k]*clearance*amount*offset*torso;
    }
  }

  function shapeSurface(xyz,out,pose,triangles) {
    const {profile,limbs} = styleReferences();
    const {root,basis,chestAxes,torso,width} = pose;
    const vertex = i=>surfacePoint(xyz,i);
    const mean = ids=>mul(ids.map(vertex).reduce(add),1/ids.length);
    const delta = new Float32Array(xyz.length);
    const active = new Uint8Array(xyz.length/3);
    const write = (i,d)=>{
      delta.set(d,3*i);
      active[i] = 1;
    };
    const mix = (a,b,t)=>add(mul(a,1-t),mul(b,t));
    // Sample the same cross sections on Maid and the posed surface.
    const contour = [
      {sides:[6678,7820],front:5715,back:5740},waistIds,ribIds,
      {sides:[6703,7795],front:5801,back:5759}
    ];
    const bands = contour.map(({sides,front,back},k)=>{
      const x = sub(...sides.map(vertex)), z = sub(vertex(front),vertex(back));
      const h = [Math.hypot(...x),Math.hypot(...z)];
      const scale = profile[k].map((target,i)=>limit((target*torso/h[i]-1)*(i===0 ? 1.07 : 1),-.407,.025));
      return [...scale,...mean(sides),...mean([front,back])];
    });
    const neck = mean(neckBase);
    const keys = [[0,-.036,-.072,...root,...root],[.18,...bands[0]],[.49,...bands[1]],
      [.715,...bands[2]],[.819,...bands[3]],[1.09,-.274,-.16,...neck,...neck]];
    // The original bone lengths are fixed in SAM. Blend torso scale
    // with the length of this particular segment for its cross section;
    // a longer leg in the sculpt should not move an ankle in the image.
    const limbsBySide = [0,1].map(side=>{
      const joint = k=>mean(rings[k][side]);
      const segments = sections.map(({from,to,cuts,ranges},k)=>{
        const [first,end] = ranges[side], a = joint(from), b = joint(to);
        const axis = sub(b,a), length = dot(axis,axis);
        const {radius,length:span} = limbs[k];
        const size = .7*torso+.3*limit(Math.sqrt(length)/span,.6*torso,1.2*torso);
        const points = Array.from({length:end-first},(_,i)=>vertex(first+i));
        const shrink = cuts.map((cut,i)=>{
          const r = limbRadius(points,a,b,cut);
          return r ? limit(1-radius[i]*size/r,0,.39) : 0;
        });
        return {first,points,a,axis,length,shrink};
      });
      const [arm,forearm,thigh,calf] = segments;
      function apply(segment,near,far,distal=false) {
        const {first,points,a,axis,length} = segment;
        const at = p=>{
          if (length<torso*torso*.02) return [0,0,0];
          const d = sub(p,a), t = limit(dot(d,axis)/length,0,1);
          const axial = segment===arm ? fade(.04,.452,t) : 1;
          let amount = near+(far-near)*fade(.12,.88,t);
          if (distal) amount *= fade(.91,.56,t);
          return mul(sub(d,mul(axis,t*axial)),-amount);
        };
        points.forEach((p,i)=>write(first+i,at(p)));
        return at;
      }
      const elbow = (arm.shrink[1]+forearm.shrink[0])*.5;
      const knee = (thigh.shrink[1]+calf.shrink[0])*.5;
      const sleeve = apply(arm,arm.shrink[0]*1.54,elbow);
      apply(forearm,elbow,forearm.shrink[1],true);
      const hip = apply(thigh,thigh.shrink[0],knee);
      apply(calf,knee,calf.shrink[1],true);
      return {upper:sleeve,thigh:hip,shoulder:arm.a,cap:arm.shrink[0],axis:arm.axis};
    });

    for (let i=trunkStart; i<limbStart; i++) {
      const p = vertex(i), t = dot(sub(p,root),basis[1])/torso;
      let a = 0;
      while (a+2<keys.length && t>keys[a+1][0]) a++;
      const m = keys[a], n = keys[a+1], f = fade(m[0],n[0],t);
      const band = m.map((x,k)=>x+(n[k]-x)*f);
      const lateral = unit(mix(basis[0],chestAxes[0],fade(.49,.71,t)));
      const depth = cross(lateral,basis[1]);
      const x = dot(sub(p,band.slice(3,6)),lateral), z = dot(sub(p,band.slice(6)),depth);
      let d = add(mul(lateral,x*band[1]),mul(depth,z*band[2]));
      const {upper,thigh,shoulder,cap} = limbsBySide[x>=0 ? 0 : 1];
      // Use the height of this shoulder, not a horizontal cut through
      // both arms. Their sockets can differ substantially in a side bend.
      const socket = sub(p,shoulder);
      const u = 1+(x>=0 ? 1 : -1)*dot(socket,lateral)/width, h = 1+dot(socket,basis[1])/torso;
      const sleeve = Math.max(fade(.87,1.44,u)*fade(.59,.86,h),
        fade(.51,.89,u)*fade(.737,1,h));
      d = mix(d,upper(p),sleeve);
      // Round the deltoid into the upper arm without pulling either
      // shoulder pivot toward the spine.
      const rim = fade(.73,1.09,h)*fade(.73,1.23,u)*fade(1.75,1.32,u);
      d = sub(d,mul(lateral,cap*rim*dot(socket,lateral)));
      const collar = fade(.963,1.16,h)*fade(1.28,.65,u);
      d = sub(d,mul(basis[1],collar*dot(d,basis[1])));
      d = mix(d,thigh(p),fade(.063,-.146,t));
      write(i,d);
    }

    smoothShape(delta,active,triangles,xyz,pose,limbsBySide);
    for (let i=trunkStart; i<active.length; i++) if (active[i]) {
      out[3*i] += delta[3*i];
      out[3*i+1] -= delta[3*i+1];
      out[3*i+2] -= delta[3*i+2];
    }
  }

  // A shoulder's four landmarks straddle the deltoid, clavicle and
  // shoulder blade. Moving only the four patches back to the pivot
  // makes a point on the cap. Distribute the same constraint across
  // the socket and taper it onto this arm, in chest coordinates.
  function sculptShoulders(delta,skin,xyz,pose,limbs) {
    const {torso,basis,chestAxes} = pose;
    const [left,right] = limbs.map(limb=>limb.shoulder);
    const span = sub(left,right), width = Math.hypot(...span)/2;
    if (width<.15*torso) return;
    const across = unit(span), up = basis[1], forward = chestAxes[2];
    const radius = .34; // in torso lengths
    for (let side=0; side<2; side++) {
      const {shoulder:origin,axis} = limbs[side];
      // The taper must end before any elbow landmark, even on
      // a shortened or hidden arm.
      const reach = Math.min(...rings.Elbow[side].map(i=>
        Math.hypot(...sub(surfacePoint(xyz,i),origin))))/torso;
      if (reach<=radius) continue;
      const direction = side ? -1 : 1;
      const spread = fade(.19,.47,direction*dot(axis,across)/torso);
      const overhead = fade(.12,.42,dot(axis,up)/torso);
      const rib = dot(sub(surfacePoint(xyz,ribIds.sides[side]),origin),up)/torso;
      const change = i=>{
        const p = surfacePoint(xyz,i), v = sub(p,origin);
        const r2 = dot(v,v)/(torso*torso);
        if (r2>=radius*radius) return;
        const x = direction*dot(v,across)/torso;
        const y = dot(v,up)/torso, z = dot(v,forward)/torso;
        const lateral = x+width/torso;
        const proximity = fade(radius,.25,Math.sqrt(r2))*fade(rib,rib+.055,y);
        // Keep the front of the rib cage intact, particularly
        // when the arm folds forward against it.
        const collar = fade(.22,.11,z)*fade(-.16,.02,y);
        const blend = proximity*fade(-.20,-.075,y+.33*x)*fade(.05,.17,lateral)*
          Math.max(collar,fade(.18,.335,lateral)*fade(.265,.18,z));
        // Lift the axillary fold only as the arm swings out.
        const hollow = proximity*spread*fade(-.035,-.16,y)*
          fade(-.17,-.025,x)*fade(.22,0,x)*fade(.22,.08,Math.abs(z));
        const raised = overhead*proximity*fade(.04,.13,x)*fade(.22,.10,Math.abs(z));
        if (!blend && !hollow && !raised) return;
        // Round the trapezius into the deltoid with a slight rise
        // above the lateral clavicle.
        const u = lateral*torso/width;
        const crest = .76-.19*fade(.045,-.05,z);
        const arch = .018*torso*fade(.26,crest,u)*fade(1.13,crest,u)*fade(-.055,.09,y);
        const lift = arch*blend+.038*torso*hollow;
        const d = [0,1,2].map(k=>blend*(skin[i*3+k]-p[k]-delta[i*3+k])+lift*up[k]);
        // A high reach exposes the hollow between the axillary folds.
        // The front crease continues diagonally onto the upper arm.
        if (raised) {
          const tuck = fade(.21,.04,Math.abs(z))*fade(.07,-.115,y)*fade(-.27,-.11,y);
          const groove = fade(-.23,.025,z)*fade(.11,0,Math.abs(y-.56*x+.13));
          for (let k=0; k<3; k++) d[k] += torso*raised*(
            .034*tuck*(.31*up[k]-direction*across[k])-.16*groove*z*forward[k]);
        }
        const w = blend*fade(.25**2,0,(x+.075)**2+(y+.05)**2+(.5*z)**2);
        return {d,w};
      };
      const pivot = rings.Shoulder[side].map(change).filter(Boolean);
      const weight = pivot.reduce((s,q)=>s+q.w,0);
      // Scale the whole correction as one unit so its mean stays zero.
      const strength = fade(.35,1.2,weight)*fade(radius,radius+.04,reach);
      if (!strength) continue;
      const correction = mul(pivot.map(q=>q.d).reduce(add),1/weight);
      for (const [a,b] of [[trunkStart,limbStart],sections[0].ranges[side]]) {
        for (let i=a; i<b; i++) {
          const patch = change(i);
          if (!patch) continue;
          for (let k=0; k<3; k++) delta[3*i+k] += strength*(patch.d[k]-correction[k]*patch.w);
        }
      }
    }
  }

  // Spread displacements over connected neighbours only. Short edges
  // along the shoulder and armpit should stay together when bent.
  function smoothShape(delta,active,triangles,xyz,pose,limbs) {
    const {torso} = pose;
    const count = new Float32Array(active.length), sum = new Float32Array(delta.length);
    const edges = new Uint16Array(triangles.length*2), weights = new Float32Array(triangles.length);
    const min = (.009*torso)**2;
    let end = 0;
    for (let j=0; j<triangles.length; j++) {
      const i = triangles[j];
      if (!active[i]) continue;
      const a = 3*i, b = 3*triangles[j%3===2 ? j-2 : j+1];
      const d = (xyz[a]-xyz[b])**2+(xyz[a+1]-xyz[b+1])**2+(xyz[a+2]-xyz[b+2])**2;
      const w = min/(min+d);
      count[i] += w;
      weights[end/2] = w;
      edges[end++] = a;
      edges[end++] = b;
    }
    function diffuse(field,steps,rate) {
      for (let pass=0; pass<steps; pass++) {
        sum.fill(0);
        for (let j=0; j<end; j+=2) {
          const a = edges[j], b = edges[j+1], w = weights[j/2];
          sum[a] += w*field[b];
          sum[a+1] += w*field[b+1];
          sum[a+2] += w*field[b+2];
        }
        for (let i=trunkStart; i<active.length; i++) if (count[i]) {
          for (let k=3*i; k<3*i+3; k++) field[k] += rate*(sum[k]/count[i]-field[k]);
        }
      }
    }
    diffuse(delta,13,.69);
    sculptChest(delta,xyz,torso);
    diffuse(delta,2,.69);
    // Fair the surface where the arm and trunk meet. Take this
    // sample before fixing individual vertices at each pivot.
    const linked = rings.Shoulder.every(ids=>ids.every(i=>count[i]));
    const skin = linked ? new Float32Array(xyz.length) : null;
    if (skin) {
      for (let i=0; i<skin.length; i++) skin[i] = (i%3 ? -xyz[i] : xyz[i])+delta[i];
      diffuse(skin,4,.69);
    }
    // The detector defines each pivot by the mean of four vertices.
    // Return that mean to its input value. Give its immediate neighbours
    // the same correction, then taper along the mesh to avoid a crease.
    const correction = new Float32Array(delta.length);
    for (const pair of Object.values(rings)) for (const ids of pair) {
      if (!active[ids[0]]) continue;
      const residual = [0,0,0];
      for (const i of ids) for (let k=0; k<3; k++) residual[k] += delta[3*i+k]/ids.length;
      for (const i of ids) {
        correction.set(residual,3*i);
        count[i] = 0;
      }
    }
    for (let j=0; j<end; j+=2) {
      const a = edges[j], b = edges[j+1];
      if (!count[a/3] && count[b/3]) {
        for (let k=0;k<3;k++) correction[b+k] = correction[a+k];
      }
    }
    for (let j=0; j<end; j+=2) {
      const a = edges[j];
      if (correction[a] || correction[a+1] || correction[a+2]) count[a/3] = 0;
    }
    diffuse(correction,16,.84);
    for (let i=3*trunkStart; i<delta.length; i++) delta[i] -= correction[i];
    if (skin) sculptShoulders(delta,skin,xyz,pose,limbs);
  }

  // Each key is [lateral, height, depth, half-width] relative to the
  // posed head. Curves use world coordinates with two extra channels for
  // width and ridge height. Only the local, unposed profile is shared.
  const bladeSteps = 3;
  // Rounded triangular section. The narrow offset bevel draws a
  // continuous ridge between two broad facets and the thin back.
  // Lateral offset, relief, and local shade at the crease.
  const bladeProfile = [
    [-1,-.078,-.279],[-.681,.124,-.038],[-.228,.287,.026],[-.105,.331,.089],
    [.073,.275,.042],[.721,.094,-.081],[1,-.064,-.327],[.072,-.188,-.272]
  ];

  // A thin folded section. Mirror the underside samples so both
  // faces follow each bend. Width, relief, shade, normal tilt.
  const fringeProfile = [
    [-1,-.041,-.332,-.283],[-.819,-.005,-.095,-.161],[-.481,.034,-.014,-.148],
    [-.279,.089,.135,-.084],[-.109,.051,-.055,.241],[.671,-.166,-.116,.172],
    [1,-.256,-.334,.304],[.671,-.198,-.161,.121],[-.109,.011,-.112,.073],
    [-.279,.047,-.058,-.027],[-.481,-.005,-.103,-.058],[-.819,-.036,-.151,-.106]
  ];

  function sampleBlade(keys,subdivisions=bladeSteps) {
    // A uniform cubic B-spline with reflected end controls passes
    // through both tips, keeps widths positive and smooths the flow.
    const steps = subdivisions*(keys.length-1);
    const curve = [keys[0]];
    for (let j=1; j<steps; j++) {
      const k = Math.floor(j/subdivisions), t = j/subdivisions-k;
      const a = keys[k-1], b = keys[k], c = keys[k+1], d = keys[k+2];
      const at = b.map((x,i)=>{
        const y = c[i], m = a ? a[i] : 2*x-y, n = d ? d[i] : 2*y-x;
        return (m*(1-t)**3+x*(4-6*t*t+3*t**3)+y*(1+3*t+3*t*t-3*t**3)+n*t**3)/6;
      });
      curve.push(at);
    }
    curve.push(keys[keys.length-1]);
    return curve;
  }

  // Taper by distance along the strand. Control points are much
  // closer around a curl than on a straight fall. The middle facet
  // narrows with the blade and loses relief as the ends fan apart.
  function taperBlade(curve) {
    const distance = [0];
    let widest = 0;
    for (let i=1; i<curve.length; i++) {
      const p = curve[i], q = curve[i-1];
      distance[i] = distance[i-1]+Math.hypot(p[0]-q[0],p[1]-q[1],p[2]-q[2]);
      if (p[3]>curve[widest][3]) widest = i;
    }
    const length = distance[distance.length-1]-distance[widest];
    if (!(length>0)) throw Error("发束没有有效长度");
    for (let i=0; i<curve.length; i++) {
      const t = Math.max(0,(distance[i]-distance[widest])/length);
      const width = curve[widest][3]*(1-t**1.585);
      if (i>widest) curve[i][3] = Math.min(width,curve[i-1][3],curve[i][3]);
      curve[i][4] = 1-.43*fade(0,1,t);
    }
  }

  // Build once per preview. Short pieces lift at the neck. Long lengths
  // pass down a specific side of the rib cage (+1 front, -1 back).
  function hairClearance(pose,xyz,{falling,tiedBack}) {
    const {center,axes,height} = pose;
    // A short cut can meet a raised shoulder on just one side. Measure
    // the local nape and shoulder line along the actual head direction.
    const shoulder = [];
    for (let i=0; i<limbStart; i++) {
      const p = sub(surfacePoint(xyz,i),center);
      const y = dot(p,axes[1])/height;
      if (y>=-.35 || y<=-1.6) continue;
      const z = dot(p,axes[2])/height;
      if (i<trunkStart && (y>-.84 || z>.24)) continue;
      shoulder.push([dot(p,axes[0])/height,y,z]);
    }
    function liftEnds(curve,bob) {
      const depth = p=>-dot(sub(p.slice(0,3),center),axes[1])/height;
      const end = depth(curve[curve.length-1]);
      if (end<.48) return;
      // Lift a whole tip by the same smooth envelope. Check the width
      // as well as the tip, or a curled blade can clip a tilted shoulder.
      const weight = y=>{
        const start = bob ? .397 : .302;
        const t = limit((y-start)/(end-start),0,1);
        return t*t*(2-t);
      };
      let lift = 0;
      for (const p of curve) {
        const y = depth(p), w = weight(y);
        if (!w) continue;
        const q = sub(p.slice(0,3),center);
        const x = dot(q,axes[0])/height, z = dot(q,axes[2])/height;
        const span = bob ? .054+.491*p[3]/height : .095+.852*p[3]/height;
        for (let i=0; i<shoulder.length; i++) {
          const s = shoulder[i], d2 = span*span-(s[0]-x)**2-(s[2]-z)**2;
          if (d2>0) lift = Math.max(lift,(s[1]+y+Math.sqrt(d2))/w);
        }
      }
      if (lift) for (const p of curve) {
        const move = Math.min(lift,.742*(end-.302))*weight(depth(p))*height;
        for (let i=0; i<3; i++) p[i] += axes[1][i]*move;
      }
    }

    const chest = p=>{
      const q = sub(p.slice(0,3),pose.shoulders);
      return pose.chestAxes.map(axis=>dot(axis,q)/pose.torso);
    };
    // Blend gravity with the local SAM spine and depths measured on the
    // current surface so the ends follow a leaning or turning torso.
    const fall = unit(add([0,.68,0],mul(pose.chestAxes[1],.32)));
    function drape(p,side) {
      const length = Math.max(0,-dot(sub(p,center),axes[1])-height);
      if (length) p = add(p,mul(sub(axes[1],fall),length*.78));
      const [x,y,z] = chest(p);
      const area = fade(.337,-.083,y)*fade(.59,.41,Math.abs(x));
      if (!area) return p;
      const [a,b,c] = side>0 ? pose.chest : pose.back;
      const depth = a+(b-a)*fade(.02,-.27,y)+(c-b)*fade(-.27,-.53,y);
      const margin = (side>0 ? .019 : .041)-.061*fade(.103,.375,Math.abs(x));
      const gap = side*(depth-z)+margin;
      if (gap<-.025) return p;
      const push = gap>.025 ? gap : (gap+.025)**2/.10;
      return add(p,mul(pose.chestAxes[2],side*area*push*pose.torso));
    }

    // Sample the posed shoulder and upper torso in an oblique frame.
    // Its outward axis points up and towards the intended side, so the
    // loose hair can clear both the top and the back of a raised shoulder.
    const body = [];
    if (falling) for (let i=trunkStart; i<limbStart; i++) {
      const q = chest(surfacePoint(xyz,i));
      if (q[1]>-.81) body.push(q);
    }
    function overShoulder(curve,side) {
      const up = .6, out = side*.8;
      const need = curve.map(point=>{
        const [x,y,z] = chest(point);
        const span = point[3]/pose.torso;
        let move = 0;
        // When the head rolls, the full width can lie on the depth
        // axis instead of across the shoulder. Clear that edge too.
        const margin = Math.max(.021,.009+span);
        for (let i=0; i<body.length; i++) {
          const p = body[i], dx = p[0]-x;
          if (Math.abs(dx)>span+.174) continue;
          const dy = p[1]-y, dz = p[2]-z;
          const distance = Math.sqrt(dx*dx+(out*dy-up*dz)**2)-span;
          if (distance>.174) continue;
          const overlap = up*dy+out*dz+margin-Math.max(0,distance)**2*3.23;
          move = Math.max(move,overlap*fade(.174,.063,distance));
        }
        return move;
      });
      const direction = axesVector(pose.chestAxes,0,up,out);
      for (let j=1; j<curve.length; j++) {
        const free = tiedBack ? fade(1,6,j) : fade(8,15,j);
        if (!free) continue;
        let lift = 0;
        for (let k=Math.max(0,j-6); k<=Math.min(j+6,curve.length-1); k++) {
          lift = Math.max(lift,need[k]*fade(7,0,Math.abs(j-k)));
        }
        for (let i=0; i<3; i++) curve[j][i] += direction[i]*lift*free*pose.torso;
      }
    }
    return {liftEnds,drape,overShoulder};
  }

  // A parted bob. The front sweeps from the crown in three groups.
  // Keep a wider section behind each split so the ends read as part
  // of a continuous curved sheet even when seen in profile.
  function bobFringe({top,section,lock,cropped}) {
    const root = (x,u,w,h=0)=>{
      const r = section(u), z = .93*Math.sqrt(Math.max(0,r*r-(x/1.127)**2));
      return [x,.04+(top-.04)*u,z+h,w];
    };
    const part = root(-.281,.967,0,-.082);
    const bang = (path,relief=1.02)=>lock([part,...path.map(([x,y,z,w])=>{
      const sweep = cropped ? fade(.93,.154,y)*fade(.858,.103,Math.abs(x)) : 0;
      const depth = z-.135*fade(.881,.435,y)*fade(.714,1.127,z);
      return [x+.126*sweep,y+.074*sweep,depth-.034*sweep,w];
    })],[0,.093,1],relief);
    // Underlapping leaves follow the forehead under the split.
    bang([root(.046,.858,.207,-.046),root(.286,.651,.288,-.034),root(.423,.493,.279,-.013),
      [.548,.399,.791,.223],[.66,.303,.761,.119],[.759,.193,.657,0]],.96);
    bang([root(.392,.761,.112,-.061),root(.573,.572,.179,.053),root(.734,.428,.164,.074),
      [.775,.315,.711,.136],[.892,.121,.63,.073],[.878,-.126,.522,0]],.91);
    // Short return to the open side of the part.
    bang([root(-.51,.839,.134),root(-.695,.619,.205,.041),root(-.742,.417,.202,.115),
      [-.743,.292,.769,.139],[-.747,.137,.712,.08],[-.721,.026,.601,0]]);
    bang([root(-.588,.846,.078,.023),root(-.779,.609,.161,.133),root(-.868,.387,.154,.181),
      [-.892,.334,.764,.127],[-.878,.109,.728,.076],[-.84,-.095,.63,0]]);
    bang([root(-.531,.766,.051,.093),root(-.613,.58,.086,.149),
      [-.698,.422,.887,.069],[-.738,.278,.848,.047],[-.755,.131,.731,0]],.812);

    // Centre fan. Let the overlap grow towards the ends of the bang.
    bang([root(-.237,.824,.189),root(-.213,.649,.231,.026),root(-.148,.422,.203,.056),
      [-.083,.345,1.001,.162],[.015,.171,.961,.089],[.172,.055,.843,0]]);
    bang([root(-.197,.787,.105,.016),root(-.231,.611,.148,.047),root(-.201,.437,.14,.118),
      [-.158,.377,1.067,.111],[-.082,.201,1.034,.061],[.012,.088,.904,0]],.943);
    bang([root(-.128,.86,.117,.046),root(-.093,.655,.167,.084),root(-.016,.456,.157,.148),
      [.065,.384,1.095,.129],[.18,.231,1.036,.069],[.344,.091,.88,0]]);
    bang([root(-.212,.886,.049,.047),root(-.174,.68,.076,.163),root(-.121,.504,.068,.212),
      [-.063,.398,1.159,.059],[.051,.203,1.097,.034],[.19,.149,.977,0]],.886);

    // A broader, shallower sweep tucked under the long side panel.
    bang([root(-.003,.832,.218),root(.136,.616,.279,.003),root(.211,.423,.278,.062),
      [.336,.339,.977,.203],[.446,.257,.928,.108],[.643,.151,.719,0]]);
    bang([root(.117,.813,.188),root(.349,.64,.273,.057),root(.524,.444,.241,.085),
      [.655,.426,.845,.191],[.761,.259,.765,.113],[.821,.055,.61,0]]);
    bang([root(-.045,.863,.087,.025),root(.061,.678,.137,.128),root(.159,.513,.148,.191),
      [.245,.497,1.132,.13],[.356,.314,1.035,.074],[.52,.222,.867,0]],.979);
    bang([root(.13,.834,.108,.086),root(.313,.704,.138,.157),root(.458,.556,.149,.215),
      [.583,.512,1.016,.116],[.697,.353,.924,.062],[.815,.188,.747,0]],.915);
    bang([root(.038,.779,.045,.137),root(.224,.589,.052,.23),[.368,.535,1.119,.062],
      [.478,.369,1.029,.036],[.617,.299,.877,0]],.76);

    return part;
  }

  // Turn the short side section back over the ear. A finer lock can
  // hang forward from the temple without hiding the ear or the nape.
  function croppedTemples({top,lock},part) {
    for (const s of [-1,1]) {
      const p = (x,y,z,w)=>[x*s,y,z,w];
      const root = [part,p(.55,top*.869,.315,.163),p(.841,top*.615,.419,.233)];
      const side = [s,.04,.32];
      lock([...root,p(1.041,.485,.468,.218),p(1.072,.174,.527,.21),
        p(1.034,-.082,.571,.158),p(.91,-.277,.649,.095),
        p(.703,-.389+.044*s,.694,0)],[s*.77,0,.625]);
      lock([part,p(.611,.966,.383,.096),p(.882,.724,.552,.124),
        p(.964,.42,.618,.139),p(.961,.138,.681,.117),p(.907,-.108,.691,.06),
        p(.781,-.256+.028*s,.658,0)],[s*.67,0,.755]);
      // Sweep over the upper rim, then split into two fine returns
      // behind the ear. Keep the cheek-side lock clear of this turn.
      lock([...root,p(1.028,.539,.296,.231),p(1.119,.356,.241,.213),
        p(1.159,.271,.085,.185),p(1.162,.247,-.125,.161),
        p(1.096,.142,-.348,.122),p(1.071,-.018,-.471,.086),p(.985,-.271,-.48,0)],[s,.13,.15]);
      lock([part,p(.636,.979,.124,.094),p(.904,.75,.271,.126),
        p(1.104,.536,.309,.107),p(1.198,.368,.241,.103),
        p(1.225,.278,.064,.084),p(1.183,.204,-.127,.067),
        p(1.164,.056,-.29,.054),p(1.118,-.134,-.349,.03),p(1.024,-.324,-.311,0)],side,.96);
      lock([part,p(.782,.849,.273,.069),p(1.011,.627,.335,.096),
        p(1.164,.383,.344,.087),p(1.208,.243,.246,.072),
        p(1.209,.173,.139,.052),p(1.162,.127,-.015,.04),
        p(1.127,.067,-.121,.026),p(1.103,-.061,-.22,0)],side,.913);
      lock([part,p(.754,.902,.361,.061),p(1.039,.698,.399,.084),
        p(1.213,.404,.406,.067),p(1.239,.143,.427,.054),
        p(1.164,-.143,.512,.031),p(1.003,-.302,.628,0)],[s,.06,.447]);
    }
  }

  function bobTemples({top,lock},part) {
    // The long side frame starts next to the part, lies just ahead of
    // the ear, then turns in towards the collar. The face-side accent
    // peels away earlier just below the cheekbone.
    for (const s of [-1,1]) {
      const p = (x,y,z,w)=>[x*s,y,z,w];
      const start = [part,p(.52,top*.858,.361,.192),p(.946,top*.61,.354,.222)];
      const tip = 1+.036*s;
      const outer = [s*.832,.028,.6];
      lock([...start,p(1.029,.451,.398,.282),p(1.075,.053,.433,.258),
        p(1.069,-.373,.453,.236),p(1.012,-.718,.522,.212),
        p(.884,-.869,.589,.161),p(.679,-.997*tip,.66,.089),
        p(.427,-1.05*tip,.723,0)],outer,1.034);
      lock([part,p(.59,top*.799,.493,.146),p(.887,.748,.561,.154),
        p(.954,.418,.609,.159),p(.967,.132,.639,.137),p(.916,-.12,.708,.131),
        p(.805,-.36,.762,.079),p(.637,-.506,.802,0)],[s*.53,0,.864],1.105);
      lock([p(.134,.988,.433,0),p(.806,.788,.521,.106),p(.994,.449,.603,.107),
        p(1.04,.085,.599,.108),p(1.031,-.355,.587,.101),
        p(.941,-.671,.651,.081),p(.773,-.89,.711,.051),p(.531,-.987*tip,.768,0)],outer,.985);
      lock([...start,p(1.085,.483,.241,.179),p(1.14,.1,.223,.175),p(1.156,-.299,.229,.161),
        p(1.113,-.731,.323,.149),p(.988,-.892,.466,.123),
        p(.871,-1.044*tip,.571,.059),p(.627,-1.115*tip,.673,0)],[s,.021,.259]);
      // Two lighter sections leave narrow windows on either side.
      // They start under the main blade, drifting apart near the jaw.
      const drift = .039*s;
      lock([part,p(.592,top*.782,.224,.083),p(1.072,.714,.388,.055),
        p(1.192,.269,.391,.067),p(1.267,-.098,.424,.062),p(1.296,-.399,.457,.054),
        p(1.264+drift*.27,-.734,.481,.038),p(1.065+drift,-.971,.608,.024),
        p(.823+drift,-1.149+1.95*drift,.719,0)],outer,1.039);
      if (s<0) {
        lock([part,p(.848,.991,-.167,.027),p(1.118,.705,-.241,.047),
          p(1.245,.329,-.331,.078),p(1.389,-.131,-.321,.066),p(1.442,-.456,-.236,.055),
          p(1.383,-.731,-.052,.039),p(1.263,-.914,.203,.032),
          p(1.147,-1.095,.465,.022),p(1.028,-1.167,.631,0)],[s,0,-.343]);
      } else {
        lock([part,p(.676,1.105,-.089,.037),p(1.077,.829,-.234,.053),
          p(1.156,.537,-.277,.084),p(1.243,.266,-.334,.091),
          p(1.36,-.023,-.442,.092),p(1.489,-.302,-.474,.076),
          p(1.393,-.566,-.393,.072),p(1.259,-.756,-.246,.064),
          p(1.195,-.864,-.083,.042),p(1.131,-.937,.134,.026),p(1.016,-1.007,.331,0)],[s,0,-.485]);
      }
      lock([part,p(.652,top*.801,.329,.123),p(.946,.618,.386,.142),
        p(.966,.256,.407,.206),p(.967,-.023,.42,.184),p(.964,-.433,.451,.167),
        p(.853,-.741,.513,.124),p(.711,-.953,.597,.074),p(.419,-1.036,.62,0)],outer,1.125);
      lock([part,p(.739,.988,.126,.102),p(1.003,.599,.21,.123),p(1.085,.227,.214,.119),
        p(1.107,-.128,.21,.091),p(1.007,-.381,.266,.056),p(.961,-.636,.339,0)],[s,0,.23]);
      // Bridge the back and the long frame just behind the ear.
      // The shorter inner lock follows the jaw towards the neck.
      lock([part,p(.779,1.038,.116,.054),p(1.093,.772,.048,.119),
        p(1.197,.395,-.041,.164),p(1.252,-.039,-.061,.163),p(1.271,-.379,-.052,.135),
        p(1.204,-.701,.019,.092),p(1.062,-.928,.161,.047),p(.878,-1.056,.354,0)],[s,.019,.186]);
      lock([p(.638,.327,-.153,0),p(.792,-.019,-.234,.156),p(.86,-.243,-.218,.193),
        p(.797,-.511,-.108,.181),p(.716,-.711,.016,.146),p(.582,-.871,.177,.073),
        p(.419,-.945,.326,0)],[.58*s,-.045,.884],.92);
    }

  }

  function bobBack({top,section,lock,cropped}) {
    // Shingled back panels turn in along the jaw, with their widest
    // section below the ear. Offset the split heights along the hem.
    const count = cropped ? 9 : 11;
    for (let j=0; j<count; j++) {
      const u = 2*j/(count-1)-1;
      const angle = u*(cropped ? 1.089 : 1.321)+.031*Math.sin(2.6*Math.PI*u+.5)*(1-u*u);
      const x = Math.sin(angle), z = -Math.cos(angle);
      const noise = Math.cos(2.746*j+.319), bend = Math.sin(j*1.672);
      const width = .299+.045*bend;
      const back = (r,y,w,turn=0)=>[r*1.127*Math.sin(angle+turn),y,-1.27*Math.cos(angle+turn)*r,w];
      const scalp = (t,w,d,offset)=>back(section(t)+d,.04+t*(top-.04),w,offset);
      const path = [scalp(.966,0,-.068,-.613),scalp(.824,.146,-.031,-.343),
        scalp(.583,.216,-.02,-.152),scalp(.321,.258,.006,-.054),
        scalp(.076,width*.914,.014,-.009)];
      // Group the shoulder-length ends in small fans without moving
      // the roots or the two outside panels beside the temples.
      const sweep = cropped ? 0 : 1-u*u;
      const fan = sweep*Math.sin(1.611*j-1.838);
      const end = cropped ? -.539+.031*noise+.033*bend-.022*z
        : -.956+.038*noise+.034*bend-.011*x+.039*z+.068*fan;
      // Round the short hem into the nape. Delay the lateral tuck
      // until the ends, keeping the upper overlap over each ear.
      const lower = (r,t,w,a,d)=>{
        const close = cropped ? fade(.203,1.154,t) : 0;
        const pos = back(r-.162*close,t*end,w*width,a-.132*x*close);
        pos[0] -= .138*x*close*close;
        pos[2] += d+.038*close;
        return pos;
      };
      const turn = .041*bend+.114*x-.112*z+.093*fan;
      if (j%2===1) {
        lock([scalp(.74,0,-.265,-.373),scalp(.418,.185,-.209,-.227),
          scalp(.024,.312,-.163,-.093),lower(.862,.396,1.175,.014,.032),
          lower(.878,.635,1.017,turn*.263,.054),lower(.846,.791,.737,turn*.491,.081),
          lower(.798,.908,.376,turn*.674,.13),lower(.727,1.012,0,turn*.986,.189)],[x,0,z],.941);
      }
      lock([...path,lower(1.039,.209,1,turn*.154,.005),lower(1.067,.446,.924,turn*.311,.013),
        lower(1.062,.61,.734,turn*.547,.021),lower(1.031,.773,.496,turn*.779,.067),
        lower(.977,.909,.214,turn+.052*x,.134),lower(.892,1.038,0,turn+.128*x-.041*z,.247)],[x,.023,z],.721);
      // A narrow split follows each panel. Reverse the offset on
      // the first one so both outside tips sweep towards the jaw.
      const peel = j===0 ? -.064 : .127+.048*noise-.045*fan;
      const lift = sweep*(.081+.041*noise-.029*bend);
      lock([path[0],scalp(.793,.071,-.027,-.321),scalp(.524,.088,.028,-.072),
        scalp(.21,.119,.069,.038),lower(1.106,.285,.374,turn*.219+peel,-.034),
        lower(1.132,.476,.36,turn*.499+peel,-.044),lower(1.131,.641,.294,turn*.722+peel+.037*x,-.036),
        lower(1.098,.781-.31*lift,.213,turn*.925+peel+.055*x,-.005),
        lower(1.039,.937-.64*lift,.115,turn+peel+.102*x,.087),
        lower(.945,1.078+.05*noise-.055*bend-lift,0,turn+peel+.193*x-.017*z,.213)],[x,0,z],.816);
    }
  }

  function styleFringe({top,section,lock,partSide,tiedBack}) {
    // Start the swept fringe inside the shared dome. A wider sweeping
    // blade leads each group, with a lighter split following its arc.
    function bang(x,u,width,rise=0) {
      const reach = section(u);
      const z = .93*Math.sqrt(Math.max(0,reach*reach-(x/1.127)**2));
      return [x,.04+(top-.04)*u,z+rise,width];
    }
    const rootFringe = bang(.144,.963,0,-.076);
    const part = [partSide*rootFringe[0],...rootFringe.slice(1)];
    const swing = tiedBack ? -.104 : .146;
    function fringe(path,weight) {
      const bent = path.map(([x,y,z,w])=>{
        const end = fade(.92,.05,y);
        const t = swing*end*fade(1,.17,Math.abs(x));
        return [partSide*(x+t),y-.51*t,z,w];
      });
      lock(bent,[0,.14,1],weight);
    }
    for (const path of [
      [rootFringe,bang(.254,.815,.19),bang(.185,.62,.312,.042),bang(.077,.4,.314,.055),
        [.002,.321,1.003,.215],[-.073,.192,.988,.106],[-.212,.051,.888,0]],
      [rootFringe,bang(.297,.75,.074),bang(.351,.547,.106,.047),[.322,.487,.983,.096],
        [.218,.273,1.01,.078],[.113,.183,.975,.038],[-.012,.087,.871,0]],
      [rootFringe,bang(.292,.816,.119,-.047),bang(.337,.628,.173,-.028),
        [.355,.582,.831,.168],[.24,.415,.842,.078],[.116,.255,.796,0]],
      [rootFringe,bang(.372,.822,.056,.041),bang(.479,.668,.086,.091),bang(.487,.509,.099,.14),
        [.462,.541,1.035,.094],[.387,.413,1.014,.062],[.238,.258,.896,0]],
      [rootFringe,bang(-.102,.825,.21),bang(-.238,.602,.272,.013),bang(-.338,.411,.252,.043),
        [-.471,.375,.899,.211],[-.613,.242,.864,.091],[-.812,.059,.719,0]],
      [rootFringe,bang(-.292,.807,.159,.028),bang(-.566,.62,.192,.091),bang(-.749,.464,.192,.151),
        [-.846,.412,.838,.152],
        [-.909,.257,.823,.119],[-.918,.053,.78,.069],[-.811,-.138,.686,0]],
      [rootFringe,bang(-.073,.665,.064,.094),bang(-.185,.485,.104,.123),[-.21,.361,1.035,.077],
        [-.26,.235,1.012,.043],[-.365,.137,.907,0]],
      [rootFringe,bang(.415,.743,.209,.01),bang(.598,.53,.252,.002),[.636,.517,.773,.255],
        [.692,.343,.796,.167],[.752,.217,.777,.088],[.774,.065,.712,0]],
      [rootFringe,bang(.556,.703,.138),bang(.729,.516,.181),[.804,.385,.689,.16],
        [.876,.194,.635,.112],[.841,.002,.588,0]],
      [rootFringe,bang(.569,.784,.143,.078),bang(.787,.56,.176,.179),[.941,.439,.799,.153],
        [.998,.118,.751,.096],[.926,-.085,.717,.051],[.82,-.193,.659,0]]
    ]) fringe(path,1.07);
    // Thin surface locks overlap the broad fringe. Their arcs diverge
    // at the part and cross the lower layer before the ends turn under.
    for (const path of [
      [bang(.104,.974,0,-.097),bang(.131,.882,.073,.067),bang(.038,.7,.126,.135),
        bang(-.112,.513,.111,.179),[-.204,.492,1.113,.087],
        [-.281,.356,1.105,.051],[-.477,.269,.982,0]],
      [bang(.205,.971,0,-.079),bang(.282,.838,.071,.064),bang(.288,.632,.097,.161),
        bang(.223,.492,.101,.203),[.084,.461,1.137,.075],
        [-.016,.335,1.145,.038],[-.169,.294,1.062,0]],
      [bang(.105,.968,0,-.088),bang(-.185,.852,.109,.019),bang(-.399,.683,.133,.078),
        bang(-.506,.513,.101,.121),[-.532,.464,.967,.07],
        [-.601,.286,.956,.035],[-.742,.167,.808,0]],
      [bang(.176,.967,0,-.081),bang(.401,.813,.098,.053),bang(.589,.619,.148,.184),
        bang(.713,.457,.139,.226),[.801,.403,.948,.09],
        [.882,.237,.879,.052],[.909,.034,.722,0]],
      [bang(-.078,.918,0,-.041),bang(-.226,.755,.028,.154),bang(-.261,.536,.052,.225),
        [-.237,.499,1.154,.039],[-.189,.326,1.131,.029],[-.068,.129,1.028,0]],
      [bang(.233,.912,0,-.027),bang(.428,.732,.051,.176),bang(.506,.538,.056,.239),
        [.542,.53,1.101,.049],[.613,.382,1.051,.031],[.797,.231,.903,0]]
    ]) fringe(path,.784);
    return part;
  }

  function styleTemples({top,lock,tiedBack},part,paired) {
    const topLock = (s,u,x,z,w)=>[s*x,.04+(top-.04)*u,z,w];
    for (const s of [-1,1]) {
      const tip = tiedBack ? -.681+.056*s : -.841+.054*s;
      const begin = [part,topLock(s,.841,.482,.463,.139),topLock(s,.604,.866,.539,.19)];
      const side = [s*.66,.04,.78];
      // Taper before the cheek locks meet so their edges do not
      // cross at eye level and leave a flat step in profile.
      lock([...begin,[.993*s,.409,.612,.176],[1.012*s,.108,.602,.117],[.94*s,tip*.435,.613,.104],
        [.748*s,tip*.83,.641,.044],[.437*s,tip*.841,.68,0]],side,1.21);
      lock([part,topLock(s,.767,.584,.355,.064),topLock(s,.532,.919,.481,.1),
        [.901*s,.396,.512,.103],[.894*s,.038,.514,.086],
        [.924*s,tip*.42,.594,.051],[.771*s,tip*.74,.613,0]],side,1);
      lock([part,topLock(s,.818,.574,.377,.175),topLock(s,.59,.913,.436,.213),
        [1.091*s,.411,.391,.215],[1.119*s,.049,.424,.131],
        [1.093*s,tip*.498,.497,.115],[.932*s,tip*.944,.672,.066],[.735*s,tip-.073,.749,.032],[.556*s,tip-.055,.748,0]],[s,.03,.54],1.27);
      lock([part,topLock(s,.836,.618,.528,.06),[1.019*s,.704,.628,.077],
        [(1.296-.055*s)*s,.355,.529,.06],[(1.312-.064*s)*s,.052,.492,.041],[1.193*s,-.196-.051*s,.517,0]],side);
    }
    // Feather the sides in front of and behind the ears. The outer
    // strands peel away from the cheek locks and clear the silhouette.
    for (const s of [-1,1]) {
      const arc = (x,y,z,w)=>[s*x,y,z,w];
      const root = [part,arc(.704,1.012,.247,.198),arc(1.028,.687,.283,.28)];
      const outer = [s,0,.39];
      if (paired) {
        lock([arc(.146,top*.962,.067,0),arc(.692,1.108,.18,.132),arc(.956,.849,.253,.156),
          arc(1.094,.522,.226,.154),arc(1.138,.366,.052,.139),arc(1.092,.266,-.316,.113),
          arc(1.033,.196,-.571,.065),arc(.907,.147,-.635,0)],[s,0,.114],.97);
        lock([arc(.598,.899,.156,0),arc(1.064,.695,.246,.085),arc(1.206,.438,.125,.099),
          arc(1.176,.219,-.194,.071),arc(1.104,.071,-.434,.04),arc(.963,.056,-.501,0)],[s,.06,.097],.828);
        lock([...root,arc(1.111,.318,.327,.196),arc(1.075,-.087,.428,.158),
          arc(.822,-.554,.638,.127),arc(.837,-.904,.665,.105),arc(1.012,-1.062,.598,.071),
          arc(1.181,-1.026,.437,.04),arc(1.245,-.918,.383,0)],[s*.635,.04,.861],1.199);
        lock([...root,arc(1.076,.22,.371,.087),arc(1.143,-.216,.47,.075),
          arc(1.106,-.58,.551,.064),arc(.912,-.897,.633,.042),
          arc(.916,-1.13,.638,.022),arc(1.216,-1.218,.581,0)],outer);
        continue;
      }
      const span = (tiedBack ? .529 : 1)*(1+.06*s);
      lock([...root,arc(1.077,.346,.324,.262),arc(1.101,.058,.368,.162),
        arc(1.176,-.279*span,.423,.121),arc(1.312,-.433*span,.464,.074),
        arc(1.596-.042*s,-(.332+.049*s)*span,.472,0)],[s*.613,0,.854],1.08);
      if (!tiedBack) {
        lock([...root,arc(1.153,.257,.214,.224),arc(1.235,-.15*span,.237,.193),
          arc(1.137,-.579*span,.347,.157),arc(.949,-.862*span,.505,.106),
          arc(.792,-1.101*span,.642,.076),arc(.598,-1.26*span,.737,.035),arc(.341,-1.309*span,.808,0)],outer,1.15);
        lock([part,arc(.77,.916,.366,.089),arc(1.106,.497,.427,.138),
          arc(1.197,.142,.488,.096),arc(1.217,-.243*span,.509,.072),
          arc(1.12,-.624*span,.585,.052),arc(1.071,-.846*span,.666,.021),arc(1.179,-1.073*span,.753,0)],[s,.025,.5]);
        lock([...root,arc(1.135,.426,.143,.184),arc(1.159,-.011,.142,.173),
          arc(1.17,-.442*span,.181,.137),arc(1.361,-.729*span,.216,.105),
          arc(1.536,-.926*span,.364,.072),arc(1.582,-1.161*span,.442,.037),
          arc(1.495,-1.329*span,.509,0)],[s*.738,.031,.743],1.076);
        lock([arc(1.031,.618,.194,0),arc(1.146,.412,.219,.041),
          arc(1.218,.138,.265,.068),arc(1.242,-.115,.313,.074),arc(1.259,-.325,.316,.065),
          arc(1.422,-.542,.327,.044),arc(1.632,-.674,.364,.027),arc(1.733,-.951*span,.42,0)],[s*.695,0,.806]);
      }
    }
    // The sides sweep up around the ear. A fine wisp escapes each
    // lower turn before it gathers into the tie.
    if (tiedBack) for (const s of [-1,1]) {
      const p = (x,y,z,w)=>[x*s,y,z,w];
      lock([p(.461,.938,.126,0),p(.897,.631,.247,.192),
        p(1.108,.377,.187,.183),p(1.155,.209,-.111,.129),
        p(1.058,.161,-.476,.074),p(.929,.256,-.684,0)],[s,.026,-.037]);
      lock([p(.736,.114,-.548,0),p(.737,-.114,-.689,.087),
        p(.587,-.258,-.663,.11),p(.507,-.419,-.61,.093),p(.49,-.55,-.647,.062),
        p(.546,-.632,-.594,.03),p(.651,-.712,-.534,0)],[.625*s,-.084,-.849],.913);
    }
  }

  function styleLongBack({top,section,lock},hair) {
    const pi = Math.PI;
    // Broad overlapping groups follow the back of the skull. Offset
    // their partings and separate the flicks lower down, away from the cap.
    const count = 13, start = 1.235;
    for (let j=0; j<count; j++) {
      const a = start+2*(pi-start)*j/(count-1);
      const x = Math.sin(a), z = Math.cos(a), s = j<(count-1)/2 ? 1 : -1;
      const wave = Math.sin(j*2.46+.3), sweep = .173*Math.cos(j*1.36-.4);
      const width = .296+.062*wave+.032*Math.cos(j*1.821);
      function at(r,y,w,drift=0) {
        const th = a+drift;
        const k = Math.cos(th);
        return [Math.sin(th)*r,y,k*r*(k>0 ? .826 : 1.127),w];
      }
      function root(u,w,turn,offset) {
        return at(1.127*section(u)+offset,.04+(top-.04)*u,w,turn);
      }
      const path = [root(.962,0,.326,-.074),root(.795,.152,.27,-.058),
        root(.547,width*.836,.183,-.015),root(.278,width,.081,.003),
        root(.043,width,.02*wave,.011)];
      const front = z>.05;
      const direction = front ? 1 : -1;
      const curls = hair==="waves";
      const length = front ? 2.747+.247*s : 3.141+.461*wave-.113*Math.abs(x);
      const outer = path.map(([x,y,z,w])=>[x,y,z,w*.387]);
      path.push(at(1.175,-.352,width,sweep*.25));
      for (let k=1; k<=10; k++) {
        const t = k/10, arc = t*pi;
        const turn = curls ? 3.36*arc+.86*x : 1.51*arc+.34*x;
        const bend = fade(0,.362,t)*Math.sin(turn);
        const tip = fade(.61,1,t);
        const fall = (sweep*.819-.174*s+.076*wave)*tip;
        const spread = front ? 1.16+.119*Math.sin(arc) : 1.147+.217*t;
        const side = x*spread+fall+(curls ? .24 : .083)*bend;
        const depth = front ? .401+.347*t : z*(1.378+.227*t)-.526*fade(0,.64,t);
        const ribbon = k===10 ? 0 : width*(1.013-.263*t)*(1-tip*.865);
        const p = [side,-.352-length*t,depth+(curls ? .169*bend : .056*sweep),ribbon];
        path.push(p);
        if (front || j%4===2) {
          outer.push([side+s*(.071+.247*Math.sin(arc)+.203*tip),p[1]+.774*t,
            p[2]+direction*(.08+.15*t),ribbon*.278]);
        }
      }
      if (outer.length>5) lock(outer,[x*.336,0,direction],1,direction);
      lock(path,[x*.413,0,direction],1.203,direction);
    }
  }

  function styleBuns({top,lock,point,place,join,vertices,faces},pair) {
    const pi = Math.PI;
    // A continuous coiled surface with swept grooves. The lower turn
    // nests inside the crown even for a narrow or strongly tilted head.
    const size = pair ? .437 : .598;
    const n = 64, rows = 18;
    for (const s of pair ? [-1,1] : [0]) {
      const x = s*.874, y = top*(pair ? .813 : 1.032), z = pair ? -.433 : -.742;
      const wrap = (u,v,w)=>[x+size*u,y+size*(.638*v+.169*w),z+size*(.875*w-.25*v)];
      const knot = (u,v,w)=>point(place(wrap(u,v,w)));
      const bottom = knot(0,-1,0);
      for (let i=1; i<rows; i++) {
        const start = vertices.length/3, phi = pi*i/rows;
        for (let j=0; j<n; j++) {
          const a = 2*pi*j/n, turn = a+(s || 1)*phi*.721;
          const radius = Math.sin(phi)*(1-.065*(.5+.5*Math.cos(7*a))**2);
          knot(radius*Math.cos(turn),-Math.cos(phi),radius*Math.sin(turn));
          if (i===1) faces.push(bottom,start+(j+1)%n,start+j);
        }
        if (i>1) join(start,n);
      }
      const peak = knot(0,1,0);
      for (let i=0; i<n; i++) faces.push(peak-n+i,peak-n+(i+1)%n,peak);
      const band = [];
      for (let i=0; i<=15; i++) {
        const t = i/15, turn = (s || 1)*t*pi*2.317;
        const rise = -.933+t*1.658;
        const r = Math.sqrt(1-rise*rise)*(1.037-.252*(1-fade(0,.207,t)*fade(1,.834,t)));
        band.push([...wrap(r*Math.cos(turn),rise,r*Math.sin(turn)),size*.238*Math.sin(t*pi)]);
      }
      lock(band,[0,0,-1],.839,0,place([x,y,z]));
    }
  }

  // Guide the rows over each ear towards the single tie. Keep the pole
  // and hairline fixed, spreading the last few rows back to the nape.
  function ponyGather(a,turn,meridian,tieAngle) {
    const side = Math.sign(turn);
    // Pull only as far as the final full row, even above the ears.
    const target = Math.min(.867*meridian/a,tieAngle);
    const f = fade(0,.241,a)*fade(1,.868,a);
    const bend = Math.max(0,1-Math.abs(turn)/1.88);
    const pull = .91*bend**(2.59+.46*Math.cos(5*a));
    const sweep = .052*Math.sin(Math.PI*bend)*(.991+.313*Math.sin(9*a+side*.351));
    let angle = meridian+f*((target-meridian)*pull+sweep);
    const phase = 2*Math.PI*(10*a+.094*Math.sin(16*a+turn)+.061*Math.cos(28*a-.85));
    const groove = (.5+.5*Math.cos(phase))**2;
    const accent = .79+.21*Math.sin(.561*phase-1.16+turn);
    const strength = f*fade(2.05,1.178,Math.abs(turn))*fade(.025,.276,Math.abs(turn));
    let ridge = strength*groove*accent;
    // Above the ear line the long sweep to a high tie fans into
    // broader locks. Vary the spacing and soften alternating creases.
    if (tieAngle<Math.PI/2 && Math.abs(turn)<Math.PI/2) {
      const blend = fade(Math.PI/2,1.13,Math.abs(turn))*fade(.742,.527,a);
      const arc = 19.7*a+.827*turn-.476;
      angle += .041*blend*f*Math.sin(arc)*fade(.093,.525,Math.abs(turn));
      ridge *= 1-.247*blend*(1+Math.sin(arc+.451));
    }
    return [angle,1-.006*ridge,1-.159*ridge+.021*strength*Math.sin(phase)];
  }

  function stylePonytail({top,section,lock,point,join,vertices,tieHeight},pose,low) {
    const {axes,radius,cap} = pose;
    // Wrap a soft tie around the gathered roots after the shoulder
    // correction, so the tie and the fall follow the same tilted arc.
    function tie(path) {
      const knot = 2*bladeSteps, mid = path[knot].slice(0,3);
      const axis = unit(sub(path[knot+1],path[knot-1]).slice(0,3));
      const x = unit(cross(axis,axes[1])), y = cross(axis,x);
      const n = 32, size = radius*cap;
      const band = [
        [-.372,.084,1],[-.264,.204,.992],[-.16,.188,.973],[-.132,.171,.919],
        [-.121,.202,.609],[-.103,.217,.411],[-.078,.221,.458],[-.045,.22,.449],
        [.017,.218,.399],[.044,.224,.488],[.058,.206,.591],[.06,.148,.594],
        [.053,.064,.679],[.051,.012,.782]
      ];
      for (const [k,[t,r,tone]] of band.entries()) {
        const start = vertices.length/3;
        for (let j=0; j<n; j++) {
          const a = 2*Math.PI*j/n;
          const u = Math.cos(a), v = Math.sin(a);
          const p = axesVector([x,y,axis],r*u,.886*r*v,t+(low ? -.049 : .044)*u-.012*v);
          point(add(mid,mul(p,size)),tone);
        }
        if (k) join(start,n);
      }
    }
    const end = (tieHeight-.04)/(top-.04);
    // Sculpt a narrow group over the ear. Run each blade into the cap
    // at both ends, letting the lower one cross under the first.
    for (const s of [-1,1]) {
      const wrap = (keys,width)=>{
        // Azimuth from the back, crown fraction, relief and width.
        const path = keys.map(([a,u,h,w])=>{
          u += .021*s*Math.sin(3*a)*fade(.19,.93,a);
          const reach = section(u)*(1-.354*fade(-.021,-.54,u))+h;
          const z = -Math.cos(a)*reach;
          return [s*1.127*Math.sin(a)*reach,.04+(top-.04)*u,z*(z<0 ? 1.27 : .93),w*width];
        });
        lock(path,[s,0,-1],.934,0,pose.center);
      };
      wrap([[2.041,.765,-.091,0],[1.931,.638,.012,.371],[1.793,.502,.062,.836],
        [1.652,.396,.113,1],[1.41,.306,.137,.893],[1.141,.204,.109,.691],
        [.969,.158,.086,.537],[.758,low ? .064 : .179,.071,.283],[.588,low ? -.015 : .271,.027,0]],.083);
      wrap([[2.09,.767,-.114,0],[1.903,.595,.016,.608],[1.729,.412,.051,.942],
        [1.483,.304,.058,1],[1.224,.209,.069,.931],[.948,.153,.059,.824],
        [.706,low ? .077 : .211,.053,.751],[.487,low ? -.058 : .315,.061,.627],
        [.279,end-.041,.042,.451],[.124,end,.073,.337],[.012,end,-.096,0]],.149);
      wrap([[1.86,.42,-.122,0],[1.724,.351,-.004,.49],[1.467,.259,.042,.815],
        [1.196,.104,.037,1],[.94,low ? -.018 : .047,.039,.954],
        [.686,low ? -.105 : .023,.048,.819],[.436,low ? -.195 : .132,.05,.71],
        [.238,end-.076,.036,.546],[.117,end-.017,.012,.329],[.013,end,-.128,0]],.103);
      if (low) wrap([[1.62,.971,-.074,0],[1.205,.926,.006,.745],[.963,.828,.037,1],
        [.779,.709,.039,.979],[.634,.53,.032,.899],[.51,.326,.027,.794],
        [.35,.108,.04,.7],[.193,-.041,.039,.556],[.076,end,.028,.371],[.01,end,-.091,0]],.139);
      else wrap([[1.819,.439,-.057,0],[1.61,.259,.05,.37],[1.423,.163,.055,.686],
        [1.221,.054,.054,.822],[1.026,-.063,.067,.911],[.819,-.17,.057,.975],
        [.634,-.206,.079,1],[.473,-.151,.068,.949],[.351,-.038,.044,.894],
        [.314,.133,.014,.826],[.217,.297,.027,.659],[.144,.421,.049,.471],
        [.091,end,.028,.311],[.019,end,-.074,0]],.124);
      if (low) wrap([[.934,.983,-.065,0],[.671,.921,.012,.747],[.469,.804,.045,1],
        [.312,.649,.046,.941],[.221,.473,.037,.871],[.136,.277,.042,.747],
        [.116,.039,.033,.687],[.123,-.102,.056,.47],[.089,end,.028,.333],[.01,end,-.084,0]],.118);
    }
    // The high pony springs up above the tie. The nape pony falls
    // immediately. Pinch the roots, then stagger the swing and depth.
    // Keys specify side offset, fraction of drop, rear depth and width.
    function strand(width,fan,level,turn,keys) {
      const tied = width*.428;
      const path = [[0,tieHeight+(low ? .049 : -.127),-.721,0],
        [.045*fan,tieHeight+.028*level,-.98,tied],[.065*fan,tieHeight+.086*level,-1.236,tied],
        [.125*fan,tieHeight+(low ? .009 : .177)+level*.113,-1.424,.716*width],
        [.215*fan,tieHeight+(low ? -.032 : .21)+level*.109,-(low ? 1.544 : 1.671),.943*width]];
      for (const [x,t,back,w] of keys) {
        const swing = low ? -.259*Math.sin(6.72*t+.573*fan+.017) : .304*Math.sin(8.608*t-.215+.716*fan);
        const offset = (low ? -.867*x : x)+swing*fade(0,.235,t);
        const curve = (.127-(low ? .116 : .177)*Math.sin(8.33*t+1.132*level+.1)-.258*level)*fade(.074,.361,t);
        const depth = (low ? .959*back+.026-.286*fade(.27,0,t) : back)-curve;
        path.push([offset,tieHeight-t*(low ? 2.965 : 4.228),-depth,width*w]);
      }
      return lock(path,[turn,0,-1],1.167,-1);
    }
    tie(strand(.281,-.035,.16,-.317,[
      [.012,.011,1.944,1],[.092,.108,2.014,.979],[.185,.221,1.872,.971],
      [.207,.329,1.677,.939],[.064,.424,1.542,.911],[-.142,.542,1.579,.869],
      [-.168,.633,1.692,.791],[-.04,.736,1.829,.712],[.218,.839,1.838,.557],
      [.292,.918,1.718,.354],[.243,.967,1.539,.194],[-.022,1.024,1.365,0]
    ]));
    strand(.209,-.791,-.436,.658,[
      [-.213,.025,1.792,1],[-.236,.109,1.811,.99],[-.251,.209,1.784,.952],
      [-.299,.297,1.747,.927],[-.301,.416,1.574,.898],[-.194,.522,1.406,.852],
      [.073,.608,1.397,.787],[.295,.714,1.52,.731],[.319,.788,1.766,.651],
      [.261,.854,1.912,.494],[.106,.903,1.942,.283],[-.199,.946,1.894,.144],
      [-.485,.972,1.701,0]
    ]);
    strand(.191,.897,.411,.433,[
      [.299,.019,2.031,1],[.343,.115,2.003,.987],[.289,.228,1.883,.966],
      [.174,.322,1.824,.942],[.031,.407,1.779,.923],[-.231,.492,1.812,.901],
      [-.338,.588,1.932,.831],[-.302,.671,1.839,.767],[-.225,.774,1.697,.65],
      [-.337,.864,1.623,.497],[-.272,.954,1.823,.339],[-.109,1.023,1.982,.166],
      [.309,1.048,2.205,0]
    ]);
    strand(.145,.575,-.741,-.651,[
      [.189,.034,1.729,1],[.223,.103,1.662,.971],[.265,.216,1.592,.966],
      [.183,.32,1.443,.934],[.037,.415,1.409,.894],[-.06,.5,1.461,.819],
      [-.038,.633,1.81,.761],[.119,.73,1.944,.65],[.173,.81,1.928,.479],
      [.085,.866,1.787,.296],[-.1,.915,1.581,.155],[-.246,.937,1.366,0]
    ]);
    strand(.145,-.606,.92,-.183,[
      [-.198,-.003,2.066,1],[-.136,.111,2.167,.992],[-.013,.204,2.035,.982],
      [.16,.333,1.798,.93],[.251,.421,1.668,.907],[.181,.531,1.716,.803],
      [-.095,.651,1.859,.732],[-.291,.746,2.031,.585],[-.32,.802,2.029,.449],
      [-.184,.864,1.842,.263],[-.047,.898,1.614,0]
    ]);
    strand(.201,-.334,-.019,.857,[
      [-.077,.037,1.933,1],[-.131,.134,1.865,.991],[-.178,.26,1.704,.947],
      [-.154,.367,1.658,.923],[-.069,.446,1.74,.913],[.11,.54,1.818,.867],
      [.153,.639,1.72,.789],[.019,.724,1.687,.667],[-.128,.784,1.628,.479],
      [-.201,.843,1.571,.294],[-.223,.866,1.506,.127],[-.227,.906,1.273,0]
    ]);
    strand(.092,-1,.57,-.854,[
      [-.329,.021,1.939,1],[-.382,.134,1.947,.989],[-.295,.222,1.773,.964],
      [-.254,.301,1.677,.942],[-.192,.403,1.634,.843],[-.099,.497,1.781,.782],
      [.166,.592,1.943,.692],[.365,.696,1.983,.536],[.43,.757,1.798,.322],
      [.42,.796,1.627,.164],[.293,.832,1.434,0]
    ]);
    strand(.067,.941,-.139,.681,[
      [.334,.023,1.841,.995],[.452,.154,1.802,1],[.459,.241,1.661,.939],
      [.308,.354,1.413,.897],[.077,.469,1.327,.814],[-.174,.531,1.369,.765],
      [-.431,.615,1.581,.657],[-.511,.702,1.823,.514],[-.49,.779,1.997,.379],
      [-.421,.853,2.149,.227],[-.198,.904,2.223,0]
    ]);
  }

  function twinSupport(xyz,knot,frame,scale,height,shoulders,behind) {
    // LOD 1 upper arms end at the elbow seams. A side bend can put
    // either arm closer to a curl than the outermost shoulder panel.
    const supports = [[trunkStart,limbStart],[limbStart,8374],[13266,13553]];
    const skin = [], [lateral,up,out] = frame;
    const step = .2, extent = 4.7*height/scale;
    for (const [start,end] of supports) for (let i=start; i<end; i++) {
      const p = sub(surfacePoint(xyz,i),knot);
      const y = -dot(p,up)/scale, x = dot(p,lateral)/scale;
      if (y<-.4 || y>extent+1 || Math.abs(x)>2) continue;
      skin.push([x,y,dot(p,out)/scale]);
    }
    const reach = dot(sub(knot,shoulders),lateral)/scale;
    const shift = limit(1.14-reach,-.75,.83)*.725-(behind ? .456 : 0);
    // Compute a shared support curve. Fitting every blade separately
    // would flatten the broad and fine layers into the same surface.
    const fall = [];
    for (let i=0; i<Math.ceil(extent/step)+3; i++) {
      const y = i*step;
      const x = .377*fade(0,.72,y)+shift*fade(.13,2.21,y)+.221*fade(.8,2.35,y);
      let z = .1;
      for (const [u,v,w] of skin) {
        const gap = Math.max(0,Math.abs(u-x)-.275);
        z = Math.max(z,w+.39-1.37*gap*gap-.444*(v-y)**2);
      }
      fall.push(z);
    }
    const depth = y=>{
      const a = limit(y/step,0,fall.length-3), i = Math.floor(a), t = a-i;
      const q = j=>(fall[Math.max(0,j-1)]+fall[j]*2+fall[j+1])/4;
      return (q(i)*(1-t)+q(i+1)*t)*fade(0,1.48,y);
    };
    return {shift,depth};
  }

  function styleTwinTails({top,section,place,blade,lock,ridges},pose,xyz) {
    const {axes,radius,height,cap,chestAxes,shoulders} = pose;
    const scale = radius*cap;
    // Hold the roots in the head frame. Let the loose hair turn with
    // the shoulders and hang with gravity, even if Lady tilts her head.
    const up = unit(add([0,.68,0],mul(chestAxes[1],.32)));
    const horizontal = cross(up,chestAxes[2]);
    const right = dot(horizontal,horizontal)>1e-6 ? unit(horizontal) : unit(cross(chestAxes[1],up));
    const front = cross(right,up);
    for (const s of [-1,1]) {
      const root = (x,y,z)=>place([s*x,y,z]);
      const knot = root(1.136,.194,-.564);
      const offset = mul(sub(knot,pose.center),1/scale);
      const behind = dot(sub(knot,shoulders),chestAxes[2])<0 || dot(offset,front)<-.947;
      const out = behind ? mul(front,-1) : front, lateral = mul(right,s);
      const frame = [lateral,up,out];
      const {shift,depth} = twinSupport(xyz,knot,frame,scale,height,shoulders,behind);
      // On the high side of a rolled head even the ear can be almost
      // directly under the knot. Route the root around the tilted crown.
      const away = unit(add(mul(lateral,Math.max(.117,dot(offset,lateral))),mul(out,Math.max(0,dot(offset,out)))));
      const metric = p=>[dot(p,axes[0])/1.151,dot(p,axes[1])*scale/(1.24*height),dot(p,axes[2])/1.327];
      const v = metric(away), vv = dot(v,v);
      // The three main arcs exchange depth. Stagger their crests and
      // open ends on the two sides, keeping the roots fully gathered.
      const curl = (controls,width,turn,stagger)=>{
        const at = (p,w)=>[...p,w*width*scale];
        const path = [at(root(.821,.27,-.51),0),at(root(1.017,.219,-.567),.53),at(knot,.437)];
        for (const [x,y,z,w] of controls) {
          const loose = fade(1.35,4.14,y);
          const drop = (y+s*(.083*fade(.08,1.534,y)+stagger*loose))*height/scale;
          const wave = fade(.4,1.66,drop)*fade(3.37,1.82,drop);
          const sway = .097*wave-.132*fade(1.44,3.139,y)+.227*fade(2.91,4.15,y);
          const a = x+shift*fade(.13,2.21,drop)+.139*wave+s*(sway+stagger*loose*.49);
          const b = depth(drop)+z+.103*Math.sin(2.98*y)*fade(0,.46,y);
          const d = axesVector(frame,a,-drop,b);
          const q = metric(sub(add(offset,d),mul(axes[1],.174)));
          const along = dot(q,v), gap = (1.039+w*width)**2-dot(q,q);
          const move = gap>0 ? (Math.sqrt(along*along+gap*vv)-along)/vv : 0;
          path.push(at(add(knot,mul(add(d,mul(away,move)),scale)),w));
        }
        const curve = sampleBlade(path,width<.06 ? 2 : bladeSteps);
        taperBlade(curve);
        blade(curve,add(out,mul(lateral,turn)),1.155,true);
      };
      curl([[.205,.132,.087,.798],[.262,.456,.104,1],[.25,.799,.099,.985],
        [.288,1.16,.069,.947],[.404,1.53,.028,.919],[.585,1.856,-.025,.907],
        [.796,2.225,-.07,.856],[.768,2.569,-.116,.815],[.55,2.947,-.154,.728],
        [.263,3.293,-.056,.586],[.196,3.631,.114,.446],[.267,3.865,.152,.286],
        [.476,4.004,.12,.168],[.677,4.022,.056,.071],[.917,3.802,-.056,0]],.198,-.351,-.135);
      curl([[.24,.094,-.071,.948],[.482,.36,-.099,1],[.545,.807,-.097,.983],
        [.629,1.433,-.08,.94],[.773,1.902,.025,.89],[.633,2.279,.089,.852],
        [.351,2.7,.131,.809],[.354,3.092,.199,.755],[.516,3.378,.134,.624],
        [.834,3.705,.048,.426],[.968,3.994,-.113,.247],[.892,4.144,-.13,.109],[.697,4.233,-.118,0]],.156,.547,.087);
      curl([[.145,.093,.023,.817],[.161,.403,-.071,.972],[.154,.903,-.129,1],
        [.235,1.356,-.096,.956],[.275,1.735,-.076,.9],[.51,2.044,.1,.857],
        [.744,2.342,.159,.81],[.783,2.648,.19,.77],[.592,2.961,.188,.677],
        [.379,3.227,.148,.534],[.316,3.544,.028,.447],[.347,3.826,-.113,.294],
        [.603,4.034,-.147,.165],[.918,4.037,-.113,0]],.12,-.408,.139);
      curl([[.254,.103,.078,.821],[.474,.309,.149,1],[.487,.92,.18,.967],
        [.405,1.311,.194,.946],[.513,1.79,.166,.914],[.744,2.141,.121,.85],[.593,2.522,.171,.792],
        [.241,2.919,.136,.701],[.162,3.234,.128,.582],[.31,3.559,.071,.479],
        [.637,3.792,-.044,.348],[.683,3.952,.022,.178],[.596,4.145,.043,0]],.085,.024,-.171);
      curl([[.24,.019,-.048,.905],[.558,.196,-.087,1],[.705,.653,-.043,.961],
        [.724,1.307,-.125,.905],[.812,1.689,-.154,.832],[.963,2.184,-.138,.775],
        [.87,2.537,.002,.683],[.654,2.807,.077,.613],[.305,3.074,.127,.557],
        [-.046,3.44,.192,.467],[-.069,3.803,.14,.321],[.105,3.998,.103,.228],
        [.456,4.094,.039,.126],[.821,3.81,-.034,0]],.055,.588,.048);
      curl([[.117,.126,-.08,.75],[.093,.591,-.17,1],[-.024,1.14,-.165,.957],
        [.082,1.439,-.048,.84],[.336,1.986,.181,.803],[.788,2.423,.225,.744],
        [.98,2.946,.102,.631],[.925,3.264,.022,.535],[.721,3.671,-.16,.42],
        [.379,3.894,-.138,.307],[.056,3.826,-.042,.134],[-.045,3.566,.166,0]],.044,-.751,.171);
      curl([[.222,.066,-.047,.918],[.352,.237,-.202,1],[.412,.601,-.246,.988],
        [.484,1.202,-.172,.937],[.543,1.683,-.132,.893],[.419,2.287,-.101,.819],
        [.407,2.704,-.064,.751],[.608,3.098,.029,.579],[.833,3.359,.194,.479],
        [.917,3.584,.225,.339],[.927,3.827,.178,.174],[.795,3.98,.056,0]],.132,.09,-.043);
      curl([[.207,.069,.143,.919],[.406,.367,.216,1],[.39,.847,.23,.926],
        [.224,1.38,.204,.844],[.295,1.674,.162,.704],[.415,1.82,.126,.6],
        [.836,2.271,.206,.484],[.892,2.623,.178,.339],[.818,2.86,.1,.228],
        [.592,3.087,.075,0]],.046,-.34,.28);
      // Feed the two combed halves into the same knots as the curls.
      const scalp = (angle,u,h,w)=>{
        const r = (section(u)*(1-.354*fade(-.021,-.54,u))+h);
        return [s*1.127*Math.sin(angle)*r,.04+(top-.04)*u,-1.27*Math.cos(angle)*r,w];
      };
      const wrap = path=>lock(path,[s,0,-1],1.142,0,pose.center);
      // Alternate over and under on a narrow plait from the crown.
      for (let k=0; k<3; k++) {
        const path = [];
        for (let j=0; j<=28; j++) {
          const t = j/28, phase = Math.PI*(3.714*t+2*k/3);
          const f = fade(0,.17,t)*fade(1,.88,t);
          const a = 1.531-.438*t+.094*Math.sin(phase)*f;
          const u = Math.cos(.216+1.247*t);
          const h = -.046+f*(.071+.054*Math.sin(2*phase));
          path.push(scalp(a,u,h,.098*f));
        }
        wrap(path);
      }
      const axis = unit(sub(knot,root(.84,.308,-.5)));
      const across = unit(cross(axes[1],axis)), vertical = cross(axis,across);
      for (const twist of [-1,1]) {
        const path = [];
        for (let j=0; j<=12; j++) {
          const t = j/12, a = 2*Math.PI*t;
          const r = .133+.005*Math.cos(a);
          const p = axesVector([axis,across,vertical],.012+.042*twist+.038*Math.cos(a),r*Math.cos(a),r*Math.sin(a));
          path.push([...add(knot,mul(p,scale)),.059*scale]);
        }
        blade(sampleBlade(path,2),out,1.233,false,knot);
      }
      const bow = (a,b,c,w)=>[...add(knot,mul(axesVector([axis,across,vertical],a,b*s,c),scale)),w*scale];
      const loop = (path,width)=>{
        const start = ridges.length;
        blade(sampleBlade(path,2),axis,width,true);
        for (let i=start; i<ridges.length; i++) ridges[i] *= .684;
      };
      loop([bow(.011,-.053,.014,0),bow(.097,.146,.069,.048),bow(.126,.33,.292,.053),
        bow(.165,.49,.255,.042),bow(.208,.522,.113,.039),bow(.217,.417,-.012,.037),
        bow(.121,.224,-.039,.026),bow(.021,-.019,.067,0)],.97);
      loop([bow(.086,-.048,.064,0),bow(.18,.113,.116,.05),bow(.248,.277,-.058,.051),
        bow(.254,.379,-.289,.043),bow(.207,.344,-.406,.039),bow(.105,.23,-.444,.047),
        bow(.064,.139,-.363,.044),bow(.037,.132,-.128,.041),bow(0,.024,0,0)],.885);
      loop([bow(.053,.077,.018,0),bow(.099,.202,-.014,.038),bow(.154,.255,-.316,.042),
        bow(.203,.471,-.632,.042),bow(.238,.439,-.743,.038),bow(.285,.331,-.798,0)],.884);
    }
  }

  // Layered, curved hair plates in the posed head frame. The hair is
  // procedural. All three sections share a high crown and a swept part.
  function surfaceHair(pose,hair,xyz) {
    const vertices = [], faces = [], ridges = [], folds = [];
    if (hair==="none") return {vertices,faces,ridges};
    const {center,axes,radius,height,fwd,rear,cap} = pose;
    const tiedBack = tied.includes(hair), cropped = hair==="crop";
    const long = hair==="long" || hair==="waves";
    const bob = hair==="short" || cropped;
    const partSide = bob || long || hair==="lowPony" || hair==="doubleBun" ? -1 : 1;
    const pair = hair==="twin" || hair==="doubleBun", low = hair==="lowPony";
    const coiled = hair==="bun" || hair==="doubleBun";
    const falling = long || hair==="pony" || low;
    const {liftEnds,drape,overShoulder} = hairClearance(pose,xyz,{falling,tiedBack});
    // Follow the depth of the artist's brow as well as the reconstructed
    // skull. The SAM nose is no longer the front of the styled face.
    const brow = 1.286*radius*limit(.755*height/radius,1,1.09);
    const forward = Math.max(brow/cap,.845*fwd);
    const place = ([x,y,z])=>add(center,axesVector(axes,radius*x*cap,height*y,(z>0 ? forward : rear)*z*cap));
    // One shallow, swept part under both the crown and the fringe.
    // Its profile is shared by all overlapping sheets.
    const top = limit(1.88*radius/height,1.26,1.41);
    const rx = 1.127*radius*cap, ry = (top-.04)*height;
    const depth = z=>(z>=0 ? .93*forward : 1.27*rear)*cap;
    function parting(x,z) {
      const width = .113;
      const d = (x-partSide*((bob ? .264 : .144)+.063*z))/width;
      return [-.021*Math.exp(-d*d)*fade(-.484,.229,z),-2*d/width];
    }
    function point(p,ridge=1) {
      const q = sub(p,center), u = (dot(q,axes[1])-.04*height)/ry;
      if (u>.39) {
        const x = dot(q,axes[0])/rx, z0 = dot(q,axes[2]), z = z0/depth(z0);
        const shift = parting(x,z)[0]*fade(.39,.823,u)*fade(1.4,1.19,Math.hypot(x,u,z));
        p = add(p,mul(axes[1],ry*shift));
      }
      ridges.push(ridge);
      vertices.push(p[0],-p[1],-p[2]);
      return vertices.length/3-1;
    }
    function join(start,n,folded=false) {
      for (let k=0; k<n; k++) {
        const a = start+k, b = start+(k+1)%n;
        if (folded && k>=n/2) faces.push(a-n,b-n,b,a-n,b,a);
        else faces.push(a-n,b-n,a,b-n,b,a);
      }
    }
    const pi = Math.PI;
    // Make the rows of the cap follow the swept channels from the
    // centre part to each knot. The crown stays one continuous surface.
    function gather(row,turn,angle) {
      const t = Math.min(turn/1.113,1);
      const a = Math.min(row/capRows,1);
      const fill = fade(.04,.294,a)*fade(1,.937,a);
      const flow = fill*fade(1.507,1.09,turn);
      const bias = .026*Math.sin(17*a-.44)+.013*Math.cos(39*a+.7);
      const pull = .85*t**1.337*(1.435-angle)+(.129+.021*Math.sin(16*a))*Math.sin(pi*t);
      const wave = pi*(row*.5+.034*Math.cos(26*a+t*4.1));
      const part = Math.exp(-((turn/.019)**2));
      const ridge = (.5+.5*Math.cos(wave))**2;
      const accent = .5+.5*Math.sin(wave*.573+t*1.16);
      const grooves = ridge*(.311+.689*accent);
      const strength = flow*fade(1.168,.724,turn);
      return [angle+flow*(pull+bias*(1-t)),
        1-strength*(.007*part+.003*grooves),
        1-strength*(.164*part+.154*grooves-.019*Math.sin(wave))];
    }

    // Roll the hairline into the forehead and around the nape. The
    // raised cap and the roots use the very same rounded cross-sections.
    const twin = hair==="twin", single = hair==="pony" || low;
    const tieHeight = low ? -.281 : .732;
    const tieAngle = single ? Math.acos((tieHeight-.04)/(top-.04)) : 0;
    const columns = twin ? 84 : single ? 80 : 64, capRows = twin ? 48 : single ? 60 : 18, rimRows = 4;
    const section = u=>Math.sqrt(Math.max(0,1-u*u))*(1+.265*u*u);
    const pole = point(place([0,top,0]));
    for (let row=1; row<=capRows+rimRows; row++) {
      const start = vertices.length/3;
      for (let j=0; j<columns; j++) {
        const theta0 = 2*pi*j/columns;
        const theta = twin ? theta0-.876*(theta0-pi)*Math.exp(-Math.abs(theta0-pi)/.234) : theta0;
        const a = Math.cos(theta);
        const ear = cropped ? .363*fade(.8,.113,Math.abs(a+.052))
          : bob ? .201*fade(.362,.051,Math.abs(a+.046))
          : tiedBack ? .273*fade(.59,.079,Math.abs(a+.019)) : 0;
        const nape = tiedBack ? .093*fade(-.418,-1,a) : 0;
        const open = bob ? .141*fade(.845,.975,a)*fade(-.089,-.234,Math.sin(theta)) : 0;
        const edge = .684-.718*fade(.94,.274,a)-.411*fade(.31,-.899,a)+ear-nape+open;
        const meridian = Math.acos((edge-.04)/(top-.04))*Math.min(row/capRows,1);
        const [angle,r,tone] = twin && a<0 ? gather(row,Math.abs(theta-pi),meridian) :
          single ? ponyGather(Math.min(row/capRows,1),theta-pi,meridian,tieAngle) : [meridian,1,1];
        const u = Math.cos(angle), roll = Math.max((row-capRows)/rimRows,0);
        const lower = fade(-.021,-.54,u);
        const tuck = bob ? .171*fade(.48,.106,u)*fade(.453,.085,Math.abs(a+.044)) : 0;
        const reach = section(u)*(1-(tiedBack || cropped ? .354 : .24)*lower)*(1-.448*roll*roll)*(1-tuck);
        point(place([1.127*Math.sin(theta)*reach*r,
          .04+(top-.04)*u+roll*(roll-.52)*.177,
          (a>=0 ? .93 : 1.27)*a*reach*r]),tone);
        if (row===1) faces.push(pole,start+(j+1)%columns,start+j);
      }
      if (row>1) join(start,columns);
    }

    const capEnd = vertices.length/3;
    // Merge the high roots into a single rounded contour. Leave space
    // for the split further down the forehead and free the tips entirely.
    function sheetPoint(p,tone) {
      const q = sub(p,center), u = (dot(q,axes[1])/height-.04)/(top-.04);
      if (u>.153) {
        const x = dot(q,axes[0]), z = dot(q,axes[2]);
        const d = Math.hypot(x/rx,z/depth(z));
        const arc = section(u);
        if (d>arc) {
          const front = fade(.04,.52,z/depth(z));
          const scale = fade(.153+.237*front,.69+.233*front,u)*(arc/d-1)*.97;
          p = add(p,axesVector(axes,x*scale,0,z*scale));
        }
      }
      const front = fade(.053,.521,dot(q,axes[2])/height);
      const reveal = fade(.904,.502,u)*fade(-.809,-.208,u);
      const rear = bob ? .464 : .246;
      point(p,1+tone*reveal*(rear+(1-rear)*front));
    }

    function lock(path,outward,thickness=1,side=0,coilCenter=null,profile=bladeProfile) {
      const keys = path.map(([x,y,z,width],i)=>{
        let p = place([x,y,z]);
        if (side) {
          const loose = tiedBack ? fade(1,3,i) : fade(3,6,i);
          if (loose) p = add(p,mul(sub(drape(p,side),p),loose));
        }
        return [...p,width*radius*cap];
      });
      const curve = sampleBlade(keys,twin && coilCenter ? 2 : bladeSteps);
      if (!coilCenter) taperBlade(curve);
      if (side) overShoulder(curve,side);
      else if (!coilCenter) liftEnds(curve,bob);
      blade(curve,axesVector(axes,...outward),thickness,tiedBack && side!==0,coilCenter,profile);
      return curve;
    }

    function blade(curve,normal,thickness,gathered,coilCenter,profile=bladeProfile) {
      const steps = curve.length-1;
      // At the crown of a ponytail its tangent points straight back.
      // Start across the tie to avoid a zero width on the first turn.
      const pony = gathered && !twin;
      let last = pony ? unit(cross(sub(curve[1],curve[0]),axes[1])) : null;
      const root = point(curve[0].slice(0,3));
      for (let j=1; j<steps; j++) {
        const mid = curve[j].slice(0,3), width = curve[j][3];
        const tangent = unit(sub(curve[j+1],curve[j-1]).slice(0,3));
        // Transport the sheet across the dome and avoid flipping a
        // curved tip when the strand rolls past the head normal.
        const arc = gathered ? 0 : fade(.48,0,j/steps);
        const outside = coilCenter ? sub(mid,coilCenter) : add(mul(normal,height*(1-arc)),mul(sub(mid,center),arc));
        let across = cross(tangent,outside);
        if (last) {
          if (dot(across,last)<0) across = mul(across,-1);
          const roll = sub(last,mul(tangent,dot(last,tangent)));
          const turn = pony ? .28*fade(.236,.478,j/steps) : .28;
          across = add(mul(roll,1-turn),mul(across,turn/height));
        }
        last = across = unit(across);
        const light = cross(across,tangent);
        const start = vertices.length/3;
        if (profile===fringeProfile) folds.push({start,light,across});
        for (const [x,y,tone] of profile) {
          const p = add(mid,add(mul(across,x*width),mul(light,y*width*thickness*(curve[j][4] || 1))));
          if (gathered || coilCenter) point(p,1+tone*(coilCenter ? .09 : .427));
          else sheetPoint(p,tone);
        }
        if (j>1) join(start,profile.length,profile===fringeProfile);
        else for (let i=0; i<profile.length; i++) faces.push(root,start+(i+1)%profile.length,start+i);
      }
      const tip = point(curve[steps].slice(0,3)), end = tip-profile.length;
      for (let i=0; i<profile.length; i++) faces.push(end+i,end+(i+1)%profile.length,tip);
    }

    function fringe(path,outward,relief=1) {
      lock(path,outward,relief,0,null,fringeProfile);
    }

    const face = {top,section,lock:fringe,partSide,cropped,tiedBack};
    if (bob) {
      const part = bobFringe(face);
      if (cropped) croppedTemples(face,part);
      else bobTemples(face,part);
      bobBack({top,section,lock,cropped});
    } else {
      const part = styleFringe(face);
      styleTemples(face,part,twin);
      if (long) styleLongBack({top,section,lock},hair);
    }
    const crownEnd = vertices.length/3;
    if (coiled) styleBuns({top,lock,point,place,join,vertices,faces},pair);
    else if (twin) styleTwinTails({top,section,place,blade,lock,ridges},pose,xyz);
    else if (single) stylePonytail({top,section,lock,point,join,vertices,tieHeight},pose,low);

    // Use the rounded crown's light field at every emergence, with a
    // few broad flowing ridges. Keep the individual blade facets below.
    function softenCrown(out,normals,start) {
      // Do not average the nearly coplanar front and back where the
      // thin folded edge turns. Use the frame on the strand instead.
      for (const fold of folds) for (let j=0; j<fringeProfile.length; j++) {
        const normal = unit(add(fold.light,mul(fold.across,fringeProfile[j][3])));
        const k = 3*(start+fold.start+j);
        normals[k] = normal[0];
        normals[k+1] = -normal[1];
        normals[k+2] = -normal[2];
      }
      for (let i=start; i<start+crownEnd; i++) {
        const p = sub(surfacePoint(out,i),center);
        const y = (dot(p,axes[1])-.04*height)/ry;
        if (y<=(tiedBack ? -.52 : 0)) continue;
        const z0 = dot(p,axes[2]), rz = depth(z0);
        const x = dot(p,axes[0])/rx, z = z0/rz;
        const d = Math.hypot(x,z), gap = d-section(y);
        const near = fade(.129,.01,Math.abs(gap));
        const fringe = fade(.027,.477,z)*fade(.881,.327,y);
        const base = fade(.011,.458,y)*(.652+.344*near)*fade(1.384,1.169,Math.hypot(x,y,z));
        // A buried root takes the underlying colour and normal. Once
        // it lifts off, the overlaid fringe keeps its own bevels.
        const contact = fade(.058,.003,gap)*fade(.281,.58,y);
        const a = base*(1-.94*fringe)*(1-contact)+contact;
        const combed = (twin && z<-.091) || (single && i-start<capEnd);
        if (contact && !combed) ridges[i-start] += (1-ridges[i-start])*contact;
        const pull = tiedBack ? fade(.093,-.491,z)*fade(-.457,-.314,y)*fade(.81,.423,y) : 0;
        if (!a && !pull) continue;
        const angle = Math.atan2(x-partSide*.144*y*y,z);
        const phase = 8*angle+partSide*(-1.664*y+1.131*z);
        const lanes = fade(.334,.78,y)*fade(.113,.338,d)*fade(-.08,.286,z);
        const seam = .5+.5*Math.cos(phase);
        let flow = (.219*Math.sin(phase)+.05*Math.sin(3*angle+.582*y))*fade(.165,.605,y)*fade(.178,.433,d)
          +.143*lanes*seam*Math.sin(phase);
        ridges[i-start] *= 1-.081*lanes*seam**3;
        if (bob) {
          const sweep = fade(.52,-.114,z)*fade(1,.665,y)*fade(.047,.424,y);
          const strand = 12*angle+.572*Math.sin(4*angle-.3)-1.846*y;
          const gain = .758+.242*Math.sin(3*angle+.9);
          flow += .216*gain*sweep*Math.sin(strand);
          ridges[i-start] *= 1-.107*sweep*gain*(.5+.5*Math.cos(strand))**3;
        }
        const [offset,slope] = parting(x,z);
        const groove = offset*slope*fade(.39,.823,y)*1.44;
        const open = y*(1+.265*y*y)*(.47+.795*y*y);
        const field = unit(axesVector(axes,(x+z*flow-open*groove)/rx,open/ry,
          (z-x*flow+partSide*.063*open*groove)/rz));
        const normal = surfacePoint(normals,i);
        let n = unit(add(mul(normal,1-a),mul(field,dot(normal,field)<0 ? -a : a)));
        if (pull && !twin && !single) {
          const turn = Math.atan2(x,-z);
          const tx = pair ? .923*Math.sign(turn) : 0, ty = low ? -.236 : coiled ? .879 : .518;
          const distance = Math.hypot(turn-tx,y-ty);
          const twist = Math.atan2(y-ty,turn-tx);
          const ridge = Math.sin((pair ? 14 : 18)*twist+1.32*distance);
          const towards = axesVector(axes,tx-x,ty-y,(pair ? -.619 : -.862)-z);
          const k = .138*pull*ridge*fade(.148,.394,distance);
          n = unit(add(n,mul(cross(n,towards),k)));
        }
        normals[3*i] = n[0];
        normals[3*i+1] = -n[1];
        normals[3*i+2] = -n[2];
      }
    }
    return {vertices,faces,ridges,softenCrown};
  }

  function closeCollar(out,pose) {
    const rim = neckBase.map(i=>surfacePoint(out,i));
    const center = add(mul(rim.reduce(add),1/rim.length),mul(pose.basis[1],.01));
    for (let i=0;i<trunkStart;i++) {
      out[i*3] = center[0];
      out[i*3+1] = -center[1];
      out[i*3+2] = -center[2];
    }
    return neckBase.flatMap((id,i)=>[neckBase[(i+1)%neckBase.length],id,0]);
  }

  function styledGeometry(xyz,triangles,pose,hair,photo,hideHead=false,face="maid") {
    if (!validHair(hair) || typeof face!=="string" || !Object.hasOwn(samFaces,face)) return null;
    const layer = surfaceHair(pose,hideHead ? "none" : hair,xyz);
    const out = new Float32Array(xyz.length+layer.vertices.length);
    out.set(xyz);
    shapeSurface(xyz,out,pose,triangles);
    out.set(layer.vertices,xyz.length);
    const art = hideHead ? null : faceReference(face);
    const {faces:head,neckStart} = hideHead ? {faces:closeCollar(out,pose)} : poseFace(out,pose,art);
    // Only this temporary copy exchanges the head. Never draw the SAM
    // face under the artist's features, including from below or in profile.
    const faces = new Uint16Array(triangles.length+head.length+layer.faces.length);
    let n = 0;
    for (let i=0; i<triangles.length; i+=3) {
      const a = triangles[i], b = triangles[i+1], c = triangles[i+2];
      if (a<trunkStart || b<trunkStart || c<trunkStart) continue;
      faces[n++] = a;
      faces[n++] = b;
      faces[n++] = c;
    }
    faces.set(head,n);
    n += head.length;
    for (const i of layer.faces) faces[n++] = xyz.length/3+i;
    for (let i=0; i<out.length; i++) {
      if (!Number.isFinite(out[i]) || (photo && i%3===2 && out[i]<=0)) return null;
    }
    const visible = faces.subarray(0,n);
    const normals = surfaceNormals(out,visible);
    layer.softenCrown?.(out,normals,xyz.length/3);
    return {out,triangles:visible,normals,neckStart,tones:art?.tones,ridges:layer.ridges,irises:art?.irises};
  }

  function styleSurface(xyz,triangles,pose,hair,face,sourceCamera) {
    const styled = styledGeometry(xyz,triangles,pose,hair,true,false,face);
    if (!styled) return null;
    const {out,triangles:visible,normals,tones,ridges} = styled;
    const gaze = gazeRig(styled,pose,xyz.length/3);
    return surfaceRenderer(out,visible,sourceCamera,{reference:xyz,tones,normals,ridges,gaze});
  }

  function gazeRig({out,neckStart,irises},pose,hairStart) {
    const {axes,chestAxes} = pose;
    if (!irises.every(eye=>eye.iris) || dot(axes[2],chestAxes[2])<0 || dot(axes[1],chestAxes[1])<0) return null;
    const weights = new Float32Array(out.length/3);
    weights.fill(1,0,neckStart);
    // The four bridge rings go from the stationary collar to the jaw.
    for (let k=0; k<4; k++) {
      const first = neckStart+k*neckBase.length;
      weights.fill(fade(0,5,k+1),first,first+neckBase.length);
    }
    // Keep the roots with the cranium. Loose lengths ease back into the
    // original drape over the fixed shoulder and back.
    for (let i=hairStart; i<weights.length; i++) {
      const drop = -dot(sub(surfacePoint(out,i),pose.center),pose.axes[1])/pose.height;
      weights[i] = fade(1.48,.49,drop);
    }
    return {pose,eyes:irises,weights};
  }

  function followCamera(xyz,normals,{pose,eyes,weights},camera) {
    const {center,axes,radius} = pose;
    const ray = sub(camera,center);
    const [x,y,z] = axes.map(axis=>dot(ray,axis));
    // Feather the start and stop of each head motion. Between these
    // short ramps the head takes the excess beyond a comfortable glance.
    const ramp = t=>t<=0 ? 0 : t<.12 ? t*t/.24 : t-.06;
    const turn = (angle,eye,range,rest,maximum)=>{
      const cap = limit(maximum-Math.sign(angle)*rest,0,range);
      const excess = Math.abs(angle)-eye+.06;
      return Math.sign(angle)*(ramp(excess)-ramp(excess-cap));
    };
    const horizontal = Math.atan2(x,z), vertical = Math.atan2(y,Math.hypot(x,z));
    // Release before either pole or the rear seam. Using only the
    // generated frame keeps the path reversible even after a large drag.
    const follow = fade(2.18,1.06,Math.abs(horizontal))*fade(1.36,.60,Math.abs(vertical));
    if (!follow || Math.hypot(...ray)<=2*radius) return {vertices:xyz,lighting:normals};
    // An already turned head has less travel towards that shoulder.
    // Measure the chest in the generated head frame so roll is preserved.
    const chest = pose.chestAxes[2];
    const restYaw = Math.atan2(-dot(chest,axes[0]),dot(chest,axes[2]));
    const restPitch = Math.asin(limit(dot(pose.chestAxes[1],axes[2]),-1,1));
    const yaw = turn(horizontal,.21,.75,restYaw,1.26)*follow;
    const pitch = turn(vertical,.15,.35,restPitch,.66)*follow;
    const [right,up,front] = headFrame(axes[1],axes[0],axes[2],yaw);
    const forward = add(mul(front,Math.cos(pitch)),mul(up,Math.sin(pitch)));
    const turned = [right,cross(forward,right),forward];
    const vertices = xyz.slice();
    let lighting = normals;
    if (yaw || pitch) {
      lighting = normals.slice();
      const delta = turned.map((axis,i)=>sub(axis,axes[i]));
      const rows = [0,1,2].map(i=>axesVector(axes,delta[0][i],delta[1][i],delta[2][i]));
      function rotate(src,out,j,x,y,z) {
        out[j] = src[j]+rows[0][0]*x+rows[0][1]*y+rows[0][2]*z;
        out[j+1] = src[j+1]-rows[1][0]*x-rows[1][1]*y-rows[1][2]*z;
        out[j+2] = src[j+2]-rows[2][0]*x-rows[2][1]*y-rows[2][2]*z;
      }
      for (let i=0; i<weights.length; i++) {
        const w = weights[i], j = 3*i;
        if (!w) continue;
        rotate(xyz,vertices,j,w*(xyz[j]-center[0]),w*(-xyz[j+1]-center[1]),w*(-xyz[j+2]-center[2]));
        rotate(normals,lighting,j,w*normals[j],-w*normals[j+1],-w*normals[j+2]);
      }
    }
    aimEyes(vertices,turned,radius,eyes,camera,follow);
    return {vertices,lighting};
  }

  function aimEyes(xyz,axes,radius,eyes,camera,follow) {
    for (const {iris,vertices,side} of eyes) {
      const center = mul(iris.map(i=>surfacePoint(xyz,i)).reduce(add),1/iris.length);
      const ray = sub(camera,center), distance = Math.hypot(...ray);
      if (!(distance>radius) || dot(ray,axes[2])<=0) continue;
      const reach = radius*follow*fade(0,.4,dot(ray,axes[2])/distance);
      const dx = reach*limit(.26*dot(ray,axes[0])/distance,-.08,.08);
      const dy = reach*limit(.23*dot(ray,axes[1])/distance,-.045,.045);
      // Follow the slope and curvature of the eye under the fixed lids.
      const depth = Math.sqrt((.26*radius)**2-dx*dx-dy*dy)-.26*radius;
      const travel = axesVector(axes,dx,dy,0);
      for (const i of vertices) {
        // Only tuck the leading edge in. Lifting the trailing edge of
        // these shallow sculpted discs can poke it through the lashes.
        const tilt = Math.max(0,dot(sub(surfacePoint(xyz,i),center),travel)/(.26*radius));
        const [x,y,z] = add(travel,mul(axes[2],-side*.3*dx+.14*dy+depth-tilt));
        xyz[3*i] += x;
        xyz[3*i+1] -= y;
        xyz[3*i+2] -= z;
      }
    }
  }

  function surfaceShade(nx,ny,nz,i,count,tones,ridges) {
    const sign = nz>0 ? -1 : 1;
    const key = Math.max(0,sign*(-.43*nx-.60*ny-.67*nz));
    const rim = Math.max(0,sign*(.85*nx-.36*ny+.32*nz));
    const value = 108+112*key+33*rim+15*Math.abs(nz);
    if (i>=count) return value*(.84*ridges[i-count]);
    if (tones?.[i]) return tones[i]+.12*(value-175);
    if (tones && i<trunkStart) return value+.20*(222-value);
    return value;
  }

  function prepareSurface(data,{width,height,guide,focal35}) {
    const {xyz,triangles} = readSurface(data,width,height);
    data = null;
    const sourceCamera = {width,height,focal35};
    const native = surfaceRenderer(xyz,triangles,sourceCamera);
    let styled, target;
    try {
      target = surfacePose(xyz,guide,sourceCamera);
      if (target) styleReferences();
    } catch { target = null; }
    guide = null;
    function style(hair,face="maid") {
      if (!target) return null;
      // Keep the current preview if an unavailable option fails to build.
      let candidate;
      try { candidate = styleSurface(xyz,triangles,target,hair,face,sourceCamera); }
      catch { return null; }
      if (!candidate) return null;
      styled?.clear();
      styled = candidate;
      return styled;
    }
    function clear() {
      target = null;
      styled?.clear();
      styled = null;
      native.clear();
    }
    return {render:native.render,style,clear,get canStyle() { return Boolean(target); }};
  }

  // Native MHR vertices are already in camera space (Y down, Z away).
  // Apply only the upright photo's layout, never the fitted OBJ camera.
  function surfaceRenderer(xyz,triangles,{width:fw,height:fh,focal35},
                           {reference=xyz,tones,normals=surfaceNormals(xyz,triangles),ridges,gaze}={}) {
    const points = Array.from({length:xyz.length/3}, () => ({x:0,y:0,z:0,value:0}));
    const focal = cameraFocal(fw,fh,focal35);
    // Orbit about the person, including in a group shot well away from
    // the principal point. Keep the camera fixed at the original angle.
    const lo = [Infinity,Infinity,Infinity], hi = [-Infinity,-Infinity,-Infinity];
    for (let i=0; i<reference.length; i++) {
      lo[i%3] = Math.min(lo[i%3],reference[i]);
      hi[i%3] = Math.max(hi[i%3],reference[i]);
    }
    const [ox,oy,oz] = mul(add(lo,hi),.5);
    const distance = 3*Math.max(...sub(hi,lo));
    if (!distance) throw Error("网格为空");
    function render(view) {
      if (!points.length) throw Error("预览已清除");
      const {width,height,whole,yaw=0,pitch=0,panX=0,panY=0,zoom=1} = view;
      const ca = Math.cos(yaw), sa = Math.sin(yaw), cb = Math.cos(pitch), sb = Math.sin(pitch);
      const photo = view.photo || {left:0,top:0,width,height};
      const cx = width*(.5+panX)-.5+(whole ? 0 : photo.left+(photo.width-width)/2)*zoom;
      const cy = height*(.5+panY)-.5+(whole ? 0 : photo.top+(photo.height-height)/2)*zoom;
      const active = validFocal35(view.focal35) ? view.focal35 : focal35;
      const current = cameraFocal(fw,fh,active);
      let lens, scale;
      if (whole && validFocal35(active)) {
        // Fit only the unstylised mesh. Each reference point imposes a
        // lower bound on eye distance along each axis of the frustum.
        const f = cameraFocal(width,height,active);
        let eye = .01;
        for (let j=0; j<reference.length; j+=3) {
          const x = reference[j]-ox, y = reference[j+1]-oy, z = reference[j+2]-oz;
          const back = ca*z-sa*x;
          eye = Math.max(eye,Math.max(.01,f*Math.abs(ca*x+sa*z)/(.45*width),
            f*Math.abs(cb*y-sb*back)/(.45*height))-(cb*back+sb*y));
        }
        lens = perspectiveLens(eye,cx,cy);
        scale = f*zoom/eye;
      } else if (!whole && (current!==focal || validFocal35(focal35))) {
        // Dolly along the optical axis, preserving the projected centre
        // and pixel scale at the source pivot even with an offset crop.
        lens = perspectiveLens(oz*(current/focal),cx,cy);
        scale = focal*photo.width/fw*zoom/oz;
      }
      let vertices = xyz, lighting = normals;
      if (view.followGaze && gaze) {
        // Undo the orbit in the head's Y-up, Z-forward coordinates.
        // Even an untagged SAM photo uses perspective at the film diagonal.
        const d = lens?.distance ?? (whole ? distance : oz);
        const pivot = [ox,-oy,-oz];
        const axes = [[ca,0,-sa],[-sa*sb,cb,-ca*sb],[sa*cb,sb,ca*cb]];
        const camera = add(pivot,axesVector(axes,whole ? 0 : -ox,whole ? 0 : oy,d));
        ({vertices,lighting} = followCamera(xyz,normals,gaze,camera));
      }
      let nearest = Infinity;
      for (let i=0, j=0; i<points.length; i++, j+=3) {
        const p = points[i];
        const x = vertices[j]-ox, y = vertices[j+1]-oy, z = vertices[j+2]-oz;
        const back = ca*z-sa*x;
        p.x = ca*x+sa*z+(whole ? 0 : ox);
        p.y = cb*y-sb*back+(whole ? 0 : oy);
        if (lens) {
          p.x = cx+p.x*scale;
          p.y = cy+p.y*scale;
          p.z = -(cb*back+sb*y);
        } else {
          p.z = cb*back+sb*y+(whole ? distance : oz);
          nearest = Math.min(nearest,p.z);
        }
        const u = lighting[j], v = lighting[j+1], w = lighting[j+2];
        const nx = ca*u+sa*w, ny = cb*v-sb*(ca*w-sa*u), nz = cb*(ca*w-sa*u)+sb*v;
        p.value = surfaceShade(nx,ny,nz,i,reference.length/3,tones,ridges);
      }
      if (!lens) {
        let f = whole ? Infinity : focal*photo.width/fw;
        // Use the original SAM camera even when the hair extends past the
        // crown. Its length must not change the orbit pivot, scale or crop.
        if (reference!==xyz && (whole || yaw || pitch)) {
          nearest = Infinity;
          for (let j=0; j<reference.length; j+=3) {
            const x = reference[j]-ox, y = reference[j+1]-oy, z = reference[j+2]-oz;
            const back = ca*z-sa*x;
            if (!whole) {
              nearest = Math.min(nearest,cb*back+sb*y+oz);
              continue;
            }
            const inv = 1/(cb*back+sb*y+distance);
            f = Math.min(f,.45*width/Math.abs((ca*x+sa*z)*inv),.45*height/Math.abs((cb*y-sb*back)*inv));
          }
        }
        const retreat = nearest>0 ? 0 : .01-nearest;
        for (const p of points) {
          // In an extreme close-up the hairstyle alone can cross the
          // camera. Drop those triangles without displacing the body.
          if (p.z+retreat<=0) {
            p.x = p.y = p.z = 0;
            continue;
          }
          p.z = 1/(p.z+retreat);
          p.x *= p.z;
          p.y *= p.z;
          p.value *= p.z;
          if (whole && reference===xyz) f = Math.min(f,.45*width/Math.abs(p.x),.45*height/Math.abs(p.y));
        }
        for (const p of points) {
          p.x = cx+p.x*f*zoom;
          p.y = cy+p.y*f*zoom;
        }
      }
      const pixels = rasterize([],[],view,null,{points,triangles,lens});
      // CSS clips fractional edges. Discard the portions outside the
      // photo in the backing store too, including the fast drag render.
      if (view.clip && !whole) {
        const {left,top,width:w,height:h} = view.clip;
        const x = Math.round(left), right = Math.round(left+w);
        const y = Math.round(top), bottom = Math.round(top+h);
        const words = new Uint32Array(pixels.buffer);
        words.fill(0,0,y*width);
        words.fill(0,bottom*width);
        if (x || right<width) for (let row=y; row<bottom; row++) {
          words.fill(0,row*width,row*width+x);
          words.fill(0,row*width+right,(row+1)*width);
        }
      }
      return pixels;
    }
    function clear() {
      xyz.fill(0);
      triangles.fill(0);
      normals.fill(0);
      ridges?.fill(0);
      gaze = null;
      reference = null;
      points.length = 0;
    }
    return {render,clear};
  }

  // One opt-in preview per verified person. The transport belongs to the
  // comparison, which may outlive several requests and has its own lease.
  function surfacePreview(button, {width,height,guide,focal35,surfaceCached},
                          {request,cancel,change,photoOnly,verify,stop,originalButton,hairSelect,preferredHair,
                           faceSelect,preferredFace,samOnly=false}) {
    const label = cancel ? "生成原生网格" : "用 Windows 生成原生网格（发送整图）";
    const scope = cancel ? "本机处理整张照片，仅为选中人物生成网格。" :
      "Windows 节点将接收整张原片（含同框人物），仅为选中人物生成网格。";
    const original = photoOnly ? "原片" : "素体";
    const cached = samOnly && surfaceCached === true;
    const styleControls = hairSelect && (samOnly || originalButton);
    let current, mesh, styled, chosen, drawn, showStyle = false, disposed = false;
    button.hidden = samOnly;
    button.textContent = samOnly ? "重试" : label;
    button.title = samOnly ? "" : scope;
    function resetStyle() {
      styled = null;
      chosen = drawn = null;
      showStyle = false;
      if (!styleControls) return;
      if (originalButton) {
        originalButton.hidden = true;
        originalButton.onclick = null;
      }
      hairSelect.hidden = true;
      hairSelect.onchange = null;
      hairSelect.replaceChildren();
      if (faceSelect) {
        faceSelect.hidden = true;
        faceSelect.onchange = null;
        faceSelect.replaceChildren();
      }
    }
    function display(switching=false,failed=false) {
      if (!samOnly) {
        button.textContent = "退出网格预览";
        button.title = "清除临时网格并恢复"+original;
      }
      if (styled || failed) {
        if (originalButton) {
          originalButton.hidden = !styled;
          originalButton.textContent = showStyle ? "查看原始 SAM" : "返回造型";
        }
        hairSelect.hidden = !showStyle && !failed;
        if (faceSelect) faceSelect.hidden = hairSelect.hidden;
      }
      const title = failed && styled ? "无法切换，已保留上次造型" :
        failed || mesh.canStyle === false ? "造型不可用，已保留原始 SAM" : showStyle ? "SAM 造型" : "原始 SAM";
      if (samOnly) {
        change(failed ? title : "姿势为推测",switching);
      } else change(title+" · 全部为推测 · 仅临时预览",switching);
    }
    function tryStyle(look) {
      if (faceSelect && !Object.hasOwn(PoseModel.samFaces,look.face)) return false;
      let next;
      try { next = mesh.style(look.hair,look.face); }
      catch { return false; }
      if (!next) return false;
      styled = next;
      chosen = look;
      return true;
    }
    function keepStyle() {
      faceSelect.value = chosen.face;
      hairSelect.value = chosen.hair;
      display(true,true);
    }
    function offerStyle(signal) {
      if (!styleControls || !mesh.canStyle) return display();
      for (const [id,label] of Object.entries(hairStyles)) {
        const option = hairSelect.ownerDocument.createElement("option");
        option.value = id;
        option.textContent = label;
        hairSelect.append(option);
      }
      const selected = preferredHair?.();
      hairSelect.value = validHair(selected) ? selected : "short";
      if (faceSelect) {
        for (const [id,label] of Object.entries(PoseModel.samFaces)) {
          const option = faceSelect.ownerDocument.createElement("option");
          option.value = id;
          option.textContent = "脸型 · "+label;
          faceSelect.append(option);
        }
        faceSelect.value = preferredFace?.() ?? "maid";
        faceSelect.onchange = () => apply(true);
      }
      function apply(switching) {
        if (signal.aborted) return;
        // Style changes replace only the temporary layer on this mesh.
        if (!tryStyle({hair:hairSelect.value,face:faceSelect?.value})) {
          if (faceSelect && styled) return keepStyle();
          styled?.clear();
          styled = null;
        }
        showStyle = Boolean(styled);
        display(switching,!styled);
      }
      hairSelect.onchange = () => apply(true);
      if (originalButton) originalButton.onclick = () => {
        if (signal.aborted || !styled) return;
        showStyle = !showStyle;
        display(true);
      };
      apply(false);
    }
    resetStyle();
    function clear(message="") {
      if (!current) return;
      current.abort();
      current = null;
      mesh?.clear();
      mesh = null;
      resetStyle();
      cancel?.();
      if (!samOnly) {
        button.textContent = label;
        button.title = scope;
      }
      change(message);
    }
    async function start() {
      if (disposed || current || !samOnly && (button.hidden || button.disabled)) return;
      const {signal} = current = new AbortController();
      button.title = "";
      if (!samOnly) button.textContent = "取消生成";
      change(cached ? "正在读取本机网格…" : samOnly ? "正在生成 SAM 网格…" : "正在生成原生网格…");
      const win = button.ownerDocument.defaultView;
      // The server waits up to 120s for a Windows result. Leave a short
      // transfer margin without disturbing the comparison's heartbeat.
      const timeout = verify && win.setTimeout(() => {
        if (!signal.aborted) clear("生成超时，已保留"+original+"。");
      },125000);
      if (timeout) signal.addEventListener("abort",() => win.clearTimeout(timeout),{once:true});
      let failure = samOnly ? "SAM 网格请求未完成，请重试。" : "网格不可用，已保留"+original+"。";
      try {
        let result = await request(signal);
        if (signal.aborted) return;
        if (verify) {
          if ([401,403,409].includes(result.status)) return stop();
          if (result.status === 200) {
            result = await result.json();
            if (signal.aborted || !await verify() || signal.aborted) return;
          } else {
            const failures = {decode:"无法解码原片",digest:"输入校验失败",size:"原片过大",encode:"网格生成失败"};
            const reason = result.status === 503 && result.headers?.get("X-Luma-Surface-Error");
            if (Object.hasOwn(failures,reason)) return clear(failures[reason]+"，已保留"+original+"。");
            result = result.status;
          }
        }
        if (!result || Number.isInteger(result)) {
          if (cached) return clear("本机网格读取失败，请重试。");
          if (samOnly) return clear("SAM 网格生成失败，请重试。");
          const messages = {422:"无法唯一匹配此人",503:"没有可用的 Windows 节点",504:"生成超时"};
          return clear((messages[result] || "暂时无法生成网格")+"，已保留"+original+"。");
        }
        if (samOnly) failure = "SAM 网格校验失败，请重试。";
        mesh = PoseModel.prepareSurface(result,{width,height,guide,focal35});
      } catch {
        if (!signal.aborted) clear(failure);
        return;
      } finally { if (timeout) win.clearTimeout(timeout); }
      offerStyle(signal);
    }
    if (!samOnly) button.onclick = () => current ? clear() : start();
    return {
      get active() { return Boolean(current); },
      get mesh() { return showStyle ? styled : mesh; },
      get styled() { return showStyle; },
      get pendingLook() { return Boolean(faceSelect && showStyle && chosen !== drawn); },
      get look() {
        const accepted = faceSelect ? drawn : chosen;
        return styled && accepted ? {...accepted} : undefined;
      },
      start,clear,
      didDraw() { if (showStyle && faceSelect) drawn = chosen; },
      drawFailed() {
        if (!showStyle) return clear("无法绘制网格，请重试。");
        // A candidate may prepare successfully and fail on its first
        // frame. Retry only the last displayed choice on this same mesh.
        if (drawn && drawn !== chosen && tryStyle(drawn)) return keepStyle();
        if (samOnly) return clear("无法绘制网格，请重试。");
        styled.clear();
        styled = null;
        chosen = drawn = null;
        showStyle = false;
        display(true,true);
      },
      dispose() {
        disposed = true;
        guide = null;
        button.hidden = true;
        button.onclick = null;
        clear();
      }
    };
  }

  // Larger depth wins, using reciprocal Z for a perspective projection.
  function rasterize(ankles, surfaces, view, model, native) {
    const cameraView = camera(view);
    const {rotate, scale} = cameraView;
    const project = cameraView.flat || cameraView.project;
    const rgba = new Uint8ClampedArray(view.width*view.height*4);
    backdrop(rgba, ankles, view, model?.sole ?? native?.sole);
    const photo = native && !native.editor;
    const lens = photo ? native.lens : cameraView.lens;
    const perspective = photo || lens;
    let clipped = false;
    function foreshorten(p) {
      p.depth = lens.distance-p.z;
      if (p.depth<lens.near) clipped = true;
      const k = lens.ratio(p.z);
      p.x = lens.cx+(p.x-lens.cx)*k;
      p.y = lens.cy+(p.y-lens.cy)*k;
      p.z = 1/Math.max(lens.near,p.depth);
      p.value *= p.z;
      if (model) p.seam *= p.z;
    }
    const accent = [0,0,0,69,103,91,132,180,74,255,228,112];
    function vertex({point, normal, tone=1, seam, fabric}) {
      const [x,y,z] = project(point);
      const [nx,ny,nz] = rotate(normal);
      if (model) {
        const key = Math.max(0,.5-.282*nx+.335*ny+.233*nz);
        const fill = .5+.27*nx-.12*ny+.28*nz;
        const edge = Math.max(0,.86*nx+.28*ny-.40*nz);
        const value = 101+122*key**1.56+30*fill+57*edge*edge;
        const matte = tone===0 ? value*.84 : tone===1 ? 194+.2*value : tone===2 ? value*fabric
          : tone===12 ? value*.735 : tone===13 ? value*.895 : tone===14 ? value*.74+61 : accent[tone];
        return {x,y,z,value:matte, seam:tone===2 ? seam : .10};
      }
      const light = Math.max(0, .18-.36*nx+.57*ny+.46*nz);
      const fill = Math.max(0, .74*nx+.25*ny+.6*nz);
      return {x, y, z, value:tone*(145+85*light+24*fill+12*nz)};
    }
    const points = native?.points || model?.mesh.map(vertex);
    if (lens && points) for (const p of points) foreshorten(p);
    const layer = points && !view.dragging ? coverage(points,view,clipped,lens ? contactStep(scale) : 0) : null;
    const {width, height} = layer || view;
    const depth = new Float32Array(width*height).fill(-Infinity);
    // Intersect an outside-to-inside edge in camera space. The outside
    // endpoint was divided by near, the inside one by its actual depth.
    // Undo that difference when interpolating pixels and attributes.
    function crossNear(a,b) {
      const t = (lens.near-a.depth)/(b.depth-a.depth);
      const left = 1-t, right = t*b.depth/lens.near;
      const cx = layer ? 2*lens.cx+.5 : lens.cx;
      const cy = layer ? 2*lens.cy+.5 : lens.cy;
      return {x:cx+left*(a.x-cx)+right*(b.x-cx),y:cy+left*(a.y-cy)+right*(b.y-cy),
        z:1/lens.near,value:left*a.value+right*b.value,seam:model && left*a.seam+right*b.seam};
    }
    function triangle(a,b,c) {
      if (clipped && (a.depth<lens.near || b.depth<lens.near || c.depth<lens.near)) {
        if (a.depth<lens.near && b.depth<lens.near && c.depth<lens.near) return;
        const polygon = [];
        let u = c;
        for (const v of [a,b,c]) {
          if (v.depth>=lens.near) {
            if (u.depth<lens.near) polygon.push(crossNear(u,v));
            polygon.push(v);
          } else if (u.depth>=lens.near) polygon.push(crossNear(v,u));
          u = v;
        }
        draw(polygon[0],polygon[1],polygon[2]);
        if (polygon.length===4) draw(polygon[0],polygon[2],polygon[3]);
      } else draw(a,b,c);
    }
    function draw(a,b,c) {
      if (perspective && (!a.z || !b.z || !c.z)) return;
      const dx = b.x-a.x, dy = b.y-a.y, ex = c.x-a.x, ey = c.y-a.y;
      const area = dx*ey-dy*ex;
      if (native ? Math.abs(area) < 1e-7 : area >= -1e-7) return;
      const left = Math.max(0, Math.ceil(Math.min(a.x,b.x,c.x)));
      const right = Math.min(width-1, Math.max(a.x,b.x,c.x));
      const top = Math.max(0, Math.ceil(Math.min(a.y,b.y,c.y)));
      const bottom = Math.min(height-1, Math.max(a.y,b.y,c.y));
      for (let y=top; y<=bottom; y++) {
        for (let x=left; x<=right; x++) {
          const u = ((x-a.x)*ey - (y-a.y)*ex)/area;
          const v = ((y-a.y)*dx - (x-a.x)*dy)/area;
          if (u < -1e-7 || v < -1e-7 || u+v > 1.0000001) continue;
          const i = y*width+x;
          const z = a.z + u*(b.z-a.z) + v*(c.z-a.z);
          // Keep contact shadows in model metres on editable figures.
          const front = lens && !photo ? lens.distance-1/z : z;
          if (front <= depth[i]) continue;
          depth[i] = front;
          let shade = a.value + u*(b.value-a.value) + v*(c.value-a.value);
          if (perspective) shade /= z;
          if (model) {
            let d = a.seam + u*(b.seam-a.seam) + v*(c.seam-a.seam);
            if (perspective) d /= z;
            if (d < .004) {
              const hem = Math.max(0,1-Math.abs(d+.002)*214);
              shade *= (d < -.003 ? .92 : 1) - .146*hem;
            }
          }
          if (layer) { layer.light[i] = shade; continue; }
          rgba[4*i] = shade;
          rgba[4*i+1] = shade+1;
          rgba[4*i+2] = shade+3;
          rgba[4*i+3] = 255;
        }
      }
    }
    if (native) {
      const faces = native.triangles;
      for (let i=0; i<faces.length; i+=3) triangle(points[faces[i]],points[faces[i+1]],points[faces[i+2]]);
    }
    if (model) {
      const {faces} = model;
      for (let i=0; i<faces.length; i+=4) {
        const a = points[faces[i]], b = points[faces[i+1]], c = points[faces[i+2]], d = points[faces[i+3]];
        triangle(a,b,c);
        if (c!==d) triangle(a,c,d);
      }
    }
    for (const rings of surfaces) {
      let prev;
      for (const ring of rings) {
        const next = ring.map(vertex);
        if (lens) for (const p of next) foreshorten(p);
        if (prev) for (let i=0; i<ring.length; i++) {
          const j = (i+1)%ring.length;
          triangle(prev[i],prev[j],next[j]);
          triangle(prev[i],next[j],next[i]);
        }
        prev = next;
      }
    }
    if (!view.dragging && !layer) contact(rgba, depth, width, scale);
    layer?.composite(rgba,depth,scale);
    return rgba;
  }
  // A wrist dragged across the chest can put the original elbow inside
  // the trunk. Rotate only the elbow around the shoulder-wrist line.
  // Evaluate the collision on MHR lengths, but keep the saved lengths,
  // endpoint and the bend from the start of this gesture.
  function chestClearance(body,side,axis,along,d,radius,bend) {
    const {rig} = shapeFor("sam");
    const [across,up,front] = frame(body.centerShoulder,sub(body.leftShoulder,body.rightShoulder));
    const out = mul(across,side==="left" ? 1 : -1);
    const upper = add(mul(axis,along),mul(bend,radius));
    const lower = sub(mul(axis,d),upper);
    const elbow = add(mul(out,rig.shoulder),mul(upper,rig.elbow/lengths.elbow));
    const forearm = mul(lower,rig.wrist/lengths.wrist);
    const wrist = add(elbow,forearm);
    const forward = fade(.08,.21,dot(wrist,front))*fade(.235,.11,dot(wrist,out));
    if (!forward) return bend;

    // Conservative inner ellipses of the upper abdomen and chest in
    // metres. Fade continuously at contact, and above the collar.
    let depth = 0;
    for (let i=0;i<=8;i++) {
      const p = add(elbow,mul(forearm,i/10)), y = -dot(p,up);
      const x = dot(p,out)/.15, z = (dot(p,front)-.043)/.119;
      depth = Math.max(depth,(1-x*x-z*z)*fade(.025,.115,y)*fade(.475,.36,y));
    }
    if (!depth) return bend;
    const pole = add(add(out,mul(front,1.35)),mul(up,-.32));
    const tangent = cross(axis,bend);
    const x = dot(pole,bend), y = dot(pole,tangent);
    const alignment = Math.hypot(x,y);
    if (alignment<.001) return bend;
    // A previously saved or estimated pose may start inside the
    // ellipse. Ease in from the gesture's original position as well.
    const start = sub(body[side+"Wrist"],body[side+"Shoulder"]);
    const travel = fade(0,.18,Math.hypot(...sub(start,mul(axis,d))));
    const amount = travel*forward*fade(0,.76,depth)*fade(.05,.45,alignment)*fade(-1,-.72,x/alignment);
    const angle = amount*Math.atan2(y,x);
    return add(mul(bend,Math.cos(angle)),mul(tangent,Math.sin(angle)));
  }

  // Two rigid segments. Keep the bend on its original side of the
  // shoulder–wrist / hip–ankle line, even when a drag exceeds reach.
  function reach(body, key, target, figure) {
    const side = key.startsWith("left") ? "left" : "right";
    const hand = key.endsWith("Wrist");
    const hinge = side+(hand ? "Elbow" : "Knee");
    const origin = body[side+(hand ? "Shoulder" : "Hip")];
    const a = hand ? lengths.elbow : lengths.knee, b = hand ? lengths.wrist : lengths.ankle;
    const delta = sub(target,origin);
    const length = Math.hypot(...delta);
    const axis = length < 1e-6 ? unit(sub(body[key],origin)) : unit(delta);
    const d = Math.max(Math.abs(a-b)+.03,Math.min(length,a+b-.0001));
    const along = (a*a-b*b+d*d)/(2*d);
    const old = unit(sub(body[key],origin));
    const joint = sub(body[hinge],origin);
    const bend = sub(joint,mul(old,dot(old,joint)));
    for (const pole of [bend,[0,0,hand ? -1 : 1],[0,-1,0]]) {
      const transverse = sub(pole,mul(axis,dot(axis,pole)));
      if (Math.hypot(...transverse)<1e-6) continue;
      const radius = Math.sqrt(a*a-along*along), direction = unit(transverse);
      const offset = mul(hand && figure==="sam"
        ? chestClearance(body,side,axis,along,d,radius,direction) : direction,radius);
      return {[hinge]:add(add(origin,mul(axis,along)),offset), [key]:add(origin,mul(axis,d))};
    }
  }

  // Rotate the head about the neck or the whole upper body about the
  // hips. Move all child points with the parent to preserve proportions.
  function tilt(body,key,target) {
    const head = key === "centerHead";
    const pivot = head ? body.centerShoulder : body.root;
    const from = unit(sub(body[key],pivot));
    const delta = sub(target,pivot);
    const axis = cross(from,delta);
    if (Math.hypot(...axis)<1e-6) return {};
    const n = unit(axis);
    const angle = Math.min(.85,Math.atan2(Math.hypot(...axis),dot(from,delta)));
    const c = Math.cos(angle), s = Math.sin(angle);
    const changes = {};
    for (const [name,point] of Object.entries(body)) {
      if (head ? name !== key : !/(Head|Shoulder|Elbow|Wrist)$/.test(name)) continue;
      const v = sub(point,pivot);
      const rotated = add(add(mul(v,c),mul(cross(n,v),s)),mul(n,dot(n,v)*(1-c)));
      changes[name] = add(pivot,rotated);
    }
    return changes;
  }

  // Only shoulder / elbow / wrist are editable. Infer axial roll from
  // the bend, then spread it along the original upper and lower twist
  // bones. The index knuckle locates the thumb side of each bind hand.
  function armMotions({bind,radial},body,visible,transforms,caps) {
    const shoulderFrame = pose=>frame(pose.centerShoulder,sub(pose.leftShoulder,pose.rightShoulder));
    const source = shoulderFrame(bind), target = shoulderFrame(body);
    const carry = v=>axesVector(target,...source.map(axis=>dot(v,axis)));
    const spin = (v,axis,angle)=>add(mul(v,Math.cos(angle)),mul(cross(axis,v),Math.sin(angle)));
    const angle = (a,b,axis)=>Math.atan2(dot(axis,cross(a,b)),dot(a,b));
    for (let i=0;i<2;i++) {
      const [side,s] = sides[i];
      const key = part=>side+part;
      const segment = (pose,a,b)=>unit(sub(pose[key(b)],pose[key(a)]));
      const upper = segment(bind,"Shoulder","Elbow"), lower = segment(bind,"Elbow","Wrist");
      const arm = segment(body,"Shoulder","Elbow"), forearm = segment(body,"Elbow","Wrist");
      const shoulder = key("Shoulder"), elbow = key("Elbow"), wrist = key("Wrist");
      const hinge = unit(cross(upper,lower)), base = 3+6*i;
      const axis = carry(upper), transverse = carry(hinge);
      const k = cross(axis,arm), d = 1+dot(axis,arm);
      // Shortest swing keeps the elbow stable through full extension.
      const start = d<.001 ? frame(arm,transverse)[0]
        : unit(add(add(transverse,cross(k,transverse)),mul(cross(k,cross(k,transverse)),1/d)));
      const bend = cross(arm,forearm);
      const flex = visible(wrist) ? fade(.04,.35,Math.hypot(...bend)) : 0;
      const twist = flex*limit(angle(start,bend,arm),-2.3,2.3);
      const upperBind = frame(upper,hinge);
      const upperMotion = t=>motion(bind[shoulder],upperBind,body[shoulder],frame(arm,spin(start,arm,twist*t)));
      transforms[base] = upperMotion(1);

      const r = frame(lower,[s*radial[0],radial[1],radial[2]])[0];
      const offset = angle(frame(lower,source[2])[0],r,lower);
      const [,up,front] = target;
      const raise = fade(-.25,.62,dot(forearm,up));
      const thumb = add(mul(front,1-.69*raise),mul(cross(front,forearm),s*raise));
      const grip = spin(frame(forearm,thumb,up)[0],forearm,offset*(1-raise));
      const edge = frame(forearm,spin(start,arm,twist),front)[0];
      const proximal = spin(edge,forearm,angle(hinge,r,lower));
      const roll = angle(proximal,grip,forearm);
      const lowerBind = frame(lower,r);
      const hand = t=>frame(forearm,spin(proximal,forearm,roll*t));
      const lowerMotion = t=>motion(bind[elbow],lowerBind,body[elbow],hand(t));
      transforms[base+1] = lowerMotion(0);
      transforms[base+2] = motion(bind[wrist],lowerBind,body[wrist],hand(1));
      for (let j=0;j<4;j++) {
        const low = 17+4*i+j, high = 25+4*i+j;
        transforms[low] = lowerMotion((j+1)/5);
        transforms[high] = upperMotion(j/4);
        caps[low] = caps[base+1];
        caps[high] = caps[base];
      }
    }
  }

  // DQS on the original MHR rest mesh. The static rig owns no posed
  // positions. Preserve every nonzero influence, including the fourth.
  function editableSkin(shape,body,visible,turn) {
    const {rig,bind,xyz,bones,weights} = shape;
    const {transforms,caps} = motions(body,visible,rig,false,turn);
    const spread = unit(sub(body.leftShoulder,body.rightShoulder));
    const forward = unit(cross(spread,body.centerShoulder));
    const head = headFrame(sub(body.centerHead,body.centerShoulder),spread,forward,turn);
    transforms[2] = motion(bind.centerHead,[[1,0,0],[0,1,0],[0,0,1]],body.centerHead,head);
    transforms[15] = transforms[0];
    transforms[16] = transforms[1];
    armMotions(shape,body,visible,transforms,caps);
    const output = new Float32Array(xyz.length), mixed = new Float64Array(8);
    for (let i=0,j=0; i<xyz.length; i+=3,j+=4) {
      let first, cap, hidden = 0;
      mixed.fill(0);
      for (let k=j; k<j+4 && weights[k]; k++) {
        const bone = bones[k];
        if (caps[bone]) {
          hidden += weights[k];
          cap ??= caps[bone];
          continue;
        }
        const q = transforms[bone];
        first ??= q;
        const sign = first[0]*q[0]+first[1]*q[1]+first[2]*q[2]+first[3]*q[3]<0 ? -1 : 1;
        const w = sign*weights[k];
        for (let t=0;t<8;t++) mixed[t] += w*q[t];
      }
      if (hidden>.8) {
        output[i] = cap[0];
        output[i+1] = -cap[1];
        output[i+2] = -cap[2];
        continue;
      }
      const a=xyz[i], b=xyz[i+1], c=xyz[i+2];
      const w=mixed[0], x=mixed[1], y=mixed[2], z=mixed[3];
      const r=mixed[4], u=mixed[5], v=mixed[6], t=mixed[7];
      const scale = 2/(w*w+x*x+y*y+z*z);
      const dx = y*c-z*b, dy = z*a-x*c, dz = x*b-y*a;
      const xx = a+scale*(w*(dx+u)-r*x+y*(dz+t)-z*(dy+v));
      const yy = b+scale*(w*(dy+v)-r*y+z*(dx+u)-x*(dz+t));
      const zz = c+scale*(w*(dz+t)-r*z+x*(dy+v)-y*(dx+u));
      const f = fade(.16,.8,hidden);
      output[i] = f ? xx+f*(cap[0]-xx) : xx;
      output[i+1] = -(f ? yy+f*(cap[1]-yy) : yy);
      output[i+2] = -(f ? zz+f*(cap[2]-zz) : zz);
    }
    return output;
  }

  // Use the same geometry and matte shader as the native preview. The
  // editor lens is shared with picking and PNG export via rasterize.
  function prepareEditable(body,visible,hair="short",turn,ankles,face) {
    const shape = editableRig();
    const xyz = editableSkin(shape,body,visible,turn);
    const hideHead = !visible("centerHead");
    const pose = hideHead ? torsoPose(xyz,body,shape.rig.torso)
      : stylePose(xyz,{...body,nose:surfacePoint(xyz,skullIds.nose)},shape.rig.torso);
    if (!pose) throw Error("SAM 造型方向无效");
    const styled = styledGeometry(xyz,shape.triangles,pose,hair,false,hideHead,face);
    if (!styled) throw Error("SAM 造型不可用");
    const {out,triangles,normals,tones,ridges} = styled;
    const points = Array.from({length:out.length/3},()=>({x:0,y:0,z:0,value:0}));
    const mesh = {points,triangles,editor:true,sole:shape.rig.sole};
    return view => {
      const {project,rotate,scale} = camera(view);
      const [cx,cy] = project([0,0,0]);
      const [ax,ay,az] = rotate([1,0,0]), [bx,by,bz] = rotate([0,-1,0]), [dx,dy,dz] = rotate([0,0,-1]);
      for (let i=0,j=0; i<points.length; i++,j+=3) {
        const p = points[i], x = out[j], y = out[j+1], z = out[j+2];
        p.x = cx+(ax*x+bx*y+dx*z)*scale;
        p.y = cy-(ay*x+by*y+dy*z)*scale;
        p.z = az*x+bz*y+dz*z;
        const u = normals[j], v = normals[j+1], w = normals[j+2];
        p.value = surfaceShade(ax*u+bx*v+dx*w,-(ay*u+by*v+dy*w),-(az*u+bz*v+dz*w),
          i,xyz.length/3,tones,ridges);
      }
      return rasterize(ankles,[],view,null,mesh);
    };
  }

  // LMR1: seven left-side bind pivots in micrometres, original LOD 1
  // centimetres and triangles, then four editing channels and weights
  // per vertex. All supported runtimes have little-endian typed arrays.
  function readEditableRig({buffer}) {
    const markers = new Int32Array(buffer,4,21);
    const count = 18439;
    const xyz = new Float32Array(buffer,4+markers.byteLength,3*count);
    const triangles = new Uint16Array(buffer,xyz.byteOffset+xyz.byteLength,36874*3);
    const bones = new Uint8Array(buffer,triangles.byteOffset+triangles.byteLength,4*count);
    const weights = new Float32Array(buffer,bones.byteOffset+bones.byteLength,4*count);
    const marker = i=>[0,1,2].map(k=>markers[3*i+k]/1e6);
    const [hip,knee,ankle,shoulder,elbow,wrist,index] = Array.from({length:7},(_,i)=>marker(i));
    const origin = [0,hip[1],hip[2]];
    const neck = sub([0,shoulder[1],shoulder[2]],origin);
    for (let j=0; j<xyz.length; j++) xyz[j] = xyz[j]/100-origin[j%3];
    const ears = skullIds.ears.map(i=>Array.from(xyz.subarray(3*i,3*i+3)));
    const head = mul(add(...ears),.5);
    const bind = {root:[0,0,0],centerShoulder:neck,centerHead:head};
    for (const [side,sign] of sides) {
      for (const [key,[x,y,z]] of Object.entries({Shoulder:shoulder,Elbow:elbow,Wrist:wrist,Hip:hip,Knee:knee,Ankle:ankle})) {
        bind[side+key] = sub([x*sign,y,z],origin);
      }
    }
    const distance = (a,b)=>Math.hypot(...sub(a,b));
    const rig = {torso:Math.hypot(...neck),head:distance(neck,head),hip:hip[0],shoulder:shoulder[0],
      elbow:distance(shoulder,elbow),wrist:distance(elbow,wrist),knee:distance(hip,knee),
      ankle:distance(knee,ankle),sole:ankle[1]};
    rig.bind = motions(bind,()=>true,rig,true).transforms;
    return {rig,bind,xyz,triangles,bones,weights,radial:sub(index,wrist)};
  }

  // Decode the public editor rig only on first use. Browsing the gallery
  // does not build a mesh or evaluate the optional style references.
  let staticRig;
  function editableRig() {
    if (staticRig !== undefined) return staticRig;
    staticRig = null;
    if (!originals || typeof data[3]!=="string" || data[3].length!==1081840) return null;
    try {
      const bytes = decode(data[3]);
      if (bytes.length!==811380 || new DataView(bytes.buffer).getUint32(0)!==0x4c4d5231) return null;
      styleReferences();
      // Packaging pins SHA-256. Also detect accidental damage to any
      // section on synchronous, offline loads (including cached resources).
      const table = new Uint32Array(256);
      for (let i=0; i<256; i++) {
        let c = i;
        for (let j=0; j<8; j++) c = (c>>>1) ^ (c&1 ? 0xedb88320 : 0);
        table[i] = c;
      }
      let crc = -1;
      for (let i=0; i<bytes.length; i++) crc = table[(crc^bytes[i])&255] ^ (crc>>>8);
      if ((~crc>>>0)!==0x52d95c41) return null;
      staticRig = readEditableRig(bytes);
    } catch { return null; }
    return staticRig;
  }
  const legacyFigures = Object.freeze([...shapes.keys()]);
  const samFigures = Object.freeze(["sam",...legacyFigures]);
  const figures = () => editableRig() ? samFigures : legacyFigures;
  // A saved hairstyle can outlive the generic mannequin that wore it.
  function savedLook(looks,character) {
    if (!Array.isArray(looks) || typeof character !== "string" || !character) return;
    const name = character.normalize();
    const matches = looks.slice(0,256).filter(row => typeof row?.name === "string" && row.name.normalize() === name);
    if (matches.length !== 1) return;
    const {figure,hair} = matches[0];
    if (validHair(hair) && (figures().includes(figure) || figure==="female" || figure==="neutral")) return {figure,hair};
  }
  // Art_Miss includes the artist's hair. Leave the other OBJ boundaries
  // untouched and keep the pack order independent of the initial choice.
  const legacyFigure = originals ? "miss" : legacyFigures[0] || "female";
  const originalName = id => id==="sam" ? "SAM 造型" : "Art_"+id[0].toUpperCase()+id.slice(1);
  return {
    get editableSAM() { return Boolean(editableRig()); },
    get editableSAMInvalid() { return data[3]!==undefined && !editableRig(); },
    get figures() { return figures(); },
    get defaultFigure() { return editableRig() ? "sam" : legacyFigure; },
    get defaultHair() { return editableRig() || !originals ? "short" : "none"; },
    originals, originalName, hairStyles, samFaces, savedLook, reference, landmarks, fromPhoto, photoFrame, preparePhotoFrame,
    tilt, reach, demo, fit, camera, filmDiagonal, validFocal35, presets,
    prepare, prepareSurface, surfacePreview, surfaceFrame, visibleParts,
    render: (points, view) => prepare(points, view.hideInferred, view.figure, view.hair, view.headTurn, view.face)(view) };
})();
if (typeof module !== "undefined") module.exports = PoseModel;
