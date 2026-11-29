-- 0021: branch-aware moving weighted-average inventory costing.
-- Additive function replacement only. Historical stock movements and journal entries remain immutable.
begin;

create or replace function public.post_sales_invoice(p_invoice uuid, p_key text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_inv invoices%rowtype; v_set org_settings%rowtype;
  v_taxable bigint; v_tax bigint; v_cogs bigint; v_total bigint;
  v_count int; v_lines jsonb; v_entry uuid; r record;
begin
  select * into v_inv from invoices where id = p_invoice for update;
  -- "غير موجود" و"ممنوع" برسالة واحدة كي لا يُكشف وجود فواتير شركات أخرى.
  if not found or not has_role(v_inv.org_id, array['owner','admin','accountant','cashier']::member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if v_inv.status = 'posted' and v_inv.journal_entry_id is not null then
    return v_inv.journal_entry_id;  -- إعادة محاولة آمنة
  end if;
  if v_inv.kind <> 'sales' then
    raise exception 'not a sales invoice' using errcode = '22023';
  end if;
  if v_inv.status <> 'draft' then
    raise exception 'invoice is not a draft' using errcode = '55000';
  end if;

  select * into v_set from org_settings where org_id = v_inv.org_id;
  if not found or v_set.receivable_account_id is null or v_set.sales_account_id is null then
    raise exception 'sales accounts are not configured' using errcode = '22023';
  end if;

  -- أقفل صفوف المنتجات بترتيب ثابت لمنع سباق صرف المخزون.
  perform 1 from products p
    where p.org_id = v_inv.org_id
      and p.id in (select product_id from invoice_lines where invoice_id = p_invoice)
    order by p.id for update;

  -- Moving weighted-average cost is calculated per product and branch.
  -- Product rows are already locked above, serializing concurrent postings for each product.
  v_cogs := 0;
  for r in
    select il.product_id, sum(il.qty_milli)::numeric as q, p.track_stock,
           coalesce(costs.onhand, 0)::numeric as onhand,
           coalesce(round(costs.weighted_value / nullif(costs.onhand, 0))::bigint, p.cost_minor) as average_cost_minor
    from invoice_lines il
    join products p on p.id = il.product_id and p.org_id = il.org_id
    left join lateral (
      select sum(sm.qty_milli)::numeric as onhand,
             sum(sm.qty_milli::numeric * sm.unit_cost_minor)::numeric as weighted_value
      from stock_movements sm
      where sm.org_id = il.org_id
        and sm.product_id = il.product_id
        and sm.branch_id is not distinct from v_inv.branch_id
    ) costs on true
    where il.invoice_id = p_invoice
    group by il.product_id, il.org_id, p.track_stock, p.cost_minor, costs.onhand, costs.weighted_value
  loop
    if r.track_stock and r.q > r.onhand then
      raise exception 'insufficient stock' using errcode = '23514';
    end if;
    if r.track_stock and r.average_cost_minor < 0 then
      raise exception 'inventory carrying value is negative; review stock history before selling' using errcode = '23514';
    end if;
    if r.track_stock then
      v_cogs := v_cogs + round(r.q * r.average_cost_minor / 1000)::bigint;
    end if;
  end loop;

  -- نفس تقريب invoice.ts: نصف بعيداً عن الصفر (round على numeric).
  with l as (
    select il.qty_milli, il.discount_bp, il.tax_bp,
           round(il.qty_milli::numeric * il.unit_minor / 1000) as net
    from invoice_lines il
    join products p on p.id = il.product_id and p.org_id = il.org_id
    where il.invoice_id = p_invoice
  ), m as (
    select *, net - round(net * discount_bp / 10000.0) as taxable from l
  )
  select count(*), coalesce(sum(taxable), 0)::bigint,
         coalesce(sum(round(taxable * tax_bp / 10000.0)), 0)::bigint
  into v_count, v_taxable, v_tax from m;

  if v_count = 0 then raise exception 'invoice has no lines' using errcode = '22023'; end if;
  v_total := v_taxable + v_tax;
  if v_total <= 0 then raise exception 'invoice total must be positive' using errcode = '22023'; end if;

  v_lines := jsonb_build_array(jsonb_build_object('account_id', v_set.receivable_account_id,
    'currency', v_inv.currency, 'debit', v_total, 'credit', 0));
  if v_taxable > 0 then
    v_lines := v_lines || jsonb_build_object('account_id', v_set.sales_account_id,
      'currency', v_inv.currency, 'debit', 0, 'credit', v_taxable);
  end if;
  if v_tax > 0 then
    if v_set.tax_account_id is null then
      raise exception 'tax account is not configured' using errcode = '22023';
    end if;
    v_lines := v_lines || jsonb_build_object('account_id', v_set.tax_account_id,
      'currency', v_inv.currency, 'debit', 0, 'credit', v_tax);
  end if;
  if v_cogs > 0 then
    if v_set.cogs_account_id is null or v_set.inventory_account_id is null then
      raise exception 'inventory accounts are not configured' using errcode = '22023';
    end if;
    v_lines := v_lines
      || jsonb_build_object('account_id', v_set.cogs_account_id, 'currency', v_inv.currency, 'debit', v_cogs, 'credit', 0)
      || jsonb_build_object('account_id', v_set.inventory_account_id, 'currency', v_inv.currency, 'debit', 0, 'credit', v_cogs);
  end if;

  v_entry := post_journal_entry(v_inv.org_id, v_inv.branch_id, v_inv.issue_date,
                                'Sales invoice ' || v_inv.number, p_key, v_lines);

  insert into stock_movements(org_id, product_id, branch_id, qty_milli, unit_cost_minor, invoice_id, created_by)
    select il.org_id, il.product_id, v_inv.branch_id, -sum(il.qty_milli),
           coalesce(round(costs.weighted_value / nullif(costs.onhand, 0))::bigint, p.cost_minor),
           p_invoice, auth.uid()
    from invoice_lines il
    join products p on p.id = il.product_id and p.org_id = il.org_id
    left join lateral (
      select sum(sm.qty_milli)::numeric as onhand,
             sum(sm.qty_milli::numeric * sm.unit_cost_minor)::numeric as weighted_value
      from stock_movements sm
      where sm.org_id = il.org_id
        and sm.product_id = il.product_id
        and sm.branch_id is not distinct from v_inv.branch_id
    ) costs on true
    where il.invoice_id = p_invoice and p.track_stock
    group by il.org_id, il.product_id, p.cost_minor, costs.onhand, costs.weighted_value;

  update invoices set status = 'posted', total_minor = v_total, journal_entry_id = v_entry
    where id = p_invoice;
  insert into audit_logs(org_id, actor, action, entity, entity_id, data)
    values (v_inv.org_id, auth.uid(), 'post', 'invoice', p_invoice,
            jsonb_build_object('number', v_inv.number, 'total', v_total, 'entry', v_entry));
  return v_entry;
end $$;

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
    group by p.id, sm.branch_id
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

comment on function public.post_sales_invoice(uuid,text) is
  'Posts sales using moving weighted-average unit cost from immutable stock movements, scoped by organization, product, and branch.';
comment on function public.get_executive_dashboard(uuid,integer) is
  'Returns financial indicators; inventory value is the carrying value derived from each immutable stock movement cost.';
comment on function public.run_background_system_audit(uuid) is
  'Checks stock non-negativity per product and branch, not merely the organization-wide net quantity.';

commit;
