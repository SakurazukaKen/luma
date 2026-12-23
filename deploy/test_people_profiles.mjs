import assert from "node:assert/strict";
import { profileOptions } from "./web/people.js";

const profiles = [
  { id: "ABC1234", profile: { cn: "青", aliases: "Sky、蓝" } },
  { id: "DEF5678", profile: { cn: "青", aliases: "" } },
  { id: "ACE7654", profile: { cn: "白" } }
];
assert.deepEqual(profileOptions(profiles, " sky ", "ACE7654"), [
  { id: "ABC1234", label: "青 · ABC123 · Sky、蓝" },
  { id: "ACE7654", label: "白" }
]);
assert.equal(profileOptions(profiles, "青", "").length, 2);
assert.deepEqual(profileOptions(profiles, "没有", ""), []);
