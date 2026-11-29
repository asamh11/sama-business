import { test } from "node:test";
import assert from "node:assert/strict";
import { buildCashboxTransfer } from "../src/lib/cashbox-transfer.ts";

const source = { id: "cash-a", branch_id: "branch-1", currency: "USD", account_id: "account-a" };
const destination = { id: "cash-b", branch_id: "branch-1", currency: "USD", account_id: "account-b" };

test("cashbox transfer is a balanced asset-to-asset movement", () => {
  const result = buildCashboxTransfer(source, destination, 12345n);
  assert.equal(result.branchId, "branch-1");
  assert.equal(result.currency, "USD");
  assert.deepEqual(result.lines, [
    { account_id: "account-b", currency: "USD", debit: "12345", credit: "0" },
    { account_id: "account-a", currency: "USD", debit: "0", credit: "12345" },
  ]);
  assert.equal(result.lines.some((line) => line.account_id === "revenue"), false);
});

test("rejects the same cashbox or same underlying ledger account", () => {
  assert.throws(() => buildCashboxTransfer(source, source, 1n));
  assert.throws(() => buildCashboxTransfer(source, { ...destination, account_id: source.account_id }, 1n));
});

test("rejects cross-branch and cross-currency transfers", () => {
  assert.throws(() => buildCashboxTransfer(source, { ...destination, branch_id: "branch-2" }, 1n));
  assert.throws(() => buildCashboxTransfer(source, { ...destination, currency: "EUR" }, 1n));
  assert.throws(() => buildCashboxTransfer({ ...source, branch_id: null }, { ...destination, branch_id: null }, 1n));
});

test("rejects zero or negative transfer amounts", () => {
  assert.throws(() => buildCashboxTransfer(source, destination, 0n));
  assert.throws(() => buildCashboxTransfer(source, destination, -1n));
});
