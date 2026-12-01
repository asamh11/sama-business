export type CashboxOption = {
  id: string;
  name?: string;
  branch_id: string | null;
  currency: string;
};

/** Prefer boxes assigned to the selected branch; use shared boxes only as a fallback. */
export function cashboxesForBranch(cashboxes: readonly CashboxOption[], branchId: string): CashboxOption[] {
  if (!branchId) return [];
  return cashboxes.filter((cashbox) => cashbox.branch_id === branchId || cashbox.branch_id === null);
}

/** Return only boxes that can settle this branch/currency, preferring branch-specific boxes. */
export function cashboxesForBranchCurrency(
  cashboxes: readonly CashboxOption[],
  branchId: string,
  currency: string,
): CashboxOption[] {
  if (!branchId || !currency) return [];
  const matching = cashboxes.filter((cashbox) =>
    cashbox.currency.toUpperCase() === currency.toUpperCase()
    && (cashbox.branch_id === branchId || cashbox.branch_id === null)
  );
  const branchSpecific = matching.filter((cashbox) => cashbox.branch_id === branchId);
  return branchSpecific.length > 0 ? branchSpecific : matching.filter((cashbox) => cashbox.branch_id === null);
}

/** Never guess when more than one eligible cashbox exists. */
export function resolveCashboxSelection(
  cashboxes: readonly CashboxOption[],
  branchId: string,
  currency: string,
  selectedId = "",
): string {
  const eligible = cashboxesForBranchCurrency(cashboxes, branchId, currency);
  if (selectedId && eligible.some((cashbox) => cashbox.id === selectedId)) return selectedId;
  return eligible.length === 1 ? eligible[0].id : "";
}
