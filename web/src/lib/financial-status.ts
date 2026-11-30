/**
 * Validates a database minor-unit integer and checks whether it is exactly zero.
 * Financial values arrive as decimal integer strings; never coerce them through Number.
 */
export function isZeroMinorInteger(value: unknown): boolean {
  if (typeof value !== "string" || !/^-?\d+$/.test(value)) return false;

  try {
    return BigInt(value) === 0n;
  } catch {
    return false;
  }
}
