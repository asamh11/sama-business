-- pgTAP: current transaction-currency catalog and legacy precision safeguards.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

select ok((select count(*) >= 150 from public.currencies where is_active),
  'the current transaction currency catalog contains the expected broad currency set');
select ok(exists(select 1 from public.currencies where code='SYP' and is_active and symbol='ل.س'),
  'Syrian Pound remains selectable with its local symbol');
select is((select decimals::int from public.currencies where code='JPY'),0,
  'JPY keeps zero minor-unit decimals');
select is((select decimals::int from public.currencies where code='KWD'),3,
  'KWD keeps three minor-unit decimals');
select is((select decimals::int from public.currencies where code='BHD'),3,
  'BHD keeps three minor-unit decimals');
select is((select display_name from public.currencies where code='KMF'),'Comorian Franc',
  'Comorian Franc display name is clean');
select is((select is_active from public.currencies where code='BGN'),false,
  'Bulgarian Lev is retained as historical but inactive for new currency selection');
select is((select decimals::int from public.currencies where code='BGN'),2,
  'historical BGN precision is not rewritten');

select * from finish();
rollback;
