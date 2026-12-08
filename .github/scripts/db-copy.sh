#!/bin/sh
# Runs inside the db-move Job. Dumps the source database, proves the dump restores
# into a scratch server, and with MODE=load restores it into the target.
# Only table names and row counts are printed; tool errors stay on the volume.
set -eu
umask 077

: "${MODE:?}" "${SOURCE_URL:?}"
BACKUP_DIR="${BACKUP_DIR:-/backup}"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
dump="$BACKUP_DIR/$stamp.dump"
errors="$BACKUP_DIR/$stamp.errors.log"
work=$(mktemp -d)

say() { echo "[db-copy] $*"; }
fail() { say "FAILED: $* (details in $errors on the db-move-backup volume)"; exit 1; }

# One "schema.table|rows" line per table.
counts() {
  psql -X -At -v ON_ERROR_STOP=1 -d "$1" <<'SQL' 2>>"$errors"
SELECT format('SELECT %L, count(*) FROM %I.%I', schemaname || '.' || tablename, schemaname, tablename)
FROM pg_tables
WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
ORDER BY schemaname, tablename
\gexec
SQL
}

counts "$SOURCE_URL" > "$work/before" || fail "counting the source"
[ -s "$work/before" ] || fail "the source has no tables"
pg_dump --format=custom --file="$dump" "$SOURCE_URL" 2>>"$errors" || fail "pg_dump"
counts "$SOURCE_URL" > "$work/after" || fail "counting the source after the dump"
say "backup written to $dump"

initdb -D "$work/pg" -U postgres --auth=trust >/dev/null 2>>"$errors" || fail "initdb for the restore test"
pg_ctl -D "$work/pg" -o "-k $work -c listen_addresses=''" -l "$work/pg.log" -w start >/dev/null 2>>"$errors" \
  || fail "starting the restore-test server"
trap 'pg_ctl -D "$work/pg" -m immediate stop >/dev/null 2>&1 || true' EXIT
createdb -h "$work" -U postgres restoretest 2>>"$errors" || fail "creating the restore-test database"
pg_restore --no-owner --no-privileges --exit-on-error -h "$work" -U postgres -d restoretest "$dump" 2>>"$errors" \
  || fail "restoring the backup into the restore-test server"
counts "host=$work user=postgres dbname=restoretest" > "$work/restored" || fail "counting the restore test"

# The source can be live during MODE=backup, so a restored table has to fall
# between the counts taken before and after the dump.
awk -F'|' '
  FILENAME == ARGV[1] { before[$1] = $2; next }
  FILENAME == ARGV[2] { after[$1] = $2; next }
  { restored[$1] = $2 }
  END {
    for (t in before) {
      lo = before[t] + 0; hi = after[t] + 0
      if (lo > hi) { x = lo; lo = hi; hi = x }
      if (!(t in restored) || restored[t] + 0 < lo || restored[t] + 0 > hi) {
        printf "[db-copy] mismatch %s: source %s then %s, restored %s\n", t, before[t], after[t], (t in restored ? restored[t] : "missing")
        bad = 1
      }
    }
    exit bad
  }' "$work/before" "$work/after" "$work/restored" || fail "restore test row counts"
sed 's/^\([^|]*\)|\(.*\)$/[db-copy] restore test ok \1: \2 rows/' "$work/restored"

[ "$MODE" = load ] || { say "done: backup restore-tested, nothing else changed"; exit 0; }

: "${TARGET_URL:?}"
cmp -s "$work/before" "$work/after" || fail "the source changed during the dump; is the app still running"
pg_restore --clean --if-exists --no-owner --no-privileges --exit-on-error -d "$TARGET_URL" "$dump" 2>>"$errors" \
  || fail "restoring into the target"
counts "$TARGET_URL" > "$work/target" || fail "counting the target"
cmp -s "$work/before" "$work/target" || fail "target row counts differ from the source"
say "done: target holds the same $(wc -l < "$work/target" | tr -d ' ') tables with the same row counts"
