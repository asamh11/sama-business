-- 0022: safe, append-only inventory adjustments with automatic balanced ledger posting.
-- Quantities are never edited in place. Every adjustment appends an immutable stock movement.
begin;

create or replace function public.record_inventory_adjustment(
  p_org uuid,
  p_branch uuid,
  p_product uuid,
  p_delta_qty_milli text,
  p_unit_cost_minor text,
  p_reason text,
  p_date date,
  p_key text
) returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $function$
declare
  v_product public.products%rowtype;
  v_settings public.org_settings%rowtype;
  v_existing jsonb;
  v_request_hash bytea;
  v_onhand numeric;
  v_weighted_value numeric;
  v_delta numeric;
  v_delta_bigint bigint;
  v_unit_cost bigint;
  v_value bigint;
  v_after numeric;
  v_entry uuid;
  v_result jsonb;
  v_lines jsonb;
begin
  if auth.uid() is null or not public.has_role(
    p_org, array['owner','admin','accountant']::public.member_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if p_key is null or length(btrim(p_key)) not between 1 and 150
     or p_reason is null or length(btrim(p_reason)) not between 1 and 250
     or p_date is null
     or p_delta_qty_milli is null
     or p_delta_qty_milli !~ '^-?[1-9][0-9]{0,18}$' then
    raise exception 'invalid inventory adjustment values' using errcode = '22023';
  end if;

  v_delta := p_delta_qty_milli::numeric;
  if abs(v_delta) > 9223372036854775807::numeric then
    raise exception 'inventory quantity is out of range' using errcode = '22003';
  end if;
  v_delta_bigint := v_delta::bigint;

  if v_delta > 0 then
    if p_unit_cost_minor is null then
      raise exception 'a nonnegative unit cost is required for stock increases' using errcode = '22023';
    end if;
    if p_unit_cost_minor !~ '^(0|[1-9][0-9]{0,18})$' then
      raise exception 'unit cost must be a nonnegative integer minor-unit string' using errcode = '22023';
    end if;
    if p_unit_cost_minor::numeric > 9223372036854775807::numeric then
      raise exception 'unit cost is out of range' using errcode = '22003';
    end if;
    v_unit_cost := p_unit_cost_minor::bigint;
  elsif p_unit_cost_minor is not null then
    raise exception 'unit cost must be omitted for stock decreases; branch average cost is calculated automatically' using errcode = '22023';
  end if;
  v_request_hash := extensions.digest(convert_to(jsonb_build_object(
    'org',p_org,'branch',p_branch,'product',p_product,
    'delta_qty_milli',v_delta_bigint::text,
    'unit_cost_minor',case when v_delta > 0 then v_unit_cost::text else null end,
    'reason',btrim(p_reason),'date',p_date
  )::text,'UTF8'),'sha256');

  perform pg_advisory_xact_lock(hashtextextended(p_org::text||':inventory-adjust:'||btrim(p_key),0));

  select data into v_existing
  from public.audit_logs
  where org_id=p_org and action='inventory_adjustment' and data->>'key'=btrim(p_key)
  order by id desc
  limit 1;

  if v_existing is not null then
    if v_existing->>'request_hash' <> encode(v_request_hash,'hex') then
      raise exception 'idempotency key reused with different inventory adjustment data' using errcode = '23505';
    end if;
    return coalesce(v_existing->'result','{}'::jsonb) || jsonb_build_object('replayed',true);
  end if;

  if not exists (
    select 1 from public.branches b where b.id=p_branch and b.org_id=p_org
  ) then
    raise exception 'invalid branch' using errcode = '22023';
  end if;

  select * into v_product
  from public.products p
  where p.id=p_product and p.org_id=p_org
  for update;

  if not found or not v_product.is_active or not v_product.track_stock then
    raise exception 'active stock-tracked product not found' using errcode = '22023';
  end if;

  if not exists (
    select 1 from public.organization_currencies oc
    where oc.org_id=p_org and oc.currency_code=v_product.currency and oc.enabled
  ) then
    raise exception 'product currency is not enabled for this organization' using errcode = '22023';
  end if;

  select coalesce(sum(sm.qty_milli),0)::numeric,
         coalesce(sum(sm.qty_milli::numeric*sm.unit_cost_minor),0)::numeric
  into v_onhand,v_weighted_value
  from public.stock_movements sm
  where sm.org_id=p_org and sm.product_id=p_product
    and sm.branch_id is not distinct from p_branch;

  if v_onhand < 0 or v_weighted_value < 0 then
    raise exception 'negative stock or carrying value exists; review branch history before adjustment' using errcode = '23514';
  end if;

  if v_delta < 0 then
    if abs(v_delta) > v_onhand then
      raise exception 'inventory adjustment exceeds available branch quantity' using errcode = '23514';
    end if;
    if v_onhand = 0 then
      raise exception 'no stock is available in this branch' using errcode = '23514';
    end if;
    v_unit_cost := round(v_weighted_value / v_onhand)::bigint;
  end if;

  v_after := v_onhand + v_delta;
  if v_after < 0 then
    raise exception 'inventory cannot become negative' using errcode = '23514';
  end if;

  v_value := round(abs(v_delta) * v_unit_cost / 1000)::bigint;

  insert into public.stock_movements(
    org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by
  ) values (
    p_org,p_product,p_branch,v_delta_bigint,v_unit_cost,auth.uid()
  );

  if v_value > 0 then
    select * into v_settings from public.org_settings where org_id=p_org;
    if not found or v_settings.inventory_account_id is null or v_settings.cogs_account_id is null then
      raise exception 'inventory and cost-of-goods accounts must be configured before stock adjustments' using errcode = '22023';
    end if;

    if v_delta > 0 then
      v_lines := jsonb_build_array(
        jsonb_build_object('account_id',v_settings.inventory_account_id,'currency',v_product.currency,'debit',v_value::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.cogs_account_id,'currency',v_product.currency,'debit','0','credit',v_value::text)
      );
    else
      v_lines := jsonb_build_array(
        jsonb_build_object('account_id',v_settings.cogs_account_id,'currency',v_product.currency,'debit',v_value::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.inventory_account_id,'currency',v_product.currency,'debit','0','credit',v_value::text)
      );
    end if;

    v_entry := public.post_journal_entry(
      p_org,p_branch,p_date,'Inventory adjustment: '||btrim(p_reason),btrim(p_key)||':ledger',v_lines
    );
  end if;

  v_result := jsonb_build_object(
    'product_id',p_product,
    'branch_id',p_branch,
    'qty_after_milli',v_after::bigint::text,
    'unit_cost_minor',v_unit_cost::text,
    'value_minor',v_value::text,
    'journal_entry_id',v_entry,
    'replayed',false
  );

  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values (
    p_org,auth.uid(),'inventory_adjustment','product',p_product,
    jsonb_build_object(
      'key',btrim(p_key),
      'request_hash',encode(v_request_hash,'hex'),
      'reason',btrim(p_reason),
      'qty_delta_milli',v_delta_bigint::text,
      'unit_cost_minor',v_unit_cost::text,
      'value_minor',v_value::text,
      'branch_id',p_branch,
      'result',v_result
    )
  );

  return v_result;
end;
$function$;

revoke all on function public.record_inventory_adjustment(uuid,uuid,uuid,text,text,text,date,text) from public,anon;
grant execute on function public.record_inventory_adjustment(uuid,uuid,uuid,text,text,text,date,text) to authenticated;

comment on function public.record_inventory_adjustment(uuid,uuid,uuid,text,text,text,date,text) is
  'Appends a branch-scoped stock adjustment, calculates moving weighted-average cost for decreases, posts the balanced inventory/COGS entry, and protects retries with an idempotency key.';

commit;
 then
      raise exception 'a valid nonnegative unit cost is required for stock increases' using errcode = '22023';
    end if;
    if p_unit_cost_minor::numeric > 9223372036854775807::numeric then
      raise exception 'unit cost is out of range' using errcode = '22003';
    end if;
    v_unit_cost := p_unit_cost_minor::bigint;
  elsif p_unit_cost_minor is not null then
    raise exception 'unit cost must be omitted for stock decreases; branch average cost is calculated automatically' using errcode = '22023';
  end if;

  v_request_hash := extensions.digest(convert_to(jsonb_build_object(
    'org',p_org,'branch',p_branch,'product',p_product,
    'delta_qty_milli',v_delta_bigint::text,
    'unit_cost_minor',case when v_delta > 0 then v_unit_cost::text else null end,
    'reason',btrim(p_reason),'date',p_date
  )::text,'UTF8'),'sha256');

  perform pg_advisory_xact_lock(hashtextextended(p_org::text||':inventory-adjust:'||btrim(p_key),0));

  select data into v_existing
  from public.audit_logs
  where org_id=p_org and action='inventory_adjustment' and data->>'key'=btrim(p_key)
  order by id desc
  limit 1;

  if v_existing is not null then
    if v_existing->>'request_hash' <> encode(v_request_hash,'hex') then
      raise exception 'idempotency key reused with different inventory adjustment data' using errcode = '23505';
    end if;
    return coalesce(v_existing->'result','{}'::jsonb) || jsonb_build_object('replayed',true);
  end if;

  if not exists (
    select 1 from public.branches b where b.id=p_branch and b.org_id=p_org
  ) then
    raise exception 'invalid branch' using errcode = '22023';
  end if;

  select * into v_product
  from public.products p
  where p.id=p_product and p.org_id=p_org
  for update;

  if not found or not v_product.is_active or not v_product.track_stock then
    raise exception 'active stock-tracked product not found' using errcode = '22023';
  end if;

  if not exists (
    select 1 from public.organization_currencies oc
    where oc.org_id=p_org and oc.currency_code=v_product.currency and oc.enabled
  ) then
    raise exception 'product currency is not enabled for this organization' using errcode = '22023';
  end if;

  select coalesce(sum(sm.qty_milli),0)::numeric,
         coalesce(sum(sm.qty_milli::numeric*sm.unit_cost_minor),0)::numeric
  into v_onhand,v_weighted_value
  from public.stock_movements sm
  where sm.org_id=p_org and sm.product_id=p_product
    and sm.branch_id is not distinct from p_branch;

  if v_onhand < 0 or v_weighted_value < 0 then
    raise exception 'negative stock or carrying value exists; review branch history before adjustment' using errcode = '23514';
  end if;

  if v_delta < 0 then
    if abs(v_delta) > v_onhand then
      raise exception 'inventory adjustment exceeds available branch quantity' using errcode = '23514';
    end if;
    if v_onhand = 0 then
      raise exception 'no stock is available in this branch' using errcode = '23514';
    end if;
    v_unit_cost := round(v_weighted_value / v_onhand)::bigint;
  end if;

  v_after := v_onhand + v_delta;
  if v_after < 0 then
    raise exception 'inventory cannot become negative' using errcode = '23514';
  end if;

  v_value := round(abs(v_delta) * v_unit_cost / 1000)::bigint;

  insert into public.stock_movements(
    org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by
  ) values (
    p_org,p_product,p_branch,v_delta_bigint,v_unit_cost,auth.uid()
  );

  if v_value > 0 then
    select * into v_settings from public.org_settings where org_id=p_org;
    if not found or v_settings.inventory_account_id is null or v_settings.cogs_account_id is null then
      raise exception 'inventory and cost-of-goods accounts must be configured before stock adjustments' using errcode = '22023';
    end if;

    if v_delta > 0 then
      v_lines := jsonb_build_array(
        jsonb_build_object('account_id',v_settings.inventory_account_id,'currency',v_product.currency,'debit',v_value::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.cogs_account_id,'currency',v_product.currency,'debit','0','credit',v_value::text)
      );
    else
      v_lines := jsonb_build_array(
        jsonb_build_object('account_id',v_settings.cogs_account_id,'currency',v_product.currency,'debit',v_value::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.inventory_account_id,'currency',v_product.currency,'debit','0','credit',v_value::text)
      );
    end if;

    v_entry := public.post_journal_entry(
      p_org,p_branch,p_date,'Inventory adjustment: '||btrim(p_reason),btrim(p_key)||':ledger',v_lines
    );
  end if;

  v_result := jsonb_build_object(
    'product_id',p_product,
    'branch_id',p_branch,
    'qty_after_milli',v_after::bigint::text,
    'unit_cost_minor',v_unit_cost::text,
    'value_minor',v_value::text,
    'journal_entry_id',v_entry,
    'replayed',false
  );

  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values (
    p_org,auth.uid(),'inventory_adjustment','product',p_product,
    jsonb_build_object(
      'key',btrim(p_key),
      'request_hash',encode(v_request_hash,'hex'),
      'reason',btrim(p_reason),
      'qty_delta_milli',v_delta_bigint::text,
      'unit_cost_minor',v_unit_cost::text,
      'value_minor',v_value::text,
      'branch_id',p_branch,
      'result',v_result
    )
  );

  return v_result;
end;
$function$;

revoke all on function public.record_inventory_adjustment(uuid,uuid,uuid,text,text,text,date,text) from public,anon;
grant execute on function public.record_inventory_adjustment(uuid,uuid,uuid,text,text,text,date,text) to authenticated;

comment on function public.record_inventory_adjustment(uuid,uuid,uuid,text,text,text,date,text) is
  'Appends a branch-scoped stock adjustment, calculates moving weighted-average cost for decreases, posts the balanced inventory/COGS entry, and protects retries with an idempotency key.';

commit;
