const test = require("node:test");
const assert = require("node:assert/strict");
const {createHash} = require("node:crypto");
const {spawnSync} = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

// This test uses only the three pinned public assets. No model inference.
const assets = process.env.LUMA_TEST_MHR_DIR;
const build = (root,out) => spawnSync(process.env.LUMA_TEST_PYTHON || "python3",
  ["-IB",path.join(__dirname,"build_editable_mhr.py"),root,out],{encoding:"utf8"});
const digest = bytes => createHash("sha256").update(bytes).digest("hex");

test("the editable rig carries the original MHR LOD 1 face stream and neutral mesh",{skip:!assets},t=>{
  const dir = fs.mkdtempSync(path.join(os.tmpdir(),"luma-rig-"));
  t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
  const out = path.join(dir,"rig");
  const result = build(assets,out);
  assert.equal(result.status,0,result.stderr);
  const rig = fs.readFileSync(out);
  assert.equal(rig.subarray(0,4).toString(),"LMR1");
  assert.equal(rig.length,811380);
  const start = 4+7*3*4, faces = start+18439*12;
  assert.equal(digest(rig.subarray(faces,faces+36874*6)),
    "f2ac1f031a34dc4fd475b5d735904a65c2cd1b76a37c77ff2c44cb77597a5c36");
  assert.equal(digest(rig.subarray(start,faces)), "2b16a5d065c9dd8aeaf648d068a1ee2721c0068a6a0f97602be68a83a560e254");
});

test("the builder rejects a changed license before opening the model archives",{skip:!assets},t=>{
  const dir = fs.mkdtempSync(path.join(os.tmpdir(),"luma-rig-"));
  t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
  fs.writeFileSync(path.join(dir,"LICENSE.txt"),Buffer.alloc(11358));
  const out = path.join(dir,"rig");
  const result = build(dir,out);
  assert.notEqual(result.status,0);
  assert.match(result.stderr,/LICENSE\.txt/);
  assert.equal(fs.existsSync(out),false);
});
