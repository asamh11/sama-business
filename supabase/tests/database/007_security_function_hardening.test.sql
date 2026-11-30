-- pgTAP: API execution boundaries for SECURITY DEFINER helpers.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function public.test_as_security(p_user uuid, p_role text default 'authenticated')
returns void language plpgsql as $$
begin
  reset role;
  perform set_config('request.jwt.claims',
    json_build_object('sub', p_user, 'role', p_role)::text, true);
  perform set_config('request.jwt.claim.sub', p_user::text, true);
  execute format('set local role %I', p_role);
end $$;

insert into auth.users(id, email)
values ('c8000000-0000-0000-0000-000000000001', 'security-owner@test.local');
insert into public.organizations(id,name,base_currency)
values ('a8000000-0000-0000-0000-000000000001','Security Test Org','USD');
insert into public.memberships(org_id,user_id,role)
values ('a8000000-0000-0000-0000-000000000001',
        'c8000000-0000-0000-0000-000000000001','owner');

select public.test_as_security('c8000000-0000-0000-0000-000000000001','anon');
select throws_ok(
  $$select public.has_role('a8000000-0000-0000-0000-000000000001', array['owner']::public.member_role[])$$,
  '42501', null,
  'anonymous clients cannot execute the SECURITY DEFINER role helper'
);
select throws_ok(
  $$select public.audit_row()$$,
  '42501', null,
  'anonymous clients cannot execute the trigger-only audit function'
);

select public.test_as_security('c8000000-0000-0000-0000-000000000001','authenticated');
select ok(
  public.has_role('a8000000-0000-0000-0000-000000000001', array['owner']::public.member_role[]),
  'authenticated RLS callers retain the role helper'
);

select * from finish();
rollback;
