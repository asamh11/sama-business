-- 0038: freeze inventory valuation identity after a product has financial history.
-- Stock movements store quantity and unit cost but not a currency snapshot. Changing
-- products.currency would therefore reinterpret every historical movement in a new
-- currency. Changing track_stock would hide existing on-hand stock from valuation.
begin;

create or replace function public.guard_product_inventory_identity()
returns trigger
language plpgsql
security invoker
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

revoke all on function public.guard_product_inventory_identity() from public, anon, authenticated;

-- Product ownership is immutable even when an editor belongs to both tenants.
drop trigger if exists products_org_fixed on public.products;
create trigger products_org_fixed
before update on public.products
for each row
execute function public.forbid_org_change();

drop trigger if exists products_inventory_identity_guard on public.products;
create trigger products_inventory_identity_guard
before update of currency, track_stock on public.products
for each row
execute function public.guard_product_inventory_identity();

comment on function public.guard_product_inventory_identity() is
  'Prevents currency or stock-tracking changes after stock or invoice history exists, preserving historical inventory valuation semantics.';

commit;
