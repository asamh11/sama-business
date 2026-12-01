import { test } from "node:test";
import assert from "node:assert/strict";
import { roundDiv, computeLine, computeInvoice, weightedAvgCost, stockAfterIssue, parsePercentToBp, MAX_MINOR } from "../src/lib/invoice.ts";
import { formatMinor, parseMinor } from "../src/lib/money.ts";

const B = (n: number) => BigInt(n);

test("roundDiv rounds half away from zero, both signs", () => {
  assert.equal(roundDiv(B(5), B(2)), B(3));
  assert.equal(roundDiv(B(-5), B(2)), B(-3));
  assert.equal(roundDiv(B(4), B(3)), B(1));
  assert.equal(roundDiv(B(-4), B(3)), B(-1));
});

test("percentage input is parsed exactly without floating point", () => {
  assert.equal(parsePercentToBp("10"), 1000);
  assert.equal(parsePercentToBp("10.25"), 1025);
  assert.equal(parsePercentToBp("0.01"), 1);
  assert.equal(parsePercentToBp("100.00"), 10000);
  for (const invalid of ["100.01", "-1", "1.001", "1e2", "1,5", "NaN"]) {
    assert.throws(() => parsePercentToBp(invalid));
  }
});

test("line: qty x price, discount, tax are exact in minor units", () => {
  const result = computeLine({ qtyMilli: B(1500), unitMinor: B(1000), discountBp: 1000, taxBp: 500 });
  assert.deepEqual(result, { net: B(1500), discount: B(150), taxable: B(1350), tax: B(68), total: B(1418) });
});

test("invoice total equals the sum of rounded line totals", () => {
  const lines = [
    { qtyMilli: B(1000), unitMinor: B(333), taxBp: 500 },
    { qtyMilli: B(1000), unitMinor: B(333), taxBp: 500 },
    { qtyMilli: B(1000), unitMinor: B(333), taxBp: 500 },
  ];
  const invoice = computeInvoice(lines);
  assert.equal(invoice.total, invoice.lines.reduce((sum, line) => sum + line.total, B(0)));
  assert.equal(invoice.total, invoice.subtotal - invoice.discount + invoice.tax);
});

test("invalid inputs and values beyond database BIGINT are rejected", () => {
  assert.throws(() => computeLine({ qtyMilli: B(0), unitMinor: B(100) }), /quantity/);
  assert.throws(() => computeLine({ qtyMilli: B(1000), unitMinor: B(-1) }), /unit price/);
  assert.throws(() => computeLine({ qtyMilli: B(1000), unitMinor: B(100), discountBp: 10001 }), /discount/);
  assert.throws(() => computeLine({ qtyMilli: B(1000), unitMinor: B(100), taxBp: 1.5 }), /tax/);
  assert.throws(() => computeInvoice([]), /at least one/);
  assert.throws(() => computeLine({ qtyMilli: B(1000), unitMinor: MAX_MINOR + 1n }), /unit price/);
  assert.throws(() => computeInvoice([{ qtyMilli: B(1000), unitMinor: MAX_MINOR }, { qtyMilli: B(1000), unitMinor: 1n }]), /invoice subtotal/);
});

test("large amounts stay exact beyond 2^53 when inside BIGINT", () => {
  const big = BigInt("9007199254740993");
  const result = computeLine({ qtyMilli: B(1000), unitMinor: big });
  assert.equal(result.total, big);
});

test("weighted average cost and negative-stock guard", () => {
  assert.equal(weightedAvgCost(B(10000), B(100), B(10000), B(200)), B(150));
  assert.equal(stockAfterIssue(B(5000), B(2000)), B(3000));
  assert.throws(() => stockAfterIssue(B(1000), B(1001)), /insufficient/);
  assert.throws(() => stockAfterIssue(B(1000), B(0)), /issued quantity/);
  assert.throws(() => weightedAvgCost(B(10000), B(-1), B(1000), B(200)), /average unit cost/);
  assert.throws(() => weightedAvgCost(B(10000), B(100), B(0), B(200)), /incoming quantity/);
});

test("barcode quantity increments remain exact in milli units", () => {
  const quantity = parseMinor("9007199254740993.125", 3);
  const incremented = quantity + 1000n;
  assert.equal(incremented, 9007199254740994125n);
  assert.equal(formatMinor(incremented, 3), "9,007,199,254,740,994.125");
  assert.equal(formatMinor(parseMinor("0.2", 3) + 1000n, 3), "1.200");
});

test("money parser rejects malformed thousands separators and preserves large values", () => {
  assert.equal(parseMinor("1,234.56", 2), 123456n);
  assert.equal(parseMinor("9007199254740993", 0), 9007199254740993n);
  for (const invalid of ["1,2", "12,34", "1,,000", ",100", "100,", "1.2,3"]) {
    assert.throws(() => parseMinor(invalid, 2), undefined, `expected rejection for ${invalid}`);
  }
  assert.throws(() => parseMinor("1.234", 2), /الحد الأقصى/);
});
