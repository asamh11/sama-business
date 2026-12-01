import { test } from "node:test";
import assert from "node:assert/strict";
import {
  cashboxesForBranchCurrency,
  resolveCashboxSelection,
} from "../src/lib/cashbox-selection.ts";

const cashboxes = [
  { id: "a-usd", branch_id: "north", currency: "USD" },
  { id: "b-usd", branch_id: "north", currency: "USD" },
  { id: "north-try", branch_id: "north", currency: "TRY" },
  { id: "shared-usd", branch_id: null, currency: "USD" },
  { id: "south-usd", branch_id: "south", currency: "USD" },
];

test("prefers boxes assigned to the selected branch over shared boxes", () => {
  assert.deepEqual(
    cashboxesForBranchCurrency(cashboxes, "north", "USD").map((box) => box.id),
    ["a-usd", "b-usd"],
  );
});

test("uses a shared box only when the selected branch has no matching-currency box", () => {
  assert.deepEqual(
    cashboxesForBranchCurrency(cashboxes, "south", "USD").map((box) => box.id),
    ["south-usd"],
  );
  assert.deepEqual(
    cashboxesForBranchCurrency(cashboxes, "south", "TRY").map((box) => box.id),
    [],
  );
});

test("does not choose between multiple eligible boxes without an explicit selection", () => {
  assert.equal(resolveCashboxSelection(cashboxes, "north", "USD"), "");
});

test("automatically selects the only eligible box", () => {
  assert.equal(resolveCashboxSelection(cashboxes, "south", "USD"), "south-usd");
});

test("preserves a valid selection and rejects a selection from another currency or branch", () => {
  assert.equal(resolveCashboxSelection(cashboxes, "north", "USD", "b-usd"), "b-usd");
  assert.equal(resolveCashboxSelection(cashboxes, "north", "USD", "south-usd"), "");
  assert.equal(resolveCashboxSelection(cashboxes, "north", "USD", "north-try"), "");
});

test("does not select a cashbox when the branch is not selected", () => {
  assert.deepEqual(cashboxesForBranchCurrency(cashboxes, "", "USD"), []);
  assert.equal(resolveCashboxSelection(cashboxes, "", "USD", "shared-usd"), "");
});
