-- 0018: harden trigger functions and role helper visibility.
-- Search paths are pinned to trusted schemas; API execution is limited to intended roles.

alter function public.forbid_change()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;
alter function public.check_entry_balanced()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;
alter function public.accounts_guard()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;
alter function public.forbid_org_change()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;
alter function public.check_cashbox_account()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;
alter function public.check_cashbox_currency()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;
alter function public.enforce_open_books()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;
alter function public.contacts_no_org_change()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;
alter function public.forbid_contact_transaction_change()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;

alter function public.audit_row()
  set search_path = pg_catalog, public, extensions, auth, pg_temp;
alter function public.has_role(uuid, public.member_role[])
  set search_path = pg_catalog, public, extensions, auth, pg_temp;

-- Trigger-only audit function must never be exposed as an RPC.
revoke all on function public.audit_row() from public, anon, authenticated;

-- The role helper is required by authenticated RLS policies and internal RPCs,
-- but must not be callable by unauthenticated clients.
revoke all on function public.has_role(uuid, public.member_role[]) from public, anon;
grant execute on function public.has_role(uuid, public.member_role[]) to authenticated;
