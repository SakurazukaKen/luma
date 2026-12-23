// Feed only the verified public benchmark projections via stdin. Optional
// local adult rig is read into memory, never written or forwarded.
const fs = require("node:fs");
const crypto = require("node:crypto");
const assert = require("node:assert/strict");
if (process.env.LUMA_EVAL_RIG) {
  const bytes = fs.readFileSync(process.env.LUMA_EVAL_RIG);
  assert.equal(crypto.createHash("sha256").update(bytes).digest("hex"),
    "cb951a74f9d5518e2ba21c124033e6373ba6b9703a36c82683671898ba8d8ce9");
  const data = require("../../deploy/web/pose-female.js");
  require.cache[require.resolve("../../deploy/web/pose-female.js")].exports =
    [data[0], data[1], bytes.toString("base64")];
}
const model = require("../../deploy/web/pose-model.js");
if (process.env.LUMA_EVAL_RIG) assert(model.originals);
const figure = model.originals ? "lady" : "neutral";
function bind(p) {
  let fit;
  try { fit = model.fromPhoto(p); } catch (e) {
    if (p.guide) throw e;
    return null;
  }
  if (p.guide) {
    assert.equal(fit.guided, true);
    for (const [k,source] of Object.entries(fit.sources)) {
      if (/^(left|right)/.test(k) && source==="original") assert.equal(p.joints[k]?.visibility,"visible");
      assert.equal(fit.evidence[k].depth,"uncertain");
    }
  }
  const {width,height} = p;
  const framing = model.photoFrame(fit,p,figure,{width,height});
  const camera = model.camera({width,height,...framing.view});
  const pts = Object.entries(model.landmarks(fit.body,figure));
  const projected = Object.fromEntries(pts.map(([k,v]) => [k,camera.project(v)]));
  assert(Object.values(projected).flat().every(Number.isFinite));
  const focused = model.photoFrame(fit,p,figure,{width:240,height:280,focus:true});
  const {clip,photo} = focused;
  assert(clip.width>0 && clip.height>0 && photo.width>0 && photo.height>0);
  const pixels = model.render(fit.body,{...focused.view,width:240,height:280,figure,
    headTurn:fit.headTurn,background:"transparent"});
  assert(pixels.some((c,i)=>i%4===3 && c));
  return {projected, original:Object.values(fit.sources).filter(k=>k==="original").length};
}
const inputs = JSON.parse(fs.readFileSync(0,"utf8"));
process.stdout.write(JSON.stringify(inputs.map(p=>({legacy:bind({...p,guide:undefined}),hybrid:bind(p)}))));
