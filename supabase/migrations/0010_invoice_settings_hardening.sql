-- 0010_invoice_settings_hardening
-- Additive hardening only: preserves all existing invoice and ledger rows.
-- Apply and test on a disposable Supabase database before production rollout.

-- The purchase UI already stores this setting; the schema must support it.
alter table public.org_settings
  add column if not exists payable_account_id uuid;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'org_settings_payable_account_fk'
      and conrelid = 'public.org_settings'::regclass
  ) then
    alter table public.org_settings
      add constraint org_settings_payable_account_fk
      foreign key (payable_account_id, org_id)
      references public.accounts(id, org_id);
  end if;
end $$;

-- Re-check membership against the NEW org_id on UPDATE, not only the old row.
drop policy if exists invoices_update_draft on public.invoices;
create policy invoices_update_draft on public.invoices
  for update to authenticated
  using (
    status = 'draft'
    and public.has_role(org_id, array['owner','admin','accountant','cashier']::public.member_role[])
  )
  with check (
    status = 'draft'
    and public.has_role(org_id, array['owner','admin','accountant','cashier']::public.member_role[])
  );

-- Tenant ownership is immutable even for otherwise authorized editors.
drop trigger if exists invoices_org_fixed on public.invoices;
create trigger invoices_org_fixed
  before update on public.invoices
  for each row execute function public.forbid_org_change();

-- Validate account nature at the database boundary. Null optional settings remain
-- allowed until the corresponding module is configured.
create or replace function public.validate_org_setting_account_types()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  if new.receivable_account_id is not null and not exists (
    select 1 from public.accounts
    where id = new.receivable_account_id and org_id = new.org_id and type = 'asset'
  ) then
    raise exception 'receivable account must be an asset account in the same organization' using errcode = '22023';
  end if;
  if new.sales_account_id is not null and not exists (
    select 1 from public.accounts
    where id = new.sales_account_id and org_id = new.org_id and type = 'revenue'
  ) then
    raise exception 'sales account must be a revenue account in the same organization' using errcode = '22023';
  end if;
  if new.tax_account_id is not null and not exists (
    select 1 from public.accounts
    where id = new.tax_account_id and org_id = new.org_id and type = 'liability'
  ) then
    raise exception 'tax account must be a liability account in the same organization' using errcode = '22023';
  end if;
  if new.inventory_account_id is not null and not exists (
    select 1 from public.accounts
    where id = new.inventory_account_id and org_id = new.org_id and type = 'asset'
  ) then
    raise exception 'inventory account must be an asset account in the same organization' using errcode = '22023';
  end if;
  if new.cogs_account_id is not null and not exists (
    select 1 from public.accounts
    where id = new.cogs_account_id and org_id = new.org_id and type = 'expense'
  ) then
    raise exception 'cost account must be an expense account in the same organization' using errcode = '22023';
  end if;
  if new.payable_account_id is not null and not exists (
    select 1 from public.accounts
    where id = new.payable_account_id and org_id = new.org_id and type = 'liability'
  ) then
    raise exception 'payable account must be a liability account in the same organization' using errcode = '22023';
  end if;
  return new;
end;
$$;

drop trigger if exists org_settings_account_types on public.org_settings;
create trigger org_settings_account_types
  before insert or update on public.org_settings
  for each row execute function public.validate_org_setting_account_types();
