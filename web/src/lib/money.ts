export function parseMinor(input: string, decimals: number): bigint {
  if (!Number.isSafeInteger(decimals) || decimals < 0 || decimals > 18) {
    throw new Error("إعداد عدد الخانات العشرية للعملة غير صالح");
  }
  const raw = input.trim();
  if (!raw) return 0n;

  // تقبل الأرقام غير المجزأة أو فواصل الآلاف الصحيحة فقط؛ لا تعِد تفسير 1,2 على أنها 12.
  const validNumber = /^(?:\d+|\d{1,3}(?:,\d{3})+)(?:\.\d+)?$/;
  if (!validNumber.test(raw)) {
    throw new Error("أدخل مبلغاً موجباً صحيح التنسيق؛ استخدم الفاصلة للآلاف والنقطة للكسور");
  }

  const cleaned = raw.replace(/,/g, "");
  const [intPart, fracPart = ""] = cleaned.split(".");
  if (fracPart.length > decimals) {
    throw new Error(`الحد الأقصى للخانات العشرية لهذه العملة هو ${decimals}`);
  }
  return BigInt(intPart + fracPart.padEnd(decimals, "0"));
}

export function formatMinor(minor: bigint | number | string, decimals: number): string {
  if (!Number.isSafeInteger(decimals) || decimals < 0 || decimals > 18) {
    throw new Error("إعداد عدد الخانات العشرية للعملة غير صالح");
  }
  if (typeof minor === "number" && !Number.isSafeInteger(minor)) {
    throw new Error("قيمة مالية رقمية تجاوزت الدقة الآمنة؛ استخدم نصاً عشرياً دقيقاً أو BigInt");
  }
  const val = typeof minor === "bigint" ? minor : BigInt(minor || 0);
  const neg = val < 0n;
  const abs = (neg ? -val : val).toString();
  if (decimals <= 0) {
    return (neg ? "-" : "") + abs.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  }
  const padded = abs.padStart(decimals + 1, "0");
  const intPart = padded.slice(0, -decimals).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  const fracPart = padded.slice(-decimals);
  return `${neg ? "-" : ""}${intPart}.${fracPart}`;
}
