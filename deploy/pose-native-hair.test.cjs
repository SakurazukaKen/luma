const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const {stylePair} = require("./pose-style-fixture.cjs");

// Run locally with LUMA_TEST_LMF2 set to the original standard.lumamesh.
// The fixture is synthetic. No photo, inference runtime or network is used.
const pack = process.env.LUMA_TEST_LMF2;
if (pack) require("./web/pose-female.js")[2] = fs.readFileSync(pack).toString("base64");
const model = require("./web/pose-model.js");
if (pack) assert.ok(model.originals);
const withOriginals = {skip:!model.originals};
const view = {width:720,height:960,dragging:true};

test("the main crown forms one high arc above the default Maid head",withOriginals,()=>{
  const {data,projection} = stylePair();
  const raw = model.prepareSurface(data,projection);
  const outline = (layer)=>{
    const pixels = layer.render(view);
    const edge = [];
    for (let x=335; x<=385; x++) {
      let y = 0;
      while (y<view.height && !pixels[4*(x+view.width*y)+3]) y++;
      edge.push(y);
    }
    return edge;
  };
  const bald = Math.min(...outline(raw.style("none")));
  for (const name of ["short","long","waves","crop","twin","pony","lowPony"]) {
    const top = outline(raw.style(name));
    assert.ok(bald-Math.min(...top)>=12,"raised crown for "+name);
    assert.ok(top.every((y,i)=>!i || Math.abs(y-top[i-1])<=2),"continuous outline for "+name);
  }
  raw.clear();
});

test("short locks break into distinct tips without breaking up the light across the part",withOriginals,()=>{
  const {data,projection} = stylePair();
  const raw = model.prepareSurface(data,projection);
  const pixels = raw.style("short").render(view);
  const at = (x,y)=>4*(y*view.width+x);
  // The roots should still read as one rounded volume in the white shader.
  const top = Math.floor(pixels.findIndex(v=>v>0)/(4*view.width));
  let breaks = 0;
  for (let y=top+3; y<top+10; y++) for (let x=349; x<371; x++) {
    const j = at(x,y);
    assert.ok(pixels[j+3]);
    if (Math.abs(pixels[j]-pixels[j+4])>14) breaks++;
  }
  assert.ok(breaks<4,"no repeated grooves in the crown");
  // Below the crown and above the eyebrows the overlaid blades must
  // remain legible. Check both halves, not just the central parting.
  for (const left of [338,363]) {
    let textured = 0;
    for (let y=135; y<146; y++) {
      let contrast = 0;
      for (let x=left; x<left+19; x++) {
        const j = at(x,y);
        if (Math.abs(pixels[j]-pixels[j+4])>10) contrast++;
      }
      if (contrast>=2) textured++;
    }
    assert.ok(textured>=6,"visible overlap in the fringe at "+left);
  }
  // Negative space separates the two sides, face and finer ends below
  // the ears. A single torn pixel does not count as a tapered lock.
  let divided = 0;
  for (let y=186; y<241; y++) {
    let spans = 0;
    for (let x=270; x<450; x++) {
      const j = at(x,y);
      if (!pixels[j-1] && pixels[j+3]) spans++;
    }
    if (spans>=5) divided++;
  }
  assert.ok(divided>=4,"separate side locks");
  raw.clear();
});

test("the outer fringe separates from the lower blades in both profiles",withOriginals,()=>{
  const {data,projection} = stylePair();
  const raw = model.prepareSurface(data,projection);
  for (const side of [-1,1]) {
    const camera = {...view,yaw:side*Math.PI/2};
    const bare = raw.style("none").render(camera);
    const hair = raw.style("short").render(camera);
    // Look inward from the edge to the bare forehead, above the brows.
    // A painted streak on a single solid sheet cannot create an air gap.
    let separated = 0;
    for (let y=141; y<163; y++) {
      let inside = false, sheets = 0;
      for (let x=86; x>=0; x--) {
        const alpha = 4*(y*view.width+360-side*x)+3;
        if (bare[alpha]) break;
        if (!inside && hair[alpha]) sheets++;
        inside = hair[alpha]>0;
      }
      if (sheets>=2) separated++;
    }
    assert.ok(separated>=8,"separate upper layer in profile "+side);
  }
  raw.clear();
});

test("the swept fringe stays clear of Lady's pupils through a three-quarter turn",withOriginals,()=>{
  const {data,projection} = stylePair();
  const raw = model.prepareSurface(data,projection);
  for (const angle of [-48,-42,0,35,42,48]) {
    const orbit = {...view,yaw:angle*Math.PI/180};
    const bare = raw.style("none","lady").render(orbit);
    const cut = raw.style("short","lady").render(orbit);
    // Keep most of the visible dark pupil ink. A thin tip may fall
    // across an eye as the view turns.
    let count = 0, kept = 0;
    for (let j=4*view.width*140; j<4*view.width*245; j+=4) {
      if (bare[j+3] && bare[j]<55) {
        count++;
        if (cut[j]===bare[j]) kept++;
      }
    }
    assert.ok(count>4);
    assert.ok(kept>=count*.6,"visible pupils at "+angle);
  }
  raw.clear();
});

test("the ear-length cut leaves both ears visible in profile and a high bun clears the crown",withOriginals,()=>{
  const {data,projection} = stylePair();
  const raw = model.prepareSurface(data,projection);
  for (const yaw of [Math.PI/2,-Math.PI/2]) {
    const side = {...view,yaw};
    const bare = raw.style("none").render(side);
    const cut = raw.style("crop").render(side);
    let uncovered = 0;
    for (let y=180; y<204; y++) for (let x=348; x<372; x++) {
      const j = 4*(y*view.width+x);
      if (bare[j+3] && cut[j]===bare[j]) uncovered++;
    }
    assert.ok(uncovered>220,"expose the original ear at "+yaw);
  }
  const top = hair=>Math.floor(raw.style(hair).render(view).findIndex(v=>v>0)/(4*view.width));
  assert.ok(top("bun")+8<top("short"));
  raw.clear();
});

test("both twin tails turn back into separate tapered ends below the shoulders",withOriginals,()=>{
  const {data,projection} = stylePair();
  // Bring the head forward so both knots are ahead of the shoulder
  // line. The unshifted fixture exercises the opposite route below.
  const xyz = Buffer.from(data.vertices,"base64"), forward = .028;
  for (let i=0; i<5681; i++) {
    const j = 12*i+8;
    xyz.writeFloatLE(xyz.readFloatLE(j)-forward,j);
  }
  data.vertices = xyz.toString("base64");
  const nose = projection.guide.nose;
  nose[1] = .5+(nose[1]-.5)*nose[2]/(nose[2]-forward);
  nose[2] -= forward;
  const raw = model.prepareSurface(data,projection);
  const bare = raw.style("none").render(view);
  const pair = raw.style("twin").render(view);
  for (const side of [-1,1]) {
    // Follow the visible fall on either side of the chest. An arm or
    // the same bare torso behind a gap does not count as another lock.
    let length = 0, split = 0;
    for (let y=297; y<410; y++) {
      let strands = 0, width = 0, gap = 3;
      for (let dx=24; dx<=132; dx++) {
        const j = 4*(y*view.width+360+side*dx);
        if (!pair[j+3] || (bare[j+3] && pair[j]===bare[j])) {
          gap++;
          continue;
        }
        if (gap>=3) strands++;
        width++;
        gap = 0;
      }
      if (width>=5) length++;
      if (strands>=2 && width>=5) split++;
    }
    assert.ok(length>=48,"visible below shoulder on side "+side);
    assert.ok(split>=16,"open curl on side "+side);
  }
  raw.clear();
});

test("the twin tail gathers remain readable across both halves of the back of the head",withOriginals,()=>{
  const {data,projection} = stylePair();
  const raw = model.prepareSurface(data,projection);
  const hair = raw.style("twin").render({...view,yaw:Math.PI});
  const crown = Math.floor(hair.findIndex(x=>x>0)/(4*view.width));
  const height = 190-crown;
  for (const side of [-1,1]) {
    let gathered = 0;
    // Follow the crown down to the ears. Count actual light/dark
    // reversals. The same ridge can span more pixels on a larger head.
    for (let n=0; n<15; n++) {
      const dx = Math.round((.12+.014*n)*height);
      let changes = 0, direction = 1, peak = 255;
      for (let y=crown+Math.round(.24*height); y<190; y++) {
        const j = 4*(y*view.width+view.width/2+side*dx);
        assert.ok(hair[j+3]);
        const rise = direction*(hair[j]-peak);
        if (rise<0) peak = hair[j];
        if (rise>=11) {
          changes++;
          peak = hair[j];
          direction = -direction;
        }
      }
      if (changes>=6) gathered++;
    }
    assert.ok(gathered>=8,"visible swept ridges on side "+side);
  }
  raw.clear();
});

test("a raised upper back cannot cut through the falling lengths",withOriginals,()=>{
  const {data,projection} = stylePair();
  // Move the fixture's ellipsoid up and back without changing any of
  // the guide landmarks. A fixed standoff at the ribs misses this bulge.
  const xyz = Buffer.from(data.vertices,"base64"), faces = Buffer.from(data.faces,"base64");
  for (let i=5900; i<6200; i++) {
    const y = xyz.readFloatLE(12*i+4);
    const rise = Math.min(1,Math.max(0,(-y-.064)/.08));
    xyz.writeFloatLE(y-.015*rise,12*i+4);
    xyz.writeFloatLE(xyz.readFloatLE(12*i+8)+.049*rise,12*i+8);
  }
  // A neutral screen in the middle of the ellipsoid keeps the front
  // locks from showing through gaps when its back faces are removed.
  const corners = [[-.1,-.2],[.1,-.2],[-.1,-.047],[.1,-.047]];
  for (const [i,[x,y]] of corners.entries()) {
    xyz.writeFloatLE(x,12*(18000+i));
    xyz.writeFloatLE(y,12*(18000+i)+4);
  }
  data.vertices = xyz.toString("base64");
  const full = model.prepareSurface(data,projection);
  // Both fits receive identical positions. Fill unused triangle slots
  // with duplicates on a distant arm, outside the test region.
  const screen = [[18000,18001,18002],[18001,18002,18003]];
  for (let i=0; i<faces.length; i+=6) {
    const a = faces.readUInt16LE(i);
    if (a<5900 || a>=6200) continue;
    const triangle = screen.pop() || [9000,9001,9020];
    triangle.forEach((v,k)=>faces.writeUInt16LE(v,i+2*k));
  }
  const open = model.prepareSurface({...data,faces:faces.toString("base64")},projection);
  const back = {...view,yaw:Math.PI};
  const torso = full.style("none").render(back), bare = open.style("none").render(back);
  // The bulge also moves the orbit centre in depth. Check the screen
  // really covers the top row before using it to isolate back hair.
  for (let x=270; x<450; x++) assert.ok(bare[4*(251*view.width+x)+3],"backing screen");
  for (const hair of ["long","waves","pony","twin","lowPony"]) {
    const actual = full.style(hair).render(back), expected = open.style(hair).render(back);
    const span = hair==="twin" ? 90 : 30;
    let overlap = 0, cut = 0;
    for (let y=251; y<311; y++) for (let x=360-span; x<360+span; x++) {
      const j = (y*view.width+x)*4;
      if (!torso[j+3] || !expected[j+3] || (bare[j+3] && bare[j]===expected[j])) continue;
      overlap++;
      if (actual[j]!==expected[j]) cut++;
    }
    assert.ok(overlap>400,"retain long hair behind the shoulders for "+hair);
    assert.equal(cut,0,"uninterrupted hair on the back for "+hair);
  }
  full.clear();
  open.clear();
});

test("each single ponytail connects to its tie and splits below the shoulders",withOriginals,()=>{
  const {data,projection} = stylePair();
  const raw = model.prepareSurface(data,projection);
  for (const [hair,tie] of [["pony",137],["lowPony",205]]) {
    const layer = raw.style(hair);
    for (const side of [-1,1]) {
      const pixels = layer.render({...view,yaw:side*Math.PI/2});
      const covered = (dx,y)=>pixels[4*(y*view.width+view.width/2+side*dx)+3]!==0;
      // The bridge between the head and the fall is above or below
      // the ear, depending on the tie. It cannot have an open column.
      for (let dx=61; dx<=81; dx++) {
        let y = tie-12;
        while (y<=tie+12 && !covered(dx,y)) y++;
        assert.ok(y<=tie+12,hair+" attached on side "+side);
      }
      // Beyond the torso of this fixture, look for gaps between
      // the falling locks. Ignore isolated subpixel tips.
      let open = 0;
      for (let y=252; y<356; y++) {
        let locks = 0, width = 0, gap = 3;
        for (let dx=56; dx<=160; dx++) {
          if (!covered(dx,y)) {
            gap++;
            continue;
          }
          if (gap>=3) width = 0;
          if (++width===2) locks++;
          gap = 0;
        }
        if (locks>=3) open++;
      }
      assert.ok(open>=12,hair+" separated tips on side "+side);
    }
  }
  raw.clear();
});
