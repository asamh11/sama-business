-- 0028: exact string representations for BIGINT values read by the browser.
-- PostgREST JSON numbers can exceed JavaScript's safe integer range. Keep every
-- financial amount as decimal text until the UI converts it to BigInt.
begin;

create or replace view public.v_products_safe
with (security_invoker = true) as
select
  p.id, p.org_id, p.sku, p.name, p.unit, p.currency,
  p.price_minor::text as price_minor,
  p.cost_minor::text as cost_minor,
  p.tax_bp, p.track_stock, p.is_active
from public.products p;

create or replace view public.v_invoices_safe
with (security_invoker = true) as
select
  i.id, i.org_id, i.branch_id, i.kind, i.number, i.party_name,
  i.contact_id, i.currency, i.issue_date, i.due_date, i.status,
  i.total_minor::text as total_minor,
  i.paid_minor::text as paid_minor,
  i.verification_code, i.journal_entry_id, i.created_by, i.created_at
from public.invoices i;

create or replace view public.v_contacts_safe
with (security_invoker = true) as
select
  c.id, c.org_id, c.name, c.kind, c.phone, c.email, c.tax_number,
  c.currency, c.credit_limit_minor::text as credit_limit_minor,
  c.notes, c.is_active, c.created_by, c.created_at
from public.contacts c;

revoke all on public.v_products_safe, public.v_invoices_safe, public.v_contacts_safe from public, anon;
grant select on public.v_products_safe, public.v_invoices_safe, public.v_contacts_safe to authenticated;

create or replace function public.get_top_habits(p_org uuid,p_limit integer default 6)
returns jsonb
language plpgsql stable security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare v_result jsonb;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant','cashier','viewer']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  select jsonb_build_object(
    'top_products',coalesce((
      select jsonb_agg(to_jsonb(x) order by x.qty_sold::numeric desc,x.name)
      from (
        select p.id,p.sku,p.name,p.unit,p.currency,
          p.price_minor::text as price_minor,
          p.cost_minor::text as cost_minor,
          p.tax_bp,p.track_stock,
          sum(il.qty_milli)::text as qty_sold
        from public.invoice_lines il
        join public.invoices i on i.id=il.invoice_id and i.org_id=il.org_id
        join public.products p on p.id=il.product_id and p.org_id=il.org_id
        where i.org_id=p_org and i.kind='sales' and i.status='posted'
        group by p.id
        order by sum(il.qty_milli) desc,p.name
        limit least(greatest(coalesce(p_limit,6),1),20)
      ) x
    ),'[]'::jsonb),
    'top_customers',coalesce((
      select jsonb_agg(jsonb_build_object('name',x.name) order by x.amount desc)
      from (
        select coalesce(c.name,i.party_name) as name,sum(i.total_minor)::numeric as amount
        from public.invoices i
        left join public.contacts c on c.id=i.contact_id and c.org_id=i.org_id
        where i.org_id=p_org and i.kind='sales' and i.status='posted'
          and coalesce(c.name,i.party_name) is not null
        group by coalesce(c.name,i.party_name)
        order by sum(i.total_minor) desc
        limit least(greatest(coalesce(p_limit,6),1),20)
      ) x
    ),'[]'::jsonb),
    'preferred_currency',(select coalesce(default_currency,base_currency) from public.organizations where id=p_org)
  ) into v_result;
  return v_result;
end;
$$;

revoke all on function public.get_top_habits(uuid,integer) from public, anon;
grant execute on function public.get_top_habits(uuid,integer) to authenticated;

comment on view public.v_products_safe is
  'Product read model with BIGINT prices represented as exact decimal text for JavaScript BigInt.';
comment on view public.v_invoices_safe is
  'Invoice read model with BIGINT totals represented as exact decimal text for JavaScript BigInt.';
comment on view public.v_contacts_safe is
  'Contact read model with BIGINT credit limits represented as exact decimal text for JavaScript BigInt.';

commit;
