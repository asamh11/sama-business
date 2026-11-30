import { test } from "node:test";
import assert from "node:assert/strict";
import { createAuthSessionGate } from "../src/lib/auth-session-gate.ts";

test("initial session may apply before a newer auth event arrives", () => {
  const gate = createAuthSessionGate();
  assert.equal(gate.mayApplyInitialSession(), true);
  gate.dispose();
});

test("a newer auth event prevents a late initial session snapshot from overwriting it", () => {
  const gate = createAuthSessionGate();
  assert.equal(gate.registerAuthEvent(), true);
  assert.equal(gate.mayApplyInitialSession(), false);
  gate.dispose();
});

test("updates are rejected after the auth effect is disposed", () => {
  const gate = createAuthSessionGate();
  gate.dispose();
  assert.equal(gate.registerAuthEvent(), false);
  assert.equal(gate.mayApplyInitialSession(), false);
});
