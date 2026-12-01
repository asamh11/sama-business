-- pgTAP: invoice posting is atomic with AR/AP party ledger, cash, tax and stock.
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
 ('c2000000-0000-0000-0000-000000000001','invoice-owner@test.local');
insert into organizations(id,name,base_currency) values
 ('a2000000-0000-0000-0000-000000000001','Invoice Test Co','USD');
insert into memberships(org_id,user_id,role) values
 ('a2000000-0000-0000-0000-000000000001','c2000000-0000-0000-0000-000000000001','owner');
insert into subscriptions(org_id,plan_code) values
 ('a2000000-0000-0000-0000-000000000001','free');
insert into branches(id,org_id,name) values
 ('e2000000-0000-0000-0000-000000000001','a2000000-0000-0000-0000-000000000001','Main');

insert into accounts(id,org_id,code,name,type) values
 ('d2000000-0000-0000-0000-000000000001','a2000000-0000-0000-0000-000000000001','1100','Receivables','asset'),
 ('d2000000-0000-0000-0000-000000000002','a2000000-0000-0000-0000-000000000001','4000','Sales','revenue'),
 ('d2000000-0000-0000-0000-000000000003','a2000000-0000-0000-0000-000000000001','2200','Output Tax','liability'),
 ('d2000000-0000-0000-0000-000000000004','a2000000-0000-0000-0000-000000000001','1300','Inventory','asset'),
 ('d2000000-0000-0000-0000-000000000005','a2000000-0000-0000-0000-000000000001','5000','COGS / Purchases Expense','expense'),
 ('d2000000-0000-0000-0000-000000000006','a2000000-0000-0000-0000-000000000001','2100','Payables','liability'),
 ('d2000000-0000-0000-0000-000000000007','a2000000-0000-0000-0000-000000000001','1000','Cash','asset'),
 ('d2000000-0000-0000-0000-000000000008','a2000000-0000-0000-0000-000000000001','1410','Input Tax','asset');

insert into cashboxes(org_id,branch_id,name,currency,account_id) values
 ('a2000000-0000-0000-0000-000000000001','e2000000-0000-0000-0000-000000000001','Main USD','USD','d2000000-0000-0000-0000-000000000007');

insert into org_settings(
 org_id,receivable_account_id,sales_account_id,tax_account_id,
 inventory_account_id,cogs_account_id,payable_account_id,input_tax_account_id
) values (
 'a2000000-0000-0000-0000-000000000001',
 'd2000000-0000-0000-0000-000000000001',
 'd2000000-0000-0000-0000-000000000002',
 'd2000000-0000-0000-0000-000000000003',
 'd2000000-0000-0000-0000-000000000004',
 'd2000000-0000-0000-0000-000000000005',
 'd2000000-0000-0000-0000-000000000006',
 'd2000000-0000-0000-0000-000000000008'
);
select throws_ok(
 $$update public.accounts set is_active=false
   where id='d2000000-0000-0000-0000-000000000004'$$,
 '55000',null,
 'configured inventory control account cannot be deactivated'
);
select throws_ok(
 $$update public.accounts set type='expense'
   where id='d2000000-0000-0000-0000-000000000001'$$,
 '55000',null,
 'configured receivables control account cannot be retyped before posting'
);

insert into products(id,org_id,sku,name,currency,price_minor,cost_minor,tax_bp)
values ('f2000000-0000-0000-0000-000000000001',
 'a2000000-0000-0000-0000-000000000001','SKU-1','Widget','USD',1000,400,500);

insert into stock_movements(org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by)
values ('a2000000-0000-0000-0000-000000000001',
 'f2000000-0000-0000-0000-000000000001',
 'e2000000-0000-0000-0000-000000000001',10000,400,'c2000000-0000-0000-0000-000000000001');

insert into invoices(id,org_id,branch_id,kind,number,party_name,currency,issue_date,due_date,status,total_minor,paid_minor,created_by)
values
 ('12000000-0000-0000-0000-000000000001','a2000000-0000-0000-0000-000000000001',
  'e2000000-0000-0000-0000-000000000001','sales','SALE-1','Customer One','USD',current_date,current_date+30,'draft',1050,400,
  'c2000000-0000-0000-0000-000000000001'),
 ('12000000-0000-0000-0000-000000000002','a2000000-0000-0000-0000-000000000001',
  'e2000000-0000-0000-0000-000000000001','purchase','PUR-1','Supplier One','USD',current_date,current_date+30,'draft',1050,200,
  'c2000000-0000-0000-0000-000000000001'),
 ('12000000-0000-0000-0000-000000000003','a2000000-0000-0000-0000-000000000001',
  'e2000000-0000-0000-0000-000000000001','sales','SALE-CASH','Walk-in','USD',current_date,null,'draft',1050,1050,
  'c2000000-0000-0000-0000-000000000001'),
 ('12000000-0000-0000-0000-000000000004','a2000000-0000-0000-0000-000000000001',
  'e2000000-0000-0000-0000-000000000001','sales','SALE-UNLINKED',null,'USD',current_date,null,'draft',1050,200,
  'c2000000-0000-0000-0000-000000000001'),
 ('12000000-0000-0000-0000-000000000005','a2000000-0000-0000-0000-000000000001',
  'e2000000-0000-0000-0000-000000000001','sales','SALE-DISABLED-CURRENCY',null,'SYP',current_date,null,'draft',1000,1000,
  'c2000000-0000-0000-0000-000000000001'),
 ('12000000-0000-0000-0000-000000000006','a2000000-0000-0000-0000-000000000001',
  'e2000000-0000-0000-0000-000000000001','sales','SALE-2','Customer One','USD',current_date,current_date+60,'draft',1050,0,
  'c2000000-0000-0000-0000-000000000001');

insert into invoice_lines(invoice_id,org_id,product_id,qty_milli,unit_minor,discount_bp,tax_bp)
values
 ('12000000-0000-0000-0000-000000000001','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000001',1000,1000,0,500),
 ('12000000-0000-0000-0000-000000000002','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000001',2000,500,0,500),
 ('12000000-0000-0000-0000-000000000003','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000001',1000,1000,0,500),
 ('12000000-0000-0000-0000-000000000004','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000001',1000,1000,0,500),
 ('12000000-0000-0000-0000-000000000005','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000001',1000,1000,0,0),
 ('12000000-0000-0000-0000-000000000006','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000001',1000,1000,0,500);

select public.test_as('c2000000-0000-0000-0000-000000000001');

select isnt(public.create_contact(
 'a2000000-0000-0000-0000-000000000001','Customer One','customer','USD',
 null,null,'0',null,'0',null,null,'e2000000-0000-0000-0000-000000000001','sale-customer-1'
),null,'create customer party');
select isnt(public.create_contact(
 'a2000000-0000-0000-0000-000000000001','Supplier One','supplier','USD',
 null,null,'0',null,'0',null,null,'e2000000-0000-0000-0000-000000000001','purchase-supplier-1'
),null,'create supplier party');

update invoices set contact_id=(select id from contacts where creation_key='sale-customer-1')
where id='12000000-0000-0000-0000-000000000001';
update invoices set contact_id=(select id from contacts where creation_key='purchase-supplier-1')
where id='12000000-0000-0000-0000-000000000002';
update invoices set contact_id=(select id from contacts where creation_key='sale-customer-1')
where id='12000000-0000-0000-0000-000000000006';

update invoices set paid_minor=400 where id='12000000-0000-0000-0000-000000000001';
select isnt(public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000001','400',
 (select id from contacts where creation_key='sale-customer-1'),
 current_date+30,'sale-post-1',
 (select id from cashboxes where name='Main USD')
),null,'sales invoice posts with partial receipt');

select throws_ok(
  $query$select public.reverse_journal_entry(
    (select journal_entry_id from public.invoices where number='SALE-1'),
    'reverse-linked-sales-invoice-1',null,current_date
  )$query$,
  '55000',null,
  'general journal reversal rejects an invoice-linked journal entry'
);
select throws_ok(
  $query$select public.reverse_journal_entry(
    (select journal_entry_id from public.contact_transactions
     where idempotency_key='sale-post-1:sales-receipt'),
    'reverse-linked-sales-receipt-1',null,current_date
  )$query$,
  '55000',null,
  'general journal reversal rejects a party receipt linked journal entry'
);
select is((select status from invoices where number='SALE-1'),'posted','sales invoice is posted');
select throws_ok(
 $query$select public.reverse_journal_entry(
   (select journal_entry_id from invoices where number='SALE-1'),
   'reverse-sales-invoice-1'
 )$query$,
 '55000',null,
 'posted sales invoice cannot be reversed without its stock and party subledgers'
);
select is((select total_minor::text from invoices where number='SALE-1'),'1050','sales total includes tax');
select is((select paid_minor::text from invoices where number='SALE-1'),'400','sales receipt amount is stored');
select is((select sum(direction::bigint*amount_minor)::text from contact_transactions
 where contact_id=(select id from contacts where creation_key='sale-customer-1')
 and account_side='receivable' and currency='USD'),'650','customer subledger carries the unpaid sales balance');
select is((select sum(amount_minor)::text from contact_allocations
 where payment_transaction_id=(select id from contact_transactions where idempotency_key='sale-post-1:sales-receipt')),'400','customer receipt is allocated to open item');
select is((select sum(a.amount_minor)::text from contact_allocations a
 where a.payment_transaction_id=(select id from contact_transactions where idempotency_key='sale-post-1:sales-receipt')
 and a.open_transaction_id=(select id from contact_transactions where idempotency_key='sale-post-1:sales-ar')),
 '400','sales receipt is allocated to the exact invoice that generated it');
select is((select qty_milli::text from v_stock_on_hand
 where org_id='a2000000-0000-0000-0000-000000000001'
 and product_id='f2000000-0000-0000-0000-000000000001'
 and branch_id='e2000000-0000-0000-0000-000000000001'),'9000','sales invoice issues branch stock');

select is(public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000001','400',
 (select id from contacts where creation_key='sale-customer-1'),
 current_date+30,'sale-post-1',
 (select id from cashboxes where name='Main USD')
),(select journal_entry_id from invoices where number='SALE-1'),'same sales request is idempotent');

-- Ledger FIFO regression: one payment must close the oldest invoice first,
-- then partially allocate the remainder to the next open invoice.
select isnt(public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000006','0',
 (select id from contacts where creation_key='sale-customer-1'),
 current_date+60,'sale-post-2',null
),null,'second credit sale posts to the same customer ledger');

select is((select total_minor::text from invoices where number='SALE-2'),'1050','second invoice total includes tax');
select is((select sum(direction::bigint*amount_minor)::text from contact_transactions
 where contact_id=(select id from contacts where creation_key='sale-customer-1')
 and account_side='receivable' and currency='USD'),'1700','two sales invoices create a combined receivable before collection');

select isnt(public.post_contact_payment(
 (select id from contacts where creation_key='sale-customer-1'),'receivable',
 'e2000000-0000-0000-0000-000000000001',
 (select id from cashboxes where name='Main USD'),'USD','800',current_date,'multi-invoice-collection-1'
),null,'one collection is allocated across multiple open invoices');

select is((select sum(amount_minor)::text from contact_allocations
 where payment_transaction_id=(select id from contact_transactions where idempotency_key='multi-invoice-collection-1')),
 '800','full collection amount is allocated without loss');

select is((select sum(a.amount_minor)::text from contact_allocations a
 join contact_transactions open_item on open_item.id=a.open_transaction_id
 where a.payment_transaction_id=(select id from contact_transactions where idempotency_key='multi-invoice-collection-1')
 and open_item.source_id='12000000-0000-0000-0000-000000000001'),
 '650','FIFO allocation closes the oldest invoice first');

select is((select sum(a.amount_minor)::text from contact_allocations a
 join contact_transactions open_item on open_item.id=a.open_transaction_id
 where a.payment_transaction_id=(select id from contact_transactions where idempotency_key='multi-invoice-collection-1')
 and open_item.source_id='12000000-0000-0000-0000-000000000006'),
 '150','remaining collection is partially allocated to the second invoice');

select is((select outstanding_minor from v_contact_open_items
 where source_id='12000000-0000-0000-0000-000000000006'),'900','second invoice retains the exact unpaid balance');

select is((select sum(direction::bigint*amount_minor)::text from contact_transactions
 where contact_id=(select id from contacts where creation_key='sale-customer-1')
 and account_side='receivable' and currency='USD'),'900','party ledger balance agrees with remaining open invoices');

select is(public.post_contact_payment(
 (select id from contacts where creation_key='sale-customer-1'),'receivable',
 'e2000000-0000-0000-0000-000000000001',
 (select id from cashboxes where name='Main USD'),'USD','800',current_date,'multi-invoice-collection-1'
),(select id from contact_transactions where idempotency_key='multi-invoice-collection-1'),
 'retrying collection with the same key does not create another movement');

select is((select count(*)::int from contact_transactions where idempotency_key='multi-invoice-collection-1'),
 '1','idempotent collection creates exactly one party movement');

select is((select sum(debit)::text from journal_lines
 where entry_id=(select journal_entry_id from contact_transactions where idempotency_key='multi-invoice-collection-1')),
 '800','multi-invoice receipt debits cash by the received amount');

select is((select sum(credit)::text from journal_lines
 where entry_id=(select journal_entry_id from contact_transactions where idempotency_key='multi-invoice-collection-1')),
 '800','multi-invoice receipt credits receivables by the same amount');

select is((select sum(debit)::text from journal_lines
 where entry_id=(select journal_entry_id from contact_transactions where idempotency_key='multi-invoice-collection-1')),
 (select sum(credit)::text from journal_lines
 where entry_id=(select journal_entry_id from contact_transactions where idempotency_key='multi-invoice-collection-1')),
 'multi-invoice collection journal entry is balanced');

select isnt(public.post_purchase_invoice(
 '12000000-0000-0000-0000-000000000002','purchase-post-1','200',
 (select id from contacts where creation_key='purchase-supplier-1'),
 current_date+30,(select id from cashboxes where name='Main USD')
),null,'purchase invoice posts with supplier payment');

select is((select status from invoices where number='PUR-1'),'posted','purchase invoice is posted');
select throws_ok(
 $query$select public.reverse_journal_entry(
   (select journal_entry_id from invoices where number='PUR-1'),
   'reverse-purchase-invoice-1'
 )$query$,
 '55000',null,
 'posted purchase invoice cannot be reversed without its stock and party subledgers'
);
select is((select total_minor::text from invoices where number='PUR-1'),'1050','purchase total includes input tax');
select is((select paid_minor::text from invoices where number='PUR-1'),'200','supplier payment amount is stored');
select is((select sum(direction::bigint*amount_minor)::text from contact_transactions
 where contact_id=(select id from contacts where creation_key='purchase-supplier-1')
 and account_side='payable' and currency='USD'),'850','supplier subledger carries unpaid purchase balance');
select is((select sum(a.amount_minor)::text from contact_allocations a
 where a.payment_transaction_id=(select id from contact_transactions where idempotency_key='purchase-post-1:supplier-payment')
 and a.open_transaction_id=(select id from contact_transactions where idempotency_key='purchase-post-1:purchase-ap')),
 '200','supplier payment is allocated to the exact purchase invoice');
select is((select qty_milli::text from v_stock_on_hand
 where org_id='a2000000-0000-0000-0000-000000000001'
 and product_id='f2000000-0000-0000-0000-000000000001'
 and branch_id='e2000000-0000-0000-0000-000000000001'),'10000','purchase invoice receives branch stock after two sales');
select is(public.post_purchase_invoice(
 '12000000-0000-0000-0000-000000000002','purchase-post-1','200',
 (select id from contacts where creation_key='purchase-supplier-1'),
 current_date+30,(select id from cashboxes where name='Main USD')
),(select journal_entry_id from invoices where number='PUR-1'),'same purchase request is idempotent');

select isnt(public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000003','1050',null,null,'sale-cash-1',
 (select id from cashboxes where name='Main USD')
),null,'walk-in cash sale posts without a customer account');

select is((select settlement_journal_entry_id from invoices where number='SALE-CASH'),
 (select id from journal_entries where memo='Cash sale receipt - SALE-CASH'),
 'cash sale stores its settlement journal reference');
select throws_ok(
  $query$select public.reverse_journal_entry(
    (select settlement_journal_entry_id from public.invoices where number='SALE-CASH'),
    'reverse-cash-sale-settlement-1',null,current_date
  )$query$,
  '55000',null,
  'general journal reversal rejects a cash-only invoice settlement entry'
);

select is((select sum(debit)::text from journal_lines
 where entry_id=(select settlement_journal_entry_id from invoices where number='SALE-CASH')),
 '1050','cash sale settlement debits the cashbox');

select throws_ok($$insert into public.products(org_id,sku,name,currency,price_minor,cost_minor)
 values ('a2000000-0000-0000-0000-000000000001','DISABLED-SYP','Disabled currency product','SYP',100,50)$$,
 '22023',null,'cannot create a product in a disabled organization currency');

select throws_ok($$select public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000005','1000',null,null,'sale-disabled-currency',
 (select id from cashboxes where name='Main USD')
)$$,'22023',null,'cannot post an invoice in a disabled organization currency');

select is((select status from invoices where number='SALE-DISABLED-CURRENCY'),'draft','disabled-currency invoice remains draft');

select throws_ok($$select public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000004','200',null,null,'sale-unlinked-partial',
 (select id from cashboxes where name='Main USD')
)$$,'22023',null,'partial sale without a registered customer is rejected');

select is((select status from invoices where number='SALE-UNLINKED'),'draft','failed partial sale remains a draft');
select is((select count(*)::int from journal_entries where memo='Sales invoice SALE-UNLINKED'),'0','failed partial sale leaves no journal entry');
select is((select qty_milli::text from v_stock_on_hand
 where org_id='a2000000-0000-0000-0000-000000000001'
 and product_id='f2000000-0000-0000-0000-000000000001'
 and branch_id='e2000000-0000-0000-0000-000000000001'),'9000','failed partial sale leaves stock unchanged after the earlier cash sale');

select is((select sum(debit)::text from journal_lines where entry_id=(select journal_entry_id from invoices where number='PUR-1')),
 (select sum(credit)::text from journal_lines where entry_id=(select journal_entry_id from invoices where number='PUR-1')),
 'purchase journal entry is balanced');


-- Fractional duplicate purchase lines must retain the exact GL inventory value.
insert into public.invoices(
 id,org_id,branch_id,kind,number,party_name,contact_id,currency,issue_date,due_date,
 status,total_minor,paid_minor,created_by
) values (
 '12000000-0000-0000-0000-000000000007',
 'a2000000-0000-0000-0000-000000000001',
 'e2000000-0000-0000-0000-000000000001',
 'purchase','PUR-ROUNDING-1','Supplier One',
 (select id from public.contacts where creation_key='purchase-supplier-1'),
 'USD',current_date,current_date+30,'draft',0,0,
 'c2000000-0000-0000-0000-000000000001'
);

insert into public.invoice_lines(
 invoice_id,org_id,product_id,qty_milli,unit_minor,discount_bp,tax_bp
) values
 ('12000000-0000-0000-0000-000000000007','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000001',5005,100,0,0),
 ('12000000-0000-0000-0000-000000000007','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000001',5005,100,0,0);

select isnt(public.post_purchase_invoice(
 '12000000-0000-0000-0000-000000000007','purchase-rounding-1','0',
 (select id from public.contacts where creation_key='purchase-supplier-1'),
 current_date+30,null
),null,'purchase invoice with fractional duplicate lines posts');

select is(
 (select sum(jl.debit::numeric-jl.credit::numeric)::text
  from public.journal_lines jl
  join public.accounts a on a.id=jl.account_id and a.org_id=jl.org_id
  where jl.entry_id=(select journal_entry_id from public.invoices where number='PUR-ROUNDING-1')
    and a.code='1300'),
 '1002',
 'purchase journal debits the exact rounded inventory line value'
);

select is(
 (select sum(sm.qty_milli::numeric*sm.unit_cost_minor)::text
  from public.stock_movements sm
  where sm.invoice_id='12000000-0000-0000-0000-000000000007'),
 '1002000',
 'purchase stock cost layers preserve exact GL inventory value at milli precision'
);

select is(
 (select sum(sm.qty_milli)::text
  from public.stock_movements sm
  where sm.invoice_id='12000000-0000-0000-0000-000000000007'),
 '10010',
 'purchase stock cost layers preserve the exact received quantity'
);


-- Exact moving-average COGS must not round the unit average before extension.
insert into public.products(
 id,org_id,sku,name,currency,price_minor,cost_minor,track_stock
) values (
 'f2000000-0000-0000-0000-000000000002',
 'a2000000-0000-0000-0000-000000000001',
 'SKU-WAVG-1','Weighted Average Test','USD',1000,101,true
);

reset role;
insert into public.stock_movements(
 org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by
) values
 ('a2000000-0000-0000-0000-000000000001','f2000000-0000-0000-0000-000000000002',
  'e2000000-0000-0000-0000-000000000001',3000,101,'c2000000-0000-0000-0000-000000000001'),
 ('a2000000-0000-0000-0000-000000000001','f2000000-0000-0000-0000-000000000002',
  'e2000000-0000-0000-0000-000000000001',2000,102,'c2000000-0000-0000-0000-000000000001');
set local role authenticated;

select public.post_journal_entry(
 'a2000000-0000-0000-0000-000000000001',
 'e2000000-0000-0000-0000-000000000001',
 current_date,'Opening weighted-average inventory','opening-wavg-stock-1',
 jsonb_build_array(
  jsonb_build_object('account_id','d2000000-0000-0000-0000-000000000004','currency','USD','debit','507','credit','0'),
  jsonb_build_object('account_id','d2000000-0000-0000-0000-000000000006','currency','USD','debit','0','credit','507')
 )
);

insert into public.invoices(
 id,org_id,branch_id,kind,number,party_name,currency,issue_date,due_date,
 status,total_minor,paid_minor,created_by
) values (
 '12000000-0000-0000-0000-000000000008',
 'a2000000-0000-0000-0000-000000000001',
 'e2000000-0000-0000-0000-000000000001',
 'sales','SALE-WAVG','Walk-in weighted average','USD',
 current_date,null,'draft',2500,2500,
 'c2000000-0000-0000-0000-000000000001'
);

insert into public.invoice_lines(
 invoice_id,org_id,product_id,qty_milli,unit_minor,discount_bp,tax_bp
) values (
 '12000000-0000-0000-0000-000000000008',
 'a2000000-0000-0000-0000-000000000001',
 'f2000000-0000-0000-0000-000000000002',
 2500,1000,0,0
);

select isnt(public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000008','2500',null,null,'sale-wavg-1',
 (select id from public.cashboxes where name='Main USD')
),null,'fractional weighted-average sale posts');

select is(
 (select sum(jl.debit-jl.credit)::text
  from public.journal_lines jl
  where jl.entry_id=(select journal_entry_id from public.invoices where number='SALE-WAVG')
    and jl.account_id='d2000000-0000-0000-0000-000000000005'),
 '254',
 'COGS is rounded from the exact weighted carrying value rather than a rounded unit average'
);

select is(
 (select sum(sm.qty_milli::numeric*sm.unit_cost_minor)::text
  from public.stock_movements sm
  where sm.invoice_id='12000000-0000-0000-0000-000000000008'),
 '-254000',
 'fractional sale stock issue value exactly equals posted COGS'
);

select is(
 (select sum(sm.qty_milli::numeric*sm.unit_cost_minor)::text
  from public.stock_movements sm
  where sm.org_id='a2000000-0000-0000-0000-000000000001'
    and sm.product_id='f2000000-0000-0000-0000-000000000002'
    and sm.branch_id='e2000000-0000-0000-0000-000000000001'),
 '253000',
 'remaining stock carrying value equals opening inventory less exact COGS'
);

select is(
 (select sum(jl.debit-jl.credit)::text
  from public.journal_lines jl
  where jl.org_id='a2000000-0000-0000-0000-000000000001'
    and jl.account_id='d2000000-0000-0000-0000-000000000004'
    and jl.currency='USD'
    and jl.entry_id in (
      select je.id from public.journal_entries je
      where je.memo in ('Opening weighted-average inventory','Sales invoice SALE-WAVG')
    )),
 '253',
 'inventory general-ledger balance for the test item equals the remaining stock carrying value'
);


-- Credit limits are enforced at the server posting boundary, not only displayed in UI.
select isnt(public.create_contact(
 'a2000000-0000-0000-0000-000000000001','Limited Customer','customer','USD',
 null,null,'500',null,'0',null,null,'e2000000-0000-0000-0000-000000000001','credit-limit-customer-1'
),null,'create customer with a configured positive credit limit');

select is((select credit_limit_minor::text from public.contacts
 where creation_key='credit-limit-customer-1'),'500',
 'configured credit limit is persisted on the customer record');

select is(
 position('v_credit_limit' in pg_get_functiondef('public.post_sales_invoice_pro(uuid,text,uuid,date,text,uuid)'::regprocedure)) > 0,
 true,
 'the active sales posting RPC contains the credit limit read'
);
select is(
 position('customer credit limit exceeded' in pg_get_functiondef('public.post_sales_invoice_pro(uuid,text,uuid,date,text,uuid)'::regprocedure)) > 0,
 true,
 'the active sales posting RPC contains the credit limit rejection'
);

insert into public.products(
 id,org_id,sku,name,currency,price_minor,cost_minor,track_stock,tax_bp
) values (
 'f2000000-0000-0000-0000-000000000003',
 'a2000000-0000-0000-0000-000000000001',
 'CREDIT-SERVICE-1','Credit limit service','USD',1000,0,false,0
);

insert into public.invoices(
 id,org_id,branch_id,kind,number,party_name,contact_id,currency,issue_date,due_date,
 status,total_minor,paid_minor,created_by
) values
 ('12000000-0000-0000-0000-000000000009',
  'a2000000-0000-0000-0000-000000000001','e2000000-0000-0000-0000-000000000001',
  'sales','SALE-LIMIT-REJECT','Limited Customer',
  (select id from public.contacts where creation_key='credit-limit-customer-1'),
  'USD',current_date,current_date+30,'draft',1000,0,
  'c2000000-0000-0000-0000-000000000001'),
 ('12000000-0000-0000-0000-000000000010',
  'a2000000-0000-0000-0000-000000000001','e2000000-0000-0000-0000-000000000001',
  'sales','SALE-LIMIT-PARTIAL','Limited Customer',
  (select id from public.contacts where creation_key='credit-limit-customer-1'),
  'USD',current_date,current_date+30,'draft',1000,600,
  'c2000000-0000-0000-0000-000000000001'),
 ('12000000-0000-0000-0000-000000000011',
  'a2000000-0000-0000-0000-000000000001','e2000000-0000-0000-0000-000000000001',
  'sales','SALE-LIMIT-OVER','Limited Customer',
  (select id from public.contacts where creation_key='credit-limit-customer-1'),
  'USD',current_date,current_date+30,'draft',1000,500,
  'c2000000-0000-0000-0000-000000000001');

select is(
 (select contact_id from public.invoices where number='SALE-LIMIT-REJECT'),
 (select id from public.contacts where creation_key='credit-limit-customer-1'),
 'over-limit test invoice is linked to the configured customer'
);

insert into public.invoice_lines(
 invoice_id,org_id,product_id,qty_milli,unit_minor,discount_bp,tax_bp
) values
 ('12000000-0000-0000-0000-000000000009','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000003',1000,1000,0,0),
 ('12000000-0000-0000-0000-000000000010','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000003',1000,1000,0,0),
 ('12000000-0000-0000-0000-000000000011','a2000000-0000-0000-0000-000000000001',
  'f2000000-0000-0000-0000-000000000003',1000,1000,0,0);

select throws_ok($limit$select public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000009','0',
 (select id from public.contacts where creation_key='credit-limit-customer-1'),
 current_date+30,'sale-limit-reject',null
)$limit$,'22023',null,'fully unpaid sale above the customer credit limit is rejected');

select is((select status from public.invoices where number='SALE-LIMIT-REJECT'),
 'draft','rejected over-limit invoice remains a draft');
select is((select count(*)::int from public.contact_transactions
 where idempotency_key='sale-limit-reject:sales-ar'),
 0,'rejected over-limit sale creates no receivable movement');

select isnt(public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000010','600',
 (select id from public.contacts where creation_key='credit-limit-customer-1'),
 current_date+30,'sale-limit-partial',
 (select id from public.cashboxes where name='Main USD')
),null,'partial payment is allowed when the remaining exposure is within the credit limit');

select is((select sum(direction::numeric*amount_minor::numeric)::text
 from public.contact_transactions
 where contact_id=(select id from public.contacts where creation_key='credit-limit-customer-1')
   and account_side='receivable' and currency='USD'),
 '400','credit exposure after the partial sale equals the unpaid balance');

update public.contacts
set credit_limit_minor=300
where creation_key='credit-limit-customer-1';

insert into public.invoices(
 id,org_id,branch_id,kind,number,party_name,contact_id,currency,issue_date,due_date,
 status,total_minor,paid_minor,created_by
) values (
 '12000000-0000-0000-0000-000000000012',
 'a2000000-0000-0000-0000-000000000001',
 'e2000000-0000-0000-0000-000000000001',
 'sales','SALE-LIMIT-CASH','Limited Customer',
 (select id from public.contacts where creation_key='credit-limit-customer-1'),
 'USD',current_date,null,'draft',1000,1000,
 'c2000000-0000-0000-0000-000000000001'
);

insert into public.invoice_lines(
 invoice_id,org_id,product_id,qty_milli,unit_minor,discount_bp,tax_bp
) values (
 '12000000-0000-0000-0000-000000000012',
 'a2000000-0000-0000-0000-000000000001',
 'f2000000-0000-0000-0000-000000000003',1000,1000,0,0
);

select isnt(public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000012','1000',
 (select id from public.contacts where creation_key='credit-limit-customer-1'),
 null,'sale-limit-cash',(select id from public.cashboxes where name='Main USD')
),null,'fully paid cash sale remains allowed when prior exposure is already over limit');

select is((select sum(direction::numeric*amount_minor::numeric)::text
 from public.contact_transactions
 where contact_id=(select id from public.contacts where creation_key='credit-limit-customer-1')
   and account_side='receivable' and currency='USD'),
 '400','fully paid sale does not increase existing receivable exposure');

select throws_ok($limit$select public.post_sales_invoice_pro(
 '12000000-0000-0000-0000-000000000011','500',
 (select id from public.contacts where creation_key='credit-limit-customer-1'),
 current_date+30,'sale-limit-over',
 (select id from public.cashboxes where name='Main USD')
)$limit$,'22023',null,'next invoice is rejected when it would push combined exposure above the limit');

select is((select status from public.invoices where number='SALE-LIMIT-OVER'),
 'draft','second over-limit invoice remains a draft');
select is((select sum(direction::numeric*amount_minor::numeric)::text
 from public.contact_transactions
 where contact_id=(select id from public.contacts where creation_key='credit-limit-customer-1')
   and account_side='receivable' and currency='USD'),
 '400','rejected invoice leaves prior customer exposure unchanged');

select * from finish();
rollback;
