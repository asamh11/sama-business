-- 0045: keep general-ledger account totals exact and JSON-safe.
-- Journal-line amounts are bigint minor units, but grouped account totals can exceed
-- bigint across many entries. Return exact decimal strings for all money values.
begin;

create or replace function public.get_financial_summary(
  p_org uuid, p_from date default null, p_to date default null
) returns jsonb
language plpgsql stable security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $function$
declare
  v_result jsonb;
begin
  if auth.uid() is null or not public.has_role(
    p_org,array['owner','admin','accountant','viewer']::public.member_role[]
  ) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_from is not null and p_to is not null and p_from>p_to then
    raise exception 'invalid date range' using errcode='22023';
  end if;

  with selected_entries as (
    select id from public.journal_entries
    where org_id=p_org
      and (p_from is null or entry_date>=p_from)
      and (p_to is null or entry_date<=p_to)
  ), rows as (
    select a.id as account_id,a.code,a.name,a.type::text as type,jl.currency,
      sum(jl.debit::numeric) as debit,
      sum(jl.credit::numeric) as credit
    from selected_entries e
    join public.journal_lines jl on jl.entry_id=e.id and jl.org_id=p_org
    join public.accounts a on a.id=jl.account_id and a.org_id=jl.org_id
    group by a.id,a.code,a.name,a.type,jl.currency
  )
  select jsonb_build_object(
    'total_entries',(select count(*) from selected_entries),
    'total_lines',(select count(*) from selected_entries e
      join public.journal_lines jl on jl.entry_id=e.id and jl.org_id=p_org),
    'accounts',coalesce((
      select jsonb_agg(jsonb_build_object(
        'account_id',account_id,
        'code',code,
        'name',name,
        'type',type,
        'currency',currency,
        'debit',debit::text,
        'credit',credit::text
      ) order by code,currency) from rows
    ),'[]'::jsonb)
  ) into v_result;

  return v_result;
end;
$function$;

revoke all on function public.get_financial_summary(uuid,date,date) from public,anon;
grant execute on function public.get_financial_summary(uuid,date,date) to authenticated;

comment on function public.get_financial_summary(uuid,date,date) is
  'Returns exact numeric account totals as decimal strings to avoid bigint aggregation overflow and unsafe JSON numbers.';

commit;
