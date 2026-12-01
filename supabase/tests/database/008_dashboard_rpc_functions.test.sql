-- pgTAP: dashboard and audit RPC contracts, tenant isolation, and access boundaries.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function public.test_as_dashboard(p_user uuid, p_role text default 'authenticated')
returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims',
    json_build_object('sub', p_user, 'role', p_role)::text, true);
  perform set_config('request.jwt.claim.sub', p_user::text, true);
  execute format('set local role %I', p_role);
end $$;

insert into auth.users(id, email)
values ('c9000000-0000-0000-0000-000000000001', 'dashboard-owner@test.local');
insert into public.organizations(id,name,base_currency,default_currency)
values ('a9000000-0000-0000-0000-000000000001','Dashboard Test Org','USD','USD');
insert into public.memberships(org_id,user_id,role)
values ('a9000000-0000-0000-0000-000000000001',
        'c9000000-0000-0000-0000-000000000001','owner');
insert into public.organization_currencies(org_id,currency_code,enabled,is_default)
values ('a9000000-0000-0000-0000-000000000001','USD',true,true)
on conflict (org_id,currency_code) do update set enabled=true,is_default=true;

select public.test_as_dashboard('c9000000-0000-0000-0000-000000000001','authenticated');

select lives_ok(
  $$select public.get_executive_dashboard('a9000000-0000-0000-0000-000000000001',30)$$,
  'authenticated organization member can load the executive dashboard'
);
select is(
  public.get_executive_dashboard('a9000000-0000-0000-0000-000000000001',30)
    #>> '{store_financials,0,currency}',
  'USD',
  'dashboard returns enabled organization currencies in the expected shape'
);
select is(
  public.get_executive_dashboard('a9000000-0000-0000-0000-000000000001',30)
    #>> '{store_financials,0,cash}',
  '0',
  'empty cashbox ledger is represented as zero, not null'
);
select ok(
  ((public.run_background_system_audit('a9000000-0000-0000-0000-000000000001')->>'score')::integer between 0 and 100),
  'background audit returns a bounded numeric readiness score'
);
select ok(
  jsonb_array_length(public.run_background_system_audit('a9000000-0000-0000-0000-000000000001')->'checks') = 5,
  'background audit exposes the five checks behind its score'
);

insert into public.accounts(id,org_id,code,name,type) values
 ('d9000000-0000-0000-0000-000000000001','a9000000-0000-0000-0000-000000000001','1000','Large Cash Asset','asset'),
 ('d9000000-0000-0000-0000-000000000002','a9000000-0000-0000-0000-000000000001','4000','Large Sales Revenue','revenue');
insert into public.cashboxes(org_id,branch_id,name,currency,account_id) values
 ('a9000000-0000-0000-0000-000000000001',null,'Large USD Cash','USD','d9000000-0000-0000-0000-000000000001');

select public.post_journal_entry(
 'a9000000-0000-0000-0000-000000000001',null,current_date,
 'Large revenue test 1','dashboard-large-revenue-1',
 jsonb_build_array(
  jsonb_build_object('account_id','d9000000-0000-0000-0000-000000000001','currency','USD','debit','5000000000000000000','credit','0'),
  jsonb_build_object('account_id','d9000000-0000-0000-0000-000000000002','currency','USD','debit','0','credit','5000000000000000000')
 )
);
select public.post_journal_entry(
 'a9000000-0000-0000-0000-000000000001',null,current_date,
 'Large revenue test 2','dashboard-large-revenue-2',
 jsonb_build_array(
  jsonb_build_object('account_id','d9000000-0000-0000-0000-000000000001','currency','USD','debit','5000000000000000000','credit','0'),
  jsonb_build_object('account_id','d9000000-0000-0000-0000-000000000002','currency','USD','debit','0','credit','5000000000000000000')
 )
);

select is(
 public.get_executive_dashboard('a9000000-0000-0000-0000-000000000001',30)
   #>> '{store_financials,0,revenue}',
 '10000000000000000000',
 'dashboard preserves revenue aggregates above bigint range as exact strings'
);
select is(
 public.get_executive_dashboard('a9000000-0000-0000-0000-000000000001',30)
   #>> '{store_financials,0,cash}',
 '10000000000000000000',
 'dashboard preserves cash aggregates above bigint range as exact strings'
);
select is(
 (select item->>'credit'
  from jsonb_array_elements(public.get_financial_summary('a9000000-0000-0000-0000-000000000001',null,null)->'accounts') item
  where item->>'code'='4000' and item->>'currency'='USD'),
 '10000000000000000000',
 'general-ledger summary preserves account totals above bigint range as exact strings'
);


select public.test_as_dashboard('c9000000-0000-0000-0000-000000000001','anon');
select throws_ok(
  $$select public.get_executive_dashboard('a9000000-0000-0000-0000-000000000001',30)$$,
  '42501', null,
  'anonymous clients cannot execute the executive dashboard RPC'
);
select throws_ok(
  $$select public.run_background_system_audit('a9000000-0000-0000-0000-000000000001')$$,
  '42501', null,
  'anonymous clients cannot execute the background audit RPC'
);

select * from finish();
rollback;
