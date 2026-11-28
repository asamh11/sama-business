-- pgTAP: a new organization is immediately usable, without fabricated financial activity.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function public.test_as_bootstrap(p_user uuid) returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims',
    json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_user::text, true);
  set local role authenticated;
end $$;

insert into auth.users(id, email)
values ('c7000000-0000-0000-0000-000000000001', 'bootstrap-owner@test.local');

select public.test_as_bootstrap('c7000000-0000-0000-0000-000000000001');
select set_config(
  'test.bootstrap_org_id',
  public.create_organization('Sama Bootstrap Test', 'USD')::text,
  true
);

select is(
  (select role::text from memberships
   where org_id = current_setting('test.bootstrap_org_id')::uuid
     and user_id = 'c7000000-0000-0000-0000-000000000001'),
  'owner',
  'the same authenticated user becomes the new organization owner'
);

select is(
  (select count(*)::int from branches
   where org_id = current_setting('test.bootstrap_org_id')::uuid),
  1,
  'one primary branch is created'
);

select ok(
  exists(select 1 from branches
    where org_id = current_setting('test.bootstrap_org_id')::uuid
      and name = 'الفرع الرئيسي'),
  'the primary branch has the expected name'
);

select is(
  (select count(*)::int from accounts
   where org_id = current_setting('test.bootstrap_org_id')::uuid),
  13,
  'a 13-account starter chart is created'
);

select is(
  (select type::text from accounts
   where org_id = current_setting('test.bootstrap_org_id')::uuid and code = '1200'),
  'asset',
  'customer receivables is an asset account'
);

select is(
  (select type::text from accounts
   where org_id = current_setting('test.bootstrap_org_id')::uuid and code = '4000'),
  'revenue',
  'sales is a revenue account'
);

select is(
  (select type::text from accounts
   where org_id = current_setting('test.bootstrap_org_id')::uuid and code = '5000'),
  'expense',
  'cost of goods sold is an expense account'
);

select is(
  (select count(*)::int from cashboxes
   where org_id = current_setting('test.bootstrap_org_id')::uuid),
  1,
  'one main cashbox is created'
);

select ok(
  exists(
    select 1
    from cashboxes cb
    join branches b on b.id = cb.branch_id and b.org_id = cb.org_id
    join accounts a on a.id = cb.account_id and a.org_id = cb.org_id
    where cb.org_id = current_setting('test.bootstrap_org_id')::uuid
      and cb.name = 'الصندوق الرئيسي'
      and cb.currency = 'USD'
      and b.name = 'الفرع الرئيسي'
      and a.code = '1000'
      and a.type = 'asset'
  ),
  'the main cashbox is linked to the branch and cash asset account'
);

select ok(
  exists(
    select 1 from org_settings s
    join accounts ar on ar.id = s.receivable_account_id and ar.org_id = s.org_id and ar.type = 'asset'
    join accounts ap on ap.id = s.payable_account_id and ap.org_id = s.org_id and ap.type = 'liability'
    join accounts ob on ob.id = s.opening_balance_account_id and ob.org_id = s.org_id and ob.type = 'equity'
    join accounts sr on sr.id = s.sales_account_id and sr.org_id = s.org_id and sr.type = 'revenue'
    join accounts tx on tx.id = s.tax_account_id and tx.org_id = s.org_id and tx.type = 'liability'
    join accounts iv on iv.id = s.inventory_account_id and iv.org_id = s.org_id and iv.type = 'asset'
    join accounts cg on cg.id = s.cogs_account_id and cg.org_id = s.org_id and cg.type = 'expense'
    join accounts it on it.id = s.input_tax_account_id and it.org_id = s.org_id and it.type = 'asset'
    where s.org_id = current_setting('test.bootstrap_org_id')::uuid
  ),
  'sales, purchase, tax, inventory and opening-balance accounts are configured'
);

select is(
  (select count(*)::int from organization_currencies
   where org_id = current_setting('test.bootstrap_org_id')::uuid and enabled),
  6,
  'six commonly used currencies are enabled for a new organization'
);

select is(
  (select currency_code from organization_currencies
   where org_id = current_setting('test.bootstrap_org_id')::uuid and is_default),
  'USD',
  'base currency is the single default transaction currency'
);

select ok(
  not exists(select 1 from journal_entries where org_id = current_setting('test.bootstrap_org_id')::uuid)
  and not exists(select 1 from journal_lines where org_id = current_setting('test.bootstrap_org_id')::uuid),
  'bootstrap does not create fictitious transactions or balances'
);

select throws_ok(
  $$select public.create_organization('Invalid inactive currency', 'BGN')$$,
  '22023',
  null,
  'inactive currencies cannot be selected as a new base currency'
);

select * from finish();
rollback;
