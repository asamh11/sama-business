-- 0044: keep party-ledger aggregates exact and serialize all money as decimal strings.
-- Individual transaction amounts remain bigint minor units; aggregate balances use
-- numeric to avoid overflow and never cross the JSON boundary as unsafe JS numbers.
begin;

create or replace function public.post_contact_payment(
  p_contact uuid,
  p_side text,
  p_branch uuid,
  p_cashbox uuid,
  p_currency text,
  p_amount_minor text,
  p_date date,
  p_key text
) returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp as $function$
declare
  v_contact public.contacts%rowtype;
  v_cashbox public.cashboxes%rowtype;
  v_settings public.org_settings%rowtype;
  v_control_account uuid;
  v_amount bigint;
  v_balance numeric;
  v_open_minor numeric;
  v_remaining bigint;
  v_alloc bigint;
  v_payment uuid;
  v_entry uuid;
  v_existing public.contact_transactions%rowtype;
  v_hash bytea;
  v_lines jsonb;
  r record;
begin
  select * into v_contact from public.contacts where id=p_contact for update;
  if not found or not public.has_role(v_contact.org_id, array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_side not in ('receivable','payable')
     or (p_side='receivable' and v_contact.kind not in ('customer','both'))
     or (p_side='payable' and v_contact.kind not in ('supplier','both'))
     or p_currency is null then
    raise exception 'invalid contact ledger side or currency' using errcode = '22023';
  end if;
  if p_amount_minor is null or p_amount_minor !~ '^[1-9][0-9]{0,18}$'
     or p_date is null or p_key is null or length(btrim(p_key)) not between 1 and 150 then
    raise exception 'invalid payment values' using errcode = '22023';
  end if;
  v_amount := p_amount_minor::bigint;
  if not exists (select 1 from public.organization_currencies
      where org_id=v_contact.org_id and currency_code=p_currency and enabled) then
    raise exception 'currency is not enabled for this organization' using errcode = '22023';
  end if;
  select * into v_cashbox from public.cashboxes
  where id=p_cashbox and org_id=v_contact.org_id
    and currency=p_currency
    and (branch_id is null or branch_id=p_branch)
  for update;
  if not found then raise exception 'cashbox must match the contact currency and branch' using errcode = '22023'; end if;

  v_hash := extensions.digest(convert_to(jsonb_build_object(
    'contact',p_contact,'side',p_side,'branch',p_branch,'cashbox',p_cashbox,
    'currency',p_currency,'amount',v_amount,'date',p_date
  )::text,'UTF8'),'sha256');
  select * into v_existing from public.contact_transactions
  where org_id=v_contact.org_id and idempotency_key=p_key;
  if found then
    if v_existing.request_hash <> v_hash then
      raise exception 'idempotency key reused with different payment data' using errcode = '23505';
    end if;
    return v_existing.id;
  end if;

  select coalesce(sum(direction::numeric * amount_minor::numeric),0)
  into v_balance from public.contact_transactions
  where org_id=v_contact.org_id and contact_id=p_contact
    and account_side=p_side and currency=p_currency;
  if v_amount > v_balance then
    raise exception 'payment exceeds outstanding balance' using errcode = '22023';
  end if;
  if v_amount <= 0 then raise exception 'payment must be positive' using errcode = '22023'; end if;
  if p_branch is not null and not exists (select 1 from public.branches where id=p_branch and org_id=v_contact.org_id) then
    raise exception 'invalid branch' using errcode = '22023';
  end if;

  select * into v_settings from public.org_settings where org_id=v_contact.org_id;
  v_control_account := case when p_side='receivable'
    then v_settings.receivable_account_id else v_settings.payable_account_id end;
  if v_control_account is null then raise exception 'control account is not configured' using errcode = '22023'; end if;

  if p_side='receivable' then
    v_lines := jsonb_build_array(
      jsonb_build_object('account_id',v_cashbox.account_id,'currency',p_currency,'debit',v_amount::text,'credit','0'),
      jsonb_build_object('account_id',v_control_account,'currency',p_currency,'debit','0','credit',v_amount::text)
    );
  else
    v_lines := jsonb_build_array(
      jsonb_build_object('account_id',v_control_account,'currency',p_currency,'debit',v_amount::text,'credit','0'),
      jsonb_build_object('account_id',v_cashbox.account_id,'currency',p_currency,'debit','0','credit',v_amount::text)
    );
  end if;

  v_entry := public.post_journal_entry(
    v_contact.org_id,p_branch,p_date,
    case when p_side='receivable' then 'Customer receipt - ' else 'Supplier payment - ' end || v_contact.name,
    p_key || ':payment-gl',v_lines
  );

  insert into public.contact_transactions(
    org_id,contact_id,branch_id,account_side,kind,currency,amount_minor,direction,
    source_type,source_id,journal_entry_id,idempotency_key,request_hash,created_by
  ) values (
    v_contact.org_id,p_contact,p_branch,p_side,
    case when p_side='receivable' then 'receipt' else 'supplier_payment' end,
    p_currency,v_amount,-1,'payment',null,v_entry,p_key,v_hash,auth.uid()
  ) returning id into v_payment;

  v_remaining := v_amount;
  for r in
    select t.id,
      (t.amount_minor::numeric - coalesce((select sum(a.amount_minor::numeric) from public.contact_allocations a
        where a.open_transaction_id=t.id and a.org_id=t.org_id),0)) as open_minor
    from public.contact_transactions t
    where t.org_id=v_contact.org_id and t.contact_id=p_contact
      and t.account_side=p_side and t.currency=p_currency and t.direction=1
      and t.kind in ('opening_balance','sales_invoice','purchase_bill','debit_note','adjustment')
    order by t.due_date nulls last, t.created_at, t.id
    for update
  loop
    exit when v_remaining=0;
    if r.open_minor < 0 or r.open_minor > 9223372036854775807::numeric then
      raise exception 'open-item allocation balance is outside the supported range' using errcode = '22003';
    end if;
    v_open_minor := r.open_minor;
    v_alloc := least(v_remaining::numeric,v_open_minor)::bigint;
    if v_alloc > 0 then
      insert into public.contact_allocations(org_id,payment_transaction_id,open_transaction_id,amount_minor)
      values (v_contact.org_id,v_payment,r.id,v_alloc);
      v_remaining := v_remaining-v_alloc;
    end if;
  end loop;
  if v_remaining <> 0 then
    raise exception 'could not allocate the full payment to open items' using errcode = '22023';
  end if;

  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values (v_contact.org_id,auth.uid(),'post','contact_payment',v_payment,
    jsonb_build_object('side',p_side,'amount_minor',v_amount,'currency',p_currency,'journal_entry_id',v_entry));
  return v_payment;
end;
$function$;

revoke all on function public.post_contact_payment(uuid,text,uuid,uuid,text,text,date,text) from public, anon;
grant execute on function public.post_contact_payment(uuid,text,uuid,uuid,text,text,date,text) to authenticated;

create or replace function public.get_debts_aging_report(p_org uuid)
returns jsonb
language plpgsql stable security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp as $function$
declare v_contacts jsonb; v_summary jsonb;
begin
  if not public.has_role(p_org, array['owner','admin','accountant','cashier','viewer']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  with open_items as (
    select o.*, o.outstanding_minor::numeric as outstanding
    from public.v_contact_open_items o
    where o.org_id=p_org
  ), grouped as (
    select c.id,c.name,c.phone,c.kind,c.credit_limit_minor,c.notes,
      oi.account_side,oi.currency,
      sum(oi.outstanding)::numeric as balance,
      coalesce(max(current_date-oi.due_date) filter (where oi.due_date<current_date),0)::int as overdue_days,
      min(oi.due_date) filter (where oi.outstanding>0) as due_date,
      coalesce(sum(oi.outstanding) filter (where oi.due_date is null or oi.due_date>=current_date),0)::numeric as current_amt,
      coalesce(sum(oi.outstanding) filter (where oi.due_date between current_date-30 and current_date-1),0)::numeric as overdue_1_30,
      coalesce(sum(oi.outstanding) filter (where oi.due_date between current_date-60 and current_date-31),0)::numeric as overdue_31_60,
      coalesce(sum(oi.outstanding) filter (where oi.due_date < current_date-60),0)::numeric as overdue_60_plus
    from open_items oi join public.contacts c on c.id=oi.contact_id and c.org_id=oi.org_id
    group by c.id,c.name,c.phone,c.kind,c.credit_limit_minor,c.notes,oi.account_side,oi.currency
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id',id,'name',name,'phone',phone,'kind',kind,'account_side',account_side,
    'currency',currency,'balance_minor',balance::text,'current_minor',current_amt::text,'overdue_1_30',overdue_1_30::text,'overdue_31_60',overdue_31_60::text,'overdue_60_plus',overdue_60_plus::text,'credit_limit_minor',credit_limit_minor::text,
    'due_date',due_date,'notes',notes,'overdue_days',overdue_days,
    'utilization_pct',case when credit_limit_minor>0 then least(round(balance*100.0/credit_limit_minor),2147483647::numeric)::int else 0 end
  ) order by name),'[]'::jsonb)
  into v_contacts from grouped;

  with open_items as (
    select o.*, o.outstanding_minor::numeric as outstanding
    from public.v_contact_open_items o where o.org_id=p_org
  ), grouped as (
    select account_side,currency,
      sum(outstanding)::numeric as total_minor,
      coalesce(sum(outstanding) filter (where due_date is null or due_date>=current_date),0)::numeric as current_minor,
      coalesce(sum(outstanding) filter (where due_date between current_date-30 and current_date-1),0)::numeric as overdue_1_30,
      coalesce(sum(outstanding) filter (where due_date between current_date-60 and current_date-31),0)::numeric as overdue_31_60,
      coalesce(sum(outstanding) filter (where due_date < current_date-60),0)::numeric as overdue_60_plus,
      count(distinct contact_id)::int as debtors_count
    from open_items group by account_side,currency
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'account_side',account_side,
    'currency',currency,
    'total_minor',total_minor::text,
    'current_minor',current_minor::text,
    'overdue_1_30',overdue_1_30::text,
    'overdue_31_60',overdue_31_60::text,
    'overdue_60_plus',overdue_60_plus::text,
    'debtors_count',debtors_count
  ) order by account_side,currency),'[]'::jsonb)
  into v_summary from grouped;

  return jsonb_build_object('summary',v_summary,'contacts',v_contacts);
end;
$function$;

revoke all on function public.get_debts_aging_report(uuid) from public, anon;
grant execute on function public.get_debts_aging_report(uuid) to authenticated;

commit;
