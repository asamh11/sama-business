-- 0047: prevent journal-only reversal of source-linked financial operations.
-- Reversing only the GL entry would leave invoices, stock movements, party
-- balances, and payment allocations posted, breaking subledger reconciliation.
begin;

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
  v_source_entry uuid;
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

  if e.reverses_entry_id is not null then
    raise exception 'reversal entries cannot be reversed; create a new correcting journal entry'
      using errcode = '55000';
  end if;

  -- Follow one reversal link so reversing a historical reversal cannot bypass
  -- the source-document guard and silently re-open its financial effect.
  v_source_entry := coalesce(e.reverses_entry_id,e.id);

  -- A journal-only reversal is unsafe for source-linked operations: their
  -- stock movements, invoice status, party balances, and payment allocations
  -- are immutable and would remain posted. Those documents need dedicated
  -- credit-note/refund/reversal workflows before they can be reversed.
  if exists (
    select 1 from public.invoices i
    where i.org_id=e.org_id
      and (i.journal_entry_id=v_source_entry or i.settlement_journal_entry_id=v_source_entry)
  ) then
    raise exception 'invoice journal entries must be reversed through a document-level credit/refund workflow'
      using errcode = '55000';
  end if;

  if exists (
    select 1 from public.contact_transactions ct
    where ct.org_id=e.org_id and ct.journal_entry_id=v_source_entry
  ) then
    raise exception 'party ledger entries must be reversed through a contact-ledger reversal workflow'
      using errcode = '55000';
  end if;

  if exists (
    select 1 from public.audit_logs al
    where al.org_id=e.org_id
      and al.action='cashbox_transfer'
      and al.entity_id=v_source_entry
  ) then
    raise exception 'cashbox transfers require a dedicated transfer reversal workflow'
      using errcode = '55000';
  end if;

  if exists (
    select 1 from public.audit_logs al
    where al.org_id=e.org_id
      and al.action='inventory_adjustment'
      and al.data #>> '{result,journal_entry_id}'=v_source_entry::text
  ) then
    raise exception 'inventory adjustments require a compensating stock adjustment'
      using errcode = '55000';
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

revoke all on function public.reverse_journal_entry(uuid,text,text,date) from public,anon;
grant execute on function public.reverse_journal_entry(uuid,text,text,date) to authenticated;

comment on function public.reverse_journal_entry(uuid,text,text,date) is
  'Reverses manual journal entries only; source-linked invoice, party, cashbox-transfer and inventory-adjustment entries require document-level compensating workflows.';

commit;
