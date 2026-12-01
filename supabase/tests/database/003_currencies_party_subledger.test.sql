-- pgTAP: organization currencies, party subledger, immutable allocations, and debt collection.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function public.test_as(u uuid) returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims', json_build_object('sub',u,'role','authenticated')::text, true);
  perform set_config('request.jwt.claim.sub',u::text,true);
  set local role authenticated;
end $$;

insert into auth.users(id,email) values
 ('c1000000-0000-0000-0000-000000000001','currency-owner@test.local'),
 ('c1000000-0000-0000-0000-000000000002','currency-viewer@test.local'),
 ('c1000000-0000-0000-0000-000000000003','currency-outsider@test.local');

insert into organizations(id,name,base_currency) values
 ('a1000000-0000-0000-0000-000000000001','Currency Test Co','USD'),
 ('b1000000-0000-0000-0000-000000000001','Other Co','USD');

insert into memberships(org_id,user_id,role) values
 ('a1000000-0000-0000-0000-000000000001','c1000000-0000-0000-0000-000000000001','owner'),
 ('a1000000-0000-0000-0000-000000000001','c1000000-0000-0000-0000-000000000002','viewer'),
 ('b1000000-0000-0000-0000-000000000001','c1000000-0000-0000-0000-000000000003','owner');

insert into subscriptions(org_id,plan_code) values
 ('a1000000-0000-0000-0000-000000000001','free'),
 ('b1000000-0000-0000-0000-000000000001','free');

insert into branches(id,org_id,name) values
 ('e1000000-0000-0000-0000-000000000001','a1000000-0000-0000-0000-000000000001','Main');

insert into accounts(id,org_id,code,name,type) values
 ('d1000000-0000-0000-0000-000000000001','a1000000-0000-0000-0000-000000000001','1100','Receivables','asset'),
 ('d1000000-0000-0000-0000-000000000002','a1000000-0000-0000-0000-000000000001','2100','Payables','liability'),
 ('d1000000-0000-0000-0000-000000000003','a1000000-0000-0000-0000-000000000001','3000','Opening Equity','equity'),
 ('d1000000-0000-0000-0000-000000000004','a1000000-0000-0000-0000-000000000001','1000','Main Cash USD','asset');

insert into cashboxes(org_id,branch_id,name,currency,account_id) values
 ('a1000000-0000-0000-0000-000000000001','e1000000-0000-0000-0000-000000000001','Main USD','USD','d1000000-0000-0000-0000-000000000004');

insert into org_settings(org_id,receivable_account_id,payable_account_id,opening_balance_account_id)
values ('a1000000-0000-0000-0000-000000000001',
 'd1000000-0000-0000-0000-000000000001',
 'd1000000-0000-0000-0000-000000000002',
 'd1000000-0000-0000-0000-000000000003');

select is((select default_currency from organizations where id='a1000000-0000-0000-0000-000000000001'),'USD','organization defaults to its base currency');
select ok(exists(select 1 from organization_currencies where org_id='a1000000-0000-0000-0000-000000000001' and currency_code='USD' and enabled and is_default),'base currency is seeded as enabled and default');
select is((select decimals::int from currencies where code='JPY'),0,'JPY uses zero decimal places');
select is((select decimals::int from currencies where code='KWD'),3,'KWD uses three decimal places');

select public.test_as('c1000000-0000-0000-0000-000000000001');
select lives_ok($$select public.set_organization_currencies(
 'a1000000-0000-0000-0000-000000000001',array['USD','SYP','KWD'],'SYP')$$,
 'owner can enable multiple currencies and choose a default');
select is((select default_currency from organizations where id='a1000000-0000-0000-0000-000000000001'),'SYP','selected transaction default is saved separately from base currency');
select throws_ok($$select public.set_organization_currencies(
 'a1000000-0000-0000-0000-000000000001',array['SYP'],'SYP')$$,
 '22023',null,'cannot disable the base accounting currency');

select isnt(public.create_contact(
 'a1000000-0000-0000-0000-000000000001','Customer Alpha','customer','USD',
 '555-0100','alpha@example.test','50000','priority customer','10000','receivable',
 current_date-20,'e1000000-0000-0000-0000-000000000001','contact-open-001'
),null,'create customer and post balanced opening receivable');

select is((select sum(direction::bigint*amount_minor)::text from contact_transactions
 where contact_id=(select id from contacts where creation_key='contact-open-001')
 and account_side='receivable' and currency='USD'),'10000','opening debt is derived from the party ledger');

select is((select count(*)::int from journal_entries where idempotency_key='contact-open-001:opening-gl'),1,'opening debt creates one general-ledger journal');

select isnt(public.post_contact_payment(
 (select id from contacts where creation_key='contact-open-001'),'receivable',
 'e1000000-0000-0000-0000-000000000001',
 (select id from cashboxes where name='Main USD'),'USD','4000',current_date,'receipt-001'
),null,'partial customer receipt posts successfully');

select is((select sum(direction::bigint*amount_minor)::text from contact_transactions
 where contact_id=(select id from contacts where creation_key='contact-open-001')
 and account_side='receivable' and currency='USD'),'6000','partial receipt reduces receivable');
select is((select sum(amount_minor)::text from contact_allocations
 where payment_transaction_id=(select id from contact_transactions where idempotency_key='receipt-001')),'4000','receipt is allocated against its open item');
select is((select sum(debit)::text from journal_lines where entry_id=(select journal_entry_id from contact_transactions where idempotency_key='receipt-001')),'4000','customer receipt debits cash');
select is((select sum(credit)::text from journal_lines where entry_id=(select journal_entry_id from contact_transactions where idempotency_key='receipt-001')),'4000','customer receipt credits receivables');
select throws_ok(
 $query$select public.reverse_journal_entry(
   (select journal_entry_id from contact_transactions where idempotency_key='receipt-001'),
   'reverse-contact-receipt-001'
 )$query$,
 '55000',null,
 'party payment cannot be reversed through the general ledger alone'
);

select is(public.post_contact_payment(
 (select id from contacts where creation_key='contact-open-001'),'receivable',
 'e1000000-0000-0000-0000-000000000001',
 (select id from cashboxes where name='Main USD'),'USD','4000',current_date,'receipt-001'
),(select id from contact_transactions where idempotency_key='receipt-001'),'retry with same key returns same receipt');
select throws_ok($$select public.post_contact_payment(
 (select id from contacts where creation_key='contact-open-001'),'receivable',
 'e1000000-0000-0000-0000-000000000001',
 (select id from cashboxes where name='Main USD'),'USD','7000',current_date,'receipt-too-large'
)$$,'22023',null,'collection cannot exceed outstanding balance');

select isnt(public.create_contact(
 'a1000000-0000-0000-0000-000000000001','Supplier Beta','supplier','USD',
 null,null,'0','supplier','5000','payable',
 current_date-5,'e1000000-0000-0000-0000-000000000001','supplier-open-001'
),null,'supplier opening payable is posted');

select isnt(public.post_contact_payment(
 (select id from contacts where creation_key='supplier-open-001'),'payable',
 'e1000000-0000-0000-0000-000000000001',
 (select id from cashboxes where name='Main USD'),'USD','2000',current_date,'supplier-pay-001'
),null,'supplier payment posts and allocates');

select is((select sum(direction::bigint*amount_minor)::text from contact_transactions
 where contact_id=(select id from contacts where creation_key='supplier-open-001')
 and account_side='payable' and currency='USD'),'3000','supplier payment reduces payable');

select ok((public.get_debts_aging_report('a1000000-0000-0000-0000-000000000001')->'contacts')::text like '%Customer Alpha%','aging report includes customer');
select ok((public.get_debts_aging_report('a1000000-0000-0000-0000-000000000001')->'summary')::text like '%receivable%','aging summary identifies subledger side');

-- Party balances can exceed bigint in aggregate even though every immutable
-- transaction is individually stored as bigint minor units. Seed these rows as
-- the database owner because clients cannot write directly to the immutable ledger.
reset role;
insert into public.contact_transactions(
 org_id,contact_id,account_side,kind,currency,amount_minor,direction,
 source_type,source_id,idempotency_key,request_hash,created_by
) values
 ('a1000000-0000-0000-0000-000000000001',
  (select id from contacts where creation_key='contact-open-001'),
  'receivable','adjustment','USD',5000000000000000000,1,
  'adjustment',null,'large-party-adjustment-1',
  extensions.digest(convert_to('large-party-adjustment-1','UTF8'),'sha256'),'c1000000-0000-0000-0000-000000000001'),
 ('a1000000-0000-0000-0000-000000000001',
  (select id from contacts where creation_key='contact-open-001'),
  'receivable','adjustment','USD',5000000000000000000,1,
  'adjustment',null,'large-party-adjustment-2',
  extensions.digest(convert_to('large-party-adjustment-2','UTF8'),'sha256'),'c1000000-0000-0000-0000-000000000001');

select public.test_as('c1000000-0000-0000-0000-000000000001');

select is(
 (select jsonb_typeof(item->'total_minor')
  from jsonb_array_elements(public.get_debts_aging_report('a1000000-0000-0000-0000-000000000001')->'summary') item
  where item->>'account_side'='receivable' and item->>'currency'='USD'),
 'string',
 'aging summary serializes money as strings, not unsafe JSON numbers'
);
select is(
 (select (item->>'total_minor')
  from jsonb_array_elements(public.get_debts_aging_report('a1000000-0000-0000-0000-000000000001')->'summary') item
  where item->>'account_side'='receivable' and item->>'currency'='USD'),
 '10000000000000006000',
 'aging summary preserves party balances larger than bigint aggregate range'
);
select isnt(
 public.post_contact_payment(
  (select id from contacts where creation_key='contact-open-001'),'receivable',
  'e1000000-0000-0000-0000-000000000001',
  (select id from cashboxes where name='Main USD'),'USD','100',current_date,'large-balance-payment-1'
 ),
 null,
 'small collection remains possible when aggregate receivable exceeds bigint range'
);


select public.test_as('c1000000-0000-0000-0000-000000000002');
select is((select count(*)::int from contacts),'2','viewer can read contacts in own organization');
select throws_ok($$select public.create_contact(
 'a1000000-0000-0000-0000-000000000001','Forbidden','customer','USD',
 null,null,'0',null,'0','receivable',null,null,'viewer-create'
)$$,'42501',null,'viewer cannot create contacts');

select public.test_as('c1000000-0000-0000-0000-000000000003');
select is((select count(*)::int from contacts),'0','another organization cannot see contacts');
select throws_ok($$select public.post_contact_payment(
 (select id from contacts where creation_key='contact-open-001'),'receivable',
 'e1000000-0000-0000-0000-000000000001',
 (select id from cashboxes where name='Main USD'),'USD','100',current_date,'cross-tenant-pay'
)$$,'42501',null,'another organization cannot collect another tenant debt');

reset role;
select throws_ok($$update contact_transactions set amount_minor=amount_minor$$,'P0001',null,'party ledger movements are immutable');
select throws_ok($$delete from contact_allocations$$,'P0001',null,'payment allocations are immutable');

select * from finish();
rollback;
