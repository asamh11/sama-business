-- pgTAP: current ISO currency catalogue and legacy currency compatibility.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function public.test_as(u uuid) returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims',json_build_object('sub',u,'role','authenticated')::text,true);
  perform set_config('request.jwt.claim.sub',u::text,true);
  set local role authenticated;
end;
$$;

insert into auth.users(id,email) values
 ('c5000000-0000-0000-0000-000000000001','usd-owner@test.local'),
 ('c5000000-0000-0000-0000-000000000002','bgn-owner@test.local');

insert into organizations(id,name,base_currency) values
 ('a5000000-0000-0000-0000-000000000001','USD Organization','USD'),
 ('b5000000-0000-0000-0000-000000000001','Legacy BGN Organization','BGN');

insert into memberships(org_id,user_id,role) values
 ('a5000000-0000-0000-0000-000000000001','c5000000-0000-0000-0000-000000000001','owner'),
 ('b5000000-0000-0000-0000-000000000001','c5000000-0000-0000-0000-000000000002','owner');

insert into subscriptions(org_id,plan_code) values
 ('a5000000-0000-0000-0000-000000000001','free'),
 ('b5000000-0000-0000-0000-000000000001','free');

select ok((select count(*) >= 150 from currencies where is_active),'current ISO monetary currency catalogue is broadly populated');
select is((select decimals::int from currencies where code='BIF'),0,'BIF uses zero decimal places');
select is((select decimals::int from currencies where code='CLP'),0,'CLP uses zero decimal places');
select is((select decimals::int from currencies where code='BHD'),3,'BHD uses three decimal places');
select is((select decimals::int from currencies where code='LYD'),3,'LYD uses three decimal places');
select is((select display_name from currencies where code='KMF'),'Comorian Franc','Comorian Franc label is clean');
select ok(exists(select 1 from currencies where code='SYP' and is_active and symbol='ل.س'),'Syrian Pound uses the local symbol');
select is((select decimals::int from currencies where code='JPY'),0,'JPY has zero minor-unit decimals');
select is((select decimals::int from currencies where code='KWD'),3,'KWD has three minor-unit decimals');
select is((select decimals::int from currencies where code='CLF'),null::int,'fund codes are excluded from transaction currency picker');
select is((select is_active from currencies where code='BGN'),false,'BGN is retained as historical and no longer offered as current');
select is((select enabled from organization_currencies where org_id='b5000000-0000-0000-0000-000000000001' and currency_code='BGN'),true,'legacy BGN base currency remains enabled');
select is((select default_currency from organizations where id='b5000000-0000-0000-0000-000000000001'),'BGN','legacy base currency default is preserved');

select public.test_as('c5000000-0000-0000-0000-000000000001');
select throws_ok($$select public.set_organization_currencies(
 'a5000000-0000-0000-0000-000000000001',array['USD','BGN'],'USD')$$,
 '22023',null,'non-BGN organizations cannot enable a historical BGN currency');
select lives_ok($$select public.set_organization_currencies(
 'a5000000-0000-0000-0000-000000000001',array['USD','EUR','JPY','KWD'],'EUR')$$,
 'organization can enable current global currencies with a separate transaction default');
select is((select currency_code from organization_currencies
 where org_id='a5000000-0000-0000-0000-000000000001' and is_default),'EUR',
 'one default currency row matches the organization default');

select public.test_as('c5000000-0000-0000-0000-000000000002');
select lives_ok($$select public.set_organization_currencies(
 'b5000000-0000-0000-0000-000000000001',array['BGN','EUR'],'EUR')$$,
 'legacy BGN-base organization can keep historical base and choose active EUR default');
select is((select count(*)::int from organization_currencies
 where org_id='b5000000-0000-0000-0000-000000000001' and enabled and is_default),1,
 'legacy organization has exactly one enabled default currency');
select is((select currency_code from organization_currencies
 where org_id='b5000000-0000-0000-0000-000000000001' and is_default),'EUR',
 'legacy organization default metadata follows its EUR transaction default');
select is((select default_currency from organizations where id='b5000000-0000-0000-0000-000000000001'),'EUR','new transaction default can be EUR while base remains BGN');
select is((select base_currency from organizations where id='b5000000-0000-0000-0000-000000000001'),'BGN','historical accounting base currency is not rewritten');

select * from finish();
rollback;
