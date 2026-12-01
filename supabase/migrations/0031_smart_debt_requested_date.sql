-- 0031: respect the caller-supplied posting date for smart opening debts.
-- The previous wrapper accepted p_date but delegated to create_contact(), which
-- always posted an opening journal entry with current_date.
begin;

create or replace function public.post_smart_debt_in(
  p_org uuid,
  p_branch uuid,
  p_date date,
  p_currency text,
  p_amount_minor text,
  p_party text,
  p_memo text,
  p_key text
) returns uuid
language plpgsql
security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $function$
declare
  v_name text;
  v_currency text;
  v_notes text;
  v_amount bigint;
  v_request_hash bytea;
  v_contact public.contacts%rowtype;
  v_settings public.org_settings%rowtype;
  v_entry uuid;
  v_lines jsonb;
begin
  if auth.uid() is null or not public.has_role(
    p_org, array['owner','admin','accountant']::public.member_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  v_name := coalesce(nullif(btrim(p_party), ''), 'دائن');
  v_currency := upper(p_currency);
  v_notes := nullif(btrim(coalesce(p_memo, '')), '');

  if p_date is null
     or v_name is null or length(v_name) not between 1 and 200
     or p_currency is null or length(p_currency) <> 3
     or p_amount_minor is null or p_amount_minor !~ '^[1-9][0-9]{0,17}$'
     or p_key is null or length(btrim(p_key)) not between 1 and 150 then
    raise exception 'invalid smart debt details' using errcode = '22023';
  end if;

  v_amount := p_amount_minor::bigint;

  if not exists (
    select 1
    from public.organization_currencies
    where org_id = p_org and currency_code = v_currency and enabled
  ) then
    raise exception 'currency is not enabled for this organization' using errcode = '22023';
  end if;

  if p_branch is not null and not exists (
    select 1 from public.branches where id = p_branch and org_id = p_org
  ) then
    raise exception 'invalid branch' using errcode = '22023';
  end if;

  -- Serialize same-key retries before checking/inserting the contact.
  perform pg_advisory_xact_lock(
    hashtextextended(p_org::text || ':smart-debt-in:' || p_key, 0)
  );

  -- Keep the exact request fingerprint format used by create_contact().
  v_request_hash := extensions.digest(convert_to(jsonb_build_object(
    'name', v_name,
    'kind', 'customer',
    'currency', v_currency,
    'phone', null,
    'email', null,
    'credit_limit', '0',
    'notes', p_memo,
    'opening', v_amount,
    'side', 'receivable',
    'due', null,
    'branch', p_branch
  )::text, 'UTF8'), 'sha256');

  select * into v_contact
  from public.contacts
  where org_id = p_org and creation_key = p_key
  for update;

  if found then
    if v_contact.request_hash is distinct from v_request_hash then
      raise exception 'idempotency key reused with different contact data' using errcode = '23505';
    end if;

    -- The legacy contact fingerprint intentionally excludes posting date.
    -- Bind retries to the original opening journal date separately, preserving
    -- compatibility with contacts created by the previous wrapper.
    if not exists (
      select 1
      from public.contact_transactions ct
      join public.journal_entries je
        on je.id = ct.journal_entry_id and je.org_id = ct.org_id
      where ct.org_id = p_org
        and ct.contact_id = v_contact.id
        and ct.kind = 'opening_balance'
        and ct.idempotency_key = p_key || ':opening'
        and ct.amount_minor = v_amount
        and ct.currency = v_currency
        and ct.branch_id is not distinct from p_branch
        and je.entry_date = p_date
    ) then
      raise exception 'idempotency key reused with a different opening debt date or amount' using errcode = '23505';
    end if;

    return v_contact.id;
  end if;

  select * into v_settings
  from public.org_settings
  where org_id = p_org;

  if not found
     or v_settings.receivable_account_id is null
     or v_settings.opening_balance_account_id is null then
    raise exception 'configure receivable and opening equity accounts first' using errcode = '22023';
  end if;

  insert into public.contacts(
    org_id, name, kind, phone, email, currency, credit_limit_minor, notes,
    created_by, creation_key, request_hash
  ) values (
    p_org, v_name, 'customer', null, null, v_currency, 0, v_notes,
    auth.uid(), p_key, v_request_hash
  ) returning * into v_contact;

  v_lines := jsonb_build_array(
    jsonb_build_object(
      'account_id', v_settings.receivable_account_id,
      'currency', v_currency,
      'debit', v_amount::text,
      'credit', '0'
    ),
    jsonb_build_object(
      'account_id', v_settings.opening_balance_account_id,
      'currency', v_currency,
      'debit', '0',
      'credit', v_amount::text
    )
  );

  -- Critical correction: use p_date, never the database session's current_date.
  v_entry := public.post_journal_entry(
    p_org,
    p_branch,
    p_date,
    'Opening balance - ' || v_name,
    p_key || ':opening-gl',
    v_lines
  );

  insert into public.contact_transactions(
    org_id, contact_id, branch_id, account_side, kind, currency,
    amount_minor, direction, due_date, source_type, source_id,
    journal_entry_id, idempotency_key, request_hash, created_by
  ) values (
    p_org, v_contact.id, p_branch, 'receivable', 'opening_balance', v_currency,
    v_amount, 1, null, 'opening_balance', v_contact.id,
    v_entry, p_key || ':opening', v_request_hash, auth.uid()
  );

  insert into public.audit_logs(org_id, actor, action, entity, entity_id, data)
  values (
    p_org, auth.uid(), 'create', 'contact', v_contact.id,
    jsonb_build_object(
      'kind', 'customer',
      'currency', v_currency,
      'opening_balance_minor', v_amount::text,
      'opening_side', 'receivable',
      'entry_date', p_date
    )
  );

  return v_contact.id;
end;
$function$;

revoke all on function public.post_smart_debt_in(uuid,uuid,date,text,text,text,text,text) from public, anon;
grant execute on function public.post_smart_debt_in(uuid,uuid,date,text,text,text,text,text) to authenticated;

-- General journal reversals are restricted to standalone/manual entries.
-- Source-linked invoices, party movements, inventory operations, and cashbox
-- transfers must be reversed through their own document workflow; reversing
-- only their journal lines would desynchronize subsidiary ledgers or stock.
create or replace function public.reverse_journal_entry(
  p_entry uuid,
  p_key text,
  p_memo text default null,
  p_date date default null
) returns uuid
language plpgsql
security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $function$
declare
  e public.journal_entries%rowtype;
  v_id uuid;
  v_old_id uuid;
  v_old_hash bytea;
  v_hash bytea;
begin
  select * into e
  from public.journal_entries
  where id = p_entry;
  if not found or not public.has_role(
    e.org_id, array['owner','admin','accountant']::public.member_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  select * into e
  from public.journal_entries
  where id = p_entry
  for update;
  if not found then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if p_key is null or length(btrim(p_key)) = 0 or length(p_key) > 200 then
    raise exception 'idempotency key must be 1-200 characters' using errcode = '22023';
  end if;

  v_hash := extensions.digest(convert_to(
    'reverse|' || p_entry::text || '|' || coalesce(p_date::text, '') || '|' || coalesce(p_memo, ''),
    'UTF8'
  ), 'sha256');

  perform pg_advisory_xact_lock(hashtextextended(e.org_id::text || ':journal:' || p_key, 0));

  select id, request_hash
  into v_old_id, v_old_hash
  from public.journal_entries
  where org_id = e.org_id and idempotency_key = p_key;
  if found then
    if v_old_hash is distinct from v_hash then
      raise exception 'idempotency key already used by a different request' using errcode = '23505';
    end if;
    return v_old_id;
  end if;

  if exists (
    select 1 from public.journal_entries where reverses_entry_id = p_entry
  ) then
    raise exception 'entry already reversed' using errcode = '23505';
  end if;

  if exists (
    select 1 from public.invoices i
    where i.org_id = e.org_id
      and (i.journal_entry_id = p_entry or i.settlement_journal_entry_id = p_entry)
  ) or exists (
    select 1 from public.contact_transactions t
    where t.org_id = e.org_id and t.journal_entry_id = p_entry
  ) or exists (
    select 1 from public.audit_logs a
    where a.org_id = e.org_id
      and (
        (a.action = 'inventory_adjustment'
          and a.data->'result'->>'journal_entry_id' = p_entry::text)
        or (a.action = 'cashbox_transfer' and a.entity_id = p_entry)
        or (a.action = 'barcode_stock_in'
          and (a.data->>'key') || ':ledger' = e.idempotency_key)
      )
  ) or e.idempotency_key like '%:sales-ledger'
    or e.idempotency_key like '%:purchase-ledger'
    or e.idempotency_key like '%:ledger' then
    raise exception
      'source-linked journal entries must be reversed from their originating invoice, party, or inventory workflow'
      using errcode = '55000';
  end if;

  perform a.id
  from public.accounts a
  where a.org_id = e.org_id
    and a.id in (
      select distinct jl.account_id
      from public.journal_lines jl
      where jl.entry_id = e.id
    )
  order by a.id
  for update;

  insert into public.journal_entries(
    org_id, branch_id, entry_date, memo, idempotency_key,
    request_hash, reverses_entry_id, created_by
  )
  values (
    e.org_id, e.branch_id,
    coalesce(p_date, (now() at time zone 'UTC')::date),
    coalesce(p_memo, 'Reversal of ' || e.id),
    p_key, v_hash, e.id, auth.uid()
  )
  returning id into v_id;

  insert into public.journal_lines(entry_id, org_id, account_id, currency, debit, credit)
  select v_id, org_id, account_id, currency, credit, debit
  from public.journal_lines
  where entry_id = e.id;

  insert into public.audit_logs(org_id, actor, action, entity, entity_id, data)
  values (
    e.org_id, auth.uid(), 'reverse', 'journal_entry', e.id,
    jsonb_build_object('reversal', v_id)
  );

  return v_id;
end;
$function$;

revoke all on function public.reverse_journal_entry(uuid,text,text,date) from public, anon;
grant execute on function public.reverse_journal_entry(uuid,text,text,date) to authenticated;

comment on function public.post_smart_debt_in(uuid,uuid,date,text,text,text,text,text) is
  'Creates a customer opening debt and balanced journal using the caller-supplied posting date; idempotent by organization and key.';

commit;
