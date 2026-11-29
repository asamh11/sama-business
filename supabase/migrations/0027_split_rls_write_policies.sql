-- 0027: separate read policies from write policies on sensitive tables.
-- This preserves each role's access while preventing permissive ALL policies from
-- also participating in SELECT authorization.
begin;

drop policy if exists invoice_lines_write on public.invoice_lines;
create policy invoice_lines_insert on public.invoice_lines
  for insert to authenticated
  with check (
    public.has_role(org_id, array['owner','admin','accountant','cashier']::public.member_role[])
    and exists (
      select 1
      from public.invoices i
      where i.id = invoice_lines.invoice_id
        and i.org_id = invoice_lines.org_id
        and i.status = 'draft'
    )
  );

create policy invoice_lines_update on public.invoice_lines
  for update to authenticated
  using (
    public.has_role(org_id, array['owner','admin','accountant','cashier']::public.member_role[])
    and exists (
      select 1
      from public.invoices i
      where i.id = invoice_lines.invoice_id
        and i.org_id = invoice_lines.org_id
        and i.status = 'draft'
    )
  )
  with check (
    public.has_role(org_id, array['owner','admin','accountant','cashier']::public.member_role[])
    and exists (
      select 1
      from public.invoices i
      where i.id = invoice_lines.invoice_id
        and i.org_id = invoice_lines.org_id
        and i.status = 'draft'
    )
  );

create policy invoice_lines_delete on public.invoice_lines
  for delete to authenticated
  using (
    public.has_role(org_id, array['owner','admin','accountant','cashier']::public.member_role[])
    and exists (
      select 1
      from public.invoices i
      where i.id = invoice_lines.invoice_id
        and i.org_id = invoice_lines.org_id
        and i.status = 'draft'
    )
  );

drop policy if exists org_settings_write on public.org_settings;
create policy org_settings_insert on public.org_settings
  for insert to authenticated
  with check (
    public.has_role(org_id, array['owner','admin']::public.member_role[])
  );

create policy org_settings_update on public.org_settings
  for update to authenticated
  using (
    public.has_role(org_id, array['owner','admin']::public.member_role[])
  )
  with check (
    public.has_role(org_id, array['owner','admin']::public.member_role[])
  );

create policy org_settings_delete on public.org_settings
  for delete to authenticated
  using (
    public.has_role(org_id, array['owner','admin']::public.member_role[])
  );

drop policy if exists products_write on public.products;
create policy products_insert on public.products
  for insert to authenticated
  with check (
    public.has_role(org_id, array['owner','admin','accountant']::public.member_role[])
  );

create policy products_update on public.products
  for update to authenticated
  using (
    public.has_role(org_id, array['owner','admin','accountant']::public.member_role[])
  )
  with check (
    public.has_role(org_id, array['owner','admin','accountant']::public.member_role[])
  );

create policy products_delete on public.products
  for delete to authenticated
  using (
    public.has_role(org_id, array['owner','admin','accountant']::public.member_role[])
  );

commit;
