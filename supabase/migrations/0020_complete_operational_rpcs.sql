-- 0020: complete RPC coverage for operational UI modules.
-- Every function is organization-scoped; accounting writes use existing ledger posting primitives.

create or replace function public.post_journal_entry_safe(
  p_org uuid, p_branch uuid, p_date date, p_memo text, p_key text, p_lines jsonb
) returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  return public.post_journal_entry(p_org,p_branch,p_date,p_memo,p_key,p_lines);
end;
$$;

create or replace function public.get_financial_summary(
  p_org uuid, p_from date default null, p_to date default null
) returns jsonb
language plpgsql stable security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare v_result jsonb;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant','viewer']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_from is not null and p_to is not null and p_from>p_to then
    raise exception 'invalid date range' using errcode='22023';
  end if;
  with selected_entries as (
    select id from public.journal_entries
    where org_id=p_org and (p_from is null or entry_date>=p_from) and (p_to is null or entry_date<=p_to)
  ), rows as (
    select a.id as account_id,a.code,a.name,a.type::text as type,jl.currency,
      sum(jl.debit)::bigint as debit,sum(jl.credit)::bigint as credit
    from selected_entries e
    join public.journal_lines jl on jl.entry_id=e.id and jl.org_id=p_org
    join public.accounts a on a.id=jl.account_id and a.org_id=jl.org_id
    group by a.id,a.code,a.name,a.type,jl.currency
  )
  select jsonb_build_object(
    'total_entries',(select count(*) from selected_entries),
    'total_lines',(select count(*) from selected_entries e join public.journal_lines jl on jl.entry_id=e.id and jl.org_id=p_org),
    'accounts',coalesce((select jsonb_agg(to_jsonb(rows) order by code,currency) from rows),'[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$$;

create or replace function public.list_journal_entries_page(
  p_org uuid, p_page integer default 1, p_page_size integer default 25,
  p_from date default null, p_to date default null, p_search text default null
) returns jsonb
language plpgsql stable security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare
  v_page integer := greatest(coalesce(p_page,1),1);
  v_size integer := least(greatest(coalesce(p_page_size,25),1),100);
  v_total bigint;
  v_items jsonb;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant','viewer']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_from is not null and p_to is not null and p_from>p_to then
    raise exception 'invalid date range' using errcode='22023';
  end if;

  with filtered as (
    select e.id,e.entry_date,e.memo,e.created_at
    from public.journal_entries e
    where e.org_id=p_org
      and (p_from is null or e.entry_date>=p_from)
      and (p_to is null or e.entry_date<=p_to)
      and (nullif(btrim(p_search),'') is null
        or coalesce(e.memo,'') ilike '%'||btrim(p_search)||'%'
        or e.id::text ilike '%'||btrim(p_search)||'%'
        or exists (
          select 1 from public.journal_lines sl
          join public.accounts sa on sa.id=sl.account_id and sa.org_id=sl.org_id
          where sl.entry_id=e.id and sl.org_id=e.org_id
            and (sa.name ilike '%'||btrim(p_search)||'%' or sa.code ilike '%'||btrim(p_search)||'%')
        ))
  )
  select count(*) into v_total from filtered;

  with filtered as (
    select e.id,e.entry_date,e.memo,e.created_at
    from public.journal_entries e
    where e.org_id=p_org
      and (p_from is null or e.entry_date>=p_from)
      and (p_to is null or e.entry_date<=p_to)
      and (nullif(btrim(p_search),'') is null
        or coalesce(e.memo,'') ilike '%'||btrim(p_search)||'%'
        or e.id::text ilike '%'||btrim(p_search)||'%'
        or exists (
          select 1 from public.journal_lines sl
          join public.accounts sa on sa.id=sl.account_id and sa.org_id=sl.org_id
          where sl.entry_id=e.id and sl.org_id=e.org_id
            and (sa.name ilike '%'||btrim(p_search)||'%' or sa.code ilike '%'||btrim(p_search)||'%')
        ))
    order by e.entry_date desc,e.created_at desc,e.id desc
    limit v_size offset (v_page-1)*v_size
  ), items as (
    select f.id,f.entry_date,coalesce(f.memo,'') as memo,
      coalesce((
        select jsonb_agg(jsonb_build_object(
          'account_id',a.id,'account_code',a.code,'account_name',a.name,
          'currency',jl.currency,'debit',jl.debit::text,'credit',jl.credit::text
        ) order by jl.id)
        from public.journal_lines jl
        join public.accounts a on a.id=jl.account_id and a.org_id=jl.org_id
        where jl.entry_id=f.id and jl.org_id=p_org
      ),'[]'::jsonb) as lines
    from filtered f
  )
  select coalesce(jsonb_agg(to_jsonb(items) order by entry_date desc,id desc),'[]'::jsonb)
  into v_items from items;

  return jsonb_build_object(
    'total',v_total,
    'total_pages',greatest(1,ceil(v_total::numeric/v_size)::integer),
    'items',coalesce(v_items,'[]'::jsonb)
  );
end;
$$;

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
        select p.id,p.sku,p.name,p.unit,p.currency,p.price_minor,p.cost_minor,p.tax_bp,p.track_stock,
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

create or replace function public.upsert_quick_product(
  p_org uuid,p_name text,p_currency text,p_price_minor text,p_cost_minor text,p_track_stock boolean
) returns jsonb
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare v_id uuid; v_sku text; v_price bigint; v_cost bigint;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_name is null or length(btrim(p_name)) not between 1 and 200
     or p_currency is null or p_price_minor is null or p_cost_minor is null
     or p_price_minor !~ '^(0|[1-9][0-9]{0,18})$'
     or p_cost_minor !~ '^(0|[1-9][0-9]{0,18})$' then
    raise exception 'invalid product name or amount' using errcode='22023';
  end if;
  v_price:=p_price_minor::bigint; v_cost:=p_cost_minor::bigint;
  if not exists(select 1 from public.organization_currencies where org_id=p_org and currency_code=upper(p_currency) and enabled) then
    raise exception 'product currency is not enabled for this organization' using errcode='22023';
  end if;
  select id into v_id from public.products
  where org_id=p_org and currency=upper(p_currency) and lower(name)=lower(btrim(p_name))
  order by is_active desc,id limit 1 for update;
  if v_id is not null then
    update public.products set price_minor=v_price,cost_minor=case when v_cost>0 then v_cost else public.products.cost_minor end,
      track_stock=(public.products.track_stock or coalesce(p_track_stock,false)),is_active=true
    where id=v_id and org_id=p_org;
  else
    v_sku:='QK-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
    insert into public.products(org_id,sku,name,currency,price_minor,cost_minor,track_stock)
    values(p_org,v_sku,btrim(p_name),upper(p_currency),v_price,v_cost,coalesce(p_track_stock,false))
    returning id into v_id;
  end if;
  return jsonb_build_object('id',v_id);
end;
$$;

create or replace function public.auto_bootstrap_org(p_org uuid)
returns void
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare
  v_base text; v_branch uuid; v_cash uuid; v_receivable uuid; v_payable uuid;
  v_inventory uuid; v_input_tax uuid; v_sales uuid; v_cogs uuid; v_tax uuid; v_opening uuid;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  select base_currency into v_base from public.organizations where id=p_org for update;
  if not found then raise exception 'organization not found' using errcode='P0002'; end if;

  insert into public.branches(org_id,name)
  select p_org,'الفرع الرئيسي'
  where not exists(select 1 from public.branches where org_id=p_org);
  select id into v_branch from public.branches where org_id=p_org order by id limit 1;

  insert into public.accounts(org_id,code,name,type) values
    (p_org,'1000','الصندوق الرئيسي','asset'),
    (p_org,'1200','ذمم العملاء','asset'),
    (p_org,'1300','المخزون','asset'),
    (p_org,'1400','ضريبة مدخلات قابلة للاسترداد','asset'),
    (p_org,'2000','ذمم الموردين','liability'),
    (p_org,'2100','ضرائب مستحقة','liability'),
    (p_org,'3000','حساب الأرصدة الافتتاحية','equity'),
    (p_org,'4000','إيرادات المبيعات','revenue'),
    (p_org,'5000','تكلفة البضاعة المباعة','expense'),
    (p_org,'6000','المصروفات التشغيلية','expense')
  on conflict(org_id,code) do nothing;

  select id into v_cash from public.accounts where org_id=p_org and code='1000';
  select id into v_receivable from public.accounts where org_id=p_org and code='1200';
  select id into v_inventory from public.accounts where org_id=p_org and code='1300';
  select id into v_input_tax from public.accounts where org_id=p_org and code='1400';
  select id into v_payable from public.accounts where org_id=p_org and code='2000';
  select id into v_tax from public.accounts where org_id=p_org and code='2100';
  select id into v_opening from public.accounts where org_id=p_org and code='3000';
  select id into v_sales from public.accounts where org_id=p_org and code='4000';
  select id into v_cogs from public.accounts where org_id=p_org and code='5000';

  if not exists(select 1 from public.cashboxes where org_id=p_org and currency=v_base) then
    insert into public.cashboxes(org_id,branch_id,name,currency,account_id)
    values(p_org,v_branch,'الصندوق الرئيسي',v_base,v_cash);
  end if;
  insert into public.org_settings(org_id,receivable_account_id,payable_account_id,opening_balance_account_id,
    sales_account_id,tax_account_id,inventory_account_id,cogs_account_id,input_tax_account_id)
  values(p_org,v_receivable,v_payable,v_opening,v_sales,v_tax,v_inventory,v_cogs,v_input_tax)
  on conflict(org_id) do update set
    receivable_account_id=coalesce(org_settings.receivable_account_id,excluded.receivable_account_id),
    payable_account_id=coalesce(org_settings.payable_account_id,excluded.payable_account_id),
    opening_balance_account_id=coalesce(org_settings.opening_balance_account_id,excluded.opening_balance_account_id),
    sales_account_id=coalesce(org_settings.sales_account_id,excluded.sales_account_id),
    tax_account_id=coalesce(org_settings.tax_account_id,excluded.tax_account_id),
    inventory_account_id=coalesce(org_settings.inventory_account_id,excluded.inventory_account_id),
    cogs_account_id=coalesce(org_settings.cogs_account_id,excluded.cogs_account_id),
    input_tax_account_id=coalesce(org_settings.input_tax_account_id,excluded.input_tax_account_id);

  update public.organization_currencies set is_default=(currency_code=v_base) where org_id=p_org;
  insert into public.organization_currencies(org_id,currency_code,enabled,is_default)
  values(p_org,v_base,true,true)
  on conflict(org_id,currency_code) do update set enabled=true,is_default=true;
end;
$$;

create or replace function public.post_smart_expense(
  p_org uuid,p_branch uuid,p_date date,p_currency text,p_amount_minor text,p_memo text,p_key text
) returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare v_amount bigint; v_expense uuid; v_cash uuid; v_lines jsonb;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_amount_minor is null or p_amount_minor !~ '^[1-9][0-9]{0,18}
  v_amount:=p_amount_minor::bigint;
  if not exists(select 1 from public.branches where id=p_branch and org_id=p_org) then raise exception 'invalid branch' using errcode='22023'; end if;
  if not exists(select 1 from public.organization_currencies where org_id=p_org and currency_code=upper(p_currency) and enabled) then raise exception 'currency is not enabled' using errcode='22023'; end if;
  select id into v_expense from public.accounts where org_id=p_org and type='expense' and is_active
  order by case when code='6000' then 0 else 1 end,code limit 1;
  select account_id into v_cash from public.cashboxes
  where org_id=p_org and currency=upper(p_currency) and (branch_id=p_branch or branch_id is null)
  order by (branch_id=p_branch) desc limit 1;
  if v_expense is null or v_cash is null then raise exception 'expense account or matching cashbox is not configured' using errcode='22023'; end if;
  v_lines:=jsonb_build_array(
    jsonb_build_object('account_id',v_expense,'currency',upper(p_currency),'debit',v_amount::text,'credit','0'),
    jsonb_build_object('account_id',v_cash,'currency',upper(p_currency),'debit','0','credit',v_amount::text)
  );
  return public.post_journal_entry(p_org,p_branch,p_date,coalesce(nullif(btrim(p_memo),''),'مصروف ذكي'),p_key,v_lines);
end;
$$;

create or replace function public.post_smart_debt_in(
  p_org uuid,p_branch uuid,p_date date,p_currency text,p_amount_minor text,p_party text,p_memo text,p_key text
) returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare v_id uuid;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_date is null then raise exception 'date is required' using errcode='22023'; end if;
  select public.create_contact(
    p_org,coalesce(nullif(btrim(p_party),''),'عميل جديد'),'customer',upper(p_currency),
    null,null,'0',p_memo,p_amount_minor,'receivable',null,p_branch,p_key
  ) into v_id;
  return v_id;
end;
$$;

create or replace function public.post_debt_collection(
  p_org uuid,p_branch uuid,p_contact uuid,p_date date,p_amount_minor text,p_key text
) returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare v_currency text; v_cashbox uuid;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  select currency into v_currency from public.contacts where id=p_contact and org_id=p_org;
  if not found then raise exception 'contact not found' using errcode='P0002'; end if;
  select id into v_cashbox from public.cashboxes
  where org_id=p_org and currency=v_currency and (branch_id=p_branch or branch_id is null)
  order by (branch_id=p_branch) desc limit 1;
  if v_cashbox is null then raise exception 'matching cashbox not found' using errcode='22023'; end if;
  return public.post_contact_payment(p_contact,'receivable',p_branch,v_cashbox,v_currency,p_amount_minor,p_date,p_key);
end;
$$;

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
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_key is null or length(btrim(p_key)) not between 1 and 150 then raise exception 'idempotency key is required' using errcode='22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_org::text||':barcode-stock:'||p_key,0));
  select data into v_existing from public.audit_logs
  where org_id=p_org and action='barcode_stock_in' and data->>'key'=p_key
  order by id desc limit 1;
  if v_existing is not null then
    return jsonb_build_object('name',v_existing->>'name','sku',v_existing->>'sku','qty_after_milli',v_existing->>'qty_after_milli');
  end if;
  if p_barcode is null or length(btrim(p_barcode)) not between 1 and 100
     or p_name is null or length(btrim(p_name)) not between 1 and 200
     or p_currency is null or p_qty_milli is null or p_price_minor is null or p_cost_minor is null
     or p_qty_milli !~ '^[1-9][0-9]{0,18}$'
     or p_price_minor !~ '^(0|[1-9][0-9]{0,18})$'
     or p_cost_minor !~ '^(0|[1-9][0-9]{0,18})$' then
    raise exception 'invalid barcode, product name, quantity, or price' using errcode='22023';
  end if;
  v_qty:=p_qty_milli::bigint; v_price:=p_price_minor::bigint; v_cost:=p_cost_minor::bigint;
  if not exists(select 1 from public.branches where id=p_branch and org_id=p_org) then raise exception 'invalid branch' using errcode='22023'; end if;
  if not exists(select 1 from public.organization_currencies where org_id=p_org and currency_code=upper(p_currency) and enabled) then raise exception 'currency is not enabled' using errcode='22023'; end if;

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

revoke all on function public.post_journal_entry_safe(uuid,uuid,date,text,text,jsonb) from public,anon;
grant execute on function public.post_journal_entry_safe(uuid,uuid,date,text,text,jsonb) to authenticated;
revoke all on function public.get_financial_summary(uuid,date,date) from public,anon;
grant execute on function public.get_financial_summary(uuid,date,date) to authenticated;
revoke all on function public.list_journal_entries_page(uuid,integer,integer,date,date,text) from public,anon;
grant execute on function public.list_journal_entries_page(uuid,integer,integer,date,date,text) to authenticated;
revoke all on function public.get_top_habits(uuid,integer) from public,anon;
grant execute on function public.get_top_habits(uuid,integer) to authenticated;
revoke all on function public.upsert_quick_product(uuid,text,text,text,text,boolean) from public,anon;
grant execute on function public.upsert_quick_product(uuid,text,text,text,text,boolean) to authenticated;
revoke all on function public.auto_bootstrap_org(uuid) from public,anon;
grant execute on function public.auto_bootstrap_org(uuid) to authenticated;
revoke all on function public.post_smart_expense(uuid,uuid,date,text,text,text,text) from public,anon;
grant execute on function public.post_smart_expense(uuid,uuid,date,text,text,text,text) to authenticated;
revoke all on function public.post_smart_debt_in(uuid,uuid,date,text,text,text,text,text) from public,anon;
grant execute on function public.post_smart_debt_in(uuid,uuid,date,text,text,text,text,text) to authenticated;
revoke all on function public.post_debt_collection(uuid,uuid,uuid,date,text,text) from public,anon;
grant execute on function public.post_debt_collection(uuid,uuid,uuid,date,text,text) to authenticated;
revoke all on function public.barcode_stock_in(uuid,uuid,text,text,text,text,text,text,boolean,text) from public,anon;
grant execute on function public.barcode_stock_in(uuid,uuid,text,text,text,text,text,text,boolean,text) to authenticated; then raise exception 'expense must be positive' using errcode='22023'; end if;
  v_amount:=p_amount_minor::bigint;
  if not exists(select 1 from public.branches where id=p_branch and org_id=p_org) then raise exception 'invalid branch' using errcode='22023'; end if;
  if not exists(select 1 from public.organization_currencies where org_id=p_org and currency_code=upper(p_currency) and enabled) then raise exception 'currency is not enabled' using errcode='22023'; end if;
  select id into v_expense from public.accounts where org_id=p_org and type='expense' and is_active
  order by case when code='6000' then 0 else 1 end,code limit 1;
  select account_id into v_cash from public.cashboxes
  where org_id=p_org and currency=upper(p_currency) and (branch_id=p_branch or branch_id is null)
  order by (branch_id=p_branch) desc limit 1;
  if v_expense is null or v_cash is null then raise exception 'expense account or matching cashbox is not configured' using errcode='22023'; end if;
  v_lines:=jsonb_build_array(
    jsonb_build_object('account_id',v_expense,'currency',upper(p_currency),'debit',v_amount::text,'credit','0'),
    jsonb_build_object('account_id',v_cash,'currency',upper(p_currency),'debit','0','credit',v_amount::text)
  );
  return public.post_journal_entry(p_org,p_branch,p_date,coalesce(nullif(btrim(p_memo),''),'مصروف ذكي'),p_key,v_lines);
end;
$$;

create or replace function public.post_smart_debt_in(
  p_org uuid,p_branch uuid,p_date date,p_currency text,p_amount_minor text,p_party text,p_memo text,p_key text
) returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare v_id uuid;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_date is null then raise exception 'date is required' using errcode='22023'; end if;
  select public.create_contact(
    p_org,coalesce(nullif(btrim(p_party),''),'عميل جديد'),'customer',upper(p_currency),
    null,null,'0',p_memo,p_amount_minor,'receivable',null,p_branch,p_key
  ) into v_id;
  return v_id;
end;
$$;

create or replace function public.post_debt_collection(
  p_org uuid,p_branch uuid,p_contact uuid,p_date date,p_amount_minor text,p_key text
) returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, extensions, auth, pg_temp
as $$
declare v_currency text; v_cashbox uuid;
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  select currency into v_currency from public.contacts where id=p_contact and org_id=p_org;
  if not found then raise exception 'contact not found' using errcode='P0002'; end if;
  select id into v_cashbox from public.cashboxes
  where org_id=p_org and currency=v_currency and (branch_id=p_branch or branch_id is null)
  order by (branch_id=p_branch) desc limit 1;
  if v_cashbox is null then raise exception 'matching cashbox not found' using errcode='22023'; end if;
  return public.post_contact_payment(p_contact,'receivable',p_branch,v_cashbox,v_currency,p_amount_minor,p_date,p_key);
end;
$$;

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
begin
  if auth.uid() is null or not public.has_role(p_org,array['owner','admin','accountant','cashier']::public.member_role[]) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  if p_key is null or length(btrim(p_key)) not between 1 and 150 then raise exception 'idempotency key is required' using errcode='22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_org::text||':barcode-stock:'||p_key,0));
  select data into v_existing from public.audit_logs
  where org_id=p_org and action='barcode_stock_in' and data->>'key'=p_key
  order by id desc limit 1;
  if v_existing is not null then
    return jsonb_build_object('name',v_existing->>'name','sku',v_existing->>'sku','qty_after_milli',v_existing->>'qty_after_milli');
  end if;
  if p_barcode is null or length(btrim(p_barcode)) not between 1 and 100
     or p_name is null or length(btrim(p_name)) not between 1 and 200
     or p_currency is null or p_qty_milli is null or p_price_minor is null or p_cost_minor is null
     or p_qty_milli !~ '^[1-9][0-9]{0,18}$'
     or p_price_minor !~ '^(0|[1-9][0-9]{0,18})$'
     or p_cost_minor !~ '^(0|[1-9][0-9]{0,18})$' then
    raise exception 'invalid barcode, product name, quantity, or price' using errcode='22023';
  end if;
  v_qty:=p_qty_milli::bigint; v_price:=p_price_minor::bigint; v_cost:=p_cost_minor::bigint;
  if not exists(select 1 from public.branches where id=p_branch and org_id=p_org) then raise exception 'invalid branch' using errcode='22023'; end if;
  if not exists(select 1 from public.organization_currencies where org_id=p_org and currency_code=upper(p_currency) and enabled) then raise exception 'currency is not enabled' using errcode='22023'; end if;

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

revoke all on function public.post_journal_entry_safe(uuid,uuid,date,text,text,jsonb) from public,anon;
grant execute on function public.post_journal_entry_safe(uuid,uuid,date,text,text,jsonb) to authenticated;
revoke all on function public.get_financial_summary(uuid,date,date) from public,anon;
grant execute on function public.get_financial_summary(uuid,date,date) to authenticated;
revoke all on function public.list_journal_entries_page(uuid,integer,integer,date,date,text) from public,anon;
grant execute on function public.list_journal_entries_page(uuid,integer,integer,date,date,text) to authenticated;
revoke all on function public.get_top_habits(uuid,integer) from public,anon;
grant execute on function public.get_top_habits(uuid,integer) to authenticated;
revoke all on function public.upsert_quick_product(uuid,text,text,text,text,boolean) from public,anon;
grant execute on function public.upsert_quick_product(uuid,text,text,text,text,boolean) to authenticated;
revoke all on function public.auto_bootstrap_org(uuid) from public,anon;
grant execute on function public.auto_bootstrap_org(uuid) to authenticated;
revoke all on function public.post_smart_expense(uuid,uuid,date,text,text,text,text) from public,anon;
grant execute on function public.post_smart_expense(uuid,uuid,date,text,text,text,text) to authenticated;
revoke all on function public.post_smart_debt_in(uuid,uuid,date,text,text,text,text,text) from public,anon;
grant execute on function public.post_smart_debt_in(uuid,uuid,date,text,text,text,text,text) to authenticated;
revoke all on function public.post_debt_collection(uuid,uuid,uuid,date,text,text) from public,anon;
grant execute on function public.post_debt_collection(uuid,uuid,uuid,date,text,text) to authenticated;
revoke all on function public.barcode_stock_in(uuid,uuid,text,text,text,text,text,text,boolean,text) from public,anon;
grant execute on function public.barcode_stock_in(uuid,uuid,text,text,text,text,text,text,boolean,text) to authenticated;