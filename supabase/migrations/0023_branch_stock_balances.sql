-- 0023: branch-aware inventory balances.
-- Keep the legacy all-branch v_stock_on_hand view unchanged for existing callers.
begin;

create or replace view public.v_stock_on_hand_by_branch
with (security_invoker = true) as
  select
    org_id,
    branch_id,
    product_id,
    sum(qty_milli)::text as qty_milli
  from public.stock_movements
  group by org_id, branch_id, product_id;

revoke all on public.v_stock_on_hand_by_branch from public, anon;
grant select on public.v_stock_on_hand_by_branch to authenticated;

comment on view public.v_stock_on_hand_by_branch is
  'Authoritative stock quantity per organization, branch (including legacy unassigned NULL), and product.';

commit;
