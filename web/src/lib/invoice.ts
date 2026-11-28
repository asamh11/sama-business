// منطق الفواتير والمخزون: دوال نقية، المبالغ bigint بالوحدات الصغرى والكميات بالألف.
// سياسة التقريب موحدة: نصف بعيداً عن الصفر. حدود المخرجات تطابق PostgreSQL BIGINT.
export type InvoiceLineInput = {
  qtyMilli: bigint;
  unitMinor: bigint;
  discountBp?: number;
  taxBp?: number;
};
export type InvoiceLineResult = { net: bigint; discount: bigint; taxable: bigint; tax: bigint; total: bigint };

const ZERO = 0n;
export const MAX_MINOR = (1n << 63n) - 1n;

function assertNonNegativeBigInt(value: bigint, name: string, allowZero = true): void {
  if (typeof value !== "bigint" || value < ZERO || (!allowZero && value === ZERO) || value > MAX_MINOR) {
    throw new Error(`${name} is outside the supported range`);
  }
}

export function roundDiv(n: bigint, d: bigint): bigint {
  if (d === ZERO) throw new Error("division by zero");
  const negative = (n < ZERO) !== (d < ZERO);
  const numerator = n < ZERO ? -n : n;
  const denominator = d < ZERO ? -d : d;
  const quotient = (numerator * 2n + denominator) / (denominator * 2n);
  return negative ? -quotient : quotient;
}

/** Parse percentage text directly to basis points; never route financial input through float. */
export function parsePercentToBp(input: string): number {
  const raw = input.trim() || "0";
  const match = /^(\d+)(?:\.(\d{1,2}))?$/.exec(raw);
  if (!match) throw new Error("النسبة يجب أن تكون رقماً حتى منزلتين عشريتين");
  const whole = BigInt(match[1] ?? "0");
  const fraction = BigInt((match[2] ?? "").padEnd(2, "0") || "0");
  const basisPoints = whole * 100n + fraction;
  if (basisPoints > 10000n) throw new Error("النسبة بين 0 و 100");
  return Number(basisPoints);
}

function checkBp(value: number | undefined, name: string): bigint {
  const points = value ?? 0;
  if (!Number.isSafeInteger(points) || points < 0 || points > 10000) {
    throw new Error(`${name} must be an integer between 0 and 10000`);
  }
  return BigInt(points);
}

export function computeLine(line: InvoiceLineInput): InvoiceLineResult {
  assertNonNegativeBigInt(line.qtyMilli, "quantity", false);
  assertNonNegativeBigInt(line.unitMinor, "unit price");
  const net = roundDiv(line.qtyMilli * line.unitMinor, 1000n);
  assertNonNegativeBigInt(net, "line net");
  const discount = roundDiv(net * checkBp(line.discountBp, "discount"), 10000n);
  assertNonNegativeBigInt(discount, "discount");
  const taxable = net - discount;
  const tax = roundDiv(taxable * checkBp(line.taxBp, "tax"), 10000n);
  const total = taxable + tax;
  assertNonNegativeBigInt(total, "line total");
  return { net, discount, taxable, tax, total };
}

/** Sum rounded line results so preview, saved invoice and posted journal use identical amounts. */
export function computeInvoice(lines: InvoiceLineInput[]) {
  if (lines.length === 0) throw new Error("invoice needs at least one line");
  const results = lines.map(computeLine);
  const sum = (key: keyof InvoiceLineResult) => results.reduce((total, line) => total + line[key], ZERO);
  const subtotal = sum("net");
  const discount = sum("discount");
  const tax = sum("tax");
  const total = sum("total");
  assertNonNegativeBigInt(subtotal, "invoice subtotal");
  assertNonNegativeBigInt(discount, "invoice discount");
  assertNonNegativeBigInt(tax, "invoice tax");
  assertNonNegativeBigInt(total, "invoice total");
  return { lines: results, subtotal, discount, tax, total };
}

/** Weighted average cost, with all quantities and unit costs in their documented minor units. */
export function weightedAvgCost(onHandMilli: bigint, avgMinor: bigint, incomingMilli: bigint, incomingCostMinor: bigint): bigint {
  assertNonNegativeBigInt(onHandMilli, "on-hand quantity");
  assertNonNegativeBigInt(avgMinor, "average unit cost");
  assertNonNegativeBigInt(incomingMilli, "incoming quantity", false);
  assertNonNegativeBigInt(incomingCostMinor, "incoming unit cost");
  const totalQty = onHandMilli + incomingMilli;
  assertNonNegativeBigInt(totalQty, "total quantity", false);
  const totalValue = onHandMilli * avgMinor + incomingMilli * incomingCostMinor;
  return roundDiv(totalValue, totalQty);
}

/** Issue stock only when sufficient quantity exists; negative stock is never silently created. */
export function stockAfterIssue(onHandMilli: bigint, issuedMilli: bigint): bigint {
  assertNonNegativeBigInt(onHandMilli, "on-hand quantity");
  assertNonNegativeBigInt(issuedMilli, "issued quantity", false);
  if (issuedMilli > onHandMilli) throw new Error("insufficient stock");
  return onHandMilli - issuedMilli;
}
