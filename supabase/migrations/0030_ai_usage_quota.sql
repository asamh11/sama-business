-- 0030: persist AI usage and atomically enforce the organization's monthly quota.
-- The quota is reserved before the Edge Function calls the external model.
begin;

create table if not exists public.ai_usage_logs (
  id bigint generated always as identity primary key,
  org_id uuid not null references public.organizations(id),
  user_id uuid not null references auth.users(id),
  mode text not null check (mode in ('command','ocr','cfo')),
  model text not null check (length(btrim(model)) between 1 and 160),
  status text not null default 'reserved'
    check (status in ('reserved','ok','failed','denied')),
  created_at timestamptz not null default now()
);

create index if not exists ai_usage_logs_org_created_idx
  on public.ai_usage_logs(org_id, created_at);

create index if not exists ai_usage_logs_user_created_idx
  on public.ai_usage_logs(user_id, created_at);

alter table public.ai_usage_logs enable row level security;

drop policy if exists ai_usage_logs_read on public.ai_usage_logs;
create policy ai_usage_logs_read on public.ai_usage_logs
for select to authenticated
using (
  public.has_role(
    org_id,
    array['owner','admin','accountant','cashier','viewer']::public.member_role[]
  )
);

revoke all on public.ai_usage_logs from public, anon, authenticated;
grant select on public.ai_usage_logs to authenticated;

create or replace function public.consume_ai_quota(
  p_org uuid,
  p_mode text,
  p_model text
) returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $function$
declare
  v_plan_code text;
  v_effective_plan text;
  v_period_end timestamptz;
  v_month_start timestamptz;
  v_month_end timestamptz;
  v_limit integer;
  v_used integer;
  v_user uuid;
begin
  v_user := auth.uid();
  if v_user is null or not public.has_role(
    p_org,
    array['owner','admin','accountant','cashier','viewer']::public.member_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if p_mode is null or p_mode not in ('command','ocr','cfo')
     or p_model is null or length(btrim(p_model)) not between 1 and 160 then
    raise exception 'invalid AI mode or model' using errcode = '22023';
  end if;

  -- The subscription row serializes concurrent quota reservations for one org.
  select s.plan_code, s.period_end
  into v_plan_code, v_period_end
  from public.subscriptions s
  where s.org_id = p_org
  for update;

  if not found then
    raise exception 'organization subscription is not configured' using errcode = '23503';
  end if;

  v_effective_plan := case
    when v_period_end is not null and v_period_end <= statement_timestamp()
      then 'free'
    else v_plan_code
  end;

  select p.ai_monthly_quota
  into v_limit
  from public.plans p
  where p.code = v_effective_plan;

  if not found or v_limit is null or v_limit < 0 then
    raise exception 'AI quota plan is missing or invalid' using errcode = '22023';
  end if;

  v_month_start := date_trunc('month', timezone('UTC', statement_timestamp())) at time zone 'UTC';
  v_month_end := (date_trunc('month', timezone('UTC', statement_timestamp())) + interval '1 month') at time zone 'UTC';

  select count(*)::integer
  into v_used
  from public.ai_usage_logs l
  where l.org_id = p_org
    and l.created_at >= v_month_start
    and l.created_at < v_month_end
    and l.status <> 'denied';

  if v_used >= v_limit then
    return jsonb_build_object(
      'allowed', false,
      'reason', 'quota_exceeded',
      'plan', v_effective_plan,
      'used', v_used,
      'limit', v_limit,
      'remaining', 0,
      'month_start', v_month_start
    );
  end if;

  insert into public.ai_usage_logs(org_id,user_id,mode,model,status)
  values (p_org,v_user,p_mode,btrim(p_model),'reserved');

  return jsonb_build_object(
    'allowed', true,
    'plan', v_effective_plan,
    'used', v_used + 1,
    'limit', v_limit,
    'remaining', greatest(v_limit - v_used - 1, 0),
    'month_start', v_month_start
  );
end;
$function$;

revoke all on function public.consume_ai_quota(uuid,text,text) from public, anon;
grant execute on function public.consume_ai_quota(uuid,text,text) to authenticated;

comment on table public.ai_usage_logs is
  'Organization-scoped AI quota reservations and usage history. Prompts and generated content are not stored.';
comment on function public.consume_ai_quota(uuid,text,text) is
  'Atomically reserves one monthly AI request for an authenticated organization member before external model execution.';

commit;
