// Exercise the optional editor using its two real, local geometry files
// when supplied. Asset-free jobs exercise UI behavior with a plain test
// mannequin behind the same public renderer interface, never image quality.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

const resource = process.env.LUMA_TEST_EDITABLE_SAM;
const read = path => fs.readFileSync(path).toString("base64");
function editableEditor(context,script,invalid=false) {
  if (resource) {
    if (script === "pose-female.js") {
      const data = vm.runInContext("PoseFemale",context);
      data[2] = read(process.env.LUMA_TEST_LMF2);
      data[3] = invalid ? "AA==" : read(resource);
    }
    if (script === "pose-model.js") {
      const model = vm.runInContext("PoseModel",context);
      assert.equal(invalid ? model.editableSAMInvalid : model.editableSAM,true);
    }
    return;
  }
  if (script !== "pose-model.js") return;
  const model = vm.runInContext("PoseModel",context);
  const {originalName,prepare,landmarks,preparePhotoFrame} = model;
  const figure = id => id === "sam" ? "neutral" : id;
  const options = {editableSAM:!invalid,editableSAMInvalid:invalid,originals:true,figures:["sam",...model.figures],
    samFaces:{maid:"Maid",lady:"Lady",girl:"Girl"},
    hairStyles:{none:"无发",crop:"露耳短发",short:"及肩短发",long:"长直发",waves:"长波浪",
      pony:"高马尾",twin:"双马尾",lowPony:"低马尾",bun:"高盘发",doubleBun:"双丸子"},
    defaultFigure:"sam",defaultHair:"short",originalName:id=>id==="sam"?"SAM 造型":originalName(id),
    prepare:(body,sources,id,...args)=>prepare(body,sources,figure(id),...args),
    landmarks:(body,id)=>landmarks(body,figure(id)),
    preparePhotoFrame(...args) {
      const camera = preparePhotoFrame(...args);
      return (id,frame)=>camera(figure(id),frame);
    }};
  for (const [key,value] of Object.entries(options)) Object.defineProperty(model,key,{value,configurable:true,writable:true});
}
module.exports = {editableEditor};
