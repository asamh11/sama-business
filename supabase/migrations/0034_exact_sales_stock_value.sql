-- 0034: consume exact moving-average inventory value when posting sales.
-- Avoid rounding the weighted unit cost before calculating COGS; split each
-- stock issue into up to two integer minor-unit layers so GL COGS and stock
-- movement carrying value remain identical after fractional sales.
begin;

create or replace function public.post_sales_invoice(p_invoice uuid, p_key text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_inv invoices%rowtype; v_set org_settings%rowtype;
  v_taxable bigint; v_tax bigint; v_cogs bigint; v_total bigint;
  v_line_cogs bigint; v_base_cost numeric; v_residual_qty bigint;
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
           coalesce(costs.weighted_value, 0)::numeric as weighted_value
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
    group by il.product_id, il.org_id, p.track_stock, costs.onhand, costs.weighted_value
  loop
    if r.track_stock and (r.q > r.onhand or r.onhand <= 0) then
      raise exception 'insufficient stock' using errcode = '23514';
    end if;
    if r.track_stock and r.weighted_value < 0 then
      raise exception 'inventory carrying value is negative; review stock history before selling' using errcode = '23514';
    end if;
    if r.track_stock then
      -- Calculate COGS from the exact weighted carrying value, not a rounded
      -- whole-unit average. The stock issue is split into integer-cost layers
      -- below so its total value equals this exact rounded COGS amount.
      v_line_cogs := round(r.q * r.weighted_value / r.onhand / 1000)::bigint;
      v_cogs := v_cogs + v_line_cogs;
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

  -- Consume the same exact carrying amount used for COGS. Integer
  -- minor-unit unit costs require at most two layers for a fractional average.
  for r in
    select il.org_id, il.product_id, sum(il.qty_milli)::numeric as q,
           coalesce(costs.onhand, 0)::numeric as onhand,
           coalesce(costs.weighted_value, 0)::numeric as weighted_value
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
    group by il.org_id, il.product_id, costs.onhand, costs.weighted_value
  loop
    v_line_cogs := round(r.q * r.weighted_value / r.onhand / 1000)::bigint;
    v_base_cost := floor(v_line_cogs::numeric * 1000 / r.q);
    v_residual_qty := mod(v_line_cogs::numeric * 1000, r.q)::bigint;

    if v_base_cost > 9223372036854775807::numeric
       or (v_residual_qty > 0 and v_base_cost >= 9223372036854775807::numeric) then
      raise exception 'sales unit cost exceeds the supported BIGINT range' using errcode='22003';
    end if;

    if r.q - v_residual_qty > 0 then
      insert into stock_movements(org_id,product_id,branch_id,qty_milli,unit_cost_minor,invoice_id,created_by)
      values (r.org_id,r.product_id,v_inv.branch_id,
        -(r.q - v_residual_qty)::bigint,v_base_cost::bigint,p_invoice,auth.uid());
    end if;
    if v_residual_qty > 0 then
      insert into stock_movements(org_id,product_id,branch_id,qty_milli,unit_cost_minor,invoice_id,created_by)
      values (r.org_id,r.product_id,v_inv.branch_id,
        -v_residual_qty,(v_base_cost + 1)::bigint,p_invoice,auth.uid());
    end if;
  end loop;

  update invoices set status = 'posted', total_minor = v_total, journal_entry_id = v_entry
    where id = p_invoice;
  insert into audit_logs(org_id, actor, action, entity, entity_id, data)
    values (v_inv.org_id, auth.uid(), 'post', 'invoice', p_invoice,
            jsonb_build_object('number', v_inv.number, 'total', v_total, 'entry', v_entry));
  return v_entry;
end $$;

revoke all on function public.post_sales_invoice(uuid,text) from public, anon;
grant execute on function public.post_sales_invoice(uuid,text) to authenticated;

comment on function public.post_sales_invoice(uuid,text) is
  'Posts sales using exact branch-aware moving weighted-average carrying value; fractional issues use at most two cost layers to keep GL and stock value equal.';

commit;
