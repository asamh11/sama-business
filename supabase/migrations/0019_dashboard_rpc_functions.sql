-- 0019: restore the dashboard RPC contract used by the web and mobile UI.
-- Read-only functions. No accounting records, balances, or business data are modified.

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
      coalesce(sum(round(coalesce(m.qty_milli,0)::numeric * p.cost_minor / 1000)),0)::numeric as amount
    from public.products p
    left join (
      select sm.org_id, sm.product_id, sum(sm.qty_milli)::numeric as qty_milli
      from public.stock_movements sm
      where sm.org_id = p_org
      group by sm.org_id, sm.product_id
    ) m on m.org_id = p.org_id and m.product_id = p.id
    where p.org_id = p_org and p.track_stock
    group by p.currency
  )
  select jsonb_build_object(
    'store_financials',
    coalesce(
      jsonb_agg(
        jsonb_build_object(
          'currency', oc.currency_code,
          'revenue', coalesce(l.revenue,0)::bigint::text,
          'expense', coalesce(l.expense,0)::bigint::text,
          'net_profit', (coalesce(l.revenue,0)-coalesce(l.expense,0))::bigint::text,
          'cash', coalesce(c.amount,0)::bigint::text,
          'inventory_value', coalesce(s.amount,0)::bigint::text,
          'receivables', coalesce(r.amount,0)::bigint::text,
          'imbalance', coalesce(l.imbalance,0)::bigint::text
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

create or replace function public.run_background_system_audit(p_org uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $function$
declare
  v_ledger_balanced boolean;
  v_currency_configured boolean;
  v_accounts_configured boolean;
  v_cashbox_configured boolean;
  v_stock_nonnegative boolean;
  v_score integer;
  v_checks jsonb;
begin
  if auth.uid() is null
     or not public.has_role(p_org, array['owner','admin','accountant','cashier','viewer']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  select not exists (
    select 1
    from public.journal_lines jl
    where jl.org_id = p_org
    group by jl.currency
    having sum(jl.debit) <> sum(jl.credit)
  ) into v_ledger_balanced;

  select exists (
    select 1
    from public.organizations o
    join public.organization_currencies oc
      on oc.org_id = o.id and oc.currency_code = o.default_currency
     and oc.enabled and oc.is_default
    where o.id = p_org
  ) into v_currency_configured;

  select exists (
    select 1 from public.org_settings s
    where s.org_id = p_org
      and s.receivable_account_id is not null
      and s.payable_account_id is not null
      and s.sales_account_id is not null
  ) into v_accounts_configured;

  select exists (
    select 1 from public.cashboxes cb where cb.org_id = p_org
  ) into v_cashbox_configured;

  select not exists (
    select 1
    from public.products p
    left join public.stock_movements sm
      on sm.org_id = p.org_id and sm.product_id = p.id
    where p.org_id = p_org and p.track_stock
    group by p.id
    having coalesce(sum(sm.qty_milli),0) < 0
  ) into v_stock_nonnegative;

  v_score :=
    (case when v_ledger_balanced then 20 else 0 end) +
    (case when v_currency_configured then 20 else 0 end) +
    (case when v_accounts_configured then 20 else 0 end) +
    (case when v_cashbox_configured then 20 else 0 end) +
    (case when v_stock_nonnegative then 20 else 0 end);

  v_checks := jsonb_build_array(
    jsonb_build_object('key','ledger_balanced','passed',v_ledger_balanced,'weight',20),
    jsonb_build_object('key','default_currency_enabled','passed',v_currency_configured,'weight',20),
    jsonb_build_object('key','control_accounts_configured','passed',v_accounts_configured,'weight',20),
    jsonb_build_object('key','cashbox_configured','passed',v_cashbox_configured,'weight',20),
    jsonb_build_object('key','stock_nonnegative','passed',v_stock_nonnegative,'weight',20)
  );

  return jsonb_build_object(
    'score', v_score,
    'overall_status', case when v_score = 100 then 'healthy'
                           when v_score >= 60 then 'needs_attention'
                           else 'critical' end,
    'checks', v_checks,
    'checked_at', statement_timestamp()
  );
end;
$function$;

revoke all on function public.get_executive_dashboard(uuid, integer) from public, anon;
grant execute on function public.get_executive_dashboard(uuid, integer) to authenticated;
revoke all on function public.run_background_system_audit(uuid) from public, anon;
grant execute on function public.run_background_system_audit(uuid) to authenticated;

comment on function public.get_executive_dashboard(uuid, integer) is
  'Read-only, organization-scoped multi-currency dashboard summary. Inventory is valued at current product cost.';
comment on function public.run_background_system_audit(uuid) is
  'Read-only organization health checks for ledger balance, default currency, control accounts, cashbox, and nonnegative stock.';
