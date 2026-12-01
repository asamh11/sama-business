-- 0041: enforce branch scope on cashbox journal postings.
-- Currency and balance checks alone were insufficient: a journal could post
-- into a cashbox assigned to Branch A while tagging the entry as Branch B.
-- Global cashboxes (branch_id NULL) remain usable by any organization branch.
begin;

create or replace function public.guard_cashbox_balance_after_journal_lines()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $function$
declare
  v_bad record;
begin
  if exists (
    select 1
    from new_rows n
    join public.journal_entries je
      on je.id = n.entry_id
     and je.org_id = n.org_id
    join public.cashboxes cb
      on cb.org_id = n.org_id
     and cb.account_id = n.account_id
    where cb.branch_id is not null
      and je.branch_id is distinct from cb.branch_id
  ) then
    raise exception 'journal branch does not match the cashbox branch'
      using errcode = '22023';
  end if;

  if exists (
    select 1
    from (
      select distinct org_id, account_id, currency
      from new_rows
    ) n
    join public.cashboxes cb
      on cb.org_id = n.org_id
     and cb.account_id = n.account_id
    where cb.currency <> n.currency
  ) then
    raise exception 'journal currency does not match the cashbox currency'
      using errcode = '22023';
  end if;

  select cb.name, cb.currency, b.balance
  into v_bad
  from (
    select org_id, account_id, currency,
           sum(debit::numeric - credit::numeric) as delta
    from new_rows
    group by org_id, account_id, currency
  ) n
  join public.cashboxes cb
    on cb.org_id = n.org_id
   and cb.account_id = n.account_id
  cross join lateral (
    select coalesce(sum(jl.debit::numeric - jl.credit::numeric), 0) as balance
    from public.journal_lines jl
    where jl.org_id = n.org_id
      and jl.account_id = n.account_id
      and jl.currency = n.currency
  ) b
  where n.delta < 0
    and b.balance < 0
  order by cb.id
  limit 1;

  if found then
    raise exception 'cashbox balance cannot become negative: % % (balance %)',
      v_bad.name, v_bad.currency, v_bad.balance
      using errcode = '23514';
  end if;

  return null;
end;
$function$;

revoke all on function public.guard_cashbox_balance_after_journal_lines() from public, anon, authenticated;

comment on function public.guard_cashbox_balance_after_journal_lines() is
  'Rejects journal postings that mismatch cashbox branch/currency or make a cashbox negative; global cashboxes remain organization-wide.';

commit;
