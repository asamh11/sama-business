-- 0042: run historical-integrity trigger checks with a fixed, privileged context.
-- Trigger functions must see complete tenant history even when the caller's
-- SELECT policies hide some ledger or operational rows. These functions are
-- not callable as RPCs; execution privileges remain revoked from client roles.
begin;

create or replace function public.guard_product_inventory_identity()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $function$
declare
  v_has_history boolean;
begin
  if new.currency is not distinct from old.currency
     and new.track_stock is not distinct from old.track_stock then
    return new;
  end if;

  select exists (
    select 1
    from public.stock_movements sm
    where sm.org_id = old.org_id
      and sm.product_id = old.id
    union all
    select 1
    from public.invoice_lines il
    where il.org_id = old.org_id
      and il.product_id = old.id
  ) into v_has_history;

  if v_has_history and new.currency is distinct from old.currency then
    raise exception
      'product currency cannot change after stock movements or invoice lines exist; create a new product in the intended currency'
      using errcode = '55000';
  end if;

  if v_has_history and new.track_stock is distinct from old.track_stock then
    raise exception
      'stock tracking cannot be toggled after stock movements or invoice lines exist; preserve the product history'
      using errcode = '55000';
  end if;

  return new;
end;
$function$;

alter function public.guard_product_inventory_identity()
  set search_path = pg_catalog, public, pg_temp;
revoke all on function public.guard_product_inventory_identity() from public, anon, authenticated;

create or replace function public.guard_cashbox_historical_identity()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $function$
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

alter function public.guard_cashbox_historical_identity()
  set search_path = pg_catalog, public, pg_temp;
revoke all on function public.guard_cashbox_historical_identity() from public, anon, authenticated;

create or replace function public.accounts_guard()
returns trigger
language plpgsql
security definer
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

alter function public.accounts_guard()
  set search_path = pg_catalog, public, pg_temp;
revoke all on function public.accounts_guard() from public, anon, authenticated;

commit;
