-- 011: browser-facing financial read models preserve exact BIGINT values.
begin;
select plan(8);

select is(
  (select data_type from information_schema.columns where table_schema='public' and table_name='v_products_safe' and column_name='price_minor'),
  'text',
  'product selling prices are exposed as exact text'
);
select is(
  (select data_type from information_schema.columns where table_schema='public' and table_name='v_products_safe' and column_name='cost_minor'),
  'text',
  'product costs are exposed as exact text'
);
select is(
  (select data_type from information_schema.columns where table_schema='public' and table_name='v_invoices_safe' and column_name='total_minor'),
  'text',
  'invoice totals are exposed as exact text'
);
select is(
  (select data_type from information_schema.columns where table_schema='public' and table_name='v_invoices_safe' and column_name='paid_minor'),
  'text',
  'invoice payments are exposed as exact text'
);
select is(
  (select data_type from information_schema.columns where table_schema='public' and table_name='v_contacts_safe' and column_name='credit_limit_minor'),
  'text',
  'contact credit limits are exposed as exact text'
);
select is(
  (select count(*)::integer
   from pg_class c
   join pg_namespace n on n.oid=c.relnamespace
   where n.nspname='public'
     and c.relname in ('v_products_safe','v_invoices_safe','v_contacts_safe')
     and c.reloptions @> array['security_invoker=true']),
  3,
  'all safe read views execute with caller privileges and underlying RLS'
);
select ok(
  position('p.price_minor::text' in pg_get_functiondef('public.get_top_habits(uuid,integer)'::regprocedure)) > 0
  and position('p.cost_minor::text' in pg_get_functiondef('public.get_top_habits(uuid,integer)'::regprocedure)) > 0,
  'top product recommendations return price and cost as exact text'
);

select ok(
  position('sum(jl.debit::numeric)' in pg_get_functiondef('public.get_financial_summary(uuid,date,date)'::regprocedure)) > 0
  and position('sum(jl.credit::numeric)' in pg_get_functiondef('public.get_financial_summary(uuid,date,date)'::regprocedure)) > 0
  and position("'debit',debit::text" in pg_get_functiondef('public.get_financial_summary(uuid,date,date)'::regprocedure)) > 0
  and position("'credit',credit::text" in pg_get_functiondef('public.get_financial_summary(uuid,date,date)'::regprocedure)) > 0,
  'general-ledger summary aggregates with numeric and serializes exact money as strings'
);

select * from finish();
rollback;
