#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/backup_restore_check.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

BIN_DIR="$TMP_DIR/bin"
mkdir -p "$BIN_DIR"

cat > "$BIN_DIR/psql" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
connection="$1"
query=""
while (($#)); do
  if [[ "$1" == "-c" ]]; then
    query="$2"
    break
  fi
  shift
done

if [[ "$query" == *"current_database"* ]]; then
  if [[ "$FAKE_SAME_DATABASE" == "1" ]]; then
    printf '127.0.0.1|5432|same-db\n'
  elif [[ "$connection" == "source://db" ]]; then
    printf '127.0.0.1|5432|source-db\n'
  else
    printf '127.0.0.1|5432|restore-db\n'
  fi
elif [[ "$query" == *"to_regclass"* ]]; then
  if [[ "$FAKE_TARGET_NONEMPTY" == "1" ]]; then
    printf 'mock target is not empty\n' >&2
    exit 23
  fi
elif [[ "$connection" == "source://db" ]]; then
  printf '%s\n' "$FAKE_SOURCE_SIG"
else
  printf '%s\n' "$FAKE_RESTORE_SIG"
fi
MOCK
chmod +x "$BIN_DIR/psql"

cat > "$BIN_DIR/pg_dump" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$FAKE_PG_DUMP_FAIL" == "1" ]]; then
  exit 31
fi
for arg in "$@"; do
  case "$arg" in
    --file=*)
      file_path="$(printf '%s' "$arg" | sed 's/^--file=//')"
      : > "$file_path"
      ;;
  esac
done
MOCK
chmod +x "$BIN_DIR/pg_dump"

cat > "$BIN_DIR/pg_restore" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
for arg in "$@"; do
  if [[ "$arg" == "--clean" || "$arg" == "--clean="* ]]; then
    printf 'unsafe --clean option detected\n' >&2
    exit 80
  fi
done
printf '%s\n' "$*" >> "$FAKE_PG_RESTORE_LOG"
if [[ "$FAKE_PG_RESTORE_FAIL" == "1" ]]; then
  exit 32
fi
if [[ -n "${FAKE_PG_RESTORE_FAIL_ON:-}" && "$*" == *"$FAKE_PG_RESTORE_FAIL_ON"* ]]; then
  exit 33
fi
MOCK
chmod +x "$BIN_DIR/pg_restore"

export PATH="$BIN_DIR:$PATH"
export SOURCE_DB_URL="source://db"
export RESTORE_DB_URL="restore://db"
export FAKE_PG_RESTORE_LOG="$TMP_DIR/restore.log"
export FAKE_SAME_DATABASE=0
export FAKE_TARGET_NONEMPTY=0
export FAKE_PG_DUMP_FAIL=0
export FAKE_PG_RESTORE_FAIL=0
export FAKE_PG_RESTORE_FAIL_ON=""
export FAKE_SOURCE_SIG="source-signature"
export FAKE_RESTORE_SIG="source-signature"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

expect_failure() {
  local label="$1"
  shift
  if env "$@" bash "$SCRIPT" >"$TMP_DIR/case.log" 2>&1; then
    fail "$label should have failed"
  fi
}

: > "$FAKE_PG_RESTORE_LOG"
bash "$SCRIPT" >"$TMP_DIR/success.log" 2>&1
grep -q 'BACKUP_RESTORE_VERIFIED_OK' "$TMP_DIR/success.log" || fail "success marker missing"
[[ "$(wc -l < "$FAKE_PG_RESTORE_LOG" | tr -d ' ')" == "3" ]] || fail "expected three restore phases"
grep -q 'auth-users-data.dump' "$FAKE_PG_RESTORE_LOG" || fail "auth users restore missing"
grep -q 'auth-identities-data.dump' "$FAKE_PG_RESTORE_LOG" || fail "auth identities restore missing"
grep -q 'public-data.dump' "$FAKE_PG_RESTORE_LOG" || fail "public data restore missing"
if grep -q -- '--clean' "$FAKE_PG_RESTORE_LOG"; then
  fail "restore must never use --clean"
fi

: > "$FAKE_PG_RESTORE_LOG"
expect_failure "pg_dump failure" "PATH=$PATH" "SOURCE_DB_URL=$SOURCE_DB_URL" "RESTORE_DB_URL=$RESTORE_DB_URL" "FAKE_PG_RESTORE_LOG=$FAKE_PG_RESTORE_LOG" "FAKE_SAME_DATABASE=0" "FAKE_TARGET_NONEMPTY=0" "FAKE_PG_DUMP_FAIL=1" "FAKE_PG_RESTORE_FAIL=0" "FAKE_SOURCE_SIG=$FAKE_SOURCE_SIG" "FAKE_RESTORE_SIG=$FAKE_RESTORE_SIG"
[[ ! -s "$FAKE_PG_RESTORE_LOG" ]] || fail "restore started after a failed dump"

: > "$FAKE_PG_RESTORE_LOG"
expect_failure "pg_restore failure" "PATH=$PATH" "SOURCE_DB_URL=$SOURCE_DB_URL" "RESTORE_DB_URL=$RESTORE_DB_URL" "FAKE_PG_RESTORE_LOG=$FAKE_PG_RESTORE_LOG" "FAKE_SAME_DATABASE=0" "FAKE_TARGET_NONEMPTY=0" "FAKE_PG_DUMP_FAIL=0" "FAKE_PG_RESTORE_FAIL=1" "FAKE_SOURCE_SIG=$FAKE_SOURCE_SIG" "FAKE_RESTORE_SIG=$FAKE_RESTORE_SIG"
[[ "$(wc -l < "$FAKE_PG_RESTORE_LOG" | tr -d ' ')" == "1" ]] || fail "script did not stop at the failed restore phase"
: > "$FAKE_PG_RESTORE_LOG"
expect_failure "auth identities restore failure" "PATH=$PATH" "SOURCE_DB_URL=$SOURCE_DB_URL" "RESTORE_DB_URL=$RESTORE_DB_URL" "FAKE_PG_RESTORE_LOG=$FAKE_PG_RESTORE_LOG" "FAKE_SAME_DATABASE=0" "FAKE_TARGET_NONEMPTY=0" "FAKE_PG_DUMP_FAIL=0" "FAKE_PG_RESTORE_FAIL=0" "FAKE_PG_RESTORE_FAIL_ON=auth-identities-data.dump" "FAKE_SOURCE_SIG=$FAKE_SOURCE_SIG" "FAKE_RESTORE_SIG=$FAKE_RESTORE_SIG"
[[ "$(wc -l < "$FAKE_PG_RESTORE_LOG" | tr -d ' ')" == "2" ]] || fail "script did not stop after the failed auth identities restore"

: > "$FAKE_PG_RESTORE_LOG"
expect_failure "public data restore failure" "PATH=$PATH" "SOURCE_DB_URL=$SOURCE_DB_URL" "RESTORE_DB_URL=$RESTORE_DB_URL" "FAKE_PG_RESTORE_LOG=$FAKE_PG_RESTORE_LOG" "FAKE_SAME_DATABASE=0" "FAKE_TARGET_NONEMPTY=0" "FAKE_PG_DUMP_FAIL=0" "FAKE_PG_RESTORE_FAIL=0" "FAKE_PG_RESTORE_FAIL_ON=public-data.dump" "FAKE_SOURCE_SIG=$FAKE_SOURCE_SIG" "FAKE_RESTORE_SIG=$FAKE_RESTORE_SIG"
[[ "$(wc -l < "$FAKE_PG_RESTORE_LOG" | tr -d ' ')" == "3" ]] || fail "script did not stop after the failed public restore"

expect_failure "same database guard" "PATH=$PATH" "SOURCE_DB_URL=$SOURCE_DB_URL" "RESTORE_DB_URL=$RESTORE_DB_URL" "FAKE_PG_RESTORE_LOG=$FAKE_PG_RESTORE_LOG" "FAKE_SAME_DATABASE=1" "FAKE_TARGET_NONEMPTY=0" "FAKE_PG_DUMP_FAIL=0" "FAKE_PG_RESTORE_FAIL=0" "FAKE_SOURCE_SIG=$FAKE_SOURCE_SIG" "FAKE_RESTORE_SIG=$FAKE_RESTORE_SIG"
expect_failure "non-empty target guard" "PATH=$PATH" "SOURCE_DB_URL=$SOURCE_DB_URL" "RESTORE_DB_URL=$RESTORE_DB_URL" "FAKE_PG_RESTORE_LOG=$FAKE_PG_RESTORE_LOG" "FAKE_SAME_DATABASE=0" "FAKE_TARGET_NONEMPTY=1" "FAKE_PG_DUMP_FAIL=0" "FAKE_PG_RESTORE_FAIL=0" "FAKE_SOURCE_SIG=$FAKE_SOURCE_SIG" "FAKE_RESTORE_SIG=$FAKE_RESTORE_SIG"
expect_failure "signature mismatch" "PATH=$PATH" "SOURCE_DB_URL=$SOURCE_DB_URL" "RESTORE_DB_URL=$RESTORE_DB_URL" "FAKE_PG_RESTORE_LOG=$FAKE_PG_RESTORE_LOG" "FAKE_SAME_DATABASE=0" "FAKE_TARGET_NONEMPTY=0" "FAKE_PG_DUMP_FAIL=0" "FAKE_PG_RESTORE_FAIL=0" "FAKE_SOURCE_SIG=$FAKE_SOURCE_SIG" "FAKE_RESTORE_SIG=wrong-signature"

printf 'backup/restore script tests: PASS\n'
