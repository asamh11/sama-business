-- 0029: guarded, additive restore of the pre-reset business archive.
-- This migration ONLY installs a private restore routine. It does not run it.
-- The routine preserves source IDs and posted journals, rebuilds branch/currency
-- cashboxes, restores party opening balances, and adds only the GL adjustments
-- required to reconcile those balances to the imported control-account totals.
-- It creates a private before-image of every public table it changes.
begin;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists private.legacy_restore_runs (
  source_schema text primary key,
  source_hash text not null,
  organization_count integer not null,
  restored_at timestamptz not null default now()
);

create table if not exists private.legacy_restore_backup_manifest (
  table_name text primary key,
  captured_at timestamptz not null default now(),
  row_count bigint not null,
  content_hash text not null
);

create or replace function private.restore_sama_pre_reset_20261128()
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions, auth, private, pg_temp
as $function$
declare
  v_source_schema constant text := 'sama_pre_reset_20261128';
  v_source_hash text;
  v_saved_hash text;
  v_org_count integer;
  v_user_id uuid;
  v_previous_sub text;
  v_previous_role text;
  v_previous_claims text;
  v_org_id uuid;
  v_default_branch uuid;
  v_base_currency text;
  v_table_name text;
  v_backup_name text;
  v_rows bigint;
  v_table_hash text;
  v_old_cash_account uuid;
  v_cash_account uuid;
  v_cash_code integer;
  v_cash_group record;
  v_branch_name text;
  v_cash_started boolean;
  v_old_account_id uuid;
  v_side text;
  v_currency text;
  v_control_account uuid;
  v_opening_account uuid;
  v_target_balance numeric;
  v_ledger_balance numeric;
  v_difference numeric;
  v_entry_id uuid;
  v_entry_date date;
  v_actor uuid;
  v_hash bytea;
  v_imported_entries integer := 0;
  v_imported_lines integer := 0;
  v_imported_contacts integer := 0;
  v_imported_contact_transactions integer := 0;
  v_opening_adjustments integer := 0;
  v_cashboxes integer := 0;
  v_accounts integer := 0;
  v_branches integer := 0;
  v_audit_logs integer := 0;
  v_activation_codes integer := 0;
  v_ai_usage_logs integer := 0;
  v_bootstrapped integer := 0;
begin
  v_previous_sub := current_setting('request.jwt.claim.sub', true);
  v_previous_role := current_setting('request.jwt.claim.role', true);
  v_previous_claims := current_setting('request.jwt.claims', true);

  perform pg_advisory_xact_lock(
    hashtextextended('sama-legacy-archive-restore-20261128', 0)
  );

  if to_regnamespace(v_source_schema) is null then
    raise exception 'Legacy archive schema % is not present; nothing was changed', v_source_schema;
  end if;

  if to_regclass(v_source_schema || '.organizations') is null
     or to_regclass(v_source_schema || '.branches') is null
     or to_regclass(v_source_schema || '.accounts') is null
     or to_regclass(v_source_schema || '.memberships') is null
     or to_regclass(v_source_schema || '.subscriptions') is null
     or to_regclass(v_source_schema || '.journal_entries') is null
     or to_regclass(v_source_schema || '.journal_lines') is null
     or to_regclass(v_source_schema || '.contacts') is null
     or to_regclass(v_source_schema || '.org_settings') is null
     or to_regclass(v_source_schema || '.audit_logs') is null
     or to_regclass(v_source_schema || '.activation_codes') is null
     or to_regclass(v_source_schema || '.platform_owners') is null
     or to_regclass(v_source_schema || '.currencies') is null
     or to_regclass(v_source_schema || '.ai_usage_logs') is null then
    raise exception 'Legacy archive is incomplete; refusing a partial restore';
  end if;

  select count(*) into v_org_count
  from sama_pre_reset_20261128.organizations;

  if v_org_count = 0 then
    raise exception 'Legacy archive contains no organizations';
  end if;

  -- A stable digest makes the operation idempotent and detects archive edits
  -- after a successful import.
  select encode(
    extensions.digest(
      convert_to(
        concat_ws(E'\n',
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.id) from sama_pre_reset_20261128.organizations x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.id) from sama_pre_reset_20261128.branches x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.id) from sama_pre_reset_20261128.accounts x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.org_id, x.user_id) from sama_pre_reset_20261128.memberships x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.org_id) from sama_pre_reset_20261128.subscriptions x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.id) from sama_pre_reset_20261128.journal_entries x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.id) from sama_pre_reset_20261128.journal_lines x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.id) from sama_pre_reset_20261128.contacts x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.org_id) from sama_pre_reset_20261128.org_settings x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.id) from sama_pre_reset_20261128.audit_logs x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.code_hash) from sama_pre_reset_20261128.activation_codes x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.user_id) from sama_pre_reset_20261128.platform_owners x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.code) from sama_pre_reset_20261128.currencies x), ''),
          coalesce((select string_agg(to_jsonb(x)::text, E'\n' order by x.id) from sama_pre_reset_20261128.ai_usage_logs x), '')
        ),
        'UTF8'
      ),
      'sha256'
    ),
    'hex'
  ) into v_source_hash;

  select source_hash into v_saved_hash
  from private.legacy_restore_runs
  where source_schema = v_source_schema;

  if found then
    if v_saved_hash <> v_source_hash then
      raise exception 'Legacy archive changed after it was restored; refusing to import it again';
    end if;
    return jsonb_build_object(
      'status', 'already_restored',
      'source_schema', v_source_schema,
      'source_hash', v_source_hash,
      'organizations', v_org_count
    );
  end if;

  -- The restore is all-or-nothing. If IDs are already present without our
  -- manifest, that is an ambiguous partial import and must be reviewed manually.
  if exists (
    select 1
    from sama_pre_reset_20261128.organizations old_org
    join public.organizations live_org on live_org.id = old_org.id
  ) then
    raise exception 'At least one legacy organization ID already exists in the live schema without a restore manifest';
  end if;

  -- Source and relationship validation.
  if exists (
    select 1 from sama_pre_reset_20261128.organizations
    where name is null or length(btrim(name)) not between 1 and 200
       or base_currency is null
  ) then
    raise exception 'Legacy organization name or base currency is invalid';
  end if;

  if exists (
    select 1 from sama_pre_reset_20261128.organizations o
    left join public.currencies c on c.code = o.base_currency and c.is_active
    where c.code is null
  ) then
    raise exception 'A legacy organization uses an unknown or inactive base currency';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.currencies old_currency
    left join public.currencies live_currency on live_currency.code = old_currency.code
    where live_currency.code is null
       or not live_currency.is_active
       or live_currency.decimals <> old_currency.decimals
  ) then
    raise exception 'A legacy currency is missing, inactive, or has a different minor-unit precision';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.organizations o
    where (
      exists (select 1 from sama_pre_reset_20261128.journal_entries e where e.org_id = o.id)
      or exists (select 1 from sama_pre_reset_20261128.contacts c where c.org_id = o.id)
    )
    and not exists (
      select 1 from sama_pre_reset_20261128.org_settings s where s.org_id = o.id
    )
  ) then
    raise exception 'A populated legacy organization is missing its account-control mapping';
  end if;

  if exists (
    select 1 from sama_pre_reset_20261128.branches old_row
    join public.branches live_row on live_row.id = old_row.id
  ) or exists (
    select 1 from sama_pre_reset_20261128.accounts old_row
    join public.accounts live_row on live_row.id = old_row.id
  ) or exists (
    select 1 from sama_pre_reset_20261128.journal_entries old_row
    join public.journal_entries live_row on live_row.id = old_row.id
  ) or exists (
    select 1 from sama_pre_reset_20261128.contacts old_row
    join public.contacts live_row on live_row.id = old_row.id
  ) then
    raise exception 'A legacy row ID already exists in a live destination table; refusing an ambiguous merge';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.activation_codes old_code
    join public.activation_codes live_code on live_code.code_hash = old_code.code_hash
    where live_code.plan_code is distinct from old_code.plan_code
       or live_code.months is distinct from old_code.months
       or live_code.agent_id is distinct from old_code.agent_id
       or live_code.redeemed_org is distinct from old_code.redeemed_org
       or live_code.redeemed_at is distinct from old_code.redeemed_at
  ) then
    raise exception 'A legacy activation code hash conflicts with different live activation-code data';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.organizations o
    left join sama_pre_reset_20261128.memberships m on m.org_id = o.id
    group by o.id
    having count(m.user_id) <> 1
  ) then
    raise exception 'Each legacy organization must have exactly one archived member before role restoration';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.memberships m
    left join auth.users u on u.id = m.user_id
    where u.id is null
  ) then
    raise exception 'A legacy membership references a user that no longer exists in Supabase Auth';
  end if;

  if exists (
    select 1 from sama_pre_reset_20261128.organizations o
    left join sama_pre_reset_20261128.subscriptions s on s.org_id = o.id
    left join public.plans p on p.code = s.plan_code
    where s.org_id is null or p.code is null
  ) then
    raise exception 'A legacy organization has no valid subscription plan';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.accounts
    where code is null or code !~ '^[1-5][0-9]*$'
       or name is null or length(btrim(name)) not between 1 and 200
  ) then
    raise exception 'A legacy account code or name cannot be mapped safely to the modern chart';
  end if;

  if exists (
    select 1 from sama_pre_reset_20261128.accounts
    group by org_id, code having count(*) > 1
  ) then
    raise exception 'Duplicate legacy account codes exist inside an organization';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.branches b
    left join sama_pre_reset_20261128.organizations o on o.id = b.org_id
    where o.id is null or b.name is null or length(btrim(b.name)) not between 1 and 200
  ) then
    raise exception 'A legacy branch has an invalid organization reference or name';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.org_settings s
    left join sama_pre_reset_20261128.accounts r on r.id = s.receivable_account_id and r.org_id = s.org_id
    left join sama_pre_reset_20261128.accounts p on p.id = s.payable_account_id and p.org_id = s.org_id
    left join sama_pre_reset_20261128.accounts a on a.id = s.sales_account_id and a.org_id = s.org_id
    left join sama_pre_reset_20261128.accounts t on t.id = s.tax_account_id and t.org_id = s.org_id
    left join sama_pre_reset_20261128.accounts i on i.id = s.inventory_account_id and i.org_id = s.org_id
    left join sama_pre_reset_20261128.accounts c on c.id = s.cogs_account_id and c.org_id = s.org_id
    where r.id is null or p.id is null or a.id is null
       or t.id is null or i.id is null or c.id is null
  ) then
    raise exception 'Legacy account settings contain a missing or cross-organization account reference';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.journal_entries e
    left join sama_pre_reset_20261128.organizations o on o.id = e.org_id
    left join sama_pre_reset_20261128.branches b on b.id = e.branch_id and b.org_id = e.org_id
    left join auth.users u on u.id = e.created_by
    where o.id is null
       or (e.branch_id is not null and b.id is null)
       or u.id is null
       or coalesce(btrim(e.idempotency_key), '') = ''
  ) then
    raise exception 'Legacy journal entry contains a missing organization, branch, creator, or idempotency key';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.journal_entries e
    left join sama_pre_reset_20261128.journal_entries reversed
      on reversed.id = e.reverses_entry_id and reversed.org_id = e.org_id
    where e.reverses_entry_id is not null and reversed.id is null
  ) then
    raise exception 'A legacy reversal references a missing journal entry';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.journal_entries child
    join sama_pre_reset_20261128.journal_entries parent
      on parent.id = child.reverses_entry_id and parent.org_id = child.org_id
    where child.reverses_entry_id is not null
      and parent.reverses_entry_id is not null
  ) then
    raise exception 'Nested legacy reversal chains are not supported by this restore path';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.journal_lines l
    left join sama_pre_reset_20261128.journal_entries e
      on e.id = l.entry_id and e.org_id = l.org_id
    left join sama_pre_reset_20261128.accounts a
      on a.id = l.account_id and a.org_id = l.org_id
    left join public.currencies c on c.code = l.currency and c.is_active
    where e.id is null or a.id is null or c.code is null
       or l.debit < 0 or l.credit < 0
       or (l.debit > 0 and l.credit > 0)
       or (l.debit = 0 and l.credit = 0)
  ) then
    raise exception 'A legacy journal line has an invalid account, currency, amount, or entry reference';
  end if;

  if exists (
    select 1
    from (
      select l.entry_id, l.org_id, l.currency,
             count(*) as line_count, sum(l.debit) as debits, sum(l.credit) as credits
      from sama_pre_reset_20261128.journal_lines l
      group by l.entry_id, l.org_id, l.currency
    ) q
    where q.line_count < 2 or q.debits <> q.credits
  ) then
    raise exception 'The legacy journal is unbalanced; restore cancelled to avoid changing historical accounting';
  end if;

  if exists (
    select 1 from sama_pre_reset_20261128.contacts c
    left join sama_pre_reset_20261128.organizations o on o.id = c.org_id
    left join public.currencies currency on currency.code = c.currency and currency.is_active
    where o.id is null or currency.code is null
       or c.name is null or length(btrim(c.name)) not between 1 and 200
       or c.kind not in ('customer','supplier','both')
       or coalesce(c.credit_limit_minor, 0) < 0
       or c.balance_minor = '-9223372036854775808'::bigint
  ) then
    raise exception 'A legacy contact has invalid currency, type, name, credit limit, or amount range';
  end if;

  if exists (
    select 1 from sama_pre_reset_20261128.contacts
    where coalesce(balance_minor, 0) <> 0 and kind = 'both'
  ) then
    raise exception 'A legacy contact marked both customer and supplier has a nonzero balance; its debit/credit side must be resolved first';
  end if;

  if exists (
    select 1 from sama_pre_reset_20261128.contacts c
    left join sama_pre_reset_20261128.org_settings s on s.org_id = c.org_id
    where c.balance_minor <> 0
      and (s.org_id is null
        or (c.kind = 'customer' and s.receivable_account_id is null)
        or (c.kind = 'supplier' and s.payable_account_id is null))
  ) then
    raise exception 'A legacy contact opening balance has no matching receivable/payable control account';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.audit_logs l
    left join sama_pre_reset_20261128.organizations o on o.id = l.org_id
    left join auth.users u on u.id = l.actor
    where o.id is null or (l.actor is not null and u.id is null)
  ) then
    raise exception 'A legacy audit log references an unknown organization or actor';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.ai_usage_logs l
    left join sama_pre_reset_20261128.organizations o on o.id = l.org_id
    left join auth.users u on u.id = l.user_id
    where o.id is null or u.id is null
       or not exists (
         select 1 from sama_pre_reset_20261128.memberships m
         where m.org_id = l.org_id and m.user_id = l.user_id
       )
       or l.mode not in ('command','ocr','cfo')
       or l.model is null or length(btrim(l.model)) not between 1 and 160
       or l.status not in ('reserved','ok','failed','denied')
  ) then
    raise exception 'A legacy AI usage row has an invalid organization, user, mode, model, or status';
  end if;

  if exists (
    select 1
    from (
      select 'cashboxes' as table_name where exists (select 1 from sama_pre_reset_20261128.cashboxes)
      union all select 'products' where exists (select 1 from sama_pre_reset_20261128.products)
      union all select 'invoices' where exists (select 1 from sama_pre_reset_20261128.invoices)
      union all select 'invoice_lines' where exists (select 1 from sama_pre_reset_20261128.invoice_lines)
      union all select 'stock_movements' where exists (select 1 from sama_pre_reset_20261128.stock_movements)
      union all select 'contact_transactions' where exists (select 1 from sama_pre_reset_20261128.contact_transactions)
      union all select 'org_habits' where exists (select 1 from sama_pre_reset_20261128.org_habits)
      union all select 'redeem_attempts' where exists (select 1 from sama_pre_reset_20261128.redeem_attempts)
    ) unsupported
  ) then
    raise exception 'Legacy archive contains operational data not covered by this restore migration; refusing a partial import';
  end if;

  if exists (
    select 1
    from sama_pre_reset_20261128.activation_codes c
    left join public.plans p on p.code = c.plan_code
    left join auth.users u on u.id = c.agent_id
    left join sama_pre_reset_20261128.organizations o on o.id = c.redeemed_org
    where p.code is null
       or (c.agent_id is not null and u.id is null)
       or (c.redeemed_org is not null and o.id is null)
  ) then
    raise exception 'A legacy activation code references a missing plan, agent, or organization';
  end if;

  -- Save a private before-image of every live table this import can change.
  -- It is created in the same transaction as the restore: a failure rolls both back.
  for v_table_name in
    select unnest(array[
      'organizations','branches','memberships','subscriptions','accounts',
      'cashboxes','org_settings','organization_currencies','journal_entries',
      'journal_lines','contacts','contact_transactions','audit_logs',
      'activation_codes','platform_owners','ai_usage_logs'
    ]::text[])
  loop
    v_backup_name := 'legacy_restore_before_' || v_table_name;
    if to_regclass('private.' || v_backup_name) is not null then
      raise exception 'A previous private before-image exists without a completed restore manifest: %', v_backup_name;
    end if;

    execute format(
      'create table private.%I as select * from public.%I',
      v_backup_name, v_table_name
    );

    execute format(
      'select count(*), md5(coalesce(string_agg(md5(to_jsonb(t)::text), '''' order by md5(to_jsonb(t)::text)), '''')) from private.%I t',
      v_backup_name
    ) into v_rows, v_table_hash;

    insert into private.legacy_restore_backup_manifest(table_name, row_count, content_hash)
    values (v_table_name, v_rows, v_table_hash);
  end loop;

  insert into public.organizations(
    id, name, base_currency, default_currency, created_at, books_closed_through
  )
  select id, name, base_currency, base_currency, coalesce(created_at, now()), books_closed_through
  from sama_pre_reset_20261128.organizations;

  -- The old membership table had no role column. Every restored organization
  -- has exactly one archived member, so that member becomes its owner.
  insert into public.memberships(org_id, user_id, role)
  select org_id, user_id, 'owner'::public.member_role
  from sama_pre_reset_20261128.memberships;

  insert into public.subscriptions(org_id, plan_code, period_end)
  select org_id, plan_code, period_end
  from sama_pre_reset_20261128.subscriptions;

  insert into public.branches(id, org_id, name)
  select id, org_id, name
  from sama_pre_reset_20261128.branches;
  get diagnostics v_branches = row_count;

  insert into public.accounts(id, org_id, code, name, type, is_active)
  select
    id, org_id, code, name,
    case left(code, 1)
      when '1' then 'asset'::public.account_type
      when '2' then 'liability'::public.account_type
      when '3' then 'equity'::public.account_type
      when '4' then 'revenue'::public.account_type
      when '5' then 'expense'::public.account_type
    end,
    coalesce(is_active, true)
  from sama_pre_reset_20261128.accounts;
  get diagnostics v_accounts = row_count;

  -- Add the modern opening-equity and input-tax control accounts without
  -- renumbering or rewriting any legacy account.
  insert into public.accounts(org_id, code, name, type)
  select s.org_id, '3000', 'حساب الأرصدة الافتتاحية', 'equity'::public.account_type
  from sama_pre_reset_20261128.org_settings s
  where not exists (
    select 1 from public.accounts a where a.org_id = s.org_id and a.code = '3000'
  );

  insert into public.accounts(org_id, code, name, type)
  select s.org_id, '1400', 'ضريبة مدخلات قابلة للاسترداد', 'asset'::public.account_type
  from sama_pre_reset_20261128.org_settings s
  where not exists (
    select 1 from public.accounts a where a.org_id = s.org_id and a.code = '1400'
  );

  insert into public.org_settings(
    org_id, receivable_account_id, sales_account_id, tax_account_id,
    inventory_account_id, cogs_account_id, payable_account_id,
    opening_balance_account_id, input_tax_account_id
  )
  select
    s.org_id,
    s.receivable_account_id,
    s.sales_account_id,
    s.tax_account_id,
    s.inventory_account_id,
    s.cogs_account_id,
    s.payable_account_id,
    (select a.id from public.accounts a where a.org_id = s.org_id and a.code = '3000'),
    (select a.id from public.accounts a where a.org_id = s.org_id and a.code = '1400')
  from sama_pre_reset_20261128.org_settings s;

  -- Enable the current starter currencies plus every currency found in legacy
  -- journals and party balances. The accounting base currency stays default.
  insert into public.organization_currencies(org_id, currency_code, enabled, is_default)
  select distinct x.org_id, x.currency_code, true,
         x.currency_code = o.base_currency
  from (
    select id as org_id, base_currency as currency_code
    from sama_pre_reset_20261128.organizations
    union
    select id, unnest(array['USD','SYP','EUR','TRY','AED','SAR']::text[])
    from sama_pre_reset_20261128.organizations
    union
    select org_id, currency from sama_pre_reset_20261128.journal_lines
    union
    select org_id, currency from sama_pre_reset_20261128.contacts
  ) x
  join sama_pre_reset_20261128.organizations o on o.id = x.org_id
  on conflict (org_id, currency_code) do update
  set enabled = true, is_default = excluded.is_default;

  -- A modern cashbox is single-currency and branch-scoped. Legacy accounts
  -- were multi-currency, so split only the cash-account postings by
  -- branch/currency into additional asset accounts; journal amounts and
  -- entry IDs remain unchanged.
  drop table if exists pg_temp.legacy_restore_cash_map;
  create temporary table legacy_restore_cash_map (
    org_id uuid not null,
    branch_id uuid,
    currency text not null,
    account_id uuid not null
  ) on commit drop;

  for v_org_id, v_base_currency in
    select id, base_currency
    from sama_pre_reset_20261128.organizations
    order by id
  loop
    select a.id into v_old_cash_account
    from sama_pre_reset_20261128.accounts a
    where a.org_id = v_org_id and a.code = '1010';

    if v_old_cash_account is null then
      -- Empty organizations are bootstrapped below; a populated legacy
      -- organization without its historical cash account is unsafe to map.
      if exists (select 1 from sama_pre_reset_20261128.journal_entries e where e.org_id = v_org_id)
         or exists (select 1 from sama_pre_reset_20261128.org_settings s where s.org_id = v_org_id) then
        raise exception 'Legacy organization % has transactions/settings but no 1010 cash account', v_org_id;
      end if;
      continue;
    end if;

    v_cash_started := false;

    for v_cash_group in
      select e.branch_id, l.currency, max(b.name) as branch_name
      from sama_pre_reset_20261128.journal_lines l
      join sama_pre_reset_20261128.journal_entries e
        on e.id = l.entry_id and e.org_id = l.org_id
      left join sama_pre_reset_20261128.branches b
        on b.id = e.branch_id and b.org_id = e.org_id
      where l.org_id = v_org_id and l.account_id = v_old_cash_account
      group by e.branch_id, l.currency
      order by (l.currency = v_base_currency) desc, e.branch_id nulls first, l.currency
    loop
      if not v_cash_started then
        v_cash_account := v_old_cash_account;
        v_cash_started := true;
      else
        v_cash_code := 1011;
        while exists (
          select 1 from public.accounts a
          where a.org_id = v_org_id and a.code = v_cash_code::text
        ) loop
          v_cash_code := v_cash_code + 1;
        end loop;

        insert into public.accounts(org_id, code, name, type)
        values (
          v_org_id,
          v_cash_code::text,
          left('الصندوق - ' || coalesce(v_cash_group.branch_name, 'عام') || ' - ' || v_cash_group.currency, 200),
          'asset'::public.account_type
        )
        returning id into v_cash_account;
      end if;

      insert into pg_temp.legacy_restore_cash_map(org_id, branch_id, currency, account_id)
      values (v_org_id, v_cash_group.branch_id, v_cash_group.currency, v_cash_account);

      insert into public.cashboxes(org_id, branch_id, name, currency, account_id)
      values (
        v_org_id,
        v_cash_group.branch_id,
        left('الصندوق - ' || coalesce(v_cash_group.branch_name, 'عام') || ' - ' || v_cash_group.currency, 200),
        v_cash_group.currency,
        v_cash_account
      );
      v_cashboxes := v_cashboxes + 1;
    end loop;

    if not v_cash_started then
      select b.id, b.name into v_default_branch, v_branch_name
      from sama_pre_reset_20261128.branches b
      where b.org_id = v_org_id
      order by (b.name = 'الفرع الرئيسي') desc, b.id
      limit 1;

      if v_branch_name is null then
        raise exception 'Legacy cash account has no branch to attach a default cashbox to';
      end if;

      insert into pg_temp.legacy_restore_cash_map(org_id, branch_id, currency, account_id)
      values (v_org_id, v_default_branch, v_base_currency, v_old_cash_account);

      insert into public.cashboxes(org_id, branch_id, name, currency, account_id)
      values (v_org_id, v_default_branch, 'الصندوق الرئيسي', v_base_currency, v_old_cash_account);
      v_cashboxes := v_cashboxes + 1;
    end if;
  end loop;

  -- Organizations that were only created for a user signup had no chart or
  -- branches yet. Bootstrap them using the original member as owner.
  for v_org_id, v_user_id in
    select o.id, m.user_id
    from sama_pre_reset_20261128.organizations o
    join sama_pre_reset_20261128.memberships m on m.org_id = o.id
    where not exists (
      select 1 from sama_pre_reset_20261128.org_settings s where s.org_id = o.id
    )
       or not exists (
      select 1 from sama_pre_reset_20261128.accounts a where a.org_id = o.id
    )
       or not exists (
      select 1 from sama_pre_reset_20261128.branches b where b.org_id = o.id
    )
  loop
    perform set_config('request.jwt.claim.sub', v_user_id::text, true);
    perform set_config('request.jwt.claim.role', 'authenticated', true);
    perform set_config('request.jwt.claims', jsonb_build_object('sub', v_user_id, 'role', 'authenticated')::text, true);
    perform public.auto_bootstrap_org(v_org_id);
    v_bootstrapped := v_bootstrapped + 1;
  end loop;

  -- Preserve every original posted journal entry ID and reversal relationship.
  insert into public.journal_entries(
    id, org_id, branch_id, entry_date, memo, idempotency_key,
    reverses_entry_id, created_by, created_at, request_hash
  )
  select
    id, org_id, branch_id, entry_date, memo, idempotency_key,
    null, created_by, coalesce(created_at, now()), request_hash
  from sama_pre_reset_20261128.journal_entries
  where reverses_entry_id is null;

  insert into public.journal_entries(
    id, org_id, branch_id, entry_date, memo, idempotency_key,
    reverses_entry_id, created_by, created_at, request_hash
  )
  select
    id, org_id, branch_id, entry_date, memo, idempotency_key,
    reverses_entry_id, created_by, coalesce(created_at, now()), request_hash
  from sama_pre_reset_20261128.journal_entries
  where reverses_entry_id is not null;
  get diagnostics v_imported_entries = row_count;

  insert into public.journal_lines(org_id, entry_id, account_id, currency, debit, credit)
  select
    l.org_id,
    l.entry_id,
    coalesce(cash_map.account_id, l.account_id),
    l.currency,
    l.debit,
    l.credit
  from sama_pre_reset_20261128.journal_lines l
  join sama_pre_reset_20261128.journal_entries e
    on e.id = l.entry_id and e.org_id = l.org_id
  join sama_pre_reset_20261128.accounts a
    on a.id = l.account_id and a.org_id = l.org_id
  left join pg_temp.legacy_restore_cash_map cash_map
    on a.code = '1010'
   and cash_map.org_id = l.org_id
   and cash_map.branch_id is not distinct from e.branch_id
   and cash_map.currency = l.currency;
  get diagnostics v_imported_lines = row_count;

  if exists (
    select 1
    from sama_pre_reset_20261128.journal_lines l
    join sama_pre_reset_20261128.accounts a on a.id = l.account_id and a.org_id = l.org_id
    join sama_pre_reset_20261128.journal_entries e on e.id = l.entry_id and e.org_id = l.org_id
    where a.code = '1010'
      and not exists (
        select 1 from pg_temp.legacy_restore_cash_map cash_map
        where cash_map.org_id = l.org_id
          and cash_map.branch_id is not distinct from e.branch_id
          and cash_map.currency = l.currency
      )
  ) then
    raise exception 'A legacy cash journal line did not map to a currency/branch cashbox';
  end if;

  -- Keep historical audit events. New identity values avoid collisions with
  -- the current audit sequence while every original event payload is retained.
  insert into public.audit_logs(org_id, actor, action, entity, entity_id, data, at)
  select org_id, actor, action, entity, entity_id, coalesce(data, '{}'::jsonb), coalesce(at, now())
  from sama_pre_reset_20261128.audit_logs;
  get diagnostics v_audit_logs = row_count;

  insert into public.platform_owners(user_id, created_at)
  select user_id, coalesce(created_at, now())
  from sama_pre_reset_20261128.platform_owners
  on conflict (user_id) do nothing;

  insert into public.ai_usage_logs(org_id,user_id,mode,model,status,created_at)
  select org_id,user_id,mode,model,status,coalesce(created_at,now())
  from sama_pre_reset_20261128.ai_usage_logs;
  get diagnostics v_ai_usage_logs = row_count;

  insert into public.activation_codes(
    code_hash, plan_code, months, agent_id, created_at, redeemed_org, redeemed_at
  )
  select code_hash, plan_code, months, agent_id, coalesce(created_at, now()), redeemed_org, redeemed_at
  from sama_pre_reset_20261128.activation_codes
  on conflict (code_hash) do nothing;
  get diagnostics v_activation_codes = row_count;

  -- Restore contacts, preserving their original IDs and amounts.
  insert into public.contacts(
    id, org_id, name, kind, phone, email, tax_number, currency,
    credit_limit_minor, notes, is_active, created_by, created_at,
    creation_key, request_hash
  )
  select
    c.id, c.org_id, c.name, c.kind, c.phone, null, null, c.currency,
    coalesce(c.credit_limit_minor, 0), c.notes, true, m.user_id,
    coalesce(c.created_at, now()),
    'legacy-archive:' || c.id::text,
    extensions.digest(
      convert_to(to_jsonb(c)::text, 'UTF8'),
      'sha256'
    )
  from sama_pre_reset_20261128.contacts c
  join sama_pre_reset_20261128.memberships m on m.org_id = c.org_id;
  get diagnostics v_imported_contacts = row_count;

  -- Compare the old control-account balance with the old party balances.
  -- The difference, if any, is posted once against the dedicated opening
  -- balance equity account; historic entries are never edited or deleted.
  drop table if exists pg_temp.legacy_restore_opening_entries;
  create temporary table legacy_restore_opening_entries (
    org_id uuid not null,
    account_side text not null,
    currency text not null,
    entry_id uuid,
    primary key (org_id, account_side, currency)
  ) on commit drop;

  for v_org_id, v_side, v_currency, v_target_balance, v_entry_date in
    select
      c.org_id,
      case c.kind when 'customer' then 'receivable' else 'payable' end,
      c.currency,
      sum(c.balance_minor::numeric),
      min(coalesce(c.created_at, now()))::date
    from sama_pre_reset_20261128.contacts c
    where c.balance_minor <> 0
    group by c.org_id, case c.kind when 'customer' then 'receivable' else 'payable' end, c.currency
    order by c.org_id, 2, 3
  loop
    select m.user_id into v_actor
    from sama_pre_reset_20261128.memberships m
    where m.org_id = v_org_id;

    if v_side = 'receivable' then
      select receivable_account_id into v_control_account
      from public.org_settings where org_id = v_org_id;
      select coalesce(sum(l.debit::numeric - l.credit::numeric), 0)
        into v_ledger_balance
      from public.journal_lines l
      where l.org_id = v_org_id and l.account_id = v_control_account and l.currency = v_currency;
    else
      select payable_account_id into v_control_account
      from public.org_settings where org_id = v_org_id;
      select coalesce(sum(l.credit::numeric - l.debit::numeric), 0)
        into v_ledger_balance
      from public.journal_lines l
      where l.org_id = v_org_id and l.account_id = v_control_account and l.currency = v_currency;
    end if;

    select id into v_opening_account
    from public.accounts
    where org_id = v_org_id and code = '3000' and type = 'equity';

    if v_control_account is null or v_opening_account is null then
      raise exception 'Missing control or opening-equity account for restored party balances in organization %', v_org_id;
    end if;

    v_difference := v_target_balance - v_ledger_balance;
    v_entry_id := null;

    if abs(v_difference) > 9223372036854775807::numeric then
      raise exception 'Opening balance reconciliation exceeds BIGINT capacity for organization %, side %, currency %', v_org_id, v_side, v_currency;
    end if;

    if v_difference <> 0 then
      v_entry_id := gen_random_uuid();
      v_hash := extensions.digest(
        convert_to(
          jsonb_build_object(
            'org_id', v_org_id,
            'side', v_side,
            'currency', v_currency,
            'target_balance', v_target_balance::text,
            'legacy_ledger_balance', v_ledger_balance::text,
            'difference', v_difference::text
          )::text,
          'UTF8'
        ),
        'sha256'
      );

      insert into public.journal_entries(
        id, org_id, branch_id, entry_date, memo, idempotency_key,
        created_by, created_at, request_hash
      )
      values (
        v_entry_id, v_org_id, null, v_entry_date,
        'تسوية الرصيد الافتتاحي المستعاد - ' || v_side || ' - ' || v_currency,
        'legacy-restore-opening:' || v_side || ':' || v_currency,
        v_actor, now(), v_hash
      );

      if v_side = 'receivable' then
        if v_difference > 0 then
          insert into public.journal_lines(org_id, entry_id, account_id, currency, debit, credit)
          values
            (v_org_id, v_entry_id, v_control_account, v_currency, v_difference::bigint, 0),
            (v_org_id, v_entry_id, v_opening_account, v_currency, 0, v_difference::bigint);
        else
          insert into public.journal_lines(org_id, entry_id, account_id, currency, debit, credit)
          values
            (v_org_id, v_entry_id, v_opening_account, v_currency, abs(v_difference)::bigint, 0),
            (v_org_id, v_entry_id, v_control_account, v_currency, 0, abs(v_difference)::bigint);
        end if;
      else
        if v_difference > 0 then
          insert into public.journal_lines(org_id, entry_id, account_id, currency, debit, credit)
          values
            (v_org_id, v_entry_id, v_opening_account, v_currency, v_difference::bigint, 0),
            (v_org_id, v_entry_id, v_control_account, v_currency, 0, v_difference::bigint);
        else
          insert into public.journal_lines(org_id, entry_id, account_id, currency, debit, credit)
          values
            (v_org_id, v_entry_id, v_control_account, v_currency, abs(v_difference)::bigint, 0),
            (v_org_id, v_entry_id, v_opening_account, v_currency, 0, abs(v_difference)::bigint);
        end if;
      end if;

      v_opening_adjustments := v_opening_adjustments + 1;

      insert into public.audit_logs(org_id, actor, action, entity, entity_id, data, at)
      values (
        v_org_id, v_actor, 'legacy_opening_balance_reconciliation', 'journal_entry', v_entry_id,
        jsonb_build_object(
          'side', v_side, 'currency', v_currency,
          'legacy_subledger_balance', v_target_balance::text,
          'legacy_gl_balance', v_ledger_balance::text,
          'opening_adjustment', v_difference::text
        ),
        now()
      );
    end if;

    insert into pg_temp.legacy_restore_opening_entries(org_id, account_side, currency, entry_id)
    values (v_org_id, v_side, v_currency, v_entry_id);
  end loop;

  insert into public.contact_transactions(
    org_id, contact_id, branch_id, account_side, kind, currency,
    amount_minor, direction, due_date, source_type, source_id,
    journal_entry_id, idempotency_key, request_hash, created_by, created_at
  )
  select
    c.org_id, c.id, null,
    case c.kind when 'customer' then 'receivable' else 'payable' end,
    'opening_balance',
    c.currency,
    abs(c.balance_minor),
    case when c.balance_minor > 0 then 1 else -1 end,
    c.due_date,
    'legacy_archive',
    c.id,
    oe.entry_id,
    'legacy-opening:' || c.id::text,
    extensions.digest(convert_to(to_jsonb(c)::text, 'UTF8'), 'sha256'),
    m.user_id,
    coalesce(c.created_at, now())
  from sama_pre_reset_20261128.contacts c
  join sama_pre_reset_20261128.memberships m on m.org_id = c.org_id
  left join pg_temp.legacy_restore_opening_entries oe
    on oe.org_id = c.org_id
   and oe.account_side = case c.kind when 'customer' then 'receivable' else 'payable' end
   and oe.currency = c.currency
  where c.balance_minor <> 0;
  get diagnostics v_imported_contact_transactions = row_count;

  -- Validate the resulting GL/subledger control balances before recording
  -- success. This catches account-side or sign mistakes inside the import.
  if exists (
    with gl as (
      select l.org_id, l.currency,
             sum(l.debit::numeric - l.credit::numeric) as ledger_balance
      from public.journal_lines l
      join public.org_settings s
        on s.org_id = l.org_id and s.receivable_account_id = l.account_id
      where l.org_id in (select id from sama_pre_reset_20261128.organizations)
      group by l.org_id, l.currency
    ),
    sl as (
      select org_id, currency,
             sum(direction::numeric * amount_minor) as subledger_balance
      from public.contact_transactions
      where account_side = 'receivable'
        and org_id in (select id from sama_pre_reset_20261128.organizations)
      group by org_id, currency
    )
    select 1 from gl full join sl using (org_id, currency)
    where coalesce(gl.ledger_balance, 0) <> coalesce(sl.subledger_balance, 0)
  ) then
    raise exception 'Restored receivable subledger does not reconcile to its control account';
  end if;

  if exists (
    with gl as (
      select l.org_id, l.currency,
             sum(l.credit::numeric - l.debit::numeric) as ledger_balance
      from public.journal_lines l
      join public.org_settings s
        on s.org_id = l.org_id and s.payable_account_id = l.account_id
      where l.org_id in (select id from sama_pre_reset_20261128.organizations)
      group by l.org_id, l.currency
    ),
    sl as (
      select org_id, currency,
             sum(direction::numeric * amount_minor) as subledger_balance
      from public.contact_transactions
      where account_side = 'payable'
        and org_id in (select id from sama_pre_reset_20261128.organizations)
      group by org_id, currency
    )
    select 1 from gl full join sl using (org_id, currency)
    where coalesce(gl.ledger_balance, 0) <> coalesce(sl.subledger_balance, 0)
  ) then
    raise exception 'Restored payable subledger does not reconcile to its control account';
  end if;

  -- Do not leak the bootstrap impersonation into the caller's remaining SQL session.
  perform set_config('request.jwt.claim.sub', coalesce(v_previous_sub, ''), true);
  perform set_config('request.jwt.claim.role', coalesce(v_previous_role, ''), true);
  perform set_config('request.jwt.claims', coalesce(v_previous_claims, ''), true);

  insert into private.legacy_restore_runs(source_schema, source_hash, organization_count)
  values (v_source_schema, v_source_hash, v_org_count);

  select count(*) into v_cashboxes
  from public.cashboxes cb
  where cb.org_id in (select id from sama_pre_reset_20261128.organizations);

  return jsonb_build_object(
    'status', 'restored',
    'source_schema', v_source_schema,
    'source_hash', v_source_hash,
    'organizations', v_org_count,
    'branches', (select count(*) from public.branches where org_id in (select id from sama_pre_reset_20261128.organizations)),
    'accounts', (select count(*) from public.accounts where org_id in (select id from sama_pre_reset_20261128.organizations)),
    'cashboxes', v_cashboxes,
    'subscriptions', (select count(*) from public.subscriptions where org_id in (select id from sama_pre_reset_20261128.organizations)),
    'journal_entries', (select count(*) from public.journal_entries where org_id in (select id from sama_pre_reset_20261128.organizations)),
    'journal_lines', (select count(*) from public.journal_lines where org_id in (select id from sama_pre_reset_20261128.organizations)),
    'contacts', v_imported_contacts,
    'contact_transactions', v_imported_contact_transactions,
    'opening_adjustment_entries', v_opening_adjustments,
    'audit_logs_imported', v_audit_logs,
    'activation_codes_imported', v_activation_codes,
    'ai_usage_logs_imported', v_ai_usage_logs,
    'bootstrapped_empty_organizations', v_bootstrapped,
    'private_backup_tables', (select count(*) from private.legacy_restore_backup_manifest)
  );
end;
$function$;

revoke all on function private.restore_sama_pre_reset_20261128() from public, anon, authenticated;
revoke all on table private.legacy_restore_runs from public, anon, authenticated;
revoke all on table private.legacy_restore_backup_manifest from public, anon, authenticated;

commit;
