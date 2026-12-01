-- 0039: preserve cashbox historical identity across currencies and branches.
-- Ledger lines store account, currency and posting branch separately from the
-- cashbox master row. Reassigning an account or branch after postings would
-- silently reclassify historical cash movements; changing currency could make
-- old balances disappear from the configured cashbox.
begin;

create or replace function public.guard_cashbox_historical_identity()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public, pg_temp
as $function$
declare
  v_account uuid;
begin
  if tg_op = 'INSERT' then
    if exists (
      select 1
      from public.journal_lines jl
      where jl.org_id = new.org_id
        and jl.account_id = new.account_id
        and jl.currency <> new.currency
    ) then
      raise exception
        'cashbox currency must match all existing ledger lines on its account'
        using errcode = '22023';
    end if;
    return new;
  end if;

  if new.account_id is distinct from old.account_id then
    if exists (
      select 1 from public.journal_lines jl
      where jl.org_id = old.org_id
        and jl.account_id = old.account_id
    ) then
      raise exception
        'cashbox account cannot change after ledger activity exists; create a new cashbox'
        using errcode = '55000';
    end if;

    if exists (
      select 1 from public.journal_lines jl
      where jl.org_id = new.org_id
        and jl.account_id = new.account_id
        and jl.currency <> new.currency
    ) then
      raise exception
        'new cashbox currency must match all existing ledger lines on its account'
        using errcode = '22023';
    end if;
  end if;

  if new.currency is distinct from old.currency
     and exists (
       select 1 from public.journal_lines jl
       where jl.org_id = old.org_id
         and jl.account_id = old.account_id
         and jl.currency <> new.currency
     ) then
    raise exception
      'cashbox currency cannot change while historical ledger lines use another currency'
      using errcode = '55000';
  end if;

  if new.branch_id is distinct from old.branch_id
     and exists (
       select 1 from public.journal_lines jl
       where jl.org_id = old.org_id
         and jl.account_id = old.account_id
     ) then
    raise exception
      'cashbox branch cannot change after ledger activity exists; create a new cashbox'
      using errcode = '55000';
  end if;

  return new;
end;
$function$;

revoke all on function public.guard_cashbox_historical_identity() from public, anon, authenticated;

drop trigger if exists cashboxes_historical_identity_guard on public.cashboxes;
create trigger cashboxes_historical_identity_guard
before insert or update of account_id, currency, branch_id on public.cashboxes
for each row
execute function public.guard_cashbox_historical_identity();

comment on function public.guard_cashbox_historical_identity() is
  'Prevents cashbox account/branch reassignment after ledger activity and prevents currency settings from contradicting historical lines.';

commit;
