-- 0046: keep dashboard financial totals as exact decimal strings.
-- Aggregate totals may exceed bigint even though every journal line is bigint.
begin;

create or replace function public.get_executive_dashboard(
  p_org uuid,
  p_stagnant_days integer default 30
)
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $function$
declare
  v_result jsonb;
begin
  if auth.uid() is null
     or not public.has_role(p_org, array['owner','admin','accountant','cashier','viewer']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_stagnant_days is null or p_stagnant_days < 1 or p_stagnant_days > 3650 then
    raise exception 'invalid stagnant day window' using errcode = '22023';
  end if;

  with ledger as (
    select jl.currency,
      coalesce(sum(case when a.type = 'revenue' then jl.credit - jl.debit else 0 end),0)::numeric as revenue,
      coalesce(sum(case when a.type = 'expense' then jl.debit - jl.credit else 0 end),0)::numeric as expense,
      coalesce(sum(jl.debit - jl.credit),0)::numeric as imbalance
    from public.journal_lines jl
    join public.accounts a on a.id = jl.account_id and a.org_id = jl.org_id
    where jl.org_id = p_org
    group by jl.currency
  ),
  cash as (
    select jl.currency, coalesce(sum(jl.debit - jl.credit),0)::numeric as amount
    from public.journal_lines jl
    join public.cashboxes cb on cb.account_id = jl.account_id and cb.org_id = jl.org_id
    where jl.org_id = p_org
    group by jl.currency
  ),
  receivables as (
    select ct.currency, coalesce(sum(ct.direction::numeric * ct.amount_minor),0)::numeric as amount
    from public.contact_transactions ct
    where ct.org_id = p_org and ct.account_side = 'receivable'
    group by ct.currency
  ),
  stock as (
    select p.currency,
      coalesce(round(sum(sm.qty_milli::numeric * sm.unit_cost_minor) / 1000),0)::numeric as amount
    from public.products p
    left join public.stock_movements sm
      on sm.org_id = p.org_id and sm.product_id = p.id
    where p.org_id = p_org and p.track_stock
    group by p.currency
  )
  select jsonb_build_object(
    'store_financials',
    coalesce(
      jsonb_agg(
        jsonb_build_object(
          'currency', oc.currency_code,
          'revenue', coalesce(l.revenue,0)::text,
          'expense', coalesce(l.expense,0)::text,
          'net_profit', (coalesce(l.revenue,0)-coalesce(l.expense,0))::text,
          'cash', coalesce(c.amount,0)::text,
          'inventory_value', coalesce(s.amount,0)::text,
          'receivables', coalesce(r.amount,0)::text,
          'imbalance', coalesce(l.imbalance,0)::text
        ) order by oc.is_default desc, oc.currency_code
      ),
      '[]'::jsonb
    ),
    'stagnant_draft_invoices',
    (select count(*) from public.invoices i
     where i.org_id = p_org and i.status = 'draft'
       and i.issue_date < current_date - p_stagnant_days)
  )
  into v_result
  from public.organization_currencies oc
  left join ledger l on l.currency = oc.currency_code
  left join cash c on c.currency = oc.currency_code
  left join receivables r on r.currency = oc.currency_code
  left join stock s on s.currency = oc.currency_code
  where oc.org_id = p_org and oc.enabled;

  return coalesce(v_result, jsonb_build_object('store_financials','[]'::jsonb,'stagnant_draft_invoices',0));
end;
$function$;

revoke all on function public.get_executive_dashboard(uuid,integer) from public,anon;
grant execute on function public.get_executive_dashboard(uuid,integer) to authenticated;

comment on function public.get_executive_dashboard(uuid,integer) is
  'Returns all monetary dashboard aggregates as exact decimal strings without narrowing numeric totals to bigint.';

commit;
