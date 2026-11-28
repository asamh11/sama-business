-- 0013: link invoices to party subledgers and atomically post sales/purchase settlements.
-- Additive only: existing invoices remain unchanged (contact_id stays NULL for legacy rows).
begin;

alter table public.invoices
  add column if not exists contact_id uuid,
  add column if not exists posting_idempotency_key text,
  add column if not exists posting_request_hash bytea,
  add column if not exists settlement_journal_entry_id uuid;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname='invoices_contact_org_fk'
      and conrelid='public.invoices'::regclass
  ) then
    alter table public.invoices
      add constraint invoices_contact_org_fk
      foreign key (contact_id,org_id)
      references public.contacts(id,org_id);
  end if;
end;
$$;
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname='invoices_settlement_journal_fk'
      and conrelid='public.invoices'::regclass
  ) then
    alter table public.invoices
      add constraint invoices_settlement_journal_fk
      foreign key (settlement_journal_entry_id,org_id)
      references public.journal_entries(id,org_id);
  end if;
end;
$$;
create index if not exists invoices_contact_idx on public.invoices(org_id,contact_id) where contact_id is not null;

alter table public.org_settings
  add column if not exists input_tax_account_id uuid;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname='org_settings_input_tax_fk'
      and conrelid='public.org_settings'::regclass
  ) then
    alter table public.org_settings
      add constraint org_settings_input_tax_fk
      foreign key (input_tax_account_id,org_id)
      references public.accounts(id,org_id);
  end if;
end;
$$;

create or replace function public.validate_input_tax_account()
returns trigger language plpgsql security invoker set search_path=public as $$
begin
  if new.input_tax_account_id is not null and not exists (
    select 1 from public.accounts
    where id=new.input_tax_account_id and org_id=new.org_id and type='asset'
  ) then
    raise exception 'input tax account must be an asset account in the same organization'
      using errcode='22023';
  end if;
  return new;
end;
$$;

drop trigger if exists org_settings_input_tax_type on public.org_settings;
create trigger org_settings_input_tax_type
before insert or update on public.org_settings
for each row execute function public.validate_input_tax_account();

-- A disabled currency may remain on historical rows, but cannot be selected for a new product.
create or replace function public.validate_new_product_currency()
returns trigger language plpgsql security invoker set search_path=public as $$
begin
  if tg_op='INSERT' or new.currency is distinct from old.currency then
    if not exists (
      select 1 from public.organization_currencies
      where org_id=new.org_id and currency_code=new.currency and enabled
    ) then
      raise exception 'product currency is not enabled for this organization' using errcode='22023';
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists products_currency_enabled on public.products;
create trigger products_currency_enabled
before insert or update on public.products
for each row execute function public.validate_new_product_currency();

-- Invoice-specific receipts/payments must settle the invoice that initiated them.
-- Generic customer collections continue to use post_contact_payment() FIFO.
create or replace function public.post_contact_payment_for_item(
  p_contact uuid,
  p_side text,
  p_branch uuid,
  p_cashbox uuid,
  p_currency text,
  p_amount_minor text,
  p_date date,
  p_key text,
  p_target_transaction uuid
) returns uuid
language plpgsql security definer set search_path=public,extensions as $$
declare
  v_contact public.contacts%rowtype;
  v_cashbox public.cashboxes%rowtype;
  v_settings public.org_settings%rowtype;
  v_target public.contact_transactions%rowtype;
  v_control_account uuid;
  v_amount bigint;
  v_balance bigint;
  v_open bigint;
  v_payment uuid;
  v_entry uuid;
  v_existing public.contact_transactions%rowtype;
  v_hash bytea;
  v_lines jsonb;
begin
  select * into v_contact from public.contacts where id=p_contact for update;
  if not found or not public.has_role(v_contact.org_id,array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_side not in ('receivable','payable')
     or (p_side='receivable' and v_contact.kind not in ('customer','both'))
     or (p_side='payable' and v_contact.kind not in ('supplier','both')) then
    raise exception 'invalid party ledger side' using errcode='22023';
  end if;
  if p_amount_minor is null or p_amount_minor !~ '^[1-9][0-9]{0,18} invoice posting plus AR subledger and optional cash receipt in one DB transaction.
create or replace function public.post_sales_invoice_pro(
  p_invoice uuid,
  p_paid_minor text,
  p_contact_id uuid default null,
  p_due_date date default null,
  p_key text default null,
  p_cashbox_id uuid default null
) returns uuid
language plpgsql security definer set search_path=public,extensions as $$
declare
  v_inv public.invoices%rowtype;
  v_contact public.contacts%rowtype;
  v_settings public.org_settings%rowtype;
  v_cashbox public.cashboxes%rowtype;
  v_contact_id uuid;
  v_due_date date;
  v_paid bigint;
  v_total bigint;
  v_entry uuid;
  v_cash_entry uuid;
  v_settlement_entry uuid;
  v_hash bytea;
  v_tx_hash bytea;
  v_balance_tx uuid;
  v_payment_tx uuid;
begin
  select * into v_inv from public.invoices where id=p_invoice for update;
  if not found or not public.has_role(v_inv.org_id,array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if v_inv.kind<>'sales' then raise exception 'not a sales invoice' using errcode='22023'; end if;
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
    raise exception 'invoice is already posted with a different request' using errcode='55000';
  end if;
  if v_inv.status<>'draft' then raise exception 'invoice is not a draft' using errcode='55000'; end if;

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
      and kind in ('customer','both') and currency=v_inv.currency
    for update;
    if not found then raise exception 'select a customer with the same invoice currency' using errcode='22023'; end if;
  end if;

  if v_paid < 0 then raise exception 'paid amount cannot be negative' using errcode='22023'; end if;
  if v_paid>0 then
    select * into v_cashbox from public.cashboxes
    where id=p_cashbox_id and org_id=v_inv.org_id and currency=v_inv.currency
      and (branch_id is null or branch_id is not distinct from v_inv.branch_id)
    for update;
    if not found then raise exception 'choose a cashbox matching invoice currency and branch' using errcode='22023'; end if;
  end if;

  if v_contact_id is null and v_paid=0 then
    raise exception 'choose an existing customer for a credit invoice' using errcode='22023';
  end if;

  v_entry := public.post_sales_invoice(p_invoice,p_key||':sales-ledger');
  select total_minor,journal_entry_id into v_total,v_entry
  from public.invoices where id=p_invoice;
  if v_paid>v_total then raise exception 'paid amount exceeds invoice total' using errcode='22023'; end if;
  if v_contact_id is null and v_paid<>v_total then
    raise exception 'a customer record is required for an unpaid invoice balance' using errcode='22023';
  end if;

  if v_contact_id is not null then
    v_tx_hash := extensions.digest(convert_to(jsonb_build_object(
      'invoice',p_invoice,'contact',v_contact_id,'amount',v_total,
      'currency',v_inv.currency,'due_date',v_due_date
    )::text,'UTF8'),'sha256');
    insert into public.contact_transactions(
      org_id,contact_id,branch_id,account_side,kind,currency,amount_minor,direction,
      due_date,source_type,source_id,journal_entry_id,idempotency_key,request_hash,created_by
    ) values (
      v_inv.org_id,v_contact_id,v_inv.branch_id,'receivable','sales_invoice',v_inv.currency,v_total,1,
      v_due_date,'invoice',p_invoice,v_entry,p_key||':sales-ar',v_tx_hash,auth.uid()
    ) returning id into v_balance_tx;

    if v_paid>0 then
      v_payment_tx := public.post_contact_payment_for_item(
        v_contact_id,'receivable',v_inv.branch_id,p_cashbox_id,v_inv.currency,
        v_paid::text,v_inv.issue_date,p_key||':sales-receipt',v_balance_tx
      );
      select journal_entry_id into v_settlement_entry
      from public.contact_transactions where id=v_payment_tx;
    end if;
  elsif v_paid>0 then
    select * into v_settings from public.org_settings where org_id=v_inv.org_id;
    if v_settings.receivable_account_id is null then raise exception 'receivable account is not configured' using errcode='22023'; end if;
    v_cash_entry := public.post_journal_entry(
      v_inv.org_id,v_inv.branch_id,v_inv.issue_date,'Cash sale receipt - '||v_inv.number,p_key||':sales-cash',
      jsonb_build_array(
        jsonb_build_object('account_id',v_cashbox.account_id,'currency',v_inv.currency,'debit',v_paid::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.receivable_account_id,'currency',v_inv.currency,'debit','0','credit',v_paid::text)
      )
    );
    v_settlement_entry := v_cash_entry;
  end if;

  update public.invoices
    set contact_id=v_contact_id,paid_minor=v_paid,due_date=v_due_date,
        posting_idempotency_key=p_key,posting_request_hash=v_hash,
        settlement_journal_entry_id=v_settlement_entry
    where id=p_invoice;
  return v_entry;
end;
$$;

-- PURCHASE: receive stock, recognize payable/input tax and optionally settle supplier.
create or replace function public.post_purchase_invoice(
  p_invoice uuid,
  p_key text,
  p_paid_minor text default '0',
  p_contact_id uuid default null,
  p_due_date date default null,
  p_cashbox_id uuid default null
) returns uuid
language plpgsql security definer set search_path=public,extensions as $$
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

  for r in
    select il.product_id,sum(il.qty_milli)::bigint as qty,
      round(sum(round(il.qty_milli::numeric*il.unit_minor/1000)
        -round(round(il.qty_milli::numeric*il.unit_minor/1000)*il.discount_bp/10000.0))
        *1000/sum(il.qty_milli))::bigint as unit_cost,
      p.track_stock
    from public.invoice_lines il
    join public.products p on p.id=il.product_id and p.org_id=il.org_id
    where il.invoice_id=p_invoice
    group by il.product_id,p.track_stock
  loop
    if r.track_stock then
      insert into public.stock_movements(org_id,product_id,branch_id,qty_milli,unit_cost_minor,invoice_id,created_by)
      values (v_inv.org_id,r.product_id,v_inv.branch_id,r.qty,r.unit_cost,p_invoice,auth.uid());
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

-- Clients must use the party-aware transaction boundary; the legacy low-level
-- posting routine is callable only by its owning SECURITY DEFINER wrapper.
revoke all on function public.post_sales_invoice(uuid,text) from public,anon,authenticated;
revoke all on function public.post_sales_invoice_pro(uuid,text,uuid,date,text,uuid) from public,anon;
revoke all on function public.post_purchase_invoice(uuid,text,text,uuid,date,uuid) from public,anon;
grant execute on function public.post_sales_invoice_pro(uuid,text,uuid,date,text,uuid) to authenticated;
grant execute on function public.post_purchase_invoice(uuid,text,text,uuid,date,uuid) to authenticated;

commit;

     or p_date is null or p_key is null or length(btrim(p_key)) not between 1 and 150
     or p_target_transaction is null then
    raise exception 'invalid payment values or target item' using errcode='22023';
  end if;
  v_amount:=p_amount_minor::bigint;

  if not exists (
    select 1 from public.organization_currencies
    where org_id=v_contact.org_id and currency_code=p_currency and enabled
  ) then
    raise exception 'currency is not enabled for this organization' using errcode='22023';
  end if;

  select * into v_cashbox from public.cashboxes
  where id=p_cashbox and org_id=v_contact.org_id and currency=p_currency
    and (branch_id is null or branch_id=p_branch)
  for update;
  if not found then
    raise exception 'cashbox must match the party currency and branch' using errcode='22023';
  end if;

  v_hash:=extensions.digest(convert_to(jsonb_build_object(
    'contact',p_contact,'side',p_side,'branch',p_branch,'cashbox',p_cashbox,
    'currency',p_currency,'amount',v_amount,'date',p_date,'target',p_target_transaction
  )::text,'UTF8'),'sha256');

  select * into v_existing from public.contact_transactions
  where org_id=v_contact.org_id and idempotency_key=p_key;
  if found then
    if v_existing.request_hash<>v_hash then
      raise exception 'idempotency key reused with different payment data' using errcode='23505';
    end if;
    return v_existing.id;
  end if;

  select * into v_target from public.contact_transactions
  where id=p_target_transaction and org_id=v_contact.org_id
    and contact_id=p_contact and account_side=p_side and currency=p_currency and direction=1
  for update;
  if not found then
    raise exception 'target open item does not belong to this party, side, or currency' using errcode='22023';
  end if;

  select v_target.amount_minor-coalesce(sum(a.amount_minor),0)
  into v_open
  from public.contact_allocations a
  where a.open_transaction_id=v_target.id and a.org_id=v_contact.org_id;
  v_open:=coalesce(v_open,v_target.amount_minor);
  if v_amount>v_open then
    raise exception 'payment exceeds the target invoice outstanding amount' using errcode='22023';
  end if;

  select coalesce(sum(direction::bigint*amount_minor),0)::bigint
  into v_balance
  from public.contact_transactions
  where org_id=v_contact.org_id and contact_id=p_contact
    and account_side=p_side and currency=p_currency;
  if v_amount>v_balance then
    raise exception 'payment exceeds total outstanding party balance' using errcode='22023';
  end if;

  if p_branch is not null and not exists (
    select 1 from public.branches where id=p_branch and org_id=v_contact.org_id
  ) then
    raise exception 'invalid branch' using errcode='22023';
  end if;

  select * into v_settings from public.org_settings where org_id=v_contact.org_id;
  v_control_account:=case when p_side='receivable'
    then v_settings.receivable_account_id else v_settings.payable_account_id end;
  if v_control_account is null then
    raise exception 'control account is not configured' using errcode='22023';
  end if;

  if p_side='receivable' then
    v_lines:=jsonb_build_array(
      jsonb_build_object('account_id',v_cashbox.account_id,'currency',p_currency,'debit',v_amount::text,'credit','0'),
      jsonb_build_object('account_id',v_control_account,'currency',p_currency,'debit','0','credit',v_amount::text)
    );
  else
    v_lines:=jsonb_build_array(
      jsonb_build_object('account_id',v_control_account,'currency',p_currency,'debit',v_amount::text,'credit','0'),
      jsonb_build_object('account_id',v_cashbox.account_id,'currency',p_currency,'debit','0','credit',v_amount::text)
    );
  end if;

  v_entry:=public.post_journal_entry(
    v_contact.org_id,p_branch,p_date,
    case when p_side='receivable' then 'Customer receipt - ' else 'Supplier payment - ' end||v_contact.name,
    p_key||':payment-gl',v_lines
  );

  insert into public.contact_transactions(
    org_id,contact_id,branch_id,account_side,kind,currency,amount_minor,direction,
    source_type,source_id,journal_entry_id,idempotency_key,request_hash,created_by
  ) values (
    v_contact.org_id,p_contact,p_branch,p_side,
    case when p_side='receivable' then 'receipt' else 'supplier_payment' end,
    p_currency,v_amount,-1,'payment',p_target_transaction,v_entry,p_key,v_hash,auth.uid()
  ) returning id into v_payment;

  insert into public.contact_allocations(org_id,payment_transaction_id,open_transaction_id,amount_minor)
  values (v_contact.org_id,v_payment,p_target_transaction,v_amount);

  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values (v_contact.org_id,auth.uid(),'post','contact_payment',v_payment,
    jsonb_build_object('side',p_side,'amount_minor',v_amount,'currency',p_currency,
                       'target_transaction',p_target_transaction,'journal_entry_id',v_entry));
  return v_payment;
end;
$$;

revoke all on function public.post_contact_payment_for_item(uuid,text,uuid,uuid,text,text,date,text,uuid) from public,anon,authenticated;

-- SALES: invoice posting plus AR subledger and optional cash receipt in one DB transaction.
create or replace function public.post_sales_invoice_pro(
  p_invoice uuid,
  p_paid_minor text,
  p_contact_id uuid default null,
  p_due_date date default null,
  p_key text default null,
  p_cashbox_id uuid default null
) returns uuid
language plpgsql security definer set search_path=public,extensions as $$
declare
  v_inv public.invoices%rowtype;
  v_contact public.contacts%rowtype;
  v_settings public.org_settings%rowtype;
  v_cashbox public.cashboxes%rowtype;
  v_contact_id uuid;
  v_due_date date;
  v_paid bigint;
  v_total bigint;
  v_entry uuid;
  v_cash_entry uuid;
  v_settlement_entry uuid;
  v_hash bytea;
  v_tx_hash bytea;
  v_balance_tx uuid;
begin
  select * into v_inv from public.invoices where id=p_invoice for update;
  if not found or not public.has_role(v_inv.org_id,array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if v_inv.kind<>'sales' then raise exception 'not a sales invoice' using errcode='22023'; end if;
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
    raise exception 'invoice is already posted with a different request' using errcode='55000';
  end if;
  if v_inv.status<>'draft' then raise exception 'invoice is not a draft' using errcode='55000'; end if;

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
      and kind in ('customer','both') and currency=v_inv.currency
    for update;
    if not found then raise exception 'select a customer with the same invoice currency' using errcode='22023'; end if;
  end if;

  if v_paid < 0 then raise exception 'paid amount cannot be negative' using errcode='22023'; end if;
  if v_paid>0 then
    select * into v_cashbox from public.cashboxes
    where id=p_cashbox_id and org_id=v_inv.org_id and currency=v_inv.currency
      and (branch_id is null or branch_id is not distinct from v_inv.branch_id)
    for update;
    if not found then raise exception 'choose a cashbox matching invoice currency and branch' using errcode='22023'; end if;
  end if;

  if v_contact_id is null and v_paid=0 then
    raise exception 'choose an existing customer for a credit invoice' using errcode='22023';
  end if;

  v_entry := public.post_sales_invoice(p_invoice,p_key||':sales-ledger');
  select total_minor,journal_entry_id into v_total,v_entry
  from public.invoices where id=p_invoice;
  if v_paid>v_total then raise exception 'paid amount exceeds invoice total' using errcode='22023'; end if;
  if v_contact_id is null and v_paid<>v_total then
    raise exception 'a customer record is required for an unpaid invoice balance' using errcode='22023';
  end if;

  if v_contact_id is not null then
    v_tx_hash := extensions.digest(convert_to(jsonb_build_object(
      'invoice',p_invoice,'contact',v_contact_id,'amount',v_total,
      'currency',v_inv.currency,'due_date',v_due_date
    )::text,'UTF8'),'sha256');
    insert into public.contact_transactions(
      org_id,contact_id,branch_id,account_side,kind,currency,amount_minor,direction,
      due_date,source_type,source_id,journal_entry_id,idempotency_key,request_hash,created_by
    ) values (
      v_inv.org_id,v_contact_id,v_inv.branch_id,'receivable','sales_invoice',v_inv.currency,v_total,1,
      v_due_date,'invoice',p_invoice,v_entry,p_key||':sales-ar',v_tx_hash,auth.uid()
    ) returning id into v_balance_tx;

    if v_paid>0 then
      v_balance_tx := public.post_contact_payment(
        v_contact_id,'receivable',v_inv.branch_id,p_cashbox_id,v_inv.currency,
        v_paid::text,v_inv.issue_date,p_key||':sales-receipt'
      );
      select journal_entry_id into v_settlement_entry
      from public.contact_transactions where id=v_balance_tx;
    end if;
  elsif v_paid>0 then
    select * into v_settings from public.org_settings where org_id=v_inv.org_id;
    if v_settings.receivable_account_id is null then raise exception 'receivable account is not configured' using errcode='22023'; end if;
    v_cash_entry := public.post_journal_entry(
      v_inv.org_id,v_inv.branch_id,v_inv.issue_date,'Cash sale receipt - '||v_inv.number,p_key||':sales-cash',
      jsonb_build_array(
        jsonb_build_object('account_id',v_cashbox.account_id,'currency',v_inv.currency,'debit',v_paid::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.receivable_account_id,'currency',v_inv.currency,'debit','0','credit',v_paid::text)
      )
    );
    v_settlement_entry := v_cash_entry;
  end if;

  update public.invoices
    set contact_id=v_contact_id,paid_minor=v_paid,due_date=v_due_date,
        posting_idempotency_key=p_key,posting_request_hash=v_hash,
        settlement_journal_entry_id=v_settlement_entry
    where id=p_invoice;
  return v_entry;
end;
$$;

-- PURCHASE: receive stock, recognize payable/input tax and optionally settle supplier.
create or replace function public.post_purchase_invoice(
  p_invoice uuid,
  p_key text,
  p_paid_minor text default '0',
  p_contact_id uuid default null,
  p_due_date date default null,
  p_cashbox_id uuid default null
) returns uuid
language plpgsql security definer set search_path=public,extensions as $$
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
  v_settlement_entry uuid;
  v_hash bytea;
  v_tx_hash bytea;
  v_lines jsonb;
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

  for r in
    select il.product_id,sum(il.qty_milli)::bigint as qty,
      round(sum(round(il.qty_milli::numeric*il.unit_minor/1000)
        -round(round(il.qty_milli::numeric*il.unit_minor/1000)*il.discount_bp/10000.0))
        *1000/sum(il.qty_milli))::bigint as unit_cost,
      p.track_stock
    from public.invoice_lines il
    join public.products p on p.id=il.product_id and p.org_id=il.org_id
    where il.invoice_id=p_invoice
    group by il.product_id,p.track_stock
  loop
    if r.track_stock then
      insert into public.stock_movements(org_id,product_id,branch_id,qty_milli,unit_cost_minor,invoice_id,created_by)
      values (v_inv.org_id,r.product_id,v_inv.branch_id,r.qty,r.unit_cost,p_invoice,auth.uid());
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
    );
    if v_paid>0 then
      v_payment := public.post_contact_payment(
        v_contact_id,'payable',v_inv.branch_id,p_cashbox_id,v_inv.currency,
        v_paid::text,v_inv.issue_date,p_key||':supplier-payment'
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

-- Clients must use the party-aware transaction boundary; the legacy low-level
-- posting routine is callable only by its owning SECURITY DEFINER wrapper.
revoke all on function public.post_sales_invoice(uuid,text) from public,anon,authenticated;
revoke all on function public.post_sales_invoice_pro(uuid,text,uuid,date,text,uuid) from public,anon;
revoke all on function public.post_purchase_invoice(uuid,text,text,uuid,date,uuid) from public,anon;
grant execute on function public.post_sales_invoice_pro(uuid,text,uuid,date,text,uuid) to authenticated;
grant execute on function public.post_purchase_invoice(uuid,text,text,uuid,date,uuid) to authenticated;

commit;
