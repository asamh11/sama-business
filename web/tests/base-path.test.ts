import { test } from "node:test";
import assert from "node:assert/strict";
import { basePathScope, normalizeBasePath, withBasePath } from "../src/lib/base-path.ts";

test("keeps root deployments unchanged", () => {
  assert.equal(normalizeBasePath(""), "");
  assert.equal(withBasePath("/icons/sama-icon.svg", ""), "/icons/sama-icon.svg");
  assert.equal(basePathScope(""), "/");
});

test("prefixes GitHub Pages project routes", () => {
  assert.equal(withBasePath("/icons/sama-icon.svg", "/sama-business"), "/sama-business/icons/sama-icon.svg");
  assert.equal(withBasePath("sw.js", "sama-business/"), "/sama-business/sw.js");
  assert.equal(basePathScope("/sama-business"), "/sama-business/");
});

test("does not duplicate an existing base path", () => {
  assert.equal(withBasePath("/sama-business/sw.js", "/sama-business"), "/sama-business/sw.js");
});
