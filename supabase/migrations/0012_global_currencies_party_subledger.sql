-- 0012: global currency catalog, organization currency controls, and party subledger.
-- Additive only. No existing monetary values or posted rows are rewritten.
begin;

-- Currency catalog metadata. Keep existing decimals unchanged: changing precision
-- after posting would reinterpret every historical amount.
alter table public.currencies
  add column if not exists display_name text,
  add column if not exists symbol text,
  add column if not exists is_active boolean not null default true;

update public.currencies set display_name = case code
  when 'USD' then 'US Dollar' when 'SYP' then 'Syrian Pound'
  when 'EUR' then 'Euro' when 'TRY' then 'Turkish Lira'
  when 'AED' then 'UAE Dirham' when 'SAR' then 'Saudi Riyal'
  else code end
where display_name is null;

update public.currencies set symbol = case code
  when 'USD' then '$' when 'SYP' then 'ل.س' when 'EUR' then '€'
  when 'TRY' then '₺' when 'AED' then 'د.إ' when 'SAR' then 'ر.س'
  else code end
where symbol is null;

insert into public.currencies(code, decimals, display_name, symbol) values
  ('GBP',2,'British Pound','£'),('JPY',0,'Japanese Yen','¥'),('CAD',2,'Canadian Dollar','C$'),
  ('AUD',2,'Australian Dollar','A$'),('CHF',2,'Swiss Franc','CHF'),('CNY',2,'Chinese Yuan','¥'),
  ('INR',2,'Indian Rupee','₹'),('PKR',2,'Pakistani Rupee','₨'),('EGP',2,'Egyptian Pound','ج.م'),
  ('JOD',3,'Jordanian Dinar','د.ا'),('IQD',3,'Iraqi Dinar','ع.د'),('KWD',3,'Kuwaiti Dinar','د.ك'),
  ('BHD',3,'Bahraini Dinar','د.ب'),('OMR',3,'Omani Rial','ر.ع'),('QAR',2,'Qatari Riyal','ر.ق'),
  ('LBP',2,'Lebanese Pound','ل.ل'),('MAD',2,'Moroccan Dirham','د.م'),('TND',3,'Tunisian Dinar','د.ت'),
  ('DZD',2,'Algerian Dinar','د.ج'),('NGN',2,'Nigerian Naira','₦'),('ZAR',2,'South African Rand','R'),
  ('SEK',2,'Swedish Krona','kr'),('NOK',2,'Norwegian Krone','kr'),('DKK',2,'Danish Krone','kr'),
  ('PLN',2,'Polish Zloty','zł'),('CZK',2,'Czech Koruna','Kč'),('HUF',2,'Hungarian Forint','Ft'),
  ('RON',2,'Romanian Leu','lei'),('BGN',2,'Bulgarian Lev','лв'),('RUB',2,'Russian Ruble','₽'),
  ('BRL',2,'Brazilian Real','R$'),('MXN',2,'Mexican Peso','$'),('SGD',2,'Singapore Dollar','S$'),
  ('HKD',2,'Hong Kong Dollar','HK$'),('NZD',2,'New Zealand Dollar','NZ$'),('THB',2,'Thai Baht','฿'),
  ('IDR',2,'Indonesian Rupiah','Rp'),('MYR',2,'Malaysian Ringgit','RM'),('KRW',0,'South Korean Won','₩'),
  ('PHP',2,'Philippine Peso','₱'),('UAH',2,'Ukrainian Hryvnia','₴'),('GEL',2,'Georgian Lari','₾')
on conflict (code) do update
set display_name = excluded.display_name, symbol = excluded.symbol, is_active = true;

-- A company's base currency is immutable accounting context. Its default
-- transaction currency is separately configurable and never converts balances.
alter table public.organizations
  add column if not exists default_currency text references public.currencies(code);

update public.organizations set default_currency = base_currency
where default_currency is null;

create or replace function public.set_default_currency_from_base()
returns trigger language plpgsql set search_path = public as $$
begin
  if new.default_currency is null then
    new.default_currency := new.base_currency;
  end if;
  return new;
end;
$$;

drop trigger if exists organizations_default_currency on public.organizations;
create trigger organizations_default_currency
before insert on public.organizations
for each row execute function public.set_default_currency_from_base();

create table if not exists public.organization_currencies (
  org_id uuid not null references public.organizations(id) on delete cascade,
  currency_code text not null references public.currencies(code),
  enabled boolean not null default true,
  is_default boolean not null default false,
  created_at timestamptz not null default now(),
  primary key (org_id, currency_code)
);
create unique index if not exists organization_one_default_currency
  on public.organization_currencies(org_id) where is_default;

insert into public.organization_currencies(org_id, currency_code, enabled, is_default)
select id, coalesce(default_currency, base_currency), true, true
from public.organizations
on conflict (org_id, currency_code) do update
set enabled = true, is_default = true;

create or replace function public.seed_organization_currency()
returns trigger language plpgsql set search_path = public as $$
begin
  insert into public.organization_currencies(org_id,currency_code,enabled,is_default)
  values (new.id,coalesce(new.default_currency,new.base_currency),true,true)
  on conflict (org_id,currency_code) do update set enabled=true,is_default=true;
  return new;
end;
$$;
drop trigger if exists organizations_seed_currency on public.organizations;
create trigger organizations_seed_currency after insert on public.organizations
for each row execute function public.seed_organization_currency();

alter table public.organization_currencies enable row level security;
grant select on public.organization_currencies to authenticated;
drop policy if exists organization_currencies_read on public.organization_currencies;
create policy organization_currencies_read on public.organization_currencies
for select to authenticated
using (public.has_role(org_id, array['owner','admin','accountant','cashier','viewer']::public.member_role[]));

revoke all on public.organization_currencies from anon;
revoke insert, update, delete on public.organization_currencies from authenticated;

create or replace function public.set_organization_currencies(
  p_org uuid, p_enabled_codes text[], p_default_code text
) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_base text;
  v_missing text;
begin
  if not public.has_role(p_org, array['owner','admin']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_enabled_codes is null or cardinality(p_enabled_codes) = 0
     or p_default_code is null or length(p_default_code) <> 3 then
    raise exception 'at least one currency and a default currency are required' using errcode = '22023';
  end if;

  select base_currency into v_base
  from public.organizations where id = p_org for update;
  if not found then raise exception 'organization not found' using errcode = 'P0002'; end if;

  if not (v_base = any(p_enabled_codes)) then
    raise exception 'the accounting base currency must remain enabled' using errcode = '22023';
  end if;
  if not (p_default_code = any(p_enabled_codes)) then
    raise exception 'the default currency must be enabled' using errcode = '22023';
  end if;

  select string_agg(x.code, ', ') into v_missing
  from (select distinct unnest(p_enabled_codes) as code) x
  left join public.currencies c on c.code = x.code and c.is_active
  where c.code is null;
  if v_missing is not null then
    raise exception 'unknown or inactive currencies: %', v_missing using errcode = '22023';
  end if;

  update public.organization_currencies
    set enabled = false, is_default = false
    where org_id = p_org;

  insert into public.organization_currencies(org_id, currency_code, enabled, is_default)
  select p_org, x.code, true, x.code = p_default_code
  from (select distinct unnest(p_enabled_codes) as code) x
  on conflict (org_id, currency_code) do update
    set enabled = excluded.enabled, is_default = excluded.is_default;

  update public.organizations set default_currency = p_default_code where id = p_org;

  insert into public.audit_logs(org_id, actor, action, entity, entity_id, data)
  values (p_org, auth.uid(), 'set_currencies', 'organization', p_org,
    jsonb_build_object('enabled', (select jsonb_agg(currency_code order by currency_code) from public.organization_currencies where org_id = p_org and enabled),
                       'default', p_default_code));
end;
$$;

revoke all on function public.set_organization_currencies(uuid, text[], text) from public, anon;
grant execute on function public.set_organization_currencies(uuid, text[], text) to authenticated;

-- Party master data. A contact can be a customer, supplier, or both.
create table if not exists public.contacts (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.organizations(id),
  name text not null check (length(btrim(name)) between 1 and 200),
  kind text not null check (kind in ('customer','supplier','both')),
  phone text,
  email text,
  tax_number text,
  currency text not null references public.currencies(code),
  credit_limit_minor bigint not null default 0 check (credit_limit_minor >= 0),
  notes text,
  is_active boolean not null default true,
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  creation_key text not null,
  request_hash bytea not null,
  unique (id, org_id),
  unique (org_id, creation_key)
);
create index if not exists contacts_org_name_idx on public.contacts(org_id, name);
create index if not exists contacts_org_kind_idx on public.contacts(org_id, kind, is_active);

-- Add the missing equity mapping required to post opening balances safely.
alter table public.org_settings
  add column if not exists opening_balance_account_id uuid;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'org_settings_opening_account_fk'
      and conrelid = 'public.org_settings'::regclass
  ) then
    alter table public.org_settings
      add constraint org_settings_opening_account_fk
      foreign key (opening_balance_account_id, org_id)
      references public.accounts(id, org_id);
  end if;
end $$;

create or replace function public.validate_opening_balance_account()
returns trigger language plpgsql security invoker set search_path = public as $$
begin
  if new.opening_balance_account_id is not null and not exists (
    select 1 from public.accounts
    where id = new.opening_balance_account_id
      and org_id = new.org_id and type = 'equity'
  ) then
    raise exception 'opening balance account must be an equity account in the same organization'
      using errcode = '22023';
  end if;
  return new;
end;
$$;
drop trigger if exists org_settings_opening_account_type on public.org_settings;
create trigger org_settings_opening_account_type
before insert or update on public.org_settings
for each row execute function public.validate_opening_balance_account();

-- Append-only subledger movements. Positive direction increases the amount
-- owed; negative direction settles it. Balances are derived, never edited.
create table if not exists public.contact_transactions (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null,
  contact_id uuid not null,
  branch_id uuid,
  account_side text not null check (account_side in ('receivable','payable')),
  kind text not null check (kind in ('opening_balance','sales_invoice','purchase_bill','receipt','supplier_payment','credit_note','debit_note','adjustment','reversal')),
  currency text not null references public.currencies(code),
  amount_minor bigint not null check (amount_minor > 0),
  direction smallint not null check (direction in (-1,1)),
  due_date date,
  source_type text,
  source_id uuid,
  journal_entry_id uuid,
  idempotency_key text not null,
  request_hash bytea not null,
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  unique (id, org_id),
  unique (org_id, idempotency_key),
  foreign key (contact_id, org_id) references public.contacts(id, org_id),
  foreign key (branch_id, org_id) references public.branches(id, org_id),
  foreign key (journal_entry_id, org_id) references public.journal_entries(id, org_id)
);
create index if not exists contact_tx_contact_currency_idx
  on public.contact_transactions(org_id, contact_id, account_side, currency, created_at);
create index if not exists contact_tx_due_idx
  on public.contact_transactions(org_id, account_side, due_date) where direction = 1;

create table if not exists public.contact_allocations (
  id bigint generated always as identity primary key,
  org_id uuid not null references public.organizations(id),
  payment_transaction_id uuid not null,
  open_transaction_id uuid not null,
  amount_minor bigint not null check (amount_minor > 0),
  created_at timestamptz not null default now(),
  foreign key (payment_transaction_id, org_id) references public.contact_transactions(id, org_id),
  foreign key (open_transaction_id, org_id) references public.contact_transactions(id, org_id),
  unique (payment_transaction_id, open_transaction_id)
);
create index if not exists contact_allocations_open_idx on public.contact_allocations(open_transaction_id);

alter table public.contacts enable row level security;
alter table public.contact_transactions enable row level security;
alter table public.contact_allocations enable row level security;

drop policy if exists contacts_read on public.contacts;
create policy contacts_read on public.contacts for select to authenticated
using (public.has_role(org_id, array['owner','admin','accountant','cashier','viewer']::public.member_role[]));
drop policy if exists contacts_update on public.contacts;
create policy contacts_update on public.contacts for update to authenticated
using (public.has_role(org_id, array['owner','admin','accountant']::public.member_role[]))
with check (public.has_role(org_id, array['owner','admin','accountant']::public.member_role[]));
drop policy if exists contact_transactions_read on public.contact_transactions;
create policy contact_transactions_read on public.contact_transactions for select to authenticated
using (public.has_role(org_id, array['owner','admin','accountant','cashier','viewer']::public.member_role[]));
drop policy if exists contact_allocations_read on public.contact_allocations;
create policy contact_allocations_read on public.contact_allocations for select to authenticated
using (public.has_role(org_id, array['owner','admin','accountant','cashier','viewer']::public.member_role[]));

revoke all on public.contacts, public.contact_transactions, public.contact_allocations from anon;
revoke insert, delete on public.contacts from authenticated;
revoke insert, update, delete on public.contact_transactions, public.contact_allocations from authenticated;
grant select, update on public.contacts to authenticated;
grant select on public.contact_transactions, public.contact_allocations to authenticated;

create or replace function public.contacts_no_org_change()
returns trigger language plpgsql as $$
begin
  if new.org_id <> old.org_id then
    raise exception 'contact organization cannot change' using errcode = '22023';
  end if;
  return new;
end;
$$;
drop trigger if exists contacts_org_fixed on public.contacts;
create trigger contacts_org_fixed before update on public.contacts
for each row execute function public.contacts_no_org_change();

drop trigger if exists contacts_audit on public.contacts;
create trigger contacts_audit after insert or update on public.contacts
for each row execute function public.audit_row();

create or replace function public.forbid_contact_transaction_change()
returns trigger language plpgsql as $$
begin
  raise exception '% on % is not allowed: party ledger records are immutable', tg_op, tg_table_name;
end;
$$;
drop trigger if exists contact_transactions_immutable on public.contact_transactions;
create trigger contact_transactions_immutable before update or delete on public.contact_transactions
for each row execute function public.forbid_contact_transaction_change();
drop trigger if exists contact_allocations_immutable on public.contact_allocations;
create trigger contact_allocations_immutable before update or delete on public.contact_allocations
for each row execute function public.forbid_contact_transaction_change();

-- Derived balance view. The org boundary is enforced by the underlying RLS.
create or replace view public.v_contact_balances
with (security_invoker = true) as
select
  c.id as contact_id, c.org_id, c.name, c.kind, c.phone, c.email, c.currency as preferred_currency,
  c.credit_limit_minor::text as credit_limit_minor, c.notes, c.is_active,
  t.account_side, t.currency,
  sum(t.direction::bigint * t.amount_minor)::text as balance_minor
from public.contacts c
left join public.contact_transactions t on t.contact_id = c.id and t.org_id = c.org_id
group by c.id, c.org_id, c.name, c.kind, c.phone, c.email, c.currency,
         c.credit_limit_minor, c.notes, c.is_active, t.account_side, t.currency;

-- Current open amount for every debit document, after FIFO/manual allocations.
create or replace view public.v_contact_open_items
with (security_invoker = true) as
select
  t.id, t.org_id, t.contact_id, t.branch_id, t.account_side, t.currency,
  t.kind, t.due_date, t.source_type, t.source_id, t.created_at,
  (t.amount_minor - coalesce(sum(a.amount_minor), 0))::text as outstanding_minor
from public.contact_transactions t
left join public.contact_allocations a
  on a.open_transaction_id = t.id and a.org_id = t.org_id
where t.direction = 1
group by t.id, t.org_id, t.contact_id, t.branch_id, t.account_side, t.currency,
         t.kind, t.due_date, t.source_type, t.source_id, t.created_at
having t.amount_minor - coalesce(sum(a.amount_minor), 0) > 0;

-- Create a contact and, optionally, post a balanced opening balance in the
-- same transaction. No user-supplied balance column is stored on contacts.
create or replace function public.create_contact(
  p_org uuid,
  p_name text,
  p_kind text,
  p_currency text,
  p_phone text,
  p_email text,
  p_credit_limit_minor text,
  p_notes text,
  p_opening_balance_minor text,
  p_opening_side text,
  p_opening_due_date date,
  p_branch uuid,
  p_key text
) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_contact uuid;
  v_existing public.contacts%rowtype;
  v_settings public.org_settings%rowtype;
  v_control_account uuid;
  v_opening_account uuid;
  v_amount bigint;
  v_hash bytea;
  v_lines jsonb;
  v_entry uuid;
begin
  if not public.has_role(p_org, array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if length(btrim(coalesce(p_name,''))) not between 1 and 200
     or p_kind not in ('customer','supplier','both')
     or p_currency is null or length(p_currency) <> 3
     or p_key is null or length(btrim(p_key)) not between 1 and 150 then
    raise exception 'invalid contact details' using errcode = '22023';
  end if;
  if not exists (
    select 1 from public.organization_currencies
    where org_id = p_org and currency_code = p_currency and enabled
  ) then
    raise exception 'currency is not enabled for this organization' using errcode = '22023';
  end if;
  if coalesce(p_credit_limit_minor,'0') !~ '^[0-9]{1,18}$'
     or coalesce(p_opening_balance_minor,'0') !~ '^[0-9]{1,18}$' then
    raise exception 'amounts must be non-negative integer minor units' using errcode = '22023';
  end if;
  v_amount := coalesce(p_opening_balance_minor,'0')::bigint;
  v_hash := extensions.digest(convert_to(jsonb_build_object(
    'name',btrim(p_name),'kind',p_kind,'currency',p_currency,'phone',p_phone,'email',p_email,
    'credit_limit',coalesce(p_credit_limit_minor,'0'),'notes',p_notes,
    'opening',v_amount,'side',p_opening_side,'due',p_opening_due_date,'branch',p_branch
  )::text,'UTF8'),'sha256');

  select * into v_existing from public.contacts
  where org_id = p_org and creation_key = p_key;
  if found then
    -- Do not silently reuse an idempotency key for a different contact payload.
    if v_existing.request_hash <> v_hash then
      raise exception 'idempotency key reused with different contact data' using errcode = '23505';
    end if;
    return v_existing.id;
  end if;

  insert into public.contacts(
    org_id,name,kind,phone,email,currency,credit_limit_minor,notes,created_by,creation_key,request_hash
  ) values (
    p_org,btrim(p_name),p_kind,nullif(btrim(coalesce(p_phone,'')),''),nullif(btrim(coalesce(p_email,'')), ''),
    p_currency,coalesce(p_credit_limit_minor,'0')::bigint,nullif(btrim(coalesce(p_notes,'')),''),auth.uid(),p_key,v_hash
  ) returning id into v_contact;

  if v_amount > 0 then
    if p_opening_side not in ('receivable','payable')
       or (p_kind = 'customer' and p_opening_side <> 'receivable')
       or (p_kind = 'supplier' and p_opening_side <> 'payable') then
      raise exception 'opening balance side does not match contact type' using errcode = '22023';
    end if;
    if p_branch is not null and not exists (select 1 from public.branches where id=p_branch and org_id=p_org) then
      raise exception 'invalid branch' using errcode = '22023';
    end if;
    select * into v_settings from public.org_settings where org_id=p_org;
    if p_opening_side = 'receivable' then
      v_control_account := v_settings.receivable_account_id;
    else
      v_control_account := v_settings.payable_account_id;
    end if;
    v_opening_account := v_settings.opening_balance_account_id;
    if v_control_account is null or v_opening_account is null then
      raise exception 'configure receivable/payable and opening equity accounts first' using errcode = '22023';
    end if;

    if p_opening_side = 'receivable' then
      v_lines := jsonb_build_array(
        jsonb_build_object('account_id',v_control_account,'currency',p_currency,'debit',v_amount::text,'credit','0'),
        jsonb_build_object('account_id',v_opening_account,'currency',p_currency,'debit','0','credit',v_amount::text)
      );
    else
      v_lines := jsonb_build_array(
        jsonb_build_object('account_id',v_opening_account,'currency',p_currency,'debit',v_amount::text,'credit','0'),
        jsonb_build_object('account_id',v_control_account,'currency',p_currency,'debit','0','credit',v_amount::text)
      );
    end if;

    v_entry := public.post_journal_entry(
      p_org,p_branch,current_date,
      'Opening balance - ' || btrim(p_name),p_key || ':opening-gl',v_lines
    );

    insert into public.contact_transactions(
      org_id,contact_id,branch_id,account_side,kind,currency,amount_minor,direction,
      due_date,source_type,source_id,journal_entry_id,idempotency_key,request_hash,created_by
    ) values (
      p_org,v_contact,p_branch,p_opening_side,'opening_balance',p_currency,v_amount,1,
      p_opening_due_date,'opening_balance',v_contact,v_entry,p_key || ':opening',
      v_hash,auth.uid()
    );
  end if;

  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values (p_org,auth.uid(),'create','contact',v_contact,
    jsonb_build_object('kind',p_kind,'currency',p_currency,'opening_balance_minor',v_amount,'opening_side',p_opening_side));
  return v_contact;
end;
$$;

-- Post a receipt/payment and allocate it against the oldest open party items.
-- The company cashbox and control account are updated in the same DB transaction.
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
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_contact public.contacts%rowtype;
  v_cashbox public.cashboxes%rowtype;
  v_settings public.org_settings%rowtype;
  v_control_account uuid;
  v_amount bigint;
  v_balance bigint;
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

  select coalesce(sum(direction::bigint * amount_minor),0)::bigint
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
      (t.amount_minor - coalesce((select sum(a.amount_minor) from public.contact_allocations a
        where a.open_transaction_id=t.id and a.org_id=t.org_id),0))::bigint as open_minor
    from public.contact_transactions t
    where t.org_id=v_contact.org_id and t.contact_id=p_contact
      and t.account_side=p_side and t.currency=p_currency and t.direction=1
      and t.kind in ('opening_balance','sales_invoice','purchase_bill','debit_note','adjustment')
    order by t.due_date nulls last, t.created_at, t.id
    for update
  loop
    exit when v_remaining=0;
    v_alloc := least(v_remaining,r.open_minor);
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
$$;

create or replace function public.get_debts_aging_report(p_org uuid)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_contacts jsonb; v_summary jsonb;
begin
  if not public.has_role(p_org, array['owner','admin','accountant','cashier','viewer']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  with open_items as (
    select o.*, o.outstanding_minor::bigint as outstanding
    from public.v_contact_open_items o
    where o.org_id=p_org
  ), grouped as (
    select c.id,c.name,c.phone,c.kind,c.credit_limit_minor,c.notes,
      oi.account_side,oi.currency,
      sum(oi.outstanding)::bigint as balance,
      coalesce(max(current_date-oi.due_date) filter (where oi.due_date<current_date),0)::int as overdue_days,
      min(oi.due_date) filter (where oi.outstanding>0) as due_date,
      coalesce(sum(oi.outstanding) filter (where oi.due_date is null or oi.due_date>=current_date),0)::bigint as current_amt,
      coalesce(sum(oi.outstanding) filter (where oi.due_date between current_date-30 and current_date-1),0)::bigint as overdue_1_30,
      coalesce(sum(oi.outstanding) filter (where oi.due_date between current_date-60 and current_date-31),0)::bigint as overdue_31_60,
      coalesce(sum(oi.outstanding) filter (where oi.due_date < current_date-60),0)::bigint as overdue_60_plus
    from open_items oi join public.contacts c on c.id=oi.contact_id and c.org_id=oi.org_id
    group by c.id,c.name,c.phone,c.kind,c.credit_limit_minor,c.notes,oi.account_side,oi.currency
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id',id,'name',name,'phone',phone,'kind',kind,'account_side',account_side,
    'currency',currency,'balance_minor',balance::text,'credit_limit_minor',credit_limit_minor::text,
    'due_date',due_date,'notes',notes,'overdue_days',overdue_days,
    'utilization_pct',case when credit_limit_minor>0 then round(balance*100.0/credit_limit_minor)::int else 0 end
  ) order by name),'[]'::jsonb)
  into v_contacts from grouped;

  with open_items as (
    select o.*, o.outstanding_minor::bigint as outstanding
    from public.v_contact_open_items o where o.org_id=p_org
  ), grouped as (
    select account_side,currency,
      sum(outstanding)::bigint as total_minor,
      coalesce(sum(outstanding) filter (where due_date is null or due_date>=current_date),0)::bigint as current_minor,
      coalesce(sum(outstanding) filter (where due_date between current_date-30 and current_date-1),0)::bigint as overdue_1_30,
      coalesce(sum(outstanding) filter (where due_date between current_date-60 and current_date-31),0)::bigint as overdue_31_60,
      coalesce(sum(outstanding) filter (where due_date < current_date-60),0)::bigint as overdue_60_plus,
      count(distinct contact_id)::int as debtors_count
    from open_items group by account_side,currency
  )
  select coalesce(jsonb_agg(to_jsonb(grouped) order by account_side,currency),'[]'::jsonb)
  into v_summary from grouped;

  return jsonb_build_object('summary',v_summary,'contacts',v_contacts);
end;
$$;

grant select on public.v_contact_balances, public.v_contact_open_items to authenticated;

create or replace function public.get_contact_statement(
  p_org uuid, p_contact uuid, p_side text, p_currency text
) returns table(
  id uuid, kind text, amount_minor text, balance_after_minor text,
  currency text, note text, due_date date, created_at timestamptz, journal_entry_id uuid
)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.has_role(p_org, array['owner','admin','accountant','cashier','viewer']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not exists (select 1 from public.contacts where id=p_contact and org_id=p_org) then
    raise exception 'contact not found' using errcode = 'P0002';
  end if;
  return query
  select t.id,t.kind,t.amount_minor::text,
    sum(t.direction::bigint*t.amount_minor) over (order by t.created_at,t.id rows between unbounded preceding and current row)::text,
    t.currency,coalesce(t.source_type,'') || case when t.source_id is not null then ' #' || t.source_id::text else '' end,
    t.due_date,t.created_at,t.journal_entry_id
  from public.contact_transactions t
  where t.org_id=p_org and t.contact_id=p_contact
    and t.account_side=p_side and t.currency=p_currency
  order by t.created_at desc,t.id desc;
end;
$$;

revoke all on function public.create_contact(uuid,text,text,text,text,text,text,text,text,text,date,uuid,text) from public, anon;
revoke all on function public.post_contact_payment(uuid,text,uuid,uuid,text,text,date,text) from public, anon;
revoke all on function public.get_debts_aging_report(uuid) from public, anon;
revoke all on function public.get_contact_statement(uuid,uuid,text,text) from public, anon;

grant execute on function public.create_contact(uuid,text,text,text,text,text,text,text,text,text,date,uuid,text) to authenticated;
grant execute on function public.post_contact_payment(uuid,text,uuid,uuid,text,text,date,text) to authenticated;
grant execute on function public.get_debts_aging_report(uuid) to authenticated;
grant execute on function public.get_contact_statement(uuid,uuid,text,text) to authenticated;

commit;
