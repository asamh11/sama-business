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
