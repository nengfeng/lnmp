#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for _upgrade_db_apply (include/upgrade_db.sh).
# Uses fake binaries and real tar archives; no database is started.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

CMSG=""; CEND=""; CWARNING=""; CFAILURE=""; CSUCCESS=""; CERROR=""
current_dir="$work/repo"
mkdir -p "$current_dir/src"
. "$ROOT/include/upgrade_db.sh"
cd "$work" || exit 97

DB_backup_file="$work/backup.sql"
: > "$DB_backup_file"
dbrootpwd="secret"
OLD_db_ver="8.4.0"
DB="MySQL"
allocator_so=""

svc_stop(){ return 0; }
svc_start(){ return 0; }
svc_restart(){ return 0; }
pidof(){ return 1; }
wait_for_db_ready(){ return 0; }
chown(){ return 0; }
rollback_db_upgrade(){ echo "rollback:$*" >> "$work/rollback.log"; return 0; }
setup_mysql_root(){ echo "root-mysql:$*" >> "$work/root.log"; return 0; }
setup_mariadb_root(){ echo "root-mariadb:$*" >> "$work/root.log"; return 0; }

# Keep sed away from the real /etc/my.cnf.
sed(){ for a in "$@"; do [ "$a" = "/etc/my.cnf" ] && return 0; done; /bin/sed "$@"; }

make_tree(){
  local dir=$1 engine=$2
  mkdir -p "$dir/bin" "$dir/scripts"
  cat > "$dir/bin/mysqld" <<'EOF'
#!/bin/bash
echo "mysqld:$*" >> "$DB_TEST_LOG"
exit 0
EOF
  cat > "$dir/bin/mysql" <<'EOF'
#!/bin/bash
cat >/dev/null
echo "mysql:$*" >> "$DB_TEST_LOG"
exit 0
EOF
  cat > "$dir/scripts/mysql_install_db" <<'EOF'
#!/bin/bash
echo "install_db:$*" >> "$DB_TEST_LOG"
exit 0
EOF
  chmod +x "$dir/bin/mysqld" "$dir/bin/mysql" "$dir/scripts/mysql_install_db"
}

run_case(){
  local engine=$1 extract=$2 archive=$3 install_dir=$4 data_dir=$5
  : > "$work/root.log"; : > "$work/rollback.log"; : > "$DB_TEST_LOG"
  mkdir -p "$install_dir" "$data_dir"
  : > "$install_dir/old-file"
  _upgrade_db_apply "$engine" "$install_dir" "$data_dir" \
    "$work/src-tree-${engine}" "$archive" "$DB_backup_file" "$extract" >/dev/null 2>&1
  local rc=$?
  [ "${rc}" -eq 0 ] && ok "${engine}: apply succeeds" || ko "${engine}: apply rc=${rc}"
  [ -x "${install_dir}/bin/mysqld" ] && ok "${engine}: new tree installed" || ko "${engine}: new tree missing"
  compgen -G "${install_dir}_old_*" >/dev/null \
    && ok "${engine}: old install tree preserved" || ko "${engine}: old install tree missing"
  [ ! -s "$work/rollback.log" ] && ok "${engine}: no rollback" || ko "${engine}: rollback was called"
  grep -q 'drop database test' "$DB_TEST_LOG" && grep -q 'reset master' "$DB_TEST_LOG" \
    && ok "${engine}: test DB dropped and master reset" || ko "${engine}: cleanup SQL missing"
}

echo "== _upgrade_db_apply: MySQL =="
DB_TEST_LOG="$work/mysql.log"; export DB_TEST_LOG
make_tree "$work/src-tree-mysql" mysql
tar cJf "$work/mysql.tar.xz" -C "$work" src-tree-mysql
DB="MySQL"
run_case mysql xz "$work/mysql.tar.xz" "$work/mysql-install" "$work/mysql-data"
grep -q 'root-mysql:.*  y$' "$work/root.log" \
  && ok "MySQL root setup receives empty reset_master + use_password=y" \
  || ko "MySQL root log=[$(cat "$work/root.log")]"

echo "== _upgrade_db_apply: MariaDB =="
DB_TEST_LOG="$work/maria.log"; export DB_TEST_LOG
make_tree "$work/src-tree-mariadb" mariadb
tar czf "$work/maria.tar.gz" -C "$work" src-tree-mariadb
DB="MariaDB"
run_case mariadb gz "$work/maria.tar.gz" "$work/maria-install" "$work/maria-data"
grep -q 'root-mariadb:.* mysql y$' "$work/root.log" \
  && ok "MariaDB root setup receives root_cmd=mysql + use_password=y" \
  || ko "MariaDB root log=[$(cat "$work/root.log")]"

echo ""
echo "DB upgrade tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
