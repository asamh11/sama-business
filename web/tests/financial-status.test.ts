import { test } from "node:test";
import assert from "node:assert/strict";
import { isZeroMinorInteger } from "../src/lib/financial-status.ts";

test("accepts exact zero values returned by PostgreSQL", () => {
  assert.equal(isZeroMinorInteger("0"), true);
  assert.equal(isZeroMinorInteger("-0"), true);
  assert.equal(isZeroMinorInteger("000"), true);
});

test("rejects non-zero and malformed values", () => {
  for (const value of ["1", "-1", "0.00", "1e3", "", " 0", "0 ", "\\d", null, undefined, 0]) {
    assert.equal(isZeroMinorInteger(value), false, String(value));
  }
});
