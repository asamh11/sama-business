-- 0025: safe cashbox transfers with serialized account posting and available-balance checks.
-- All ledger posting primitives acquire account-row locks in deterministic order.
-- Cashbox transfer verifies the source balance while those locks are held.
begin;

create or replace function public.post_journal_entry(
  p_org uuid,
  p_branch uuid,
  p_date date,
  p_memo text,
  p_key text,
  p_lines jsonb
) returns uuid
language plpgsql
security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $function$
declare
  v_id uuid;
  v_old_id uuid;
  v_old_hash bytea;
  v_hash bytea;
  v_bad integer;
begin
  if not public.has_role(p_org, array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_key is null or length(btrim(p_key)) = 0 or length(p_key) > 200 then
    raise exception 'idempotency key must be 1-200 characters' using errcode = '22023';
  end if;
  if p_date is null then
    raise exception 'entry date required' using errcode = '22023';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) < 2 then
    raise exception 'an entry needs at least 2 lines' using errcode = '22023';
  end if;

  select count(*) into v_bad
  from jsonb_to_recordset(p_lines) as l(account_id uuid, currency text, debit bigint, credit bigint)
  where l.account_id is null or l.currency is null
     or coalesce(l.debit, 0) < 0 or coalesce(l.credit, 0) < 0
     or (coalesce(l.debit, 0) > 0) = (coalesce(l.credit, 0) > 0);
  if v_bad > 0 then
    raise exception 'every line needs account_id, currency and exactly one positive debit or credit'
      using errcode = '22023';
  end if;

  select count(*) into v_bad from (
    select 1
    from jsonb_to_recordset(p_lines) as l(account_id uuid, currency text, debit bigint, credit bigint)
    group by l.currency
    having sum(coalesce(l.debit, 0)) <> sum(coalesce(l.credit, 0))
  ) x;
  if v_bad > 0 then
    raise exception 'entry is not balanced per currency' using errcode = '22023';
  end if;

  -- Canonical order-independent request fingerprint, preserved from 0002.
  select extensions.digest(convert_to(jsonb_build_object(
      'branch', p_branch, 'date', p_date, 'memo', p_memo,
      'lines', (
        select jsonb_agg(jsonb_build_object(
                 'a', l.account_id, 'c', l.currency,
                 'd', coalesce(l.debit, 0), 'k', coalesce(l.credit, 0)
               )
               order by l.account_id, l.currency, coalesce(l.debit, 0), coalesce(l.credit, 0))
        from jsonb_to_recordset(p_lines) as l(account_id uuid, currency text, debit bigint, credit bigint)
      )
    )::text, 'UTF8'), 'sha256')
  into v_hash;

  -- Serialize retries with the same idempotency key before locking accounts.
  perform pg_advisory_xact_lock(hashtextextended(p_org::text || ':journal:' || p_key, 0));

  select id, request_hash
  into v_old_id, v_old_hash
  from public.journal_entries
  where org_id = p_org and idempotency_key = p_key;
  if found then
    if v_old_hash is distinct from v_hash then
      raise exception 'idempotency key already used by a different request' using errcode = '23505';
    end if;
    return v_old_id;
  end if;

  -- Serialize concurrent postings that touch the same accounts, in one stable order.
  perform a.id
  from public.accounts a
  where a.org_id = p_org
    and a.id in (
      select distinct l.account_id
      from jsonb_to_recordset(p_lines) as l(account_id uuid, currency text, debit bigint, credit bigint)
    )
  order by a.id
  for update;

  insert into public.journal_entries(
    org_id, branch_id, entry_date, memo, idempotency_key, request_hash, created_by
  )
  values (p_org, p_branch, p_date, p_memo, p_key, v_hash, auth.uid())
  returning id into v_id;

  insert into public.journal_lines(entry_id, org_id, account_id, currency, debit, credit)
  select v_id, p_org, l.account_id, l.currency, coalesce(l.debit, 0), coalesce(l.credit, 0)
  from jsonb_to_recordset(p_lines) as l(account_id uuid, currency text, debit bigint, credit bigint);

  insert into public.audit_logs(org_id, actor, action, entity, entity_id, data)
  values (
    p_org, auth.uid(), 'post', 'journal_entry', v_id,
    jsonb_build_object('key', p_key, 'lines', jsonb_array_length(p_lines))
  );
  return v_id;
end;
$function$;

revoke all on function public.post_journal_entry(uuid,uuid,date,text,text,jsonb) from public, anon;
grant execute on function public.post_journal_entry(uuid,uuid,date,text,text,jsonb) to authenticated;

drop function if exists public.reverse_journal_entry(uuid, text, text);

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
  -- Authorize before acquiring a row lock.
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

  -- A reversal touches the same accounts as its original entry.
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
  values (e.org_id, auth.uid(), 'reverse', 'journal_entry', e.id, jsonb_build_object('reversal', v_id));

  return v_id;
end;
$function$;

revoke all on function public.reverse_journal_entry(uuid,text,text,date) from public, anon;
grant execute on function public.reverse_journal_entry(uuid,text,text,date) to authenticated;

create or replace function public.transfer_cashbox_balance(
  p_org uuid,
  p_source_cashbox uuid,
  p_destination_cashbox uuid,
  p_amount_minor text,
  p_date date,
  p_memo text,
  p_key text
) returns uuid
language plpgsql
security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $function$
declare
  v_source_account uuid;
  v_destination_account uuid;
  v_source_branch uuid;
  v_destination_branch uuid;
  v_source_currency text;
  v_destination_currency text;
  v_source_name text;
  v_destination_name text;
  v_source_type public.account_type;
  v_destination_type public.account_type;
  v_source_active boolean;
  v_destination_active boolean;
  v_amount bigint;
  v_source_balance numeric;
  v_request_hash bytea;
  v_existing_hash text;
  v_existing_entry uuid;
  v_memo text;
  v_entry uuid;
  v_lines jsonb;
begin
  if auth.uid() is null or not public.has_role(
    p_org,array['owner','admin','accountant','cashier']::public.member_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if p_source_cashbox is null or p_destination_cashbox is null
     or p_source_cashbox=p_destination_cashbox
     or p_date is null
     or coalesce(btrim(p_key),'') = ''
     or length(btrim(p_key)) > 150
     or p_amount_minor is null
     or p_amount_minor !~ '^[1-9][0-9]{0,18}$' then
    raise exception 'invalid cashbox transfer input' using errcode = '22023';
  end if;
  if p_amount_minor::numeric > 9223372036854775807::numeric then
    raise exception 'transfer amount is out of range' using errcode = '22003';
  end if;
  if p_memo is not null and length(btrim(p_memo)) > 180 then
    raise exception 'transfer memo is too long' using errcode = '22023';
  end if;

  v_amount := p_amount_minor::bigint;
  v_request_hash := extensions.digest(convert_to(jsonb_build_object(
    'org',p_org,
    'source_cashbox',p_source_cashbox,
    'destination_cashbox',p_destination_cashbox,
    'amount_minor',v_amount::text,
    'date',p_date,
    'memo',coalesce(btrim(p_memo),'')
  )::text,'UTF8'),'sha256');

  perform pg_advisory_xact_lock(hashtextextended(
    p_org::text||':cashbox-transfer:'||btrim(p_key),0
  ));

  select al.entity_id,al.data->>'request_hash'
  into v_existing_entry,v_existing_hash
  from public.audit_logs al
  where al.org_id=p_org
    and al.action='cashbox_transfer'
    and al.data->>'key'=btrim(p_key)
  order by al.id desc
  limit 1;

  if v_existing_entry is not null then
    if v_existing_hash <> encode(v_request_hash,'hex') then
      raise exception 'idempotency key reused with different transfer data' using errcode = '23505';
    end if;
    return v_existing_entry;
  end if;

  if exists (
    select 1 from public.journal_entries
    where org_id=p_org and idempotency_key=btrim(p_key)
  ) then
    raise exception 'idempotency key already belongs to another journal operation' using errcode = '23505';
  end if;

  select cb.account_id,cb.branch_id,cb.currency,cb.name,a.type,a.is_active
  into v_source_account,v_source_branch,v_source_currency,v_source_name,v_source_type,v_source_active
  from public.cashboxes cb
  join public.accounts a on a.id=cb.account_id and a.org_id=cb.org_id
  where cb.id=p_source_cashbox and cb.org_id=p_org;

  if not found then
    raise exception 'source cashbox not found in this organization' using errcode = '22023';
  end if;

  select cb.account_id,cb.branch_id,cb.currency,cb.name,a.type,a.is_active
  into v_destination_account,v_destination_branch,v_destination_currency,
       v_destination_name,v_destination_type,v_destination_active
  from public.cashboxes cb
  join public.accounts a on a.id=cb.account_id and a.org_id=cb.org_id
  where cb.id=p_destination_cashbox and cb.org_id=p_org;

  if not found then
    raise exception 'destination cashbox not found in this organization' using errcode = '22023';
  end if;

  if v_source_branch is null or v_destination_branch is null
     or v_source_branch<>v_destination_branch then
    raise exception 'cashbox transfers require two cashboxes in the same assigned branch' using errcode = '22023';
  end if;
  if v_source_currency<>v_destination_currency then
    raise exception 'cashbox currencies must match' using errcode = '22023';
  end if;
  if v_source_account=v_destination_account then
    raise exception 'cashboxes must use different ledger accounts' using errcode = '22023';
  end if;
  if v_source_type<>'asset' or v_destination_type<>'asset'
     or not v_source_active or not v_destination_active then
    raise exception 'both cashboxes must use active asset accounts' using errcode = '22023';
  end if;

  -- Match the global ledger posting lock order (idempotency key, then accounts).
  perform pg_advisory_xact_lock(hashtextextended(p_org::text || ':journal:' || btrim(p_key), 0));

  -- Lock both accounts in one deterministic order, then read the current ledger balance.
  perform a.id
  from public.accounts a
  where a.org_id=p_org
    and a.id in (v_source_account,v_destination_account)
  order by a.id
  for update;

  select coalesce(sum(jl.debit::numeric-jl.credit::numeric),0)
  into v_source_balance
  from public.journal_lines jl
  where jl.org_id=p_org
    and jl.account_id=v_source_account
    and jl.currency=v_source_currency;

  if v_source_balance < v_amount::numeric then
    raise exception 'insufficient source cashbox balance' using errcode = '23514';
  end if;

  v_memo := 'Internal cashbox transfer: '||v_source_name||' -> '||v_destination_name;
  if coalesce(btrim(p_memo),'')<>'' then
    v_memo := v_memo||' — '||btrim(p_memo);
  end if;

  v_lines := jsonb_build_array(
    jsonb_build_object('account_id',v_destination_account,'currency',v_source_currency,'debit',v_amount::text,'credit','0'),
    jsonb_build_object('account_id',v_source_account,'currency',v_source_currency,'debit','0','credit',v_amount::text)
  );

  v_entry := public.post_journal_entry(
    p_org,v_source_branch,p_date,v_memo,btrim(p_key),v_lines
  );

  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values (
    p_org,auth.uid(),'cashbox_transfer','journal_entry',v_entry,
    jsonb_build_object(
      'key',btrim(p_key),
      'request_hash',encode(v_request_hash,'hex'),
      'source_cashbox_id',p_source_cashbox,
      'destination_cashbox_id',p_destination_cashbox,
      'source_account_id',v_source_account,
      'destination_account_id',v_destination_account,
      'currency',v_source_currency,
      'amount_minor',v_amount::text,
      'branch_id',v_source_branch
    )
  );

  return v_entry;
end;
$function$;

revoke all on function public.transfer_cashbox_balance(uuid,uuid,uuid,text,date,text,text) from public,anon;
grant execute on function public.transfer_cashbox_balance(uuid,uuid,uuid,text,date,text,text) to authenticated;

comment on function public.post_journal_entry(uuid,uuid,date,text,text,jsonb) is
  'Canonical balanced journal posting primitive. Locks affected account rows in deterministic order to serialize concurrent ledger postings.';
comment on function public.reverse_journal_entry(uuid,text,text,date) is
  'Reverses an immutable journal entry after locking its affected accounts in deterministic order.';
comment on function public.transfer_cashbox_balance(uuid,uuid,uuid,text,date,text,text) is
  'Idempotent same-branch cashbox transfer. Verifies source asset balance under account locks and posts a balanced asset-to-asset journal entry without P&L impact.';

commit;
