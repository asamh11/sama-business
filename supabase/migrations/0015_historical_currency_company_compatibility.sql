-- 0015: preserve historical BGN ledgers while removing BGN from new currency choices.
-- No historical journal lines, invoice totals, or product costs are rewritten.
begin;

create or replace function public.set_organization_currencies(
  p_org uuid, p_enabled_codes text[], p_default_code text
) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_base text;
  v_missing text;
begin
  if not public.has_role(p_org, array['owner','admin']::public.member_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_enabled_codes is null or cardinality(p_enabled_codes) = 0
     or p_default_code is null or length(p_default_code) <> 3 then
    raise exception 'at least one currency and a default currency are required' using errcode = '22023';
  end if;
  select base_currency into v_base
  from public.organizations where id=p_org for update;
  if not found then raise exception 'organization not found' using errcode='P0002'; end if;

  if not (v_base=any(p_enabled_codes)) then
    raise exception 'the accounting base currency must remain enabled' using errcode='22023';
  end if;
  if not (p_default_code=any(p_enabled_codes)) then
    raise exception 'the default currency must be enabled' using errcode='22023';
  end if;
  if not exists (
    select 1 from public.currencies
    where code=p_default_code and (is_active or code=v_base)
  ) then
    raise exception 'the default currency must be active, except for a legacy base currency' using errcode='22023';
  end if;

  select string_agg(x.code,', ') into v_missing
  from (select distinct unnest(p_enabled_codes) as code) x
  left join public.currencies c on c.code=x.code and (c.is_active or c.code=v_base)
  where c.code is null;
  if v_missing is not null then
    raise exception 'unknown or inactive currencies: %',v_missing using errcode='22023';
  end if;

  update public.organization_currencies
    set enabled=false,is_default=false where org_id=p_org;
  insert into public.organization_currencies(org_id,currency_code,enabled,is_default)
  select p_org,x.code,true,x.code=p_default_code
  from (select distinct unnest(p_enabled_codes) as code) x
  on conflict (org_id,currency_code) do update
    set enabled=excluded.enabled,is_default=excluded.is_default;

  update public.organizations set default_currency=p_default_code where id=p_org;
  insert into public.audit_logs(org_id,actor,action,entity,entity_id,data)
  values (p_org,auth.uid(),'set_currencies','organization',p_org,
    jsonb_build_object(
      'enabled',(select jsonb_agg(currency_code order by currency_code) from public.organization_currencies where org_id=p_org and enabled),
      'default',p_default_code
    ));
end;
$$;

-- Non-BGN-base organizations no longer offer BGN for new transactions.
update public.organization_currencies oc
set enabled=false,is_default=false
from public.organizations o
where o.id=oc.org_id and oc.currency_code='BGN' and o.base_currency<>'BGN';

-- If BGN was merely a selected transaction default, revert future entry defaults
-- to the organization's own accounting base currency without converting old data.
update public.organizations
set default_currency=base_currency
where default_currency='BGN' and base_currency<>'BGN';

-- Legacy organizations whose accounting base is BGN keep BGN enabled for continuity.
update public.organization_currencies oc
set enabled=true
from public.organizations o
where o.id=oc.org_id and oc.currency_code='BGN' and o.base_currency='BGN';

commit;
