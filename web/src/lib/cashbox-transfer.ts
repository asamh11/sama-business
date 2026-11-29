export type TransferCashbox = {
  id: string;
  branch_id: string | null;
  currency: string;
  account_id: string;
};

export type CashboxTransferLine = {
  account_id: string;
  currency: string;
  debit: string;
  credit: string;
};

export function buildCashboxTransfer(
  source: TransferCashbox,
  destination: TransferCashbox,
  amountMinor: bigint,
): { branchId: string; currency: string; lines: [CashboxTransferLine, CashboxTransferLine] } {
  if (source.id === destination.id) throw new Error("اختر صندوقين مختلفين");
  if (!source.branch_id || source.branch_id !== destination.branch_id) {
    throw new Error("التحويل متاح حالياً بين صناديق الفرع نفسه فقط");
  }
  if (source.currency !== destination.currency) {
    throw new Error("لا يمكن تحويل مبلغ بين عملتين مختلفتين كتحويل نقدي مباشر");
  }
  if (source.account_id === destination.account_id) {
    throw new Error("الصندوقان مرتبطان بالحساب المحاسبي نفسه؛ اختر حسابين مستقلين");
  }
  if (amountMinor <= 0n) throw new Error("مبلغ التحويل يجب أن يكون أكبر من صفر");

  return {
    branchId: source.branch_id,
    currency: source.currency,
    lines: [
      { account_id: destination.account_id, currency: source.currency, debit: amountMinor.toString(), credit: "0" },
      { account_id: source.account_id, currency: source.currency, debit: "0", credit: amountMinor.toString() },
    ],
  };
}
