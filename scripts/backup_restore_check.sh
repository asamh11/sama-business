#!/usr/bin/env bash
set -euo pipefail

: "$SOURCE_DB_URL"
: "$RESTORE_DB_URL"

for command_name in pg_dump pg_restore psql; do
  command -v "$command_name" >/dev/null 2>&1 || {
    printf 'ERROR: الأمر المطلوب غير مثبت: %s\n' "$command_name" >&2
    exit 127
  }
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

die() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

printf '1) التحقق من أن المصدر والوجهة قاعدتان منفصلتان...\n'
DB_ID_SQL="select coalesce(inet_server_addr()::text, 'local') || '|' || coalesce(inet_server_port()::text, '') || '|' || current_database()"
SOURCE_DB_ID="$(psql "$SOURCE_DB_URL" -X -A -t -v ON_ERROR_STOP=1 -c "$DB_ID_SQL")"
RESTORE_DB_ID="$(psql "$RESTORE_DB_URL" -X -A -t -v ON_ERROR_STOP=1 -c "$DB_ID_SQL")"

[[ -n "$SOURCE_DB_ID" && -n "$RESTORE_DB_ID" ]] || die "تعذر تحديد هوية قاعدة المصدر أو الوجهة."
[[ "$SOURCE_DB_ID" != "$RESTORE_DB_ID" ]] || die "المصدر والوجهة يشيران إلى قاعدة البيانات نفسها؛ أوقفت العملية لحماية البيانات."

printf '2) التأكد من أن وجهة الاستعادة مهيأة وفارغة...\n'
RESTORE_PREFLIGHT_SQL=$(cat <<'SQL'
do $$
declare
  item record;
  has_rows boolean;
begin
  if to_regclass('auth.users') is null or to_regclass('auth.identities') is null then
    raise exception 'Restore target must be a pre-initialized Supabase database with auth.users and auth.identities';
  end if;

  if to_regclass('public.organizations') is null
     or to_regclass('public.accounts') is null
     or to_regclass('public.journal_entries') is null
     or to_regclass('public.journal_lines') is null
     or to_regclass('public.invoices') is null
     or to_regclass('public.stock_movements') is null then
    raise exception 'Restore target schema is incomplete; apply the matching migrations first';
  end if;

  if exists (select 1 from auth.users) then
    raise exception 'Restore target auth.users must be empty';
  end if;

  if exists (select 1 from auth.identities) then
    raise exception 'Restore target auth.identities must be empty';
  end if;

  for item in
    select tablename
    from pg_tables
    where schemaname = 'public'
    order by tablename
  loop
    execute format('select exists (select 1 from public.%I)', item.tablename)
      into has_rows;
    if has_rows then
      raise exception 'Restore target public table % is not empty', item.tablename;
    end if;
  end loop;
end
$$;
SQL
)
psql "$RESTORE_DB_URL" -X -v ON_ERROR_STOP=1 -c "$RESTORE_PREFLIGHT_SQL" >/dev/null

printf '3) أخذ نسخ بيانات مستقلة دون نسخ أو حذف بنية Supabase المُدارة...\n'
pg_dump "$SOURCE_DB_URL" --format=custom --data-only --no-owner --no-privileges \
  --schema=public \
  --file="$TMP_DIR/public-data.dump"

pg_dump "$SOURCE_DB_URL" --format=custom --data-only --no-owner --no-privileges \
  --table=auth.users \
  --file="$TMP_DIR/auth-users-data.dump"

pg_dump "$SOURCE_DB_URL" --format=custom --data-only --no-owner --no-privileges \
  --table=auth.identities \
  --file="$TMP_DIR/auth-identities-data.dump"

printf '4) استعادة المستخدمين أولاً ثم بيانات التطبيق، دون --clean أو حذف جداول...\n'
pg_restore --dbname="$RESTORE_DB_URL" --single-transaction --exit-on-error \
  --no-owner --no-privileges "$TMP_DIR/auth-users-data.dump"

pg_restore --dbname="$RESTORE_DB_URL" --single-transaction --exit-on-error \
  --no-owner --no-privileges "$TMP_DIR/auth-identities-data.dump"

pg_restore --dbname="$RESTORE_DB_URL" --single-transaction --exit-on-error \
  --no-owner --no-privileges "$TMP_DIR/public-data.dump"

printf '5) مقارنة الأعداد والبصمات ومجاميع المدين والدائن...\n'
hash_expr() {
  printf "(select md5(coalesce(string_agg(row_hash, '' order by row_hash), '')) from (select md5(to_jsonb(t)::text) as row_hash from %s t) hash_rows)" "$1"
}

CHECK_SQL="select
  (select count(*)::text from auth.users) || '|' || $(hash_expr auth.users) || '|' ||
  (select count(*)::text from auth.identities) || '|' || $(hash_expr auth.identities) || '|' ||
  (select count(*)::text from public.currencies) || '|' || $(hash_expr public.currencies) || '|' ||
  (select count(*)::text from public.organizations) || '|' || $(hash_expr public.organizations) || '|' ||
  (select count(*)::text from public.branches) || '|' || $(hash_expr public.branches) || '|' ||
  (select count(*)::text from public.memberships) || '|' || $(hash_expr public.memberships) || '|' ||
  (select count(*)::text from public.accounts) || '|' || $(hash_expr public.accounts) || '|' ||
  (select count(*)::text from public.cashboxes) || '|' || $(hash_expr public.cashboxes) || '|' ||
  (select count(*)::text from public.journal_entries) || '|' || $(hash_expr public.journal_entries) || '|' ||
  (select count(*)::text from public.journal_lines) || '|' ||
  coalesce((select sum(debit)::text from public.journal_lines), '0') || '|' ||
  coalesce((select sum(credit)::text from public.journal_lines), '0') || '|' || $(hash_expr public.journal_lines) || '|' ||
  (select count(*)::text from public.audit_logs) || '|' || $(hash_expr public.audit_logs) || '|' ||
  (select count(*)::text from public.plans) || '|' || $(hash_expr public.plans) || '|' ||
  (select count(*)::text from public.subscriptions) || '|' || $(hash_expr public.subscriptions) || '|' ||
  (select count(*)::text from public.activation_codes) || '|' || $(hash_expr public.activation_codes) || '|' ||
  (select count(*)::text from public.organization_currencies) || '|' || $(hash_expr public.organization_currencies) || '|' ||
  (select count(*)::text from public.org_settings) || '|' || $(hash_expr public.org_settings) || '|' ||
  (select count(*)::text from public.products) || '|' || $(hash_expr public.products) || '|' ||
  (select count(*)::text from public.invoices) || '|' || $(hash_expr public.invoices) || '|' ||
  (select count(*)::text from public.invoice_lines) || '|' || $(hash_expr public.invoice_lines) || '|' ||
  (select count(*)::text from public.stock_movements) || '|' || $(hash_expr public.stock_movements) || '|' ||
  (select count(*)::text from public.contacts) || '|' || $(hash_expr public.contacts) || '|' ||
  (select count(*)::text from public.contact_transactions) || '|' || $(hash_expr public.contact_transactions) || '|' ||
  (select count(*)::text from public.contact_allocations) || '|' || $(hash_expr public.contact_allocations) || '|' ||
  (select count(*)::text from public.inventory_transfers) || '|' || $(hash_expr public.inventory_transfers)"

SOURCE_SIGNATURE="$(psql "$SOURCE_DB_URL" -X -A -t -v ON_ERROR_STOP=1 -c "$CHECK_SQL")"
RESTORE_SIGNATURE="$(psql "$RESTORE_DB_URL" -X -A -t -v ON_ERROR_STOP=1 -c "$CHECK_SQL")"

printf 'المصدر    : %s\n' "$SOURCE_SIGNATURE"
printf 'المستعاد  : %s\n' "$RESTORE_SIGNATURE"

[[ "$SOURCE_SIGNATURE" == "$RESTORE_SIGNATURE" ]] || die "فشل التحقق: بصمة البيانات أو المجاميع لا تتطابق."

printf 'BACKUP_RESTORE_VERIFIED_OK\n'
