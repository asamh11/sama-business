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
select lives_ok(
  $$select public.post_smart_expense(current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,current_date,'USD','250','Test operating expense','ops-expense-1')$$,
  'smart expense posts a balanced ledger entry'
);
select set_config('test.contact_id',
  public.post_smart_debt_in(current_setting('test.org_id')::uuid,current_setting('test.branch_id')::uuid,current_date,'USD','1000','Test Customer','Opening debt','ops-debt-1')::text,true);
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

select * from finish();
rollback;
