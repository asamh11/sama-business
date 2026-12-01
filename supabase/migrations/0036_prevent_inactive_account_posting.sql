-- 0036: block new journal postings to archived accounts.
-- Historical entries and dedicated reversals remain immutable/available.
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

  -- Locking alone is not enough: archived accounts must not receive new
  -- postings. Reversals remain permitted through the dedicated reversal path.
  select count(*) into v_bad
  from (
    select distinct l.account_id
    from jsonb_to_recordset(p_lines) as l(account_id uuid, currency text, debit bigint, credit bigint)
  ) requested
  join public.accounts a
    on a.id = requested.account_id
   and a.org_id = p_org
  where not a.is_active;

  if v_bad > 0 then
    raise exception 'cannot post to an inactive account' using errcode = '55000';
  end if;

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

comment on function public.post_journal_entry(uuid,uuid,date,text,text,jsonb) is
  'Canonical balanced, idempotent, organization-scoped journal posting; refuses inactive accounts and enforces the cashbox ledger guard.';

commit;
