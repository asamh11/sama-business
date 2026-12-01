-- 0035: prevent journal postings from driving a cashbox below zero.
-- Cashbox balances are derived from immutable journal lines. A statement-level
-- trigger checks the complete entry after insertion, so split lines are
-- evaluated as one posting. The canonical posting RPC locks account rows before
-- insertion, serializing concurrent writes that touch the same cashbox account.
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

drop trigger if exists journal_lines_cashbox_balance_guard on public.journal_lines;
create trigger journal_lines_cashbox_balance_guard
after insert on public.journal_lines
referencing new table as new_rows
for each statement
execute function public.guard_cashbox_balance_after_journal_lines();

comment on function public.guard_cashbox_balance_after_journal_lines() is
  'Rejects ledger postings that would make a cashbox balance negative or post a currency different from its configured currency.';

commit;
