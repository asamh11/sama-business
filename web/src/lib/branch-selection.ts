export type BranchOption = { id: string };

/**
 * Keep a valid user-selected branch. Auto-select only when exactly one branch
 * exists; never silently post to the first branch in a multi-branch company.
 */
export function resolveBranchSelection(
  currentBranchId: string,
  branches: readonly BranchOption[],
): string {
  if (currentBranchId && branches.some((branch) => branch.id === currentBranchId)) {
    return currentBranchId;
  }

  return branches.length === 1 ? branches[0].id : "";
}
