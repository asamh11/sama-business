-- 0033: reject idempotency-key reuse with a different barcode stock-in payload.
-- Legacy audit rows without a request hash remain safely replayable; all new
-- receipts store a canonical normalized request fingerprint.
begin;

create or replace function public.barcode_stock_in(
  p_org uuid,p_branch uuid,p_barcode text,p_name text,p_currency text,
  p_price_minor text,p_cost_minor text,p_qty_milli text,p_post_entry boolean default true,p_key text default null
) returns jsonb
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare
  v_product public.products%rowtype; v_existing jsonb; v_qty bigint; v_cost bigint; v_price bigint;
  v_after bigint; v_total bigint; v_settings public.org_settings%rowtype; v_entry uuid; v_lines jsonb;
  v_request_hash bytea; v_existing_hash text;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_key is null or length(btrim(p_key)) not between 1 and 150 then
    raise exception 'idempotency key is required' using errcode='22023';
  end if;
  if p_barcode is null or length(btrim(p_barcode)) not between 1 and 100
     or p_name is null or length(btrim(p_name)) not between 1 and 200
     or p_currency is null or p_qty_milli is null or p_price_minor is null or p_cost_minor is null
     or p_qty_milli !~ '^[1-9][0-9]{0,18}

  select * into v_product from public.products where org_id=p_org and sku=btrim(p_barcode) for update;
  if found then
    if v_product.currency<>upper(p_currency) then raise exception 'barcode already belongs to a product in another currency' using errcode='22023'; end if;
    update public.products set name=btrim(p_name),price_minor=v_price,cost_minor=v_cost,track_stock=true,is_active=true
    where id=v_product.id and org_id=p_org returning * into v_product;
  else
    insert into public.products(org_id,sku,name,currency,price_minor,cost_minor,track_stock)
    values(p_org,btrim(p_barcode),btrim(p_name),upper(p_currency),v_price,v_cost,true)
    returning * into v_product;
  end if;

  insert into public.stock_movements(org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by)
  values(p_org,v_product.id,p_branch,v_qty,v_cost,auth.uid());
  select coalesce(sum(qty_milli),0)::bigint into v_after from public.stock_movements
  where org_id=p_org and product_id=v_product.id and branch_id=p_branch;

  if coalesce(p_post_entry,true) then
    select * into v_settings from public.org_settings where org_id=p_org;
    v_total:=round(v_qty::numeric*v_cost/1000)::bigint;
    if v_total>0 then
      if v_settings.inventory_account_id is null or v_settings.payable_account_id is null then
        raise exception 'inventory or payable account is not configured' using errcode='22023';
      end if;
      v_lines:=jsonb_build_array(
        jsonb_build_object('account_id',v_settings.inventory_account_id,'currency',upper(p_currency),'debit',v_total::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.payable_account_id,'currency',upper(p_currency),'debit','0','credit',v_total::text)
      );
      v_entry:=public.post_journal_entry(p_org,p_branch,current_date,'إدخال مخزون بالباركود '||btrim(p_barcode),p_key||':ledger',v_lines);
    end if;
  end if;
  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values(p_org,auth.uid(),'barcode_stock_in','product',v_product.id,
    jsonb_build_object(
      'key',p_key,
      'request_hash',encode(v_request_hash,'hex'),
      'name',v_product.name,
      'sku',v_product.sku,
      'qty_after_milli',v_after::text
    ));
  return jsonb_build_object('name',v_product.name,'sku',v_product.sku,'qty_after_milli',v_after::text);
end;
$$;
     or p_price_minor !~ '^(0|[1-9][0-9]{0,18})

  select * into v_product from public.products where org_id=p_org and sku=btrim(p_barcode) for update;
  if found then
    if v_product.currency<>upper(p_currency) then raise exception 'barcode already belongs to a product in another currency' using errcode='22023'; end if;
    update public.products set name=btrim(p_name),price_minor=v_price,cost_minor=v_cost,track_stock=true,is_active=true
    where id=v_product.id and org_id=p_org returning * into v_product;
  else
    insert into public.products(org_id,sku,name,currency,price_minor,cost_minor,track_stock)
    values(p_org,btrim(p_barcode),btrim(p_name),upper(p_currency),v_price,v_cost,true)
    returning * into v_product;
  end if;

  insert into public.stock_movements(org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by)
  values(p_org,v_product.id,p_branch,v_qty,v_cost,auth.uid());
  select coalesce(sum(qty_milli),0)::bigint into v_after from public.stock_movements
  where org_id=p_org and product_id=v_product.id and branch_id=p_branch;

  if coalesce(p_post_entry,true) then
    select * into v_settings from public.org_settings where org_id=p_org;
    v_total:=round(v_qty::numeric*v_cost/1000)::bigint;
    if v_total>0 then
      if v_settings.inventory_account_id is null or v_settings.payable_account_id is null then
        raise exception 'inventory or payable account is not configured' using errcode='22023';
      end if;
      v_lines:=jsonb_build_array(
        jsonb_build_object('account_id',v_settings.inventory_account_id,'currency',upper(p_currency),'debit',v_total::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.payable_account_id,'currency',upper(p_currency),'debit','0','credit',v_total::text)
      );
      v_entry:=public.post_journal_entry(p_org,p_branch,current_date,'إدخال مخزون بالباركود '||btrim(p_barcode),p_key||':ledger',v_lines);
    end if;
  end if;
  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values(p_org,auth.uid(),'barcode_stock_in','product',v_product.id,
    jsonb_build_object('key',p_key,'name',v_product.name,'sku',v_product.sku,'qty_after_milli',v_after::text));
  return jsonb_build_object('name',v_product.name,'sku',v_product.sku,'qty_after_milli',v_after::text);
end;
$$;
     or p_cost_minor !~ '^(0|[1-9][0-9]{0,18})

  select * into v_product from public.products where org_id=p_org and sku=btrim(p_barcode) for update;
  if found then
    if v_product.currency<>upper(p_currency) then raise exception 'barcode already belongs to a product in another currency' using errcode='22023'; end if;
    update public.products set name=btrim(p_name),price_minor=v_price,cost_minor=v_cost,track_stock=true,is_active=true
    where id=v_product.id and org_id=p_org returning * into v_product;
  else
    insert into public.products(org_id,sku,name,currency,price_minor,cost_minor,track_stock)
    values(p_org,btrim(p_barcode),btrim(p_name),upper(p_currency),v_price,v_cost,true)
    returning * into v_product;
  end if;

  insert into public.stock_movements(org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by)
  values(p_org,v_product.id,p_branch,v_qty,v_cost,auth.uid());
  select coalesce(sum(qty_milli),0)::bigint into v_after from public.stock_movements
  where org_id=p_org and product_id=v_product.id and branch_id=p_branch;

  if coalesce(p_post_entry,true) then
    select * into v_settings from public.org_settings where org_id=p_org;
    v_total:=round(v_qty::numeric*v_cost/1000)::bigint;
    if v_total>0 then
      if v_settings.inventory_account_id is null or v_settings.payable_account_id is null then
        raise exception 'inventory or payable account is not configured' using errcode='22023';
      end if;
      v_lines:=jsonb_build_array(
        jsonb_build_object('account_id',v_settings.inventory_account_id,'currency',upper(p_currency),'debit',v_total::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.payable_account_id,'currency',upper(p_currency),'debit','0','credit',v_total::text)
      );
      v_entry:=public.post_journal_entry(p_org,p_branch,current_date,'إدخال مخزون بالباركود '||btrim(p_barcode),p_key||':ledger',v_lines);
    end if;
  end if;
  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values(p_org,auth.uid(),'barcode_stock_in','product',v_product.id,
    jsonb_build_object('key',p_key,'name',v_product.name,'sku',v_product.sku,'qty_after_milli',v_after::text));
  return jsonb_build_object('name',v_product.name,'sku',v_product.sku,'qty_after_milli',v_after::text);
end;
$$; then
    raise exception 'invalid barcode, product name, quantity, or price' using errcode='22023';
  end if;
  v_qty:=p_qty_milli::bigint; v_price:=p_price_minor::bigint; v_cost:=p_cost_minor::bigint;
  if not exists(select 1 from public.branches where id=p_branch and org_id=p_org) then
    raise exception 'invalid branch' using errcode='22023';
  end if;
  if not exists(select 1 from public.organization_currencies where org_id=p_org and currency_code=upper(p_currency) and enabled) then
    raise exception 'currency is not enabled' using errcode='22023';
  end if;

  v_request_hash := extensions.digest(convert_to(jsonb_build_object(
    'branch',p_branch,
    'barcode',btrim(p_barcode),
    'name',btrim(p_name),
    'currency',upper(p_currency),
    'price_minor',v_price,
    'cost_minor',v_cost,
    'qty_milli',v_qty,
    'post_entry',coalesce(p_post_entry,true)
  )::text,'UTF8'),'sha256');

  perform pg_advisory_xact_lock(hashtextextended(p_org::text||':barcode-stock:'||p_key,0));
  select data into v_existing from public.audit_logs
  where org_id=p_org and action='barcode_stock_in' and data->>'key'=p_key
  order by id desc limit 1;
  if v_existing is not null then
    v_existing_hash := v_existing->>'request_hash';
    -- Legacy receipts created before this fingerprint existed remain replayable;
    -- all new receipts reject a reused key with a different request payload.
    if v_existing_hash is not null and v_existing_hash <> encode(v_request_hash,'hex') then
      raise exception 'barcode stock-in key already used with different request data' using errcode='23505';
    end if;
    return jsonb_build_object('name',v_existing->>'name','sku',v_existing->>'sku','qty_after_milli',v_existing->>'qty_after_milli');
  end if;

  select * into v_product from public.products where org_id=p_org and sku=btrim(p_barcode) for update;
  if found then
    if v_product.currency<>upper(p_currency) then raise exception 'barcode already belongs to a product in another currency' using errcode='22023'; end if;
    update public.products set name=btrim(p_name),price_minor=v_price,cost_minor=v_cost,track_stock=true,is_active=true
    where id=v_product.id and org_id=p_org returning * into v_product;
  else
    insert into public.products(org_id,sku,name,currency,price_minor,cost_minor,track_stock)
    values(p_org,btrim(p_barcode),btrim(p_name),upper(p_currency),v_price,v_cost,true)
    returning * into v_product;
  end if;

  insert into public.stock_movements(org_id,product_id,branch_id,qty_milli,unit_cost_minor,created_by)
  values(p_org,v_product.id,p_branch,v_qty,v_cost,auth.uid());
  select coalesce(sum(qty_milli),0)::bigint into v_after from public.stock_movements
  where org_id=p_org and product_id=v_product.id and branch_id=p_branch;

  if coalesce(p_post_entry,true) then
    select * into v_settings from public.org_settings where org_id=p_org;
    v_total:=round(v_qty::numeric*v_cost/1000)::bigint;
    if v_total>0 then
      if v_settings.inventory_account_id is null or v_settings.payable_account_id is null then
        raise exception 'inventory or payable account is not configured' using errcode='22023';
      end if;
      v_lines:=jsonb_build_array(
        jsonb_build_object('account_id',v_settings.inventory_account_id,'currency',upper(p_currency),'debit',v_total::text,'credit','0'),
        jsonb_build_object('account_id',v_settings.payable_account_id,'currency',upper(p_currency),'debit','0','credit',v_total::text)
      );
      v_entry:=public.post_journal_entry(p_org,p_branch,current_date,'إدخال مخزون بالباركود '||btrim(p_barcode),p_key||':ledger',v_lines);
    end if;
  end if;
  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values(p_org,auth.uid(),'barcode_stock_in','product',v_product.id,
    jsonb_build_object('key',p_key,'name',v_product.name,'sku',v_product.sku,'qty_after_milli',v_after::text));
  return jsonb_build_object('name',v_product.name,'sku',v_product.sku,'qty_after_milli',v_after::text);
end;
$$;

revoke all on function public.barcode_stock_in(uuid,uuid,text,text,text,text,text,text,boolean,text) from public, anon;
grant execute on function public.barcode_stock_in(uuid,uuid,text,text,text,text,text,text,boolean,text) to authenticated;

comment on function public.barcode_stock_in(uuid,uuid,text,text,text,text,text,text,boolean,text) is
  'Organization-scoped barcode stock intake with immutable stock movement, optional balanced ledger posting, and payload-bound idempotency.';

commit;
