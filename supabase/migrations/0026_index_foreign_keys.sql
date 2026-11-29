-- 0026: index foreign-key columns in the active public schema.
-- This does not touch the preserved pre-reset archive schema.
-- Only missing full-prefix B-tree indexes are created; existing indexes are preserved.
begin;

do $migration$
declare
  fk record;
  v_columns text;
  v_index_name text;
begin
  for fk in
    select
      c.oid as constraint_oid,
      c.conrelid as relation_oid,
      c.conkey as key_columns,
      ns.nspname as schema_name,
      rel.relname as table_name,
      c.conname as constraint_name
    from pg_catalog.pg_constraint c
    join pg_catalog.pg_class rel on rel.oid = c.conrelid
    join pg_catalog.pg_namespace ns on ns.oid = rel.relnamespace
    where c.contype = 'f'
      and ns.nspname = 'public'
      and not exists (
        select 1
        from pg_catalog.pg_index idx
        join pg_catalog.pg_am am on am.oid = idx.relam
        where idx.indrelid = c.conrelid
          and idx.indisvalid
          and idx.indisready
          and idx.indpred is null
          and idx.indexprs is null
          and am.amname = 'btree'
          and (idx.indkey::smallint[])[0:pg_catalog.cardinality(c.conkey)-1] = c.conkey
      )
    order by ns.nspname, rel.relname, c.conname
  loop
    select pg_catalog.string_agg(
      pg_catalog.format('%I', att.attname),
      ', ' order by key_cols.ordinality
    )
    into v_columns
    from pg_catalog.unnest(fk.key_columns) with ordinality as key_cols(attnum, ordinality)
    join pg_catalog.pg_attribute att
      on att.attrelid = fk.relation_oid
     and att.attnum = key_cols.attnum;

    v_index_name := 'fk_' || pg_catalog.left(fk.table_name, 30)
      || '_' || pg_catalog.substr(pg_catalog.md5(fk.constraint_oid::text), 1, 8);

    execute pg_catalog.format(
      'create index if not exists %I on %I.%I using btree (%s)',
      v_index_name, fk.schema_name, fk.table_name, v_columns
    );
  end loop;
end;
$migration$;

comment on schema public is
  'Active application schema; foreign-key supporting B-tree indexes are maintained by migration 0026.';

commit;
