#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for restore.sh. No network, no real database, no real site:
# the mysql/psql clients and tools/db_bk.sh are stubbed and the shell LOGIC is
# asserted (archive verification, refusal paths, pre-restore snapshot,
# rollback, secret handling).
# Run: tools/test_restore.sh (called by tools/offline/meta.sh)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# shellcheck source=test_lib.sh
. "$(cd "$(dirname "$0")" && pwd)/test_lib.sh"

# --------------------------------------------------------------- sandbox
# restore.sh resolves everything relative to its own location (it pushd's into
# tools/), so build a throwaway copy of that layout instead of running against
# the real repo root.
SITE="$work/site"
mkdir -p "$SITE/tools" "$SITE/include" "$work/tmp" "$work/backup" "$work/wwwroot"
cp "$ROOT/restore.sh" "$SITE/restore.sh"
# The real libraries (colour, common, check_dir, verynginx) - restore.sh sources
# them from ./include, and stubbing them would test the stub, not the wiring.
cp -a "$ROOT/include/." "$SITE/include/"

FAKE_DB="$work/fakedb"
mkdir -p "$FAKE_DB/bin" "$FAKE_DB/support-files"

DB_LIST="$work/db-list"
: > "$DB_LIST"

cat > "$FAKE_DB/bin/mysql" <<'EOF'
#!/usr/bin/env bash
printf 'argv:%s\n' "$*" >> "$FAKE_MYSQL_LOG"
printf 'pwd:%s\n' "${MYSQL_PWD:-}" >> "$FAKE_MYSQL_LOG"
# -e means the statement is on argv; otherwise it arrives on stdin.
case "$*" in
  *"-e "*)
    case "$*" in
      *"SHOW DATABASES"*) cat "$FAKE_DB_LIST" 2>/dev/null; exit 0 ;;
    esac
    exit 0 ;;
esac
stdin_data=$(cat)
printf 'stdin:%s\n' "${stdin_data}" >> "$FAKE_MYSQL_LOG"
case "${stdin_data}" in
  *"information_schema.schemata"*)
    [ -n "${FAKE_CHARSET:-}" ] && printf '%s\n' "${FAKE_CHARSET}"
    exit 0 ;;
  *"CREATE DATABASE"*)
    name=$(printf '%s' "${stdin_data}" | sed -n 's/.*CREATE DATABASE[^`"]*[`"]\([A-Za-z0-9._-]*\)[`"].*/\1/p' | head -n 1)
    [ -n "${name}" ] && printf '%s\n' "${name}" >> "$FAKE_DB_LIST"
    exit "${FAKE_DDL_RC:-0}" ;;
  *"DROP DATABASE"*)
    name=$(printf '%s' "${stdin_data}" | sed -n 's/.*DROP DATABASE[^`"]*[`"]\([A-Za-z0-9._-]*\)[`"].*/\1/p' | head -n 1)
    [ -n "${name}" ] && grep -vxF "${name}" "$FAKE_DB_LIST" > "$FAKE_DB_LIST.tmp" && mv "$FAKE_DB_LIST.tmp" "$FAKE_DB_LIST"
    exit "${FAKE_DDL_RC:-0}" ;;
esac
# Anything else is the dump import.
exit "${FAKE_IMPORT_RC:-0}"
EOF

cat > "$FAKE_DB/bin/mysqldump" <<'EOF'
#!/usr/bin/env bash
printf 'mysqldump:%s\n' "$*" >> "$FAKE_MYSQL_LOG"
exit 0
EOF

# detect_backup_engine() requires an executable mysqldump, and check_dir.sh
# requires support-files/ to consider the tree installed.
chmod +x "$FAKE_DB/bin/mysql" "$FAKE_DB/bin/mysqldump"

cat > "$SITE/tools/db_bk.sh" <<'EOF'
#!/usr/bin/env bash
printf 'db_bk:%s\n' "$*" >> "$FAKE_DBBK_LOG"
exit "${FAKE_DBBK_RC:-0}"
EOF
chmod +x "$SITE/tools/db_bk.sh"

cat > "$SITE/options.conf" <<EOF
mysql_install_dir=${FAKE_DB}
mariadb_install_dir=${work}/no-mariadb
pgsql_install_dir=${work}/no-pgsql
nginx_install_dir=${work}/no-nginx
tengine_install_dir=${work}/no-tengine
openresty_install_dir=${work}/no-openresty
verynginx_install_dir=${work}/no-verynginx
wwwroot_dir=${work}/wwwroot
backup_dir=${work}/backup
expired_days=5
dbrootpwd='S3cret-Pwd'
dbpostgrespwd='Pg-S3cret'
EOF

# restore.sh refuses to run as non-root; CI runners are not root.
FAKE_ROOT_ENV="$work/fake-root-env"
cat > "$FAKE_ROOT_ENV" <<'EOF'
id() {
  if [ "$#" -eq 1 ] && [ "$1" = "-u" ]; then
    echo 0
  else
    command id "$@"
  fi
}
EOF

export FAKE_MYSQL_LOG="$work/mysql.log"
export FAKE_DBBK_LOG="$work/dbbk.log"
export FAKE_DB_LIST="$DB_LIST"
: > "$FAKE_MYSQL_LOG"
: > "$FAKE_DBBK_LOG"

# run_restore <args...> -> stdout+stderr in $OUT, rc in $RC
OUT=""
RC=0
run_restore() {
  RC=0
  OUT=$(cd "$SITE" && TMPDIR="$work/tmp" TERM='' BASH_ENV="$FAKE_ROOT_ENV" \
        timeout 20 bash "$SITE/restore.sh" "$@" 2>&1 </dev/null) || RC=$?
  return 0
}

# The stub clients read their knobs from the environment; set and clear them
# explicitly (a `VAR=x func` prefix would leak into every later call).
with_stub() {
  # with_stub <VAR>=<value> -- <restore args...>
  local assign=$1
  shift
  [ "$1" = "--" ] && shift
  local name=${assign%%=*} value=${assign#*=}
  export "${name}=${value}"
  run_restore "$@"
  unset "${name}"
}

reset_logs() {
  : > "$FAKE_MYSQL_LOG"
  : > "$FAKE_DBBK_LOG"
}

# make_dump <db-name> <archive-path> [footer]
# An explicitly EMPTY footer builds a truncated dump; only an OMITTED third
# argument gets the default (${3-...}, not ${3:-...}, which would treat "" as
# unset and silently re-add the footer).
make_dump() {
  local name=$1 archive=$2 footer=${3--- Dump completed on 2026-01-01  1:00:00}
  local build="$work/build.$$"
  rm -rf "$build"; mkdir -p "$build"
  {
    printf -- '-- MySQL dump\n'
    printf -- 'CREATE TABLE t (id INT);\n'
    printf -- "INSERT INTO t VALUES (1, 'restore-marker-42');\n"
    [ -n "${footer}" ] && printf -- '%s\n' "${footer}"
  } > "$build/DB_${name}_20260101_010101.sql"
  tar -czf "${archive}" -C "$build" "DB_${name}_20260101_010101.sql"
  rm -rf "$build"
}

# make_site_archive <site> <archive-path> [extra-member]
make_site_archive() {
  local site=$1 archive=$2 extra=$3
  local build="$work/build.$$"
  rm -rf "$build"; mkdir -p "$build/${site}"
  printf 'restore-web-marker-42\n' > "$build/${site}/marker.txt"
  tar -czf "${archive}" -C "$build" "./${site}"
  if [ -n "${extra}" ]; then
    # Re-pack with an additional hostile member.
    mkdir -p "$build/evil"
    printf 'pwned\n' > "$build/evil/pwned.txt"
    tar -czf "${archive}" -C "$build" "./${site}" "${extra}"
  fi
  rm -rf "$build"
}

echo "== CLI guards =="
reset_logs
run_restore --db
[ "$RC" -ne 0 ] && grep -qF -- "--db requires a value" <<< "$OUT" \
  && ok "--db without a value is refused" \
  || ko "--db missing-value guard failed (rc=$RC): $(tail -2 <<< "$OUT" | tr '\n' ' ')"

run_restore --web
[ "$RC" -ne 0 ] && grep -qF -- "--web requires a value" <<< "$OUT" \
  && ok "--web without a value is refused" \
  || ko "--web missing-value guard failed (rc=$RC)"

run_restore --file
[ "$RC" -ne 0 ] && grep -qF -- "--file requires a value" <<< "$OUT" \
  && ok "--file without a value is refused" \
  || ko "--file missing-value guard failed (rc=$RC)"

run_restore --bogus
[ "$RC" -ne 0 ] && grep -qF -- "Unknown option" <<< "$OUT" \
  && ok "an unknown option is refused" \
  || ko "unknown-option guard failed (rc=$RC)"

run_restore --drop-db
[ "$RC" -ne 0 ] && grep -qF -- "Nothing to restore" <<< "$OUT" \
  && ok "flags without a target are refused" \
  || ko "no-target guard failed (rc=$RC)"

run_restore --db "evil;drop" --yes
[ "$RC" -ne 0 ] && grep -qF -- "unsafe database name" <<< "$OUT" \
  && ok "an unsafe database name is refused before anything is touched" \
  || ko "unsafe-name guard failed (rc=$RC)"
[ ! -s "$FAKE_MYSQL_LOG" ] \
  && ok "the unsafe name never reached the database client" \
  || ko "the unsafe name reached the database client: $(head -1 "$FAKE_MYSQL_LOG")"

echo "== archive discovery and verification =="
reset_logs
run_restore --db nosuchdb --yes
[ "$RC" -ne 0 ] && grep -qF -- "No archive for database nosuchdb" <<< "$OUT" \
  && ok "a missing archive is reported, not guessed" \
  || ko "missing-archive path failed (rc=$RC)"

# A truncated dump (no mysqldump footer) must be refused BEFORE any DDL.
reset_logs
make_dump trunc "$work/backup/DB_trunc_20260101_010101.tgz" ""
run_restore --db trunc --yes
[ "$RC" -ne 0 ] && grep -qF -- "truncated" <<< "$OUT" \
  && ok "a dump without the 'Dump completed' footer is refused" \
  || ko "footer guard failed (rc=$RC): $(tail -3 <<< "$OUT" | tr '\n' ' ')"
if grep -qE 'stdin:.*(CREATE|DROP) DATABASE' "$FAKE_MYSQL_LOG"; then
  ko "a truncated dump still issued DDL"
else
  ok "a truncated dump issues no DDL"
fi

# A member outside the expected database name means a mislabelled archive.
reset_logs
mkdir -p "$work/build.other"
printf -- '-- Dump completed\n' > "$work/build.other/DB_other_20260101_010101.sql"
tar -czf "$work/backup/DB_mixed_20260101_010101.tgz" -C "$work/build.other" "DB_other_20260101_010101.sql"
run_restore --db mixed --yes
[ "$RC" -ne 0 ] && grep -qF -- "unexpected member" <<< "$OUT" \
  && ok "an archive holding another database's dump is refused" \
  || ko "member-name guard failed (rc=$RC)"

# Path traversal: a member that would escape the staging directory. GNU tar
# strips '..' on creation unless -P is given, which is exactly how a hostile
# archive would have been produced.
reset_logs
mkdir -p "$work/build.trav"
printf -- '-- Dump completed\n' > "$work/build.trav/DB_trav_20260101_010101.sql"
printf 'pwned\n' > "$work/evil.sql"
tar -cPf "$work/trav.tar" -C "$work/build.trav" "DB_trav_20260101_010101.sql" "../evil.sql" 2>/dev/null
gzip -cf "$work/trav.tar" > "$work/backup/DB_trav_20260101_010101.tgz"
run_restore --db trav --yes
[ "$RC" -ne 0 ] && grep -qE "parent-directory member rejected|failed verification" <<< "$OUT" \
  && ok "an archive with a '..' member is refused" \
  || ko "traversal guard failed (rc=$RC): $(tail -3 <<< "$OUT" | tr '\n' ' ')"
# Extraction happens under $work/tmp/lnmp-restore.XXXXXX, so '../evil.sql' would
# land in $work/tmp. The source copy at $work/evil.sql is expected to exist.
[ ! -e "$work/tmp/evil.sql" ] \
  && ok "the '..' member was never written outside the staging directory" \
  || ko "the '..' member escaped the staging directory"

# Link escape: the member NAME is innocent, the TARGET is not. A later member
# writing through that link would land outside the staging directory, so the
# archive must be refused on the link alone. This runs on a WEBSITE archive
# because a database archive is already rejected by the stricter
# one-.sql-member rule, which would mask the link guard.
reset_logs
mkdir -p "$work/build.link/site4"
printf 'restore-web-marker-42\n' > "$work/build.link/site4/marker.txt"
ln -s /etc/passwd "$work/build.link/site4/passwd"
tar -czf "$work/backup/Web_site4_20260101_01.tgz" -C "$work/build.link" "./site4" 2>/dev/null
run_restore --web site4 --yes
[ "$RC" -ne 0 ] && grep -qE "absolute link target rejected|failed verification" <<< "$OUT" \
  && ok "a site archive with an absolute symlink target is refused" \
  || ko "link-target guard failed (rc=$RC): $(tail -3 <<< "$OUT" | tr '\n' ' ')"
[ ! -e "$work/wwwroot/site4" ] \
  && ok "the link-carrying archive never reached the docroot" \
  || ko "the link-carrying archive reached the docroot"

echo "== confirmation gate =="
reset_logs
make_dump gate "$work/backup/DB_gate_20260101_010101.tgz"
run_restore --db gate
[ "$RC" -ne 0 ] && grep -qF -- "without --yes" <<< "$OUT" \
  && ok "a non-interactive restore without --yes is refused" \
  || ko "--yes gate failed (rc=$RC): $(tail -2 <<< "$OUT" | tr '\n' ' ')"
# A read-only existence probe (SHOW DATABASES) may already have run - it
# decides the PostgreSQL guard and the dry-run report. What must NOT happen is
# any statement that changes state, or a snapshot of the live data.
if grep -q '^stdin:' "$FAKE_MYSQL_LOG" || [ -s "$FAKE_DBBK_LOG" ]; then
  ko "the refused run still changed state: $(head -2 "$FAKE_MYSQL_LOG" | tr '\n' ' ')"
else
  ok "the refused run issues no statement and takes no snapshot"
fi

echo "== dry run =="
reset_logs
run_restore --db gate --dry-run --yes
[ "$RC" -eq 0 ] && grep -qF -- "[dry-run]" <<< "$OUT" \
  && ok "--dry-run reports the plan and exits 0" \
  || ko "--dry-run failed (rc=$RC): $(tail -3 <<< "$OUT" | tr '\n' ' ')"
if grep -qE 'stdin:' "$FAKE_MYSQL_LOG"; then
  ko "--dry-run still issued statements"
else
  ok "--dry-run issues no statements"
fi

echo "== happy path: database does not exist =="
reset_logs
: > "$DB_LIST"
run_restore --db gate --yes
[ "$RC" -eq 0 ] \
  && ok "restoring into a new database exits 0" \
  || ko "restore into a new database failed (rc=$RC): $(tail -5 <<< "$OUT" | tr '\n' ' ')"
grep -q 'stdin:.*CREATE DATABASE' "$FAKE_MYSQL_LOG" \
  && ok "the database is created before the import" \
  || ko "no CREATE DATABASE was issued"
grep -q 'restore-marker-42' "$FAKE_MYSQL_LOG" \
  && ok "the dump content reached the client" \
  || ko "the dump content never reached the client"
[ ! -s "$FAKE_DBBK_LOG" ] \
  && ok "no pre-restore snapshot is taken for a database that does not exist" \
  || ko "a pre-restore snapshot was taken for a nonexistent database"

echo "== happy path: existing database =="
reset_logs
printf 'gate\n' > "$DB_LIST"
run_restore --db gate --yes
[ "$RC" -eq 0 ] \
  && ok "restoring over an existing database exits 0" \
  || ko "restore over an existing database failed (rc=$RC): $(tail -5 <<< "$OUT" | tr '\n' ' ')"
grep -q 'db_bk:gate' "$FAKE_DBBK_LOG" \
  && ok "the current state is snapshotted before the import" \
  || ko "no pre-restore snapshot was taken"
if grep -qE 'stdin:.*DROP DATABASE' "$FAKE_MYSQL_LOG"; then
  ko "an existing database was dropped without --drop-db"
else
  ok "an existing database is not dropped without --drop-db"
fi

echo "== pre-restore failure aborts before any change =="
reset_logs
printf 'gate\n' > "$DB_LIST"
with_stub FAKE_DBBK_RC=1 -- --db gate --yes
[ "$RC" -ne 0 ] && grep -qF -- "Pre-restore backup of gate failed" <<< "$OUT" \
  && ok "a failed pre-restore snapshot aborts the restore" \
  || ko "pre-restore failure was not fatal (rc=$RC)"
if grep -q 'restore-marker-42' "$FAKE_MYSQL_LOG"; then
  ko "the dump was imported even though the pre-restore snapshot failed"
else
  ok "nothing was imported after a failed pre-restore snapshot"
fi

echo "== --drop-db recreates with the original charset =="
reset_logs
printf 'gate\n' > "$DB_LIST"
with_stub "FAKE_CHARSET=$(printf 'utf8mb4\tutf8mb4_general_ci')" -- --db gate --drop-db --yes
[ "$RC" -eq 0 ] \
  && ok "--drop-db restore exits 0" \
  || ko "--drop-db restore failed (rc=$RC): $(tail -5 <<< "$OUT" | tr '\n' ' ')"
grep -q 'stdin:.*DROP DATABASE' "$FAKE_MYSQL_LOG" \
  && ok "--drop-db drops the database" \
  || ko "--drop-db did not drop the database"
grep -q 'DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci' "$FAKE_MYSQL_LOG" \
  && ok "--drop-db recreates with the original charset/collation" \
  || ko "--drop-db lost the original charset: $(grep -i 'CREATE DATABASE' "$FAKE_MYSQL_LOG" | head -1)"

echo "== import failure is reported =="
reset_logs
printf 'gate\n' > "$DB_LIST"
with_stub FAKE_IMPORT_RC=1 -- --db gate --yes
[ "$RC" -ne 0 ] \
  && ok "a failed import makes restore.sh exit non-zero" \
  || ko "a failed import still exited 0"

echo "== secrets never reach argv =="
reset_logs
printf 'gate\n' > "$DB_LIST"
run_restore --db gate --yes
if grep '^argv:' "$FAKE_MYSQL_LOG" | grep -qF 'S3cret-Pwd'; then
  ko "the database password leaked into the client argv"
else
  ok "the database password stays out of the client argv"
fi
grep -q 'pwd:S3cret-Pwd' "$FAKE_MYSQL_LOG" \
  && ok "the client receives the password in its environment" \
  || ko "the client never received MYSQL_PWD"

echo "== PostgreSQL refuses to restore over an existing database =="
reset_logs
PG_FAKE="$work/fakepg"
mkdir -p "$PG_FAKE/bin"
cat > "$PG_FAKE/bin/psql" <<'EOF'
#!/usr/bin/env bash
printf 'psql:%s\n' "$*" >> "$FAKE_PG_LOG"
case "$*" in
  *"-tAc"*) printf 'pgdb\n' ;;
esac
exit 0
EOF
cat > "$PG_FAKE/bin/pg_dump" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$PG_FAKE/bin/psql" "$PG_FAKE/bin/pg_dump"
export FAKE_PG_LOG="$work/pg.log"
: > "$FAKE_PG_LOG"
sed -i "s#^pgsql_install_dir=.*#pgsql_install_dir=${PG_FAKE}#" "$SITE/options.conf"
# The MySQL tree must disappear for detect_backup_engine to pick pgsql.
mv "$FAKE_DB/bin/mysqldump" "$FAKE_DB/bin/mysqldump.off"
make_dump pgdb "$work/backup/DB_pgdb_20260101_010101.tgz"
run_restore --db pgdb --yes
[ "$RC" -ne 0 ] && grep -qF -- "needs --drop-db" <<< "$OUT" \
  && ok "PostgreSQL refuses to restore over an existing database without --drop-db" \
  || ko "PostgreSQL overwrite guard failed (rc=$RC): $(tail -3 <<< "$OUT" | tr '\n' ' ')"
mv "$FAKE_DB/bin/mysqldump.off" "$FAKE_DB/bin/mysqldump"
sed -i "s#^pgsql_install_dir=.*#pgsql_install_dir=${work}/no-pgsql#" "$SITE/options.conf"

echo "== website restore =="
reset_logs
make_site_archive site1 "$work/backup/Web_site1_20260101_01.tgz"
mkdir -p "$work/wwwroot/site1"
printf 'current-content\n' > "$work/wwwroot/site1/old.txt"
run_restore --web site1 --yes
[ "$RC" -eq 0 ] \
  && ok "website restore exits 0" \
  || ko "website restore failed (rc=$RC): $(tail -5 <<< "$OUT" | tr '\n' ' ')"
grep -q 'restore-web-marker-42' "$work/wwwroot/site1/marker.txt" 2>/dev/null \
  && ok "the archived content is back in place" \
  || ko "the archived content is missing"
[ ! -e "$work/wwwroot/site1/old.txt" ] \
  && ok "the replaced content is gone from the live site" \
  || ko "the replaced content is still in the live site"
if find "$work/backup/prerestore" -name 'old.txt' -print -quit 2>/dev/null | grep -q .; then
  ok "the previous site directory is kept under backup_dir/prerestore"
else
  ko "the previous site directory was not preserved"
fi

# An archive carrying another site's files must be refused outright.
reset_logs
make_site_archive site2 "$work/backup/Web_site2_20260101_01.tgz" "./evil"
run_restore --web site2 --yes
[ "$RC" -ne 0 ] && grep -qE "unexpected member outside|failed verification" <<< "$OUT" \
  && ok "a site archive carrying foreign members is refused" \
  || ko "site member-prefix guard failed (rc=$RC): $(tail -3 <<< "$OUT" | tr '\n' ' ')"
[ ! -e "$work/wwwroot/evil" ] \
  && ok "the foreign member was never written to the docroot" \
  || ko "the foreign member reached the docroot"

echo "== website mirror restore =="
reset_logs
mkdir -p "$work/backup/site3"
printf 'mirror-marker-42\n' > "$work/backup/site3/marker.txt"
run_restore --web site3 --yes
[ "$RC" -eq 0 ] && grep -q 'mirror-marker-42' "$work/wwwroot/site3/marker.txt" 2>/dev/null \
  && ok "a mirrored (too-large-to-archive) site restores from its mirror" \
  || ko "mirror restore failed (rc=$RC): $(tail -5 <<< "$OUT" | tr '\n' ' ')"

echo "== --list =="
run_restore --list
[ "$RC" -eq 0 ] && grep -q 'DB_gate_20260101_010101.tgz' <<< "$OUT" \
  && ok "--list shows the database archives" \
  || ko "--list failed (rc=$RC)"
grep -q 'Web_site1_20260101_01.tgz' <<< "$OUT" \
  && ok "--list shows the website archives" \
  || ko "--list omitted the website archives"

echo "== no staging directory is left behind =="
leftover=$(find "$work/tmp" -maxdepth 1 -name 'lnmp-restore.*' -print 2>/dev/null | wc -l)
[ "${leftover}" -eq 0 ] \
  && ok "every staging directory was cleaned up" \
  || ko "${leftover} staging directories were left behind"

test_summary "restore.sh offline tests" || exit 1
