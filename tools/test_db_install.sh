#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for include/db-common.sh install_db_common parameter passing.
# No real database, no root, no /etc changes.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

CMSG=""; CEND=""; CWARNING=""; CFAILURE=""; CSUCCESS=""; CERROR=""
current_dir="$work/repo"
mkdir -p "$current_dir/src"
: > "$current_dir/options.conf"
. "$ROOT/include/db-common.sh"

# --- stubs ---------------------------------------------------------------
fix_libaio_symlink(){ return 0; }
create_mysql_user(){ return 0; }
has_systemd(){ return 1; }
chown(){ return 0; }
mv(){ if [ "$1" = "/etc/mysql" ]; then return 0; fi; /bin/mv "$@"; }
escape_password(){ printf '%s\n' "$1"; }
success_msg(){ return 0; }
fail_msg(){ echo "fail_msg: $*" >&2; return 1; }
setup_db_service(){ return 0; }
config_my_cnf_scenario(){ return 0; }
svc_start(){ return 0; }
add_to_path(){ return 0; }
post_install_db(){ return 0; }

install_mysql_binary(){ mkdir -p "$2/support-files"; return 0; }
install_mariadb_binary(){ mkdir -p "$2/support-files"; return 0; }

CNF_LOG="$work/cnf.log"
ROOT_LOG="$work/root.log"
: > "$CNF_LOG"; : > "$ROOT_LOG"

test_cnf(){ echo "cnf:$*" >> "$CNF_LOG"; return 0; }
test_root(){ echo "root:$*" >> "$ROOT_LOG"; return 0; }
test_init(){ return 0; }
test_cleanup(){ return 0; }

dbrootpwd="secret"
Mem=1024
server_scenario="vps"
THREAD=1
allocator_so=""
Wsl=false

echo "== install_db_common: MySQL explicit cnf/root args =="
install_db_common \
  "mysql" "$work/mysql" "$work/mysql-data" "1" "" "1" \
  "test_init" "test_cleanup" "test_root" \
  "8.4.0" "" "test_cnf" "yes" >/dev/null 2>&1
rc=$?
[ "${rc}" -eq 0 ] && ok "MySQL install_db_common succeeds" || ko "MySQL install_db_common rc=${rc}"
[ "$(cat "$CNF_LOG")" = "cnf:$work/mysql $work/mysql-data" ] \
  && ok "MySQL cnf_func receives install_dir/data_dir" \
  || ko "MySQL cnf log=[$(cat "$CNF_LOG")]"
[ "$(cat "$ROOT_LOG")" = "root:$work/mysql secret yes" ] \
  && ok "MySQL root_setup_func receives reset_master explicitly" \
  || ko "MySQL root log=[$(cat "$ROOT_LOG")]"

echo "== install_db_common: MariaDB explicit cnf/root args =="
: > "$CNF_LOG"; : > "$ROOT_LOG"
install_db_common \
  "mariadb" "$work/maria" "$work/maria-data" "1" "" "1" \
  "test_init" "test_cleanup" "test_root" \
  "" "11.8.0" "test_cnf" "mysql" >/dev/null 2>&1
rc=$?
[ "${rc}" -eq 0 ] && ok "MariaDB install_db_common succeeds" || ko "MariaDB install_db_common rc=${rc}"
[ "$(cat "$CNF_LOG")" = "cnf:$work/maria $work/maria-data" ] \
  && ok "MariaDB cnf_func receives install_dir/data_dir" \
  || ko "MariaDB cnf log=[$(cat "$CNF_LOG")]"
[ "$(cat "$ROOT_LOG")" = "root:$work/maria secret mysql" ] \
  && ok "MariaDB root_setup_func receives root_cmd explicitly" \
  || ko "MariaDB root log=[$(cat "$ROOT_LOG")]"

echo ""
echo "DB install tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
