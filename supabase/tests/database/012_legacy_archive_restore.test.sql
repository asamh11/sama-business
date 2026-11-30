-- pgTAP: guarded, idempotent migration of the private pre-reset archive.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

insert into auth.users(id,email) values
  ('ca000000-0000-0000-0000-000000000001','legacy-restore-owner@test.local'),
  ('ca000000-0000-0000-0000-000000000002','legacy-restore-member@test.local');

select set_config('request.jwt.claim.sub','ca000000-0000-0000-0000-000000000001',true);
select set_config('request.jwt.claim.role','authenticated',true);
select set_config('request.jwt.claims',jsonb_build_object(
  'sub','ca000000-0000-0000-0000-000000000001','role','authenticated'
)::text,true);
select set_config(
  'test.live_org_id',
  public.create_organization('Current Live Organization','USD')::text,
  true
);

create schema sama_pre_reset_20261128;

create table sama_pre_reset_20261128.organizations (
  id uuid primary key,
  name text not null,
  base_currency text not null,
  created_at timestamptz not null,
  books_closed_through date
);
create table sama_pre_reset_20261128.branches (
  id uuid primary key,
  org_id uuid not null,
  name text not null
);
create table sama_pre_reset_20261128.accounts (
  id uuid primary key,
  org_id uuid not null,
  code text not null,
  name text not null,
  is_active boolean not null default true
);
create table sama_pre_reset_20261128.memberships (
  org_id uuid not null,
  user_id uuid not null
);
create table sama_pre_reset_20261128.subscriptions (
  org_id uuid primary key,
  plan_code text not null,
  period_end timestamptz
);
create table sama_pre_reset_20261128.journal_entries (
  id uuid primary key,
  org_id uuid not null,
  branch_id uuid,
  entry_date date not null,
  memo text,
  idempotency_key text not null,
  reverses_entry_id uuid,
  created_by uuid not null,
  created_at timestamptz not null,
  request_hash bytea
);
create table sama_pre_reset_20261128.journal_lines (
  id bigint primary key,
  entry_id uuid not null,
  org_id uuid not null,
  account_id uuid not null,
  currency text not null,
  debit bigint not null,
  credit bigint not null
);
create table sama_pre_reset_20261128.contacts (
  id uuid primary key,
  org_id uuid not null,
  name text not null,
  phone text,
  kind text not null,
  balance_minor bigint not null default 0,
  currency text not null,
  created_at timestamptz not null,
  credit_limit_minor bigint not null default 0,
  due_date date,
  notes text
);
create table sama_pre_reset_20261128.org_settings (
  org_id uuid primary key,
  receivable_account_id uuid not null,
  sales_account_id uuid not null,
  tax_account_id uuid not null,
  inventory_account_id uuid not null,
  cogs_account_id uuid not null,
  payable_account_id uuid not null
);
create table sama_pre_reset_20261128.audit_logs (
  id bigint primary key,
  org_id uuid not null,
  actor uuid,
  action text not null,
  entity text not null,
  entity_id uuid,
  data jsonb,
  at timestamptz not null
);
create table sama_pre_reset_20261128.activation_codes (
  code_hash bytea primary key,
  plan_code text not null,
  months integer not null,
  agent_id uuid,
  created_at timestamptz not null,
  redeemed_org uuid,
  redeemed_at timestamptz
);
create table sama_pre_reset_20261128.platform_owners (
  user_id uuid primary key,
  created_at timestamptz not null
);

create table sama_pre_reset_20261128.currencies (
  code text primary key,
  decimals smallint not null
);
create table sama_pre_reset_20261128.ai_usage_logs (
  id bigint primary key,
  org_id uuid not null,
  user_id uuid not null,
  mode text not null,
  model text not null,
  status text not null,
  created_at timestamptz not null
);
create table sama_pre_reset_20261128.cashboxes (id uuid);
create table sama_pre_reset_20261128.products (id uuid);
create table sama_pre_reset_20261128.invoices (id uuid);
create table sama_pre_reset_20261128.invoice_lines (id bigint);
create table sama_pre_reset_20261128.stock_movements (id bigint);
create table sama_pre_reset_20261128.contact_transactions (id uuid);
create table sama_pre_reset_20261128.org_habits (id bigint);
create table sama_pre_reset_20261128.redeem_attempts (id bigint);

-- Two populated organizations and three historical empty signup organizations.
insert into sama_pre_reset_20261128.organizations(id,name,base_currency,created_at) values
  ('b1000000-0000-0000-0000-000000000001','Hwawa','USD','2026-11-20T00:00:00Z'),
  ('b1000000-0000-0000-0000-000000000002','Hamd','SYP','2026-11-21T00:00:00Z'),
  ('b1000000-0000-0000-0000-000000000003','H','SYP','2026-11-22T00:00:00Z'),
  ('b1000000-0000-0000-0000-000000000004','ا','SYP','2026-11-23T00:00:00Z'),
  ('b1000000-0000-0000-0000-000000000005','ع','SYP','2026-11-24T00:00:00Z');

insert into sama_pre_reset_20261128.currencies(code,decimals)
values ('USD',2),('SYP',2),('AED',2);

insert into sama_pre_reset_20261128.ai_usage_logs(id,org_id,user_id,mode,model,status,created_at)
values (1,'b1000000-0000-0000-0000-000000000001',
  'ca000000-0000-0000-0000-000000000001','command','gemini-test','ok','2026-11-28T10:00:00Z');

insert into sama_pre_reset_20261128.memberships(org_id,user_id) values
  ('b1000000-0000-0000-0000-000000000001','ca000000-0000-0000-0000-000000000001'),
  ('b1000000-0000-0000-0000-000000000002','ca000000-0000-0000-0000-000000000002'),
  ('b1000000-0000-0000-0000-000000000003','ca000000-0000-0000-0000-000000000001'),
  ('b1000000-0000-0000-0000-000000000004','ca000000-0000-0000-0000-000000000002'),
  ('b1000000-0000-0000-0000-000000000005','ca000000-0000-0000-0000-000000000002');

insert into sama_pre_reset_20261128.subscriptions(org_id,plan_code,period_end)
select id,'free','2027-01-01T00:00:00Z'
from sama_pre_reset_20261128.organizations;

insert into sama_pre_reset_20261128.branches(id,org_id,name) values
  ('b2000000-0000-0000-0000-000000000001','b1000000-0000-0000-0000-000000000001','الفرع الرئيسي'),
  ('b2000000-0000-0000-0000-000000000002','b1000000-0000-0000-0000-000000000001','الاكسسوارات'),
  ('b2000000-0000-0000-0000-000000000003','b1000000-0000-0000-0000-000000000001','الرصيد'),
  ('b2000000-0000-0000-0000-000000000004','b1000000-0000-0000-0000-000000000002','الفرع الرئيسي'),
  ('b2000000-0000-0000-0000-000000000005','b1000000-0000-0000-0000-000000000002','هواوي');

insert into sama_pre_reset_20261128.accounts(id,org_id,code,name,is_active) values
  ('b3000000-0000-0000-0000-000000000001','b1000000-0000-0000-0000-000000000001','1','الديون',true),
  ('b3000000-0000-0000-0000-000000000002','b1000000-0000-0000-0000-000000000001','1010','الصندوق الرئيسي',true),
  ('b3000000-0000-0000-0000-000000000003','b1000000-0000-0000-0000-000000000001','1020','المخزون السلعي',true),
  ('b3000000-0000-0000-0000-000000000004','b1000000-0000-0000-0000-000000000001','1030','ذمم العملاء',true),
  ('b3000000-0000-0000-0000-000000000005','b1000000-0000-0000-0000-000000000001','2','حسابات',true),
  ('b3000000-0000-0000-0000-000000000006','b1000000-0000-0000-0000-000000000001','2010','ذمم الموردين',true),
  ('b3000000-0000-0000-0000-000000000007','b1000000-0000-0000-0000-000000000001','2020','ضريبة المبيعات',true),
  ('b3000000-0000-0000-0000-000000000008','b1000000-0000-0000-0000-000000000001','3010','رأس المال',true),
  ('b3000000-0000-0000-0000-000000000009','b1000000-0000-0000-0000-000000000001','4010','إيرادات المبيعات',true),
  ('b3000000-0000-0000-0000-000000000010','b1000000-0000-0000-0000-000000000001','5010','تكلفة البضاعة المباعة',true),
  ('b3000000-0000-0000-0000-000000000011','b1000000-0000-0000-0000-000000000001','5020','المصاريف التشغيلية',true);

-- The second organization has a complete nine-account chart and settings.
insert into sama_pre_reset_20261128.accounts(id,org_id,code,name,is_active) values
  ('b4100000-0000-0000-0000-000000000001','b1000000-0000-0000-0000-000000000002','1010','الصندوق الرئيسي',true),
  ('b4100000-0000-0000-0000-000000000002','b1000000-0000-0000-0000-000000000002','1020','المخزون السلعي',true),
  ('b4100000-0000-0000-0000-000000000009','b1000000-0000-0000-0000-000000000002','1030','ذمم العملاء',true),
  ('b4100000-0000-0000-0000-000000000003','b1000000-0000-0000-0000-000000000002','2010','ذمم الموردين',true),
  ('b4100000-0000-0000-0000-000000000004','b1000000-0000-0000-0000-000000000002','2020','ضريبة المبيعات',true),
  ('b4100000-0000-0000-0000-000000000005','b1000000-0000-0000-0000-000000000002','3010','رأس المال',true),
  ('b4100000-0000-0000-0000-000000000006','b1000000-0000-0000-0000-000000000002','4010','إيرادات المبيعات',true),
  ('b4100000-0000-0000-0000-000000000007','b1000000-0000-0000-0000-000000000002','5010','تكلفة البضاعة المباعة',true),
  ('b4100000-0000-0000-0000-000000000008','b1000000-0000-0000-0000-000000000002','5020','المصاريف التشغيلية',true);

insert into sama_pre_reset_20261128.org_settings(
  org_id,receivable_account_id,sales_account_id,tax_account_id,inventory_account_id,cogs_account_id,payable_account_id
)
select
  'b1000000-0000-0000-0000-000000000001',
  'b3000000-0000-0000-0000-000000000004',
  'b3000000-0000-0000-0000-000000000009',
  'b3000000-0000-0000-0000-000000000007',
  'b3000000-0000-0000-0000-000000000003',
  'b3000000-0000-0000-0000-000000000010',
  'b3000000-0000-0000-0000-000000000006';

insert into sama_pre_reset_20261128.org_settings(
  org_id,receivable_account_id,sales_account_id,tax_account_id,inventory_account_id,cogs_account_id,payable_account_id
)
values (
  'b1000000-0000-0000-0000-000000000002',
  'b4100000-0000-0000-0000-000000000009',
  'b4100000-0000-0000-0000-000000000006',
  'b4100000-0000-0000-0000-000000000004',
  'b4100000-0000-0000-0000-000000000002',
  'b4100000-0000-0000-0000-000000000007',
  'b4100000-0000-0000-0000-000000000003'
);

insert into sama_pre_reset_20261128.journal_entries(
  id,org_id,branch_id,entry_date,memo,idempotency_key,reverses_entry_id,created_by,created_at
) values
  ('b5000000-0000-0000-0000-000000000001','b1000000-0000-0000-0000-000000000001','b2000000-0000-0000-0000-000000000001','2026-11-27','Rent reversal','legacy-e1',null,'ca000000-0000-0000-0000-000000000001','2026-11-27T10:00:00Z'),
  ('b5000000-0000-0000-0000-000000000002','b1000000-0000-0000-0000-000000000001','b2000000-0000-0000-0000-000000000001','2026-11-27','Rent paid','legacy-e2','b5000000-0000-0000-0000-000000000001','ca000000-0000-0000-0000-000000000001','2026-11-27T11:00:00Z'),
  ('b5000000-0000-0000-0000-000000000003','b1000000-0000-0000-0000-000000000001','b2000000-0000-0000-0000-000000000002','2026-11-27','Borrowed USD','legacy-e3',null,'ca000000-0000-0000-0000-000000000001','2026-11-27T12:00:00Z'),
  ('b5000000-0000-0000-0000-000000000004','b1000000-0000-0000-0000-000000000001','b2000000-0000-0000-0000-000000000002','2026-11-27','USD reversal','legacy-e4','b5000000-0000-0000-0000-000000000003','ca000000-0000-0000-0000-000000000001','2026-11-27T13:00:00Z'),
  ('b5000000-0000-0000-0000-000000000005','b1000000-0000-0000-0000-000000000001','b2000000-0000-0000-0000-000000000002','2026-11-28','SYP debt A','legacy-e5',null,'ca000000-0000-0000-0000-000000000001','2026-11-28T10:00:00Z'),
  ('b5000000-0000-0000-0000-000000000006','b1000000-0000-0000-0000-000000000001','b2000000-0000-0000-0000-000000000002','2026-11-28','SYP debt B','legacy-e6',null,'ca000000-0000-0000-0000-000000000001','2026-11-28T11:00:00Z');

insert into sama_pre_reset_20261128.journal_lines(id,entry_id,org_id,account_id,currency,debit,credit) values
  (1,'b5000000-0000-0000-0000-000000000001','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000002','AED',5000,0),
  (2,'b5000000-0000-0000-0000-000000000001','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000011','AED',0,5000),
  (3,'b5000000-0000-0000-0000-000000000002','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000002','AED',0,5000),
  (4,'b5000000-0000-0000-0000-000000000002','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000011','AED',5000,0),
  (5,'b5000000-0000-0000-0000-000000000003','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000002','USD',10000,0),
  (6,'b5000000-0000-0000-0000-000000000003','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000006','USD',0,10000),
  (7,'b5000000-0000-0000-0000-000000000004','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000006','USD',10000,0),
  (8,'b5000000-0000-0000-0000-000000000004','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000002','USD',0,10000),
  (9,'b5000000-0000-0000-0000-000000000005','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000002','SYP',30000,0),
  (10,'b5000000-0000-0000-0000-000000000005','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000006','SYP',0,30000),
  (11,'b5000000-0000-0000-0000-000000000006','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000002','SYP',50000,0),
  (12,'b5000000-0000-0000-0000-000000000006','b1000000-0000-0000-0000-000000000001','b3000000-0000-0000-0000-000000000006','SYP',0,50000);

insert into sama_pre_reset_20261128.contacts(
 id,org_id,name,kind,balance_minor,currency,created_at,credit_limit_minor,notes
) values
 ('b6000000-0000-0000-0000-000000000001','b1000000-0000-0000-0000-000000000001','Legacy Customer','customer',50000,'SYP','2026-11-28T00:00:00Z',0,'customer opening balance'),
 ('b6000000-0000-0000-0000-000000000002','b1000000-0000-0000-0000-000000000001','Legacy Supplier A','supplier',30000,'SYP','2026-11-28T00:00:00Z',0,'supplier opening balance'),
 ('b6000000-0000-0000-0000-000000000003','b1000000-0000-0000-0000-000000000001','Legacy Supplier B','supplier',50000,'SYP','2026-11-28T00:00:00Z',0,'supplier opening balance'),
 ('b6000000-0000-0000-0000-000000000004','b1000000-0000-0000-0000-000000000001','Legacy USD Supplier','supplier',10000,'USD','2026-11-28T00:00:00Z',0,'supplier USD opening balance');

insert into sama_pre_reset_20261128.audit_logs(id,org_id,actor,action,entity,entity_id,data,at)
values
 (1,'b1000000-0000-0000-0000-000000000001','ca000000-0000-0000-0000-000000000001','create','legacy_test',null,'{"fixture":true}','2026-11-28T00:00:00Z');

insert into sama_pre_reset_20261128.activation_codes(code_hash,plan_code,months,agent_id,created_at,redeemed_org)
values(decode(repeat('ab',32),'hex'),'free',1,'ca000000-0000-0000-0000-000000000001','2026-11-28T00:00:00Z','b1000000-0000-0000-0000-000000000001');

insert into sama_pre_reset_20261128.platform_owners(user_id,created_at)
values('ca000000-0000-0000-0000-000000000001','2026-11-28T00:00:00Z');

select set_config('test.restore_result',private.restore_sama_pre_reset_20261128()::text,true);

select set_config('request.jwt.claim.sub','ca000000-0000-0000-0000-000000000001',true);
select set_config('request.jwt.claim.role','authenticated',true);
select set_config('request.jwt.claims',jsonb_build_object(
  'sub','ca000000-0000-0000-0000-000000000001','role','authenticated'
)::text,true);
select is(
  public.consume_ai_quota('b1000000-0000-0000-0000-000000000001','command','gemini-test')->>'allowed',
  'true',
  'an authorized organization member can reserve an AI request below the monthly limit'
);
select is(
  (select count(*)::integer from public.ai_usage_logs
   where org_id='b1000000-0000-0000-0000-000000000001'),
  2,
  'each allowed AI request is atomically recorded against the organization quota'
);

select is((current_setting('test.restore_result')::jsonb->>'status'),'restored',
  'legacy archive restoration completes as one atomic operation');
select is((current_setting('test.restore_result')::jsonb->>'organizations')::integer,5,
  'all five legacy organizations are preserved');
select is((select count(*)::integer from public.organizations where id in (
  'b1000000-0000-0000-0000-000000000001','b1000000-0000-0000-0000-000000000002',
  'b1000000-0000-0000-0000-000000000003','b1000000-0000-0000-0000-000000000004',
  'b1000000-0000-0000-0000-000000000005')),5,
  'organization IDs are preserved exactly');
select is((select count(*)::integer from public.branches where org_id in (
  select id from sama_pre_reset_20261128.organizations)),8,
  'legacy branches are preserved and empty organizations receive a usable main branch');
select is((select count(*)::integer from public.accounts where org_id in (
  select id from sama_pre_reset_20261128.organizations)),56,
  'legacy chart accounts are retained and bootstrap accounts are added where needed');
select is((select count(*)::integer from public.cashboxes where org_id in (
  select id from sama_pre_reset_20261128.organizations)),7,
  'cashboxes are rebuilt by branch and currency, including bootstrapped empty organizations');
select is((select count(*)::integer from public.journal_entries where org_id='b1000000-0000-0000-0000-000000000001'),8,
  'six original entries and two opening reconciliation entries are present');
select is((select count(*)::integer from public.journal_lines where org_id='b1000000-0000-0000-0000-000000000001'),16,
  'all original journal lines and balanced opening adjustment lines are present');
select is((select count(*)::integer from public.contacts where org_id='b1000000-0000-0000-0000-000000000001'),4,
  'all legacy contacts are restored');
select is((select count(*)::integer from public.contact_transactions where org_id='b1000000-0000-0000-0000-000000000001'),4,
  'all nonzero legacy party balances become opening subledger transactions');
select is((select sum(direction::numeric*amount_minor)::bigint from public.contact_transactions
  where org_id='b1000000-0000-0000-0000-000000000001' and account_side='receivable' and currency='SYP'),50000::bigint,
  'customer SYP opening balance is preserved');
select is((select sum(direction::numeric*amount_minor)::bigint from public.contact_transactions
  where org_id='b1000000-0000-0000-0000-000000000001' and account_side='payable' and currency='SYP'),80000::bigint,
  'supplier SYP opening balances are preserved');
select is((select sum(direction::numeric*amount_minor)::bigint from public.contact_transactions
  where org_id='b1000000-0000-0000-0000-000000000001' and account_side='payable' and currency='USD'),10000::bigint,
  'supplier USD opening balance is preserved');
select is((select sum(debit-credit)::bigint from public.journal_lines
  where org_id='b1000000-0000-0000-0000-000000000001' and account_id='b3000000-0000-0000-0000-000000000004' and currency='SYP'),50000::bigint,
  'receivable control account is adjusted to the customer subledger');
select is((select sum(credit-debit)::bigint from public.journal_lines
  where org_id='b1000000-0000-0000-0000-000000000001' and account_id='b3000000-0000-0000-0000-000000000006' and currency='SYP'),80000::bigint,
  'supplier SYP control account is not double-counted');
select is((select sum(credit-debit)::bigint from public.journal_lines
  where org_id='b1000000-0000-0000-0000-000000000001' and account_id='b3000000-0000-0000-0000-000000000006' and currency='USD'),10000::bigint,
  'supplier USD control account receives only the opening difference');
select is((select count(*)::integer from (
  select entry_id,currency from public.journal_lines
  where org_id in (select id from sama_pre_reset_20261128.organizations)
  group by entry_id,currency
  having sum(debit)<>sum(credit)
) q),0,'all restored and opening journal entries balance per currency');
select is((select count(*)::integer from public.ai_usage_logs where org_id='b1000000-0000-0000-0000-000000000001' and status='ok'),1,
  'archived AI usage history is restored with its original status');

select is((select count(*)::integer from private.legacy_restore_backup_manifest),16,
  'a private before-image is captured for every live table changed by the restore');
select is((select count(*)::integer from private.legacy_restore_before_organizations),1,
  'the private organization before-image contains the pre-restore live organization');
select ok(exists(select 1 from public.organizations where id=current_setting('test.live_org_id')::uuid),
  'the existing live organization remains intact after restoring the archive');
select ok(not has_schema_privilege('anon','private','USAGE')
  and not has_schema_privilege('authenticated','private','USAGE'),
  'the private restore and backup schema is not exposed to app roles');
select ok(not has_function_privilege('anon','private.restore_sama_pre_reset_20261128()','EXECUTE')
  and not has_function_privilege('authenticated','private.restore_sama_pre_reset_20261128()','EXECUTE'),
  'the restore routine cannot be called through client roles');
select is((private.restore_sama_pre_reset_20261128()->>'status'),'already_restored',
  'a second invocation is a no-op');
select is((select count(*)::integer from public.journal_entries where org_id='b1000000-0000-0000-0000-000000000001'),8,
  'idempotent retry does not duplicate entries');
select is((select count(*)::integer from sama_pre_reset_20261128.journal_entries),6,
  'the original archive remains untouched');

select * from finish();
rollback;
