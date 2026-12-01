-- 0037: preserve exact carrying value in stock adjustments and inter-branch transfers.
-- Both paths calculate the amount from the exact moving-average value, then
-- append up to two integer-cost layers whose weighted value equals that amount.
-- Historical stock movements and journal entries are not rewritten.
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
  v_value numeric;
  v_abs_delta bigint;
  v_base_cost numeric;
  v_residual_qty bigint;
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

  v_abs_delta := abs(v_delta_bigint);
  if v_delta < 0 then
    -- Exact branch carrying value, without rounding the average unit cost first.
    v_value := round(v_abs_delta::numeric * v_weighted_value / v_onhand / 1000);
  else
    v_value := round(v_abs_delta::numeric * v_unit_cost / 1000);
  end if;

  if v_value > 9223372036854775807::numeric then
    raise exception 'inventory adjustment value is out of range' using errcode='22003';
  end if;

  -- Normalize the rounded accounting value to one/two integer-cost layers.
  -- This keeps movement value (qty_milli * unit_cost_minor) exactly equal to
  -- the journal amount (value_minor * 1000), for both increases and decreases.
  v_base_cost := floor(v_value * 1000 / v_abs_delta::numeric);
  v_residual_qty := mod(v_value * 1000, v_abs_delta::numeric)::bigint;

  if v_base_cost > 9223372036854775807::numeric
     or (v_residual_qty > 0 and v_base_cost >= 9223372036854775807::numeric) then
    raise exception 'inventory adjustment unit cost is out of range' using errcode='22003';
  end if;

  if v_abs_delta - v_residual_qty > 0 then
    insert into public.stock_movements(
      org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by
    ) values (
      p_org,p_product,p_branch,
      case when v_delta > 0 then v_abs_delta-v_residual_qty else -(v_abs_delta-v_residual_qty) end,
      v_base_cost::bigint,auth.uid()
    );
  end if;

  if v_residual_qty > 0 then
    insert into public.stock_movements(
      org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by
    ) values (
      p_org,p_product,p_branch,
      case when v_delta > 0 then v_residual_qty else -v_residual_qty end,
      (v_base_cost+1)::bigint,auth.uid()
    );
  end if;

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

revoke all on function public.record_inventory_adjustment(uuid,uuid,uuid,text,text,text,date,text) from public, anon;
grant execute on function public.record_inventory_adjustment(uuid,uuid,uuid,text,text,text,date,text) to authenticated;

create or replace function public.transfer_inventory_between_branches(
  p_org uuid,
  p_source_branch uuid,
  p_destination_branch uuid,
  p_product uuid,
  p_qty_milli text,
  p_date date,
  p_reason text,
  p_key text
) returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $function$
declare
  v_product public.products%rowtype;
  v_existing public.inventory_transfers%rowtype;
  v_request_hash bytea;
  v_source_onhand numeric;
  v_source_value numeric;
  v_destination_onhand numeric;
  v_destination_value numeric;
  v_qty bigint;
  v_unit_cost bigint;
  v_value numeric;
  v_base_cost numeric;
  v_residual_qty bigint;
  v_transfer_id uuid;
  v_result jsonb;
begin
  if auth.uid() is null or not public.has_role(
    p_org, array['owner','admin','accountant']::public.member_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if p_source_branch is null or p_destination_branch is null
     or p_source_branch = p_destination_branch
     or p_date is null
     or p_reason is null or length(btrim(p_reason)) not between 1 and 250
     or p_key is null or length(btrim(p_key)) not between 1 and 150
     or p_qty_milli is null or p_qty_milli !~ '^[1-9][0-9]{0,18}$' then
    raise exception 'invalid inventory transfer values' using errcode = '22023';
  end if;

  if p_qty_milli::numeric > 9223372036854775807::numeric then
    raise exception 'transfer quantity is out of range' using errcode = '22003';
  end if;
  v_qty := p_qty_milli::bigint;

  v_request_hash := extensions.digest(convert_to(jsonb_build_object(
    'org',p_org,
    'source_branch',p_source_branch,
    'destination_branch',p_destination_branch,
    'product',p_product,
    'qty_milli',v_qty::text,
    'date',p_date,
    'reason',btrim(p_reason)
  )::text,'UTF8'),'sha256');

  perform pg_advisory_xact_lock(hashtextextended(
    p_org::text||':inventory-transfer:'||btrim(p_key),0
  ));

  select * into v_existing
  from public.inventory_transfers
  where org_id=p_org and idempotency_key=btrim(p_key)
  limit 1;

  if found then
    if v_existing.request_hash <> encode(v_request_hash,'hex') then
      raise exception 'idempotency key reused with different transfer data' using errcode = '23505';
    end if;
    return jsonb_build_object(
      'transfer_id',v_existing.id,
      'source_branch_id',v_existing.source_branch_id,
      'destination_branch_id',v_existing.destination_branch_id,
      'product_id',v_existing.product_id,
      'qty_milli',v_existing.qty_milli::text,
      'unit_cost_minor',v_existing.unit_cost_minor::text,
      'value_minor',v_existing.value_minor::text,
      'source_qty_after_milli',v_existing.source_qty_after_milli::text,
      'destination_qty_after_milli',v_existing.destination_qty_after_milli::text,
      'replayed',true
    );
  end if;

  if not exists (
    select 1 from public.branches
    where id=p_source_branch and org_id=p_org
  ) or not exists (
    select 1 from public.branches
    where id=p_destination_branch and org_id=p_org
  ) then
    raise exception 'source or destination branch does not belong to this organization' using errcode = '22023';
  end if;

  select * into v_product
  from public.products
  where id=p_product and org_id=p_org
  for update;

  if not found or not v_product.is_active or not v_product.track_stock then
    raise exception 'active stock-tracked product not found' using errcode = '22023';
  end if;

  select coalesce(sum(sm.qty_milli),0)::numeric,
         coalesce(sum(sm.qty_milli::numeric*sm.unit_cost_minor),0)::numeric
  into v_source_onhand,v_source_value
  from public.stock_movements sm
  where sm.org_id=p_org
    and sm.product_id=p_product
    and sm.branch_id=p_source_branch;

  if v_source_onhand < 0 or v_source_value < 0
     or (v_source_onhand = 0 and v_source_value <> 0) then
    raise exception 'source branch has a negative or inconsistent inventory balance' using errcode = '23514';
  end if;
  if v_source_onhand = 0 or v_qty::numeric > v_source_onhand then
    raise exception 'insufficient stock in source branch' using errcode = '23514';
  end if;

  if v_source_onhand > 9223372036854775807::numeric then
    raise exception 'source stock quantity exceeds supported range' using errcode = '22003';
  end if;

  -- Retained as display metadata; the exact transfer carrying amount is computed below.
  v_unit_cost := round(v_source_value / v_source_onhand)::bigint;

  select coalesce(sum(sm.qty_milli),0)::numeric,
         coalesce(sum(sm.qty_milli::numeric*sm.unit_cost_minor),0)::numeric
  into v_destination_onhand,v_destination_value
  from public.stock_movements sm
  where sm.org_id=p_org
    and sm.product_id=p_product
    and sm.branch_id=p_destination_branch;

  if v_destination_onhand < 0 or v_destination_value < 0
     or (v_destination_onhand = 0 and v_destination_value <> 0) then
    raise exception 'destination branch has a negative or inconsistent inventory balance' using errcode = '23514';
  end if;

  -- Calculate from the exact source carrying value, not the rounded unit average.
  v_value := round(v_qty::numeric * v_source_value / v_source_onhand / 1000);
  if v_value > 9223372036854775807::numeric then
    raise exception 'transfer carrying value is out of range' using errcode = '22003';
  end if;

  v_base_cost := floor(v_value * 1000 / v_qty::numeric);
  v_residual_qty := mod(v_value * 1000, v_qty::numeric)::bigint;
  if v_base_cost > 9223372036854775807::numeric
     or (v_residual_qty > 0 and v_base_cost >= 9223372036854775807::numeric) then
    raise exception 'transfer unit cost is out of range' using errcode = '22003';
  end if;

  v_transfer_id := gen_random_uuid();

  insert into public.inventory_transfers(
    id,org_id,source_branch_id,destination_branch_id,product_id,
    qty_milli,unit_cost_minor,value_minor,source_qty_after_milli,
    destination_qty_after_milli,transfer_date,reason,idempotency_key,
    request_hash,created_by
  ) values (
    v_transfer_id,p_org,p_source_branch,p_destination_branch,p_product,
    v_qty,v_unit_cost,v_value::bigint,
    v_source_onhand-v_qty,v_destination_onhand+v_qty,
    p_date,btrim(p_reason),btrim(p_key),encode(v_request_hash,'hex'),auth.uid()
  );

  -- Paired cost layers preserve the exact same carrying amount at both branches.
  if v_qty - v_residual_qty > 0 then
    insert into public.stock_movements(
      org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by,transfer_id
    ) values
      (p_org,p_product,p_source_branch,-(v_qty-v_residual_qty),v_base_cost::bigint,auth.uid(),v_transfer_id),
      (p_org,p_product,p_destination_branch, v_qty-v_residual_qty,v_base_cost::bigint,auth.uid(),v_transfer_id);
  end if;

  if v_residual_qty > 0 then
    insert into public.stock_movements(
      org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by,transfer_id
    ) values
      (p_org,p_product,p_source_branch,-v_residual_qty,(v_base_cost+1)::bigint,auth.uid(),v_transfer_id),
      (p_org,p_product,p_destination_branch, v_residual_qty,(v_base_cost+1)::bigint,auth.uid(),v_transfer_id);
  end if;

  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values (
    p_org,auth.uid(),'inventory_transfer','inventory_transfer',v_transfer_id,
    jsonb_build_object(
      'key',btrim(p_key),
      'request_hash',encode(v_request_hash,'hex'),
      'source_branch_id',p_source_branch,
      'destination_branch_id',p_destination_branch,
      'product_id',p_product,
      'qty_milli',v_qty::text,
      'unit_cost_minor',v_unit_cost::text,
      'value_minor',v_value::bigint::text
    )
  );

  v_result := jsonb_build_object(
    'transfer_id',v_transfer_id,
    'source_branch_id',p_source_branch,
    'destination_branch_id',p_destination_branch,
    'product_id',p_product,
    'qty_milli',v_qty::text,
    'unit_cost_minor',v_unit_cost::text,
    'value_minor',v_value::bigint::text,
    'source_qty_after_milli',(v_source_onhand-v_qty)::text,
    'destination_qty_after_milli',(v_destination_onhand+v_qty)::text,
    'replayed',false
  );

  return v_result;
end;
$function$;

revoke all on function public.transfer_inventory_between_branches(uuid,uuid,uuid,uuid,text,date,text,text) from public, anon;
grant execute on function public.transfer_inventory_between_branches(uuid,uuid,uuid,uuid,text,date,text,text) to authenticated;

comment on function public.record_inventory_adjustment(uuid,uuid,uuid,text,text,text,date,text) is
  'Appends branch-scoped adjustments at exact carrying value; weighted stock movement value equals the rounded journal amount.';
comment on function public.transfer_inventory_between_branches(uuid,uuid,uuid,uuid,text,date,text,text) is
  'Transfers stock at exact source carrying value using paired integer-cost layers; total company inventory value is preserved.';

commit;
