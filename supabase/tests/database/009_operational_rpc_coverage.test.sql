-- pgTAP: verify all operational RPCs called by the UI and their ledger effects.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function public.test_as_operations(p_user uuid,p_role text default 'authenticated')
returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims',json_build_object('sub',p_user,'role',p_role)::text,true);
  perform set_config('request.jwt.claim.sub',p_user::text,true);
  execute format('set local role %I',p_role);
end $$;

insert into auth.users(id,email)
values('ca000000-0000-0000-0000-000000000001','operations-rpc@test.local');

select public.test_as_operations('ca000000-0000-0000-0000-000000000001','authenticated');
select set_config('test.org_id',public.create_organization('Operations RPC Test','USD')::text,true);
select set_config('test.branch_id',(select id::text from public.branches where org_id=current_setting('test.org_id')::uuid limit 1),true);

select lives_ok(
  $$select public.auto_bootstrap_org(current_setting('test.org_id')::uuid)$$,
  'bootstrap is safe to run again for an already initialized organization'
);
select lives_ok(
  $$select public.upsert_quick_product(current_setting('test.org_id')::uuid,'Quick Test Product','USD','1250','500',true)$$,
  'quick product RPC creates or updates an organization-scoped product'
);
select public.post_journal_entry(
  current_setting('test.org_id')::uuid,
  current_setting('test.branch_id')::uuid,
  current_date,
  'Opening cash test balance',
  'ops-cash-opening-1',
  jsonb_build_array(
    jsonb_build_object(
      'account_id',(select account_id from public.cashboxes
        where org_id=current_setting('test.org_id')::uuid and currency='USD' limit 1),
      'currency','USD','debit','5000','credit','0'
    ),
    jsonb_build_object(
      'account_id',(select opening_balance_account_id from public.org_settings
        where org_id=current_setting('test.org_id')::uuid),
      'currency','USD','debit','0','credit','5000'
    )
  )
);
select lives_ok(
  $$select public.post_smart_expense(current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,current_date,'USD','250','Test operating expense','ops-expense-1')$$,
  'smart expense posts a balanced ledger entry'
);
select set_config('test.contact_id',
  public.post_smart_debt_in(current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,current_date - 3,'USD','1000','Test Customer','Opening debt','ops-debt-1')::text,true);
select is(
  (select je.entry_date::text
   from public.contact_transactions ct
   join public.journal_entries je on je.id=ct.journal_entry_id and je.org_id=ct.org_id
   where ct.org_id=current_setting('test.org_id')::uuid
     and ct.contact_id=current_setting('test.contact_id')::uuid
     and ct.kind='opening_balance'
   limit 1),
  (current_date - 3)::text,
  'smart opening debt journal uses the caller-supplied posting date'
);
select is(
 public.post_smart_debt_in(
   current_setting('test.org_id')::uuid,
   current_setting('test.branch_id')::uuid,
   current_date - 3,
   'USD','1000','Test Customer','Opening debt','ops-debt-1'
 )::text,
 current_setting('test.contact_id'),
 'retrying smart opening debt with the same key and payload returns the original contact'
);
select throws_ok(
 $query$select public.post_smart_debt_in(
   current_setting('test.org_id')::uuid,
   current_setting('test.branch_id')::uuid,
   current_date - 2,
   'USD','1000','Test Customer','Opening debt','ops-debt-1'
 )$query$,
 '23505',null,
 'reusing the smart debt key with a different posting date is rejected'
);
select lives_ok(
  $$select public.post_debt_collection(current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,current_setting('test.contact_id')::uuid,current_date,'250','ops-collection-1')$$,
  'smart debt collection uses the existing contact payment ledger'
);
select lives_ok(
  $$select public.barcode_stock_in(current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,'BC-TEST-1','Barcode Test Product','USD','2000','100','2000',true,'ops-barcode-1')$$,
  'barcode stock-in posts inventory and its matching payable entry'
);
select is(
  (public.barcode_stock_in(current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,'BC-TEST-1','Barcode Test Product','USD','2000','100','2000',true,'ops-barcode-1')->>'qty_after_milli'),
  '2000',
  'barcode retry with the same idempotency key does not duplicate stock'
);
select throws_ok(
  $query$select public.barcode_stock_in(
    current_setting('test.org_id')::uuid,
    current_setting('test.branch_id')::uuid,
    'BC-TEST-1','Barcode Test Product','USD','2000','100','3000',
    true,'ops-barcode-1'
  )$query$,
  '23505',null,
  'barcode stock-in rejects a different quantity with an existing idempotency key'
);
select set_config('test.stock_product_id',(
  select id::text from public.products
  where org_id=current_setting('test.org_id')::uuid and sku='BC-TEST-1'
),true);

select is(
  public.record_inventory_adjustment(
    current_setting('test.org_id')::uuid,
    current_setting('test.branch_id')::uuid,
    current_setting('test.stock_product_id')::uuid,
    '3000','300','opening surplus adjustment',current_date,'ops-stock-adjust-in'
  )->>'qty_after_milli',
  '5000',
  'stock increase appends 3 units to the selected branch'
);
select is(
  public.record_inventory_adjustment(
    current_setting('test.org_id')::uuid,
    current_setting('test.branch_id')::uuid,
    current_setting('test.stock_product_id')::uuid,
    '3000','300','opening surplus adjustment',current_date,'ops-stock-adjust-in'
  )->>'replayed',
  'true',
  'retrying the same adjustment key returns the original result without duplicate stock'
);
select throws_ok(
  $$select public.record_inventory_adjustment(
    current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
    current_setting('test.stock_product_id')::uuid,'4000','300','changed request',current_date,'ops-stock-adjust-in'
   )$$,
  '23505',null,
  'reusing an adjustment key with different values is rejected'
);
select is(
  (select sum(qty_milli::numeric)::text from public.stock_movements
   where org_id=current_setting('test.org_id')::uuid
     and product_id=current_setting('test.stock_product_id')::uuid
     and branch_id=current_setting('test.branch_id')::uuid),
  '5000',
  'idempotent retry leaves the stock movement total unchanged'
);

select is(
  public.record_inventory_adjustment(
    current_setting('test.org_id')::uuid,
    current_setting('test.branch_id')::uuid,
    current_setting('test.stock_product_id')::uuid,
    '-1000',null,'damaged item write-off',current_date,'ops-stock-adjust-out'
  )->>'qty_after_milli',
  '4000',
  'stock decrease uses moving weighted average and leaves 4 units'
);
select is(
  (select unit_cost_minor::text from public.stock_movements
   where org_id=current_setting('test.org_id')::uuid
     and product_id=current_setting('test.stock_product_id')::uuid
     and branch_id=current_setting('test.branch_id')::uuid
   order by id desc limit 1),
  '220',
  'stock decrease records the branch moving weighted-average cost'
);
select is(
  (select sum(jl.debit)::text from public.journal_lines jl
   join public.journal_entries je on je.id=jl.entry_id
   join public.accounts a on a.id=jl.account_id and a.org_id=jl.org_id
   where je.org_id=current_setting('test.org_id')::uuid
     and je.memo='Inventory adjustment: damaged item write-off'
     and a.code='5000'),
  '220',
  'stock write-off posts matching COGS debit'
);
select throws_ok(
  $$select public.record_inventory_adjustment(
    current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
    current_setting('test.stock_product_id')::uuid,'1000','not-a-number','invalid cost',current_date,'ops-stock-adjust-invalid-cost'
  )$$,
  '22023',null,
  'stock increase rejects malformed unit cost without a numeric cast failure'
);
select throws_ok(
  $$select public.record_inventory_adjustment(
    current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
    current_setting('test.stock_product_id')::uuid,'-9000',null,'invalid overdraw',current_date,'ops-stock-adjust-overdraw'
   )$$,
  '23514',null,
  'inventory decrease cannot exceed stock available in the selected branch'
);
select is(
  (select sum(qty_milli::numeric)::text from public.stock_movements
   where org_id=current_setting('test.org_id')::uuid
     and product_id=current_setting('test.stock_product_id')::uuid
     and branch_id=current_setting('test.branch_id')::uuid),
  '4000',
  'rejected overdraw does not change stock movements'
);

select is(
  (select qty_milli from public.v_stock_on_hand_by_branch
   where org_id=current_setting('test.org_id')::uuid
     and branch_id=current_setting('test.branch_id')::uuid
     and product_id=current_setting('test.stock_product_id')::uuid),
  '4000',
  'branch stock view reports the exact per-branch balance'
);
select is(
  (select sum(qty_milli::numeric)::text from public.v_stock_on_hand_by_branch
   where org_id=current_setting('test.org_id')::uuid
     and product_id=current_setting('test.stock_product_id')::uuid),
  '4000',
  'branch view preserves the total while exposing the branch dimension'
);

-- Fractional moving-average adjustment: 3 units @ 101 + 2 units @ 102,
-- then write off 2.5 units. Exact carrying value is 254 minor units, not 253.
select lives_ok(
 $query$select public.barcode_stock_in(
   current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
   'BC-AVG-1','Weighted Average Test','USD','2000','101','3000',true,'ops-barcode-avg-1'
 )$query$,
 'first weighted-average layer is received'
);
select lives_ok(
 $query$select public.barcode_stock_in(
   current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
   'BC-AVG-1','Weighted Average Test','USD','2000','102','2000',true,'ops-barcode-avg-2'
 )$query$,
 'second weighted-average layer is received'
);
select set_config('test.rounding_product_id',(
 select id::text from public.products
 where org_id=current_setting('test.org_id')::uuid and sku='BC-AVG-1'
),true);

select is(
 public.record_inventory_adjustment(
   current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
   current_setting('test.rounding_product_id')::uuid,'-2500',null,
   'fractional weighted-average write-off',current_date,'ops-adjust-avg-out'
 )->>'value_minor',
 '254',
 'stock write-off rounds the exact moving-average carrying value'
);
select is(
 (select sum(sm.qty_milli::numeric*sm.unit_cost_minor)::text
  from public.stock_movements sm
  where sm.org_id=current_setting('test.org_id')::uuid
    and sm.product_id=current_setting('test.rounding_product_id')::uuid
    and sm.branch_id=current_setting('test.branch_id')::uuid
    and sm.qty_milli<0),
 '-254000',
 'adjustment movement value exactly equals the write-off journal amount'
);
select throws_ok(
 $query$select public.reverse_journal_entry(
   (public.record_inventory_adjustment(
     current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
     current_setting('test.rounding_product_id')::uuid,'-2500',null,
     'fractional weighted-average write-off',current_date,'ops-adjust-avg-out'
   )->>'journal_entry_id')::uuid,
   'reverse-inventory-adjustment-1'
 )$query$,
 '55000',null,
 'inventory adjustment cannot be reversed without a compensating stock movement'
);
select set_config(
 'test.adjustment_entry_id',
 (public.record_inventory_adjustment(
   current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
   current_setting('test.rounding_product_id')::uuid,'-2500',null,
   'fractional weighted-average write-off',current_date,'ops-adjust-avg-out'
 )->>'journal_entry_id'),
 true
);
select is(
 (select sum(jl.debit-jl.credit)::text
  from public.journal_lines jl
  where jl.entry_id=current_setting('test.adjustment_entry_id')::uuid
    and jl.account_id=(select inventory_account_id from public.org_settings where org_id=current_setting('test.org_id')::uuid)
    and jl.currency='USD'),
 '-254',
 'inventory GL credit exactly matches the adjustment carrying value'
);
select is(
 (select sum(sm.qty_milli::numeric*sm.unit_cost_minor)::text
  from public.stock_movements sm
  where sm.org_id=current_setting('test.org_id')::uuid
    and sm.product_id=current_setting('test.rounding_product_id')::uuid
    and sm.branch_id=current_setting('test.branch_id')::uuid),
 '253000',
 'remaining stock carries exactly the GL inventory balance after write-off'
);
select throws_ok(
 $$update public.products set currency='EUR'
   where id=current_setting('test.rounding_product_id')::uuid$$,
 '55000',null,
 'product currency cannot change after stock or invoice history exists'
);
select throws_ok(
 $$update public.products set track_stock=false
   where id=current_setting('test.rounding_product_id')::uuid$$,
 '55000',null,
 'stock tracking cannot be disabled after stock history exists'
);
select lives_ok(
 $$update public.products set cost_minor=777, name='Weighted Average Test Renamed'
   where id=current_setting('test.rounding_product_id')::uuid$$,
 'product master cost and name remain editable without rewriting historical movement costs'
);
select is(
 (select sum(sm.qty_milli::numeric*sm.unit_cost_minor)::text
  from public.stock_movements sm
  where sm.org_id=current_setting('test.org_id')::uuid
    and sm.product_id=current_setting('test.rounding_product_id')::uuid
    and sm.branch_id=current_setting('test.branch_id')::uuid),
 '253000',
 'changing the product master cost does not alter historical inventory carrying value'
);


select lives_ok(
  $$insert into public.branches(org_id,name)
    values(current_setting('test.org_id')::uuid,'Inventory Transfer Target Branch')$$,
  'a second branch can be created for inventory transfer testing'
);
select set_config('test.target_branch_id',(
  select id::text from public.branches
  where org_id=current_setting('test.org_id')::uuid
    and name='Inventory Transfer Target Branch'
),true);
select set_config('test.entries_before_transfer',(
  select count(*)::text from public.journal_entries
  where org_id=current_setting('test.org_id')::uuid
),true);

select is(
  public.transfer_inventory_between_branches(
    current_setting('test.org_id')::uuid,
    current_setting('test.branch_id')::uuid,
    current_setting('test.target_branch_id')::uuid,
    current_setting('test.stock_product_id')::uuid,
    '1000',current_date,'transfer to second branch','ops-inventory-transfer-1'
  )->>'source_qty_after_milli',
  '3000',
  'inventory transfer issues one unit from source branch'
);
select is(
  (select destination_qty_after_milli::text from public.inventory_transfers
   where org_id=current_setting('test.org_id')::uuid
     and idempotency_key='ops-inventory-transfer-1'),
  '1000',
  'inventory transfer receives one unit in destination branch'
);
select is(
  (select unit_cost_minor::text from public.inventory_transfers
   where org_id=current_setting('test.org_id')::uuid
     and idempotency_key='ops-inventory-transfer-1'),
  '220',
  'branch transfer preserves source moving-average unit cost'
);
select is(
  public.transfer_inventory_between_branches(
    current_setting('test.org_id')::uuid,
    current_setting('test.branch_id')::uuid,
    current_setting('test.target_branch_id')::uuid,
    current_setting('test.stock_product_id')::uuid,
    '1000',current_date,'transfer to second branch','ops-inventory-transfer-1'
  )->>'replayed',
  'true',
  'retrying an inventory transfer does not duplicate stock movements'
);
select is(
  (select count(*)::text from public.stock_movements
   where transfer_id=(select id from public.inventory_transfers
     where org_id=current_setting('test.org_id')::uuid
       and idempotency_key='ops-inventory-transfer-1')),
  '2',
  'each transfer has exactly one linked issue and one linked receipt movement'
);
select is(
  (select qty_milli from public.v_stock_on_hand_by_branch
   where org_id=current_setting('test.org_id')::uuid
     and branch_id=current_setting('test.branch_id')::uuid
     and product_id=current_setting('test.stock_product_id')::uuid),
  '3000',
  'source branch balance is reduced by the transferred amount'
);
select is(
  (select qty_milli from public.v_stock_on_hand_by_branch
   where org_id=current_setting('test.org_id')::uuid
     and branch_id=current_setting('test.target_branch_id')::uuid
     and product_id=current_setting('test.stock_product_id')::uuid),
  '1000',
  'destination branch balance is increased by the transferred amount'
);
select is(
  (select sum(sm.qty_milli::numeric * sm.unit_cost_minor)::text
   from public.stock_movements sm
   where sm.org_id=current_setting('test.org_id')::uuid
     and sm.product_id=current_setting('test.stock_product_id')::uuid
     and sm.branch_id in (current_setting('test.branch_id')::uuid,current_setting('test.target_branch_id')::uuid)),
  '880000',
  'internal branch transfer preserves total inventory carrying value'
);
select is(
  (select count(*)::text from public.journal_entries
   where org_id=current_setting('test.org_id')::uuid),
  current_setting('test.entries_before_transfer'),
  'internal inventory transfer creates no revenue, expense, or journal entry'
);

-- Fractional transfer: after the write-off above, 2.5 units carry 253 minor
-- units. Moving 1.25 units transfers 127 minor units (half rounds away).
select is(
 public.transfer_inventory_between_branches(
   current_setting('test.org_id')::uuid,
   current_setting('test.branch_id')::uuid,
   current_setting('test.target_branch_id')::uuid,
   current_setting('test.rounding_product_id')::uuid,
   '1250',current_date,'fractional weighted-average transfer','ops-transfer-avg-1'
 )->>'value_minor',
 '127',
 'branch transfer uses exact source carrying value before rounding'
);
select is(
 (select count(*)::text from public.stock_movements sm
  where sm.transfer_id=(select id from public.inventory_transfers
   where org_id=current_setting('test.org_id')::uuid
     and idempotency_key='ops-transfer-avg-1')),
 '4',
 'fractional branch transfer records paired two-layer movements'
);
select is(
 (select sum(sm.qty_milli::numeric*sm.unit_cost_minor)::text
  from public.stock_movements sm
  where sm.transfer_id=(select id from public.inventory_transfers
   where org_id=current_setting('test.org_id')::uuid
     and idempotency_key='ops-transfer-avg-1')
    and sm.branch_id=current_setting('test.branch_id')::uuid),
 '-127000',
 'fractional transfer source issue equals the exact transfer value'
);
select is(
 (select sum(sm.qty_milli::numeric*sm.unit_cost_minor)::text
  from public.stock_movements sm
  where sm.transfer_id=(select id from public.inventory_transfers
   where org_id=current_setting('test.org_id')::uuid
     and idempotency_key='ops-transfer-avg-1')
    and sm.branch_id=current_setting('test.target_branch_id')::uuid),
 '127000',
 'fractional transfer destination receipt equals the exact transfer value'
);
select is(
 (select sum(sm.qty_milli::numeric*sm.unit_cost_minor)::text
  from public.stock_movements sm
  where sm.org_id=current_setting('test.org_id')::uuid
    and sm.product_id=current_setting('test.rounding_product_id')::uuid
    and sm.branch_id in (current_setting('test.branch_id')::uuid,current_setting('test.target_branch_id')::uuid)),
 '253000',
 'fractional branch transfer preserves total carrying value exactly'
);
select throws_ok(
  $$select public.transfer_inventory_between_branches(
    current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
    current_setting('test.target_branch_id')::uuid,current_setting('test.stock_product_id')::uuid,
    '2000',current_date,'changed payload','ops-inventory-transfer-1'
  )$$,
  '23505',null,
  'reusing a transfer key with different values is rejected'
);
select throws_ok(
  $$select public.transfer_inventory_between_branches(
    current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,
    current_setting('test.target_branch_id')::uuid,current_setting('test.stock_product_id')::uuid,
    '4000',current_date,'source overdraw','ops-inventory-transfer-overdraw'
  )$$,
  '23514',null,
  'inventory transfer cannot issue more stock than the source branch holds'
);

-- Cashbox transfer must be server-validated against the current source asset balance.
insert into public.accounts(id,org_id,code,name,type) values
  ('dc000000-0000-0000-0000-000000000001',current_setting('test.org_id')::uuid,'990001','Transfer Source Asset','asset'),
  ('dc000000-0000-0000-0000-000000000002',current_setting('test.org_id')::uuid,'990002','Transfer Destination Asset','asset'),
  ('dc000000-0000-0000-0000-000000000003',current_setting('test.org_id')::uuid,'990003','Transfer Opening Offset','equity');

insert into public.cashboxes(org_id,branch_id,name,currency,account_id) values
  (current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,'Transfer Source Box','USD','dc000000-0000-0000-0000-000000000001'),
  (current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,'Transfer Destination Box','USD','dc000000-0000-0000-0000-000000000002');

select set_config('test.cash_source_box',(
  select id::text from public.cashboxes
  where org_id=current_setting('test.org_id')::uuid and name='Transfer Source Box'
),true);
select set_config('test.cash_destination_box',(
  select id::text from public.cashboxes
  where org_id=current_setting('test.org_id')::uuid and name='Transfer Destination Box'
),true);

select public.post_journal_entry(
  current_setting('test.org_id')::uuid,
  current_setting('test.branch_id')::uuid,
  current_date,
  'Opening balance for cashbox transfer test',
  'ops-cashbox-opening-1',
  jsonb_build_array(
    jsonb_build_object('account_id','dc000000-0000-0000-0000-000000000001','currency','USD','debit','5000','credit','0'),
    jsonb_build_object('account_id','dc000000-0000-0000-0000-000000000003','currency','USD','debit','0','credit','5000')
  )
);

select set_config('test.cash_transfer_entry',public.transfer_cashbox_balance(
  current_setting('test.org_id')::uuid,
  current_setting('test.cash_source_box')::uuid,
  current_setting('test.cash_destination_box')::uuid,
  '2500',current_date,'cashbox transfer test','ops-cashbox-transfer-1'
)::text,true);

select is(
  (select sum(jl.debit::numeric-jl.credit::numeric)::text
   from public.journal_lines jl
   where jl.org_id=current_setting('test.org_id')::uuid
     and jl.account_id='dc000000-0000-0000-0000-000000000001'
     and jl.currency='USD'),
  '2500',
  'cashbox transfer reduces the source by the exact amount without a negative balance'
);
select is(
  (select sum(jl.debit::numeric-jl.credit::numeric)::text
   from public.journal_lines jl
   where jl.org_id=current_setting('test.org_id')::uuid
     and jl.account_id='dc000000-0000-0000-0000-000000000002'
     and jl.currency='USD'),
  '2500',
  'cashbox transfer increases the destination by the same amount'
);
select is(
  public.transfer_cashbox_balance(
    current_setting('test.org_id')::uuid,
    current_setting('test.cash_source_box')::uuid,
    current_setting('test.cash_destination_box')::uuid,
    '2500',current_date,'cashbox transfer test','ops-cashbox-transfer-1'
  )::text,
  current_setting('test.cash_transfer_entry'),
  'retrying an identical cashbox transfer returns the original journal entry'
);
select throws_ok(
  $query$select public.transfer_cashbox_balance(
    current_setting('test.org_id')::uuid,
    current_setting('test.cash_source_box')::uuid,
    current_setting('test.cash_destination_box')::uuid,
    '2400',current_date,'changed amount','ops-cashbox-transfer-1'
  )$query$,
  '23505',null,
  'reusing a cashbox transfer key with different values is rejected'
);
select throws_ok(
  $$select public.transfer_cashbox_balance(
    current_setting('test.org_id')::uuid,
    current_setting('test.cash_source_box')::uuid,
    current_setting('test.cash_destination_box')::uuid,
    '2600',current_date,'overdraw source box','ops-cashbox-transfer-overdraw'
  )$$,
  '23514',null,
  'cashbox transfer rejects an amount greater than the available source balance'
);
select is(
  (select count(*)::text
   from public.journal_lines jl
   where jl.entry_id=current_setting('test.cash_transfer_entry')::uuid),
  '2',
  'cashbox transfer posts exactly two ledger lines'
);
select throws_ok(
 $query$select public.reverse_journal_entry(
   current_setting('test.cash_transfer_entry')::uuid,
   'reverse-cashbox-transfer-1'
 )$query$,
 '55000',null,
 'cashbox transfer cannot be reversed through the general ledger alone'
);
select is(
  (select count(*)::text
   from public.journal_lines jl
   join public.accounts a on a.id=jl.account_id and a.org_id=jl.org_id
   where jl.entry_id=current_setting('test.cash_transfer_entry')::uuid
     and a.type in ('revenue','expense')),
  '0',
  'cashbox transfer has no profit and loss accounts'
);
select is(
  (select count(*)::text
   from public.audit_logs al
   where al.org_id=current_setting('test.org_id')::uuid
     and al.action='cashbox_transfer'
     and al.data->>'key'='ops-cashbox-transfer-1'),
  '1',
  'cashbox transfer is recorded once in the audit log'
);
select throws_ok(
  $query$select public.post_journal_entry(
    current_setting('test.org_id')::uuid,
    current_setting('test.branch_id')::uuid,
    current_date,
    'Attempted cashbox overdraft',
    'ops-cashbox-overdraft-1',
    jsonb_build_array(
      jsonb_build_object(
        'account_id',(select account_id from public.cashboxes
          where id=current_setting('test.cash_source_box')::uuid),
        'currency','USD','debit','0','credit','2600'
      ),
      jsonb_build_object(
        'account_id',(select id from public.accounts
          where org_id=current_setting('test.org_id')::uuid and code='6000'),
        'currency','USD','debit','2600','credit','0'
      )
    )
  )$query$,
  '23514',null,
  'general journal posting cannot make a cashbox balance negative'
);

select lives_ok(
  $$select public.post_journal_entry_safe(
    current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,current_date,
    'Safe journal test','ops-safe-journal-1',
    jsonb_build_array(
      jsonb_build_object('account_id',(select id from public.accounts where org_id=current_setting('test.org_id')::uuid and code='6000'),'currency','USD','debit','100','credit','0'),
      jsonb_build_object('account_id',(select account_id from public.cashboxes where org_id=current_setting('test.org_id')::uuid and currency='USD' limit 1),'currency','USD','debit','0','credit','100')
    )
  )$$,
  'safe journal RPC delegates to the canonical ledger posting function'
);
select ok(
  jsonb_typeof(public.get_financial_summary(current_setting('test.org_id')::uuid,null,null)->'accounts')='array',
  'financial summary returns grouped account balances'
);
select ok(
  (public.list_journal_entries_page(current_setting('test.org_id')::uuid,1,25,null,null,null)->>'total')::integer >= 3,
  'journal pagination returns the posted operations'
);
select ok(
  jsonb_typeof(public.get_top_habits(current_setting('test.org_id')::uuid,6)->'top_products')='array',
  'invoice insights return a top products array'
);
select ok(
  not exists (
    select 1
    from jsonb_array_elements(public.get_financial_summary(current_setting('test.org_id')::uuid,null,null)->'accounts') a
    where jsonb_typeof(a->'debit')<>'string' or jsonb_typeof(a->'credit')<>'string'
  ),
  'financial summary returns every debit and credit as exact decimal strings'
);


-- Organization-wide cashboxes (branch_id NULL) can transfer to each other,
-- but may not transfer to a branch-assigned cashbox.
insert into public.accounts(id,org_id,code,name,type) values
 ('dc000000-0000-0000-0000-000000000004',current_setting('test.org_id')::uuid,'990004','General Source Asset','asset'),
 ('dc000000-0000-0000-0000-000000000005',current_setting('test.org_id')::uuid,'990005','General Destination Asset','asset'),
 ('dc000000-0000-0000-0000-000000000006',current_setting('test.org_id')::uuid,'990006','General Cash Transfer Offset','equity');

insert into public.cashboxes(org_id,branch_id,name,currency,account_id) values
 (current_setting('test.org_id')::uuid,null,'General Source Box','USD','dc000000-0000-0000-0000-000000000004'),
 (current_setting('test.org_id')::uuid,null,'General Destination Box','USD','dc000000-0000-0000-0000-000000000005');

select public.post_journal_entry(
 current_setting('test.org_id')::uuid,null,current_date,
 'Opening general cashbox balance','ops-global-cashbox-opening-1',
 jsonb_build_array(
  jsonb_build_object('account_id','dc000000-0000-0000-0000-000000000004','currency','USD','debit','5000','credit','0'),
  jsonb_build_object('account_id','dc000000-0000-0000-0000-000000000006','currency','USD','debit','0','credit','5000')
 )
);

select isnt(
 public.transfer_cashbox_balance(
  current_setting('test.org_id')::uuid,
  (select id from public.cashboxes where name='General Source Box'),
  (select id from public.cashboxes where name='General Destination Box'),
  '2500',current_date,'general-to-general transfer','ops-global-cashbox-transfer-1'
 ),
 null,
 'two organization-wide cashboxes can transfer balances without a branch assignment'
);

select is(
 (select sum(jl.debit-jl.credit)::text
  from public.journal_lines jl
  where jl.org_id=current_setting('test.org_id')::uuid
    and jl.account_id='dc000000-0000-0000-0000-000000000004'
    and jl.currency='USD'),
 '2500',
 'global cashbox transfer decreases the source balance'
);
select is(
 (select sum(jl.debit-jl.credit)::text
  from public.journal_lines jl
  where jl.org_id=current_setting('test.org_id')::uuid
    and jl.account_id='dc000000-0000-0000-0000-000000000005'
    and jl.currency='USD'),
 '2500',
 'global cashbox transfer increases the destination balance'
);
select throws_ok(
 $query$select public.transfer_cashbox_balance(
  current_setting('test.org_id')::uuid,
  (select id from public.cashboxes where name='General Source Box'),
  current_setting('test.cash_destination_box')::uuid,
  '100',current_date,'mixed scope transfer','ops-global-to-branch-transfer-1'
 )$query$,
 '22023',null,
 'global cashboxes cannot transfer directly to a branch-assigned cashbox'
);

select * from finish();
rollback;
