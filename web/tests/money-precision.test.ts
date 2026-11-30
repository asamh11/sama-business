import { test } from "node:test";
import assert from "node:assert/strict";
import { formatMinor } from "../src/lib/money.ts";
import { trialBalance } from "../src/lib/reports.ts";

test("formats large financial amounts exactly from decimal text and BigInt", () => {
  const exact = "9007199254740993";
  const expected = "90,071,992,547,409.93";
  assert.equal(formatMinor(exact, 2), expected);
  assert.equal(formatMinor(BigInt(exact), 2), expected);
});

test("rejects unsafe JavaScript numbers before they can corrupt a displayed amount", () => {
  assert.throws(
    () => formatMinor(Number.MAX_SAFE_INTEGER + 1, 2),
    /الدقة الآمنة/
  );
});

test("rejects unsafe JavaScript numbers before ledger aggregation", () => {
  assert.throws(
    () => trialBalance(
      [{ id: "cash", code: "100", name: "Cash", type: "asset" }],
      [{ account_id: "cash", currency: "USD", debit: Number.MAX_SAFE_INTEGER + 1, credit: 0 }]
    ),
    /دقة Number الآمنة/
  );
});

test("rejects invalid currency decimal precision when formatting", () => {
  assert.throws(() => formatMinor("100", 19), /الخانات العشرية/);
});
