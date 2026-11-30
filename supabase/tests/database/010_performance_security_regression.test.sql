-- 010: performance and security policy regression checks.
begin;
select plan(4);

select is(
  (
    select count(*)::integer
    from pg_catalog.pg_constraint c
    join pg_catalog.pg_class rel on rel.oid=c.conrelid
    join pg_catalog.pg_namespace ns on ns.oid=rel.relnamespace
    where c.contype='f'
      and ns.nspname='public'
      and not exists (
        select 1
        from pg_catalog.pg_index idx
        join pg_catalog.pg_class idx_rel on idx_rel.oid=idx.indexrelid
        join pg_catalog.pg_am am on am.oid=idx_rel.relam
        where idx.indrelid=c.conrelid
          and idx.indisvalid and idx.indisready
          and idx.indpred is null and idx.indexprs is null
          and am.amname='btree'
          and (idx.indkey::smallint[])[0:pg_catalog.cardinality(c.conkey)-1]=c.conkey
      )
  ),
  0,
  'every public foreign key has a supporting full-prefix B-tree index'
);

select is(
  (select count(*)::integer
   from pg_catalog.pg_policies
   where schemaname='public'
     and tablename in ('invoice_lines','org_settings','products')
     and permissive='PERMISSIVE'
     and cmd='ALL'),
  0,
  'sensitive write policies do not also grant SELECT through ALL'
);

select is(
  (select count(*)::integer
   from pg_catalog.pg_policies
   where schemaname='public'
     and tablename in ('invoice_lines','org_settings','products')
     and policyname like '%_write'
     and cmd in ('ALL','SELECT')),
  0,
  'legacy write policies are not applied to SELECT'
);

select is(
  (select count(*)::integer
   from pg_catalog.pg_policies
   where schemaname='public'
     and (
       (tablename='invoice_lines' and policyname in ('invoice_lines_insert','invoice_lines_update','invoice_lines_delete'))
       or (tablename='org_settings' and policyname in ('org_settings_insert','org_settings_update','org_settings_delete'))
       or (tablename='products' and policyname in ('products_insert','products_update','products_delete'))
     )
     and cmd in ('INSERT','UPDATE','DELETE')),
  9,
  'invoice, organization settings, and product changes have explicit command-scoped policies'
);

select * from finish();
rollback;
