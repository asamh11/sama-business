-- 0048: enforce configured customer credit limits during atomic sales posting.
-- A zero credit_limit_minor remains unlimited for compatibility with legacy contacts.
-- Positive limits cap outstanding receivables in the contact currency.
begin;

CREATE OR REPLACE FUNCTION public.post_sales_invoice_pro(p_invoice uuid, p_paid_minor text, p_contact_id uuid DEFAULT NULL::uuid, p_due_date date DEFAULT NULL::date, p_key text DEFAULT NULL::text, p_cashbox_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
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
  v_open_balance numeric;
  v_credit_limit bigint;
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

  -- Re-read the locked contact row after the base invoice posting and use
  -- an explicit scalar limit value at the enforcement boundary.
  if v_contact_id is not null then
    select c.credit_limit_minor
      into v_credit_limit
    from public.contacts c
    where c.id = v_contact_id
      and c.org_id = v_inv.org_id
    for update;

    if not found then
      raise exception 'customer not found for credit validation' using errcode = '22023';
    end if;
  end if;

  -- A zero limit remains unlimited for legacy contacts; a fully paid invoice
  -- does not increase receivable exposure and remains allowed.
  if v_contact_id is not null and coalesce(v_credit_limit, 0) > 0 and v_total > v_paid then
    select coalesce(sum(t.direction::numeric * t.amount_minor::numeric), 0)
      into v_open_balance
    from public.contact_transactions t
    where t.org_id = v_inv.org_id
      and t.contact_id = v_contact_id
      and t.account_side = 'receivable'
      and t.currency = v_inv.currency;

    if v_open_balance + (v_total - v_paid)::numeric > v_credit_limit::numeric then
      raise exception 'customer credit limit exceeded: current %, additional %, limit %',
        v_open_balance, (v_total - v_paid), v_credit_limit
        using errcode = '22023';
    end if;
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
$function$;

commit;
