-- 0024: immutable, idempotent inventory transfers between branches.
-- A transfer appends paired issue/receipt movements at the source branch moving-average cost.
-- It does not create revenue, expense, or a company-level journal entry.
begin;

create table public.inventory_transfers (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null,
  source_branch_id uuid not null,
  destination_branch_id uuid not null,
  product_id uuid not null,
  qty_milli bigint not null check (qty_milli > 0),
  unit_cost_minor bigint not null check (unit_cost_minor >= 0),
  value_minor bigint not null check (value_minor >= 0),
  source_qty_after_milli numeric not null,
  destination_qty_after_milli numeric not null,
  transfer_date date not null,
  reason text not null check (length(btrim(reason)) between 1 and 250),
  idempotency_key text not null,
  request_hash text not null,
  created_by uuid not null,
  created_at timestamptz not null default now(),
  unique (org_id, idempotency_key),
  unique (id, org_id),
  foreign key (source_branch_id, org_id) references public.branches(id, org_id),
  foreign key (destination_branch_id, org_id) references public.branches(id, org_id),
  foreign key (product_id, org_id) references public.products(id, org_id),
  check (source_branch_id <> destination_branch_id)
);

alter table public.stock_movements
  add column transfer_id uuid;

alter table public.stock_movements
  add constraint stock_movements_transfer_org_fkey
  foreign key (transfer_id, org_id)
  references public.inventory_transfers(id, org_id)
  on delete restrict;

create index stock_movements_transfer_id_idx
  on public.stock_movements(transfer_id)
  where transfer_id is not null;

alter table public.inventory_transfers enable row level security;

create policy inventory_transfers_read on public.inventory_transfers
  for select to authenticated
  using (public.has_role(org_id, array['owner','admin','accountant','cashier','viewer']::public.member_role[]));

revoke all on public.inventory_transfers from public, anon, authenticated;
grant select on public.inventory_transfers to authenticated;

create trigger inventory_transfers_no_change
  before update or delete on public.inventory_transfers
  for each row execute function public.forbid_change();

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

  v_value := round(v_qty::numeric * v_unit_cost / 1000);
  if v_value > 9223372036854775807::numeric then
    raise exception 'transfer carrying value is out of range' using errcode = '22003';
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

  insert into public.stock_movements(
    org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by,transfer_id
  ) values
    (p_org,p_product,p_source_branch,-v_qty,v_unit_cost,auth.uid(),v_transfer_id),
    (p_org,p_product,p_destination_branch,v_qty,v_unit_cost,auth.uid(),v_transfer_id);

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

revoke all on function public.transfer_inventory_between_branches(uuid,uuid,uuid,uuid,text,date,text,text) from public,anon;
grant execute on function public.transfer_inventory_between_branches(uuid,uuid,uuid,uuid,text,date,text,text) to authenticated;

comment on function public.transfer_inventory_between_branches(uuid,uuid,uuid,uuid,text,date,text,text) is
  'Appends paired issue/receipt stock movements at the source branch moving-average cost; branch transfers do not create revenue, expenses, or ledger profit.';

commit;
