-- 0040: prevent archiving or retyping configured accounts.
-- Inactive accounts cannot receive new postings. This trigger additionally
-- prevents deactivating nonzero ledger balances or accounts still referenced by
-- a cashbox/control-account setting, and prevents changing the nature of an
-- already configured control account before any journal lines exist.
begin;

create or replace function public.accounts_guard()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public, pg_temp
as $function$
declare
  v_has_balance boolean;
  v_is_configured boolean;
begin
  if new.org_id is distinct from old.org_id then
    raise exception 'account organization cannot change' using errcode = '22023';
  end if;

  if new.type is distinct from old.type then
    if exists (
      select 1 from public.journal_lines jl
      where jl.org_id = old.org_id and jl.account_id = old.id
    ) then
      raise exception 'account type cannot change after it has ledger lines' using errcode = '22023';
    end if;

    select exists (
      select 1 from public.cashboxes cb
      where cb.org_id = old.org_id and cb.account_id = old.id
      union all
      select 1
      from public.org_settings s
      where s.org_id = old.org_id
        and old.id in (
          s.receivable_account_id,
          s.sales_account_id,
          s.tax_account_id,
          s.inventory_account_id,
          s.cogs_account_id,
          s.payable_account_id,
          s.input_tax_account_id,
          s.opening_balance_account_id
        )
    ) into v_is_configured;

    if v_is_configured then
      raise exception 'account type cannot change while the account is configured for a cashbox or accounting control'
        using errcode = '55000';
    end if;
  end if;

  if old.is_active and not new.is_active then
    select exists (
      select 1 from public.cashboxes cb
      where cb.org_id = old.org_id and cb.account_id = old.id
      union all
      select 1
      from public.org_settings s
      where s.org_id = old.org_id
        and old.id in (
          s.receivable_account_id,
          s.sales_account_id,
          s.tax_account_id,
          s.inventory_account_id,
          s.cogs_account_id,
          s.payable_account_id,
          s.input_tax_account_id,
          s.opening_balance_account_id
        )
    ) into v_is_configured;

    if v_is_configured then
      raise exception 'configured cashbox or control accounts cannot be deactivated'
        using errcode = '55000';
    end if;

    select exists (
      select 1
      from public.journal_lines jl
      where jl.org_id = old.org_id and jl.account_id = old.id
      group by jl.currency
      having sum(jl.debit::numeric - jl.credit::numeric) <> 0
    ) into v_has_balance;

    if v_has_balance then
      raise exception 'an account with a nonzero ledger balance cannot be deactivated'
        using errcode = '55000';
    end if;
  end if;

  return new;
end;
$function$;

revoke all on function public.accounts_guard() from public, anon, authenticated;

comment on function public.accounts_guard() is
  'Keeps account tenant ownership immutable, preserves account type after posting/configuration, and blocks deactivation of configured or nonzero-balance accounts.';

commit;
