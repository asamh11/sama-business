import { test } from "node:test";
import assert from "node:assert/strict";
import { resolveBranchSelection } from "../src/lib/branch-selection.ts";

const branches = [{ id: "north" }, { id: "south" }];

test("preserves a valid branch selection", () => {
  assert.equal(resolveBranchSelection("south", branches), "south");
});

test("does not guess a branch in a multi-branch company", () => {
  assert.equal(resolveBranchSelection("", branches), "");
  assert.equal(resolveBranchSelection("removed", branches), "");
});

test("auto-selects only when a company has exactly one branch", () => {
  assert.equal(resolveBranchSelection("", [{ id: "only" }]), "only");
  assert.equal(resolveBranchSelection("removed", [{ id: "only" }]), "only");
});

test("clears selection when there are no branches", () => {
  assert.equal(resolveBranchSelection("old", []), "");
});
