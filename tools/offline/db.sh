#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# db-common my.cnf/data-dir logic and upgrade_db rollback paths
# Extracted from the former monolithic tools/test_offline.sh; runs standalone
# and is executed by tools/test_offline.sh for CI.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_lib.sh"

# shellcheck disable=SC1090  # _unit_lib is set by _lib.sh, sourced above
. "${_unit_lib}"

echo "== cleanup_mysql_files / cleanup_mariadb_files (include/db-common.sh) =="
_cdir="$work/cleanup"; mkdir -p "$_cdir"; pushd "$_cdir" > /dev/null
export SYS_ARCH_M=x86_64
mkdir -p "mysql-8.4.11-linux-glibc2.28-x86_64" keepme boost_1_85_0 boost_9_9_9
cleanup_mysql_files "8.4.11" "1" >/dev/null 2>&1
[ ! -d "mysql-8.4.11-linux-glibc2.28-x86_64" ] && ok "method 1: glob'd binary tree removed" || ko "method 1 left the tree behind"
[ -d keepme ] && ok "method 1: unrelated dir untouched" || ko "method 1 removed something it should not"
# method 2 must take the boost dir THAT VERSION extracted and leave every other
# boost_* alone - the old unquoted form interpolated whatever was in the var.
cleanup_mysql_files "8.4.11" "2" "1.85.0" >/dev/null 2>&1
[ ! -d boost_1_85_0 ] && ok "method 2: matching boost dir removed" || ko "method 2 left boost_1_85_0"
[ -d boost_9_9_9 ] && ok "method 2: non-matching boost dir preserved" || ko "method 2 deleted boost_9_9_9"
# Regression guard for the empty-boost case: with boost_ver unset the guard
# must short-circuit BEFORE rm, so an unrelated boost_* is never in reach.
mkdir -p "mysql-8.4.11" boost_9_9_9
cleanup_mysql_files "8.4.11" "2" "" >/dev/null 2>&1
[ ! -d "mysql-8.4.11" ] && ok "method 2: tree removed even with empty boost_ver" || ko "empty boost_ver blocked the tree cleanup"
[ -d boost_9_9_9 ] && ok "empty boost_ver does NOT reach any boost_* dir" || ko "empty boost_ver deleted boost_9_9_9"
# NOTE the '-linux-systemd-' infix: mariadb's binary tarball layout differs
# from mysql's (mysql-<ver>-*-<arch>), so a test that omits it matches nothing
# and would pass vacuously while the real cleanup path went untested.
mkdir -p "mariadb-11.4.13-linux-systemd-x86_64"
cleanup_mariadb_files "11.4.13" "1" >/dev/null 2>&1
[ ! -d "mariadb-11.4.13-linux-systemd-x86_64" ] && ok "mariadb method 1: tree removed" || ko "mariadb method 1 left the tree"
popd > /dev/null

echo "== init_mysql_data / init_mariadb_data (include/db-common.sh) =="
# These are the two callbacks that replaced the old `eval "${init_cmd}"` string
# path. They take NO arguments - every path is read from the globals - so the
# only thing worth pinning is that the binary receives exactly the basedir and
# datadir it should. A fake binary records its argv.
_idir="$work/initdb"; mkdir -p "$_idir/bin" "$_idir/scripts" "$_idir/data"
_ARGLOG="$_idir/argv"
for _fake in "$_idir/bin/mysqld" "$_idir/scripts/mysql_install_db"; do
  printf '#!/bin/bash\nprintf "%%s\\n" "$@" > "%s"\nexit 0\n' "$_ARGLOG" > "$_fake"
  chmod +x "$_fake"
done
mysql_install_dir="$_idir"; mysql_data_dir="$_idir/data"
init_mysql_data >/dev/null 2>&1; _rc=$?
[ $_rc -eq 0 ] && ok "init_mysql_data exits 0" || ko "init_mysql_data rc=$_rc"
grep -qx -- "--initialize-insecure" "$_ARGLOG" && ok "mysqld got --initialize-insecure" || ko "missing --initialize-insecure"
grep -qx -- "--user=mysql" "$_ARGLOG" && ok "mysqld got --user=mysql" || ko "missing --user=mysql"
grep -qx -- "--basedir=$_idir" "$_ARGLOG" && ok "mysqld basedir = mysql_install_dir" || ko "wrong basedir: $(tr '\n' ' ' < "$_ARGLOG")"
grep -qx -- "--datadir=$_idir/data" "$_ARGLOG" && ok "mysqld datadir = mysql_data_dir" || ko "wrong datadir: $(tr '\n' ' ' < "$_ARGLOG")"
# init_mariadb_data reads mariadb_data_dir (NOT mysql_data_dir): setting only
# the mysql one leaves --datadir empty, which the assertion below catches.
mariadb_install_dir="$_idir"; mariadb_data_dir="$_idir/data"
init_mariadb_data >/dev/null 2>&1; _rc=$?
[ $_rc -eq 0 ] && ok "init_mariadb_data exits 0" || ko "init_mariadb_data rc=$_rc"
grep -qx -- "--user=mysql" "$_ARGLOG" && ok "mysql_install_db got --user=mysql" || ko "missing --user=mysql"
grep -qx -- "--basedir=$_idir" "$_ARGLOG" && ok "mysql_install_db basedir = mariadb_install_dir" || ko "wrong basedir"
grep -qx -- "--datadir=$_idir/data" "$_ARGLOG" && ok "mysql_install_db datadir = mysql_data_dir" || ko "wrong datadir"
unset mysql_install_dir mysql_data_dir mariadb_install_dir mariadb_data_dir

echo "== config_my_cnf_memory (include/db-common.sh) =="
_mkcnf(){ printf 'innodb_buffer_pool_size = 8G\nmax_connections = 999\n' > "$1"; }
_grepval(){ grep -E "^$2" "$1" | head -1; }
_mkcnf "$work/c.cnf"; config_my_cnf_memory "$work/c.cnf" 512 >/dev/null 2>&1
[ "$(_grepval "$work/c.cnf" innodb_buffer_pool_size)" = "innodb_buffer_pool_size = 128M" ] && ok "512M box -> buffer pool 128M" || ko "got [$(_grepval "$work/c.cnf" innodb_buffer_pool_size)]"
[ "$(_grepval "$work/c.cnf" max_connections)" = "max_connections = 20" ] && ok "512M box -> max_connections 20" || ko "got [$(_grepval "$work/c.cnf" max_connections)]"
_mkcnf "$work/c.cnf"; config_my_cnf_memory "$work/c.cnf" 1024 >/dev/null 2>&1
[ "$(_grepval "$work/c.cnf" max_connections)" = "max_connections = 20" ] && ok "boundary 1024 still uses the low-memory branch (-le)" || ko "got [$(_grepval "$work/c.cnf" max_connections)]"
_mkcnf "$work/c.cnf"; config_my_cnf_memory "$work/c.cnf" 1025 >/dev/null 2>&1
[ "$(_grepval "$work/c.cnf" innodb_buffer_pool_size)" = "innodb_buffer_pool_size = 512M" ] && ok "1025M steps up to the 1-2G branch" || ko "got [$(_grepval "$work/c.cnf" innodb_buffer_pool_size)]"
_mkcnf "$work/c.cnf"; config_my_cnf_memory "$work/c.cnf" 2048 >/dev/null 2>&1
[ "$(_grepval "$work/c.cnf" max_connections)" = "max_connections = 50" ] && ok "boundary 2048 still in the 1-2G branch" || ko "got [$(_grepval "$work/c.cnf" max_connections)]"
_mkcnf "$work/c.cnf"; config_my_cnf_memory "$work/c.cnf" 8192 >/dev/null 2>&1
[ "$(_grepval "$work/c.cnf" innodb_buffer_pool_size)" = "innodb_buffer_pool_size = 8G" ] && ok "8G box: no override (branches are <=2G only)" || ko "8G box was rewritten to [$(_grepval "$work/c.cnf" innodb_buffer_pool_size)]"

echo "== generate_my_cnf (include/db-common.sh) =="
# One common body + engine-specific snippets. These assertions pin the
# differences that used to live in three near-identical heredocs, so a future
# merge cannot silently drop an engine's required directive.
_mycnf_gen(){ LNMP_MY_CNF_TARGET="$1" generate_my_cnf_"$2" /opt/mysql /data/mysql >/dev/null 2>&1; }
_mycnf_gen "$work/my8.cnf" mysql8
_mycnf_gen "$work/my80.cnf" mysql80
_mycnf_gen "$work/maria.cnf" mariadb
for _f in "$work/my8.cnf" "$work/my80.cnf" "$work/maria.cnf"; do
  grep -q '^basedir = /opt/mysql$' "$_f" && grep -q '^datadir = /data/mysql$' "$_f" \
    && ok "$(basename "$_f"): basedir/datadir rendered" \
    || ko "$(basename "$_f"): basedir/datadir missing"
done
grep -q '^innodb_redo_log_capacity = 2G$' "$work/my8.cnf" \
  && ! grep -q '^binlog_format = mixed$' "$work/my8.cnf" \
  && ! grep -q '^default_authentication_plugin' "$work/my8.cnf" \
  && ! grep -q '^query_cache_type' "$work/my8.cnf" \
  && ok "mysql8 uses redo log and omits 8.0/MariaDB-only lines" \
  || ko "mysql8 engine-specific lines are wrong"
grep -q '^default_authentication_plugin = mysql_native_password$' "$work/my80.cnf" \
  && grep -q '^binlog_format = mixed$' "$work/my80.cnf" \
  && grep -q '^innodb_log_file_size = 32M$' "$work/my80.cnf" \
  && grep -q '^innodb_log_files_in_group = 3$' "$work/my80.cnf" \
  && ! grep -q '^innodb_redo_log_capacity' "$work/my80.cnf" \
  && ok "mysql80 uses native auth, binlog_format and log files" \
  || ko "mysql80 engine-specific lines are wrong"
grep -q '^query_cache_type = 1$' "$work/maria.cnf" \
  && grep -q '^expire_logs_days = 7$' "$work/maria.cnf" \
  && ! grep -q '^binlog_expire_logs_seconds' "$work/maria.cnf" \
  && ! grep -q '^\[mysql\]$' "$work/maria.cnf" \
  && ! grep -q '^collation-server' "$work/maria.cnf" \
  && ! grep -q '^explicit_defaults_for_timestamp$' "$work/maria.cnf" \
  && ok "mariadb keeps query cache and its own expire/auth lines" \
  || ko "mariadb engine-specific lines are wrong"
unset _mycnf_gen


echo "== rollback_db_upgrade (include/upgrade_db.sh) =="
# The invariants: a missing *_old_<ts> backup must abort with rc!=0 and say so,
# and a rollback whose old server won't come back must also fail loudly rather
# than report success over a dead database.
wait_for_db_ready(){ return 0; }
_dbi="$work/dbinstall"; _dbd="$work/dbdata"
DB=MySQL; OLD_db_ver="8.4.10"; CSUCCESS=""; CFAILURE=""; CEND=""
rm -rf "$_dbi" "$_dbd"; mkdir -p "$_dbi" "$_dbd" "${_dbi}_old_20250101" "${_dbd}_old_20250101"
rollback_db_upgrade "$_dbi" "$_dbd" "20250101" > "$work/rb1.log" 2>&1; _rc=$?
[ $_rc -eq 0 ] && ok "rollback succeeds with both backups present" || ko "rollback rc=$_rc: $(cat "$work/rb1.log")"
[ -d "$_dbi" ] && [ ! -d "${_dbi}_old_20250101" ] && ok "old install tree moved back into place" || ko "install tree not restored"
[ -d "$_dbd" ] && [ ! -d "${_dbd}_old_20250101" ] && ok "old data dir moved back into place" || ko "data dir not restored"
rm -rf "$_dbi" "$_dbd" "${_dbi}_old_"* "${_dbd}_old_"*; mkdir -p "$_dbi" "$_dbd"
rollback_db_upgrade "$_dbi" "$_dbd" "20250102" > "$work/rb2.log" 2>&1; _rc=$?
[ $_rc -ne 0 ] && ok "rollback aborts when the *_old_* install tree is absent" || ko "rollback reported success with no backup tree"
grep -q 'Rollback failed' "$work/rb2.log" && ok "missing-backup failure is reported to the user" || ko "no 'Rollback failed' message: $(cat "$work/rb2.log")"
rm -rf "$_dbi" "$_dbd" "${_dbi}_old_"* ; mkdir -p "$_dbi" "$_dbd" "${_dbi}_old_20250103"
rollback_db_upgrade "$_dbi" "$_dbd" "20250103" > "$work/rb3.log" 2>&1; _rc=$?
[ $_rc -ne 0 ] && ok "rollback aborts when the *_old_* data dir is absent" || ko "rollback reported success with no data backup"
wait_for_db_ready(){ return 1; }
rm -rf "$_dbi" "$_dbd"; mkdir -p "$_dbi" "$_dbd" "${_dbi}_old_20250104" "${_dbd}_old_20250104"
rollback_db_upgrade "$_dbi" "$_dbd" "20250104" > "$work/rb4.log" 2>&1; _rc=$?
[ $_rc -ne 0 ] && ok "rollback fails when the restored server will not start" || ko "reported success over a database that cannot start"
grep -q 'could not be restarted' "$work/rb4.log" && ok "unstartable-restore failure names the cause" || ko "message missing: $(cat "$work/rb4.log")"
grep -Fq "$_dbi" "$work/rb4.log" && grep -Fq "$_dbd" "$work/rb4.log" && ok "failure message points at the restored install and data dirs" || ko "restored data location not mentioned in: $(cat "$work/rb4.log")"
rm -rf "$_dbi" "$_dbd" "${_dbi}_old_"* "${_dbd}_old_"*
unset -f wait_for_db_ready pidof

# [ -x ] is unreliable on Windows checkouts (MSYS exec-bit emulation):
# the fixtures below chmod +x and the function under test probes [ -x ].
# Skip the section where that probe cannot be trusted - CI on Linux
# (the authoritative gate) still runs it.
_xp="$work/xprobe"; mkdir -p "$_xp"; : > "$_xp/f"; chmod +x "$_xp/f"
if [ -x "$_xp/f" ]; then
echo "== detect_backup_engine (include/check_dir.sh) =="
# The bug this function exists for: on a PostgreSQL-only host db_install_dir
# is EMPTY (check_dir.sh only ever assigns it from a MySQL/MariaDB tree), so
# the old tools/db_bk.sh built "/bin/mysql", the existence probe never matched
# and every PostgreSQL database was reported as missing - i.e. never backed up.
pushd "$ROOT" > /dev/null || exit 97
. ./include/check_dir.sh
popd > /dev/null

_eng="$work/engine"; rm -rf "$_eng"
_mk_mysqldump(){ mkdir -p "$1/bin"; : > "$1/bin/mysqldump"; chmod +x "$1/bin/mysqldump"; }
_mk_pgsql(){ mkdir -p "$1/bin"; : > "$1/bin/pg_dump"; : > "$1/bin/psql"; chmod +x "$1/bin/pg_dump" "$1/bin/psql"; }

# The exact failing shape: no MySQL/MariaDB dir at all, so the first argument
# is the empty string a PostgreSQL-only box really passes.
_mk_pgsql "$_eng/pgsql"
got=$(detect_backup_engine "" "$_eng/pgsql"); _rc=$?
[ "$got" = "pgsql" ] && [ $_rc -eq 0 ] && ok "PostgreSQL-only host selects pgsql (db_install_dir empty)" || ko "got [$got] rc=$_rc"

# Nothing installed at all must be an explicit, non-zero answer - the caller
# turns "none" into a logged failure instead of a silent skip.
got=$(detect_backup_engine "" ""); _rc=$?
[ "$got" = "none" ] && [ $_rc -ne 0 ] && ok "no engine -> 'none' and rc!=0" || ko "got [$got] rc=$_rc"

_mk_mysqldump "$_eng/mysql8"
got=$(detect_backup_engine "$_eng/mysql8" "")
[ "$got" = "mysql" ] && ok "MySQL tree selects mysql" || ko "got [$got]"

_mk_mysqldump "$_eng/mariadb"
got=$(detect_backup_engine "$_eng/mariadb" "")
[ "$got" = "mysql" ] && ok "MariaDB tree maps to the same mysql bucket" || ko "got [$got]"

# Historical default pinned: when both trees exist MySQL must keep winning,
# otherwise an existing backup job would silently switch engines.
got=$(detect_backup_engine "$_eng/mysql8" "$_eng/pgsql")
[ "$got" = "mysql" ] && ok "mysql wins when both trees exist (historical default)" || ko "got [$got]"

# A MySQL dir without mysqldump must not shadow a perfectly good PostgreSQL
# install: the probe is on the binary, not on the directory.
mkdir -p "$_eng/brokenmysql"
got=$(detect_backup_engine "$_eng/brokenmysql" "$_eng/pgsql")
[ "$got" = "pgsql" ] && ok "dir without mysqldump falls through to pgsql" || ko "got [$got]"

# Half a PostgreSQL tree (pg_dump but no psql) is unusable for both the probe
# and the dump - reject it rather than start a dump we cannot verify.
mkdir -p "$_eng/partial/bin"; : > "$_eng/partial/bin/pg_dump"; chmod +x "$_eng/partial/bin/pg_dump"
got=$(detect_backup_engine "" "$_eng/partial"); _rc=$?
[ "$got" = "none" ] && [ $_rc -ne 0 ] && ok "pgsql tree missing psql is rejected" || ko "got [$got] rc=$_rc"

# -x not -e: a non-executable file present in the tree must not count.
mkdir -p "$_eng/noexec/bin"; : > "$_eng/noexec/bin/pg_dump"; : > "$_eng/noexec/bin/psql"
got=$(detect_backup_engine "" "$_eng/noexec"); _rc=$?
[ "$got" = "none" ] && [ $_rc -ne 0 ] && ok "non-executable pg binaries do not count" || ko "got [$got] rc=$_rc"

rm -rf "$_eng"

fi

echo "== Upgrade_DB on a PostgreSQL-only host (include/upgrade_db.sh) =="
# The reporting bug: db_install_dir is empty on such a host, so the generic
# probe reported "MySQL/MariaDB is not installed" - identical to a box with no
# database at all - and never hinted that PostgreSQL was present. The upgrade
# itself stays out of scope (see the README roadmap); what has to change is
# that the script admits what it found and says what to do instead.
_pgup="$work/pgonly"; rm -rf "$_pgup"; mkdir -p "$_pgup/bin"
printf '#!/bin/bash\necho "psql (PostgreSQL) 16.4"\n' > "$_pgup/bin/psql"
chmod +x "$_pgup/bin/psql"
# check_dir.sh leaves db_install_dir unset with no MySQL/MariaDB tree present
db_install_dir=""; pgsql_install_dir="$_pgup"
( Upgrade_DB ) > "$work/pgup.log" 2>&1; _rc=$?
[ $_rc -ne 0 ] && ok "PostgreSQL-only host: Upgrade_DB exits non-zero" || ko "rc=$_rc"
grep -q 'PostgreSQL 16.4' "$work/pgup.log" && ok "message names the installed PostgreSQL version" || ko "no version in: $(cat "$work/pgup.log")"
if grep -q 'MySQL/MariaDB is not installed' "$work/pgup.log"; then
  ko "still claims MySQL/MariaDB is missing"
else
  ok "no longer claims MySQL/MariaDB is missing"
fi
grep -q 'pg_dumpall' "$work/pgup.log" && ok "message says how to back up before upgrading" || ko "no pg_dumpall guidance in: $(cat "$work/pgup.log")"
unset db_install_dir pgsql_install_dir


echo "== db install helpers (include/db-common.sh) =="
if bash "$ROOT/tools/test_db_install.sh"; then
  ok "db-install helper tests passed"
else
  ko "db-install helper tests failed"
fi

echo "== db upgrade helpers (include/upgrade_db.sh) =="
if bash "$ROOT/tools/test_db_upgrade.sh"; then
  ok "db-upgrade helper tests passed"
else
  ko "db-upgrade helper tests failed"
fi

offline_summary "db-common my.cnf/data-dir logic and upgrade_db rollback paths"
