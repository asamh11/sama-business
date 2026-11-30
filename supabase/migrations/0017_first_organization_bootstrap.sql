-- 0017: bootstrap a usable first organization without sample financial activity.
-- The existing Supabase auth user is retained. This runs only when that user creates
-- a new organization; it does not delete or rewrite existing organizations or ledger rows.

create or replace function public.create_organization(p_name text, p_base_currency text)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_org uuid;
  v_branch uuid;
  v_cash_account uuid;
  v_receivable_account uuid;
  v_inventory_account uuid;
  v_input_tax_account uuid;
  v_payable_account uuid;
  v_output_tax_account uuid;
  v_opening_account uuid;
  v_sales_account uuid;
  v_cogs_account uuid;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;

  if p_name is null or length(btrim(p_name)) not between 2 and 200 then
    raise exception 'organization name must contain 2 to 200 characters' using errcode = '22023';
  end if;

  p_base_currency := upper(btrim(coalesce(p_base_currency, '')));
  if not exists (
    select 1
    from public.currencies c
    where c.code = p_base_currency
      and c.is_active
  ) then
    raise exception 'base currency is unknown or inactive' using errcode = '22023';
  end if;

  insert into public.organizations(name, base_currency)
  values (btrim(p_name), p_base_currency)
  returning id into v_org;

  insert into public.memberships(org_id, user_id, role)
  values (v_org, auth.uid(), 'owner');

  insert into public.subscriptions(org_id, plan_code)
  values (v_org, 'free');

  insert into public.audit_logs(org_id, actor, action, entity, entity_id)
  values (v_org, auth.uid(), 'create', 'organization', v_org);

  -- One usable branch is created for the first transactions.
  insert into public.branches(org_id, name)
  values (v_org, 'الفرع الرئيسي')
  returning id into v_branch;

  -- Posting accounts only: no opening balances, invoices, stock or fake transactions.
  insert into public.accounts(org_id, code, name, type) values
    (v_org, '1000', 'الصندوق الرئيسي', 'asset'),
    (v_org, '1100', 'الحسابات البنكية', 'asset'),
    (v_org, '1200', 'ذمم العملاء', 'asset'),
    (v_org, '1300', 'المخزون', 'asset'),
    (v_org, '1400', 'ضريبة مدخلات قابلة للاسترداد', 'asset'),
    (v_org, '2000', 'ذمم الموردين', 'liability'),
    (v_org, '2100', 'ضرائب مستحقة', 'liability'),
    (v_org, '3000', 'حساب الأرصدة الافتتاحية', 'equity'),
    (v_org, '3100', 'رأس المال', 'equity'),
    (v_org, '4000', 'إيرادات المبيعات', 'revenue'),
    (v_org, '4100', 'إيرادات أخرى', 'revenue'),
    (v_org, '5000', 'تكلفة البضاعة المباعة', 'expense'),
    (v_org, '6000', 'المصروفات التشغيلية', 'expense');

  select id into v_cash_account from public.accounts where org_id = v_org and code = '1000';
  select id into v_receivable_account from public.accounts where org_id = v_org and code = '1200';
  select id into v_inventory_account from public.accounts where org_id = v_org and code = '1300';
  select id into v_input_tax_account from public.accounts where org_id = v_org and code = '1400';
  select id into v_payable_account from public.accounts where org_id = v_org and code = '2000';
  select id into v_output_tax_account from public.accounts where org_id = v_org and code = '2100';
  select id into v_opening_account from public.accounts where org_id = v_org and code = '3000';
  select id into v_sales_account from public.accounts where org_id = v_org and code = '4000';
  select id into v_cogs_account from public.accounts where org_id = v_org and code = '5000';

  -- A default cashbox is a view over the cash ledger account; its balance remains derived.
  insert into public.cashboxes(org_id, branch_id, name, currency, account_id)
  values (v_org, v_branch, 'الصندوق الرئيسي', p_base_currency, v_cash_account);

  -- Configure invoice posting so sales and purchases do not fail with missing accounts.
  insert into public.org_settings(
    org_id,
    receivable_account_id,
    payable_account_id,
    opening_balance_account_id,
    sales_account_id,
    tax_account_id,
    inventory_account_id,
    cogs_account_id,
    input_tax_account_id
  ) values (
    v_org,
    v_receivable_account,
    v_payable_account,
    v_opening_account,
    v_sales_account,
    v_output_tax_account,
    v_inventory_account,
    v_cogs_account,
    v_input_tax_account
  );

  -- Enable the base currency plus a useful starter set. All currencies remain
  -- individually selectable later from the full ISO currency catalogue.
  insert into public.organization_currencies(org_id, currency_code, enabled, is_default)
  select v_org, c.code, true, c.code = p_base_currency
  from public.currencies c
  where c.is_active
    and c.code = any(array[p_base_currency, 'USD', 'SYP', 'EUR', 'TRY', 'AED', 'SAR']::text[])
  on conflict (org_id, currency_code) do update
    set enabled = excluded.enabled,
        is_default = excluded.is_default;

  return v_org;
end;
$$;

revoke all on function public.create_organization(text, text) from public, anon;
grant execute on function public.create_organization(text, text) to authenticated;
