-- 0032: preserve exact purchase inventory carrying value across fractional quantities.
-- A product receipt can span multiple invoice lines; rounding one weighted unit
-- cost to integer minor units can make stock value differ from the GL inventory
-- debit. Store at most two immutable cost layers so weighted movement value
-- equals the posted inventory amount exactly.
begin;

create or replace function public.post_purchase_invoice(
  p_invoice uuid,
  p_key text,
  p_paid_minor text default '0',
  p_contact_id uuid default null,
  p_due_date date default null,
  p_cashbox_id uuid default null
) returns uuid
language plpgsql security definer set search_path=pg_catalog,public,extensions,auth,pg_temp as $$
declare
  v_inv public.invoices%rowtype;
  v_contact public.contacts%rowtype;
  v_settings public.org_settings%rowtype;
  v_cashbox public.cashboxes%rowtype;
  v_contact_id uuid;
  v_due_date date;
  v_paid bigint;
  v_total bigint;
  v_net bigint;
  v_tax bigint;
  v_stock_net bigint;
  v_expense_net bigint;
  v_count integer;
  v_entry uuid;
  v_cash_entry uuid;
  v_payment uuid;
  v_balance_tx uuid;
  v_settlement_entry uuid;
  v_hash bytea;
  v_tx_hash bytea;
  v_lines jsonb;
  v_base_cost numeric;
  v_residual_qty bigint;
  r record;
begin
  select * into v_inv from public.invoices where id=p_invoice for update;
  if not found or not public.has_role(v_inv.org_id,array['owner','admin','accountant']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if v_inv.kind<>'purchase' then raise exception 'not a purchase invoice' using errcode='22023'; end if;
  if not exists (
    select 1 from public.organization_currencies
    where org_id=v_inv.org_id and currency_code=v_inv.currency and enabled
  ) then raise exception 'invoice currency is not enabled for this organization' using errcode='22023'; end if;
  if p_key is null or length(btrim(p_key)) not between 1 and 150
     or p_paid_minor is null or p_paid_minor !~ '^(0|[1-9][0-9]{0,18})$' then
    raise exception 'invalid posting key or paid amount' using errcode='22023';
  end if;
  v_contact_id := coalesce(p_contact_id,v_inv.contact_id);
  v_due_date := coalesce(p_due_date,v_inv.due_date);
  v_paid := p_paid_minor::bigint;
  v_hash := extensions.digest(convert_to(jsonb_build_object(
    'invoice',p_invoice,'paid_minor',v_paid,'contact',v_contact_id,
    'due_date',v_due_date,'cashbox',p_cashbox_id
  )::text,'UTF8'),'sha256');

  if v_inv.status='posted' then
    if v_inv.posting_idempotency_key=p_key and v_inv.posting_request_hash=v_hash then
      return v_inv.journal_entry_id;
    end if;
    raise exception 'purchase invoice is already posted with a different request' using errcode='55000';
  end if;
  if v_inv.status<>'draft' then raise exception 'purchase invoice is not a draft' using errcode='55000'; end if;

  if exists (
    select 1 from public.invoice_lines il
    join public.products p on p.id=il.product_id and p.org_id=il.org_id
    where il.invoice_id=p_invoice and p.currency<>v_inv.currency
  ) then
    raise exception 'invoice currency must match every product currency' using errcode='22023';
  end if;

  if v_contact_id is not null then
    select * into v_contact from public.contacts
    where id=v_contact_id and org_id=v_inv.org_id
      and kind in ('supplier','both') and currency=v_inv.currency
    for update;
    if not found then raise exception 'select a supplier with the same invoice currency' using errcode='22023'; end if;
  end if;

  if v_paid>0 then
    select * into v_cashbox from public.cashboxes
    where id=p_cashbox_id and org_id=v_inv.org_id and currency=v_inv.currency
      and (branch_id is null or branch_id is not distinct from v_inv.branch_id)
    for update;
    if not found then raise exception 'choose a cashbox matching invoice currency and branch' using errcode='22023'; end if;
  end if;
  if v_contact_id is null and v_paid=0 then
    raise exception 'choose an existing supplier for a credit purchase' using errcode='22023';
  end if;

  perform 1 from public.products p
    where p.org_id=v_inv.org_id
      and p.id in (select product_id from public.invoice_lines where invoice_id=p_invoice)
    order by p.id for update;

  with line_base as (
    select il.product_id,il.qty_milli,il.discount_bp,il.tax_bp,p.track_stock,
      round(il.qty_milli::numeric*il.unit_minor/1000) as gross_minor
    from public.invoice_lines il
    join public.products p on p.id=il.product_id and p.org_id=il.org_id
    where il.invoice_id=p_invoice
  ), amounts as (
    select *,gross_minor-round(gross_minor*discount_bp/10000.0) as net_minor
    from line_base
  ), taxed as (
    select *,round(net_minor*tax_bp/10000.0) as tax_minor
    from amounts
  )
  select count(*),
    coalesce(sum(net_minor),0)::bigint,
    coalesce(sum(tax_minor),0)::bigint,
    coalesce(sum(case when track_stock then net_minor else 0 end),0)::bigint,
    coalesce(sum(case when not track_stock then net_minor else 0 end),0)::bigint
  into v_count,v_net,v_tax,v_stock_net,v_expense_net from taxed;

  if v_count=0 then raise exception 'purchase invoice has no lines' using errcode='22023'; end if;
  v_total:=v_net+v_tax;
  if v_total<=0 or v_paid>v_total then raise exception 'invalid purchase total or paid amount' using errcode='22023'; end if;
  if v_contact_id is null and v_paid<>v_total then
    raise exception 'a supplier record is required for an unpaid purchase balance' using errcode='22023';
  end if;

  select * into v_settings from public.org_settings where org_id=v_inv.org_id;
  if not found or v_settings.payable_account_id is null then raise exception 'payable account is not configured' using errcode='22023'; end if;
  if v_stock_net>0 and v_settings.inventory_account_id is null then raise exception 'inventory account is not configured' using errcode='22023'; end if;
  if v_expense_net>0 and v_settings.cogs_account_id is null then raise exception 'purchase expense account is not configured' using errcode='22023'; end if;
  if v_tax>0 and v_settings.input_tax_account_id is null then raise exception 'input tax asset account is not configured' using errcode='22023'; end if;

  v_lines:='[]'::jsonb;
  if v_stock_net>0 then
    v_lines:=v_lines||jsonb_build_object('account_id',v_settings.inventory_account_id,'currency',v_inv.currency,'debit',v_stock_net::text,'credit','0');
  end if;
  if v_expense_net>0 then
    v_lines:=v_lines||jsonb_build_object('account_id',v_settings.cogs_account_id,'currency',v_inv.currency,'debit',v_expense_net::text,'credit','0');
  end if;
  if v_tax>0 then
    v_lines:=v_lines||jsonb_build_object('account_id',v_settings.input_tax_account_id,'currency',v_inv.currency,'debit',v_tax::text,'credit','0');
  end if;
  v_lines:=v_lines||jsonb_build_object('account_id',v_settings.payable_account_id,'currency',v_inv.currency,'debit','0','credit',v_total::text);

  v_entry:=public.post_journal_entry(
    v_inv.org_id,v_inv.branch_id,v_inv.issue_date,'Purchase invoice '||v_inv.number,p_key||':purchase-ledger',v_lines
  );

  -- Preserve the exact invoice inventory value despite integer minor-unit
  -- unit-cost precision. Split the receipt into at most two cost layers:
  --   floor(total_minor * 1000 / qty_milli)
  -- and that cost + 1 for the residual milli-quantity.
  -- Their weighted value sums to total_minor * 1000 exactly.
  for r in
    select
      il.product_id,
      sum(il.qty_milli)::bigint as qty,
      sum(
        round(il.qty_milli::numeric * il.unit_minor / 1000)
        - round(
            round(il.qty_milli::numeric * il.unit_minor / 1000)
            * il.discount_bp / 10000.0
          )
      )::bigint as total_cost_minor,
      p.track_stock
    from public.invoice_lines il
    join public.products p on p.id=il.product_id and p.org_id=il.org_id
    where il.invoice_id=p_invoice
    group by il.product_id,p.track_stock
  loop
    if r.track_stock then
      if r.qty <= 0 or r.total_cost_minor < 0 then
        raise exception 'invalid aggregated stock receipt values' using errcode='22023';
      end if;

      v_base_cost := floor(r.total_cost_minor::numeric * 1000 / r.qty::numeric);
      v_residual_qty := mod(r.total_cost_minor::numeric * 1000, r.qty::numeric)::bigint;

      if v_base_cost > 9223372036854775807::numeric
         or (v_residual_qty > 0 and v_base_cost >= 9223372036854775807::numeric) then
        raise exception 'purchase unit cost exceeds the supported BIGINT range' using errcode='22003';
      end if;

      if r.qty - v_residual_qty > 0 then
        insert into public.stock_movements(
          org_id,product_id,branch_id,qty_milli,unit_cost_minor,invoice_id,created_by
        ) values (
          v_inv.org_id,r.product_id,v_inv.branch_id,
          r.qty - v_residual_qty,v_base_cost::bigint,p_invoice,auth.uid()
        );
      end if;

      if v_residual_qty > 0 then
        insert into public.stock_movements(
          org_id,product_id,branch_id,qty_milli,unit_cost_minor,invoice_id,created_by
        ) values (
          v_inv.org_id,r.product_id,v_inv.branch_id,
          v_residual_qty,(v_base_cost + 1)::bigint,p_invoice,auth.uid()
        );
      end if;
    end if;
  end loop;

  if v_contact_id is not null then
    v_tx_hash:=extensions.digest(convert_to(jsonb_build_object(
      'invoice',p_invoice,'contact',v_contact_id,'amount',v_total,
      'currency',v_inv.currency,'due_date',v_due_date
    )::text,'UTF8'),'sha256');
    insert into public.contact_transactions(
      org_id,contact_id,branch_id,account_side,kind,currency,amount_minor,direction,
      due_date,source_type,source_id,journal_entry_id,idempotency_key,request_hash,created_by
    ) values (
      v_inv.org_id,v_contact_id,v_inv.branch_id,'payable','purchase_bill',v_inv.currency,v_total,1,
      v_due_date,'invoice',p_invoice,v_entry,p_key||':purchase-ap',v_tx_hash,auth.uid()
    ) returning id into v_balance_tx;
    if v_paid>0 then
      v_payment := public.post_contact_payment_for_item(
        v_contact_id,'payable',v_inv.branch_id,p_cashbox_id,v_inv.currency,
        v_paid::text,v_inv.issue_date,p_key||':supplier-payment',v_balance_tx
      );
      select journal_entry_id into v_settlement_entry
      from public.contact_transactions where id=v_payment;
    end if;
  elsif v_paid>0 then
    v_cash_entry:=public.post_journal_entry(
      v_inv.org_id,v_inv.branch_id,v_inv.issue_date,'Cash purchase payment - '||v_inv.number,p_key||':purchase-cash',
      jsonb_build_array(
        jsonb_build_object('account_id',v_settings.payable_account_id,'currency',v_inv.currency,'debit',v_paid::text,'credit','0'),
        jsonb_build_object('account_id',v_cashbox.account_id,'currency',v_inv.currency,'debit','0','credit',v_paid::text)
      )
    );
    v_settlement_entry := v_cash_entry;
  end if;

  update public.invoices set status='posted',total_minor=v_total,paid_minor=v_paid,
    journal_entry_id=v_entry,contact_id=v_contact_id,due_date=v_due_date,
    posting_idempotency_key=p_key,posting_request_hash=v_hash,
    settlement_journal_entry_id=v_settlement_entry
  where id=p_invoice;
  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values (v_inv.org_id,auth.uid(),'post','purchase_invoice',p_invoice,
    jsonb_build_object('number',v_inv.number,'total_minor',v_total,'paid_minor',v_paid,'journal_entry_id',v_entry));
  return v_entry;
end;
$$;

revoke all on function public.post_purchase_invoice(uuid,text,text,uuid,date,uuid) from public, anon;
grant execute on function public.post_purchase_invoice(uuid,text,text,uuid,date,uuid) to authenticated;

comment on function public.post_purchase_invoice(uuid,text,text,uuid,date,uuid) is
  'Atomically posts purchase GL/AP/cash and appends exact-value branch stock cost layers using integer minor-unit precision.';

commit;
