#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline regression tests for CLI argument validation, secret handling and
# backup/health-check failure paths.
# Run: tools/test_hardening.sh (called by tools/test_offline.sh)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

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

# expect_guard <label> <expected-output> <cwd-or-empty> <command...>
expect_guard() {
  local label=$1 expected=$2 cwd=$3
  shift 3
  local out="$work/guard.out" rc=0
  if [ -n "$cwd" ]; then
    (cd "$cwd" && TERM='' BASH_ENV="$FAKE_ROOT_ENV" timeout 5 "$@") \
      >"$out" 2>&1 || rc=$?
  else
    TERM='' BASH_ENV="$FAKE_ROOT_ENV" timeout 5 "$@" >"$out" 2>&1 || rc=$?
  fi
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && grep -qF -- "$expected" "$out"; then
    ok "$label rejects a missing option value"
  else
    ko "$label missing-value guard failed (rc=$rc): $(tail -3 "$out" | tr '\n' ' ')"
  fi
}

echo "== CLI options with values reject a missing argument =="
for opt in --nginx_option --php_option --mphp_ver --phpcache_option \
           --php_extensions --db_option --dbrootpwd --dbinstallmethod \
           --pgsqlinstallmethod --pgsql_ver --ssh_port; do
  expect_guard "install.sh $opt" "requires a value" "" bash "$ROOT/install.sh" "$opt"
done
expect_guard "vhost.sh --mphp_ver" "requires a value" "" \
  bash "$ROOT/vhost.sh" --mphp_ver
for opt in --mphp_ver --php_extensions; do
  expect_guard "uninstall.sh $opt" "requires a value" "" \
    bash "$ROOT/uninstall.sh" "$opt"
done
for opt in -d --domain -u --upstream --host-header --custom-host --cert \
           --email --dns --cert-file --key-file --verify-upstream \
           --connect-timeout --read-timeout; do
  expect_guard "reverse_proxy.sh $opt" "requires a value" "" \
    bash "$ROOT/reverse_proxy.sh" add "$opt"
done

# pureftpd_vhost.sh checks the FTP tree before parsing arguments, so run a copy
# against a disposable options.conf.
PFT_DIR="$work/pureftpd"
mkdir -p "$PFT_DIR/prefix/etc" "$PFT_DIR/www"
ln -s "$ROOT/include" "$PFT_DIR/include"
cp "$ROOT/pureftpd_vhost.sh" "$PFT_DIR/pureftpd_vhost.sh"
cat > "$PFT_DIR/options.conf" <<EOF
pureftpd_install_dir='$PFT_DIR/prefix'
wwwroot_dir='$PFT_DIR/www'
run_user='www'
run_group='www'
EOF
printf 'PureDB %s/prefix/etc/pureftpd.pdb\n' "$PFT_DIR" \
  > "$PFT_DIR/prefix/etc/pure-ftpd.conf"
for opt in -u --username -p --password -d -D --directory; do
  expect_guard "pureftpd_vhost.sh $opt" "requires a value" "" \
    bash "$PFT_DIR/pureftpd_vhost.sh" "$opt"
done

# reset_db_root_password.sh also probes the database tree before parsing.
RDB_DIR="$work/reset-db"
mkdir -p "$RDB_DIR/fakedb"
ln -s "$ROOT/include" "$RDB_DIR/include"
cp "$ROOT/reset_db_root_password.sh" "$RDB_DIR/reset_db_root_password.sh"
cat > "$RDB_DIR/options.conf" <<EOF
db_install_dir='$RDB_DIR/fakedb'
mysql_install_dir=''
mariadb_install_dir=''
mysql_data_dir=''
mariadb_data_dir=''
EOF
for opt in -p --password; do
  expect_guard "reset_db_root_password.sh $opt" "requires a value" "" \
    bash "$RDB_DIR/reset_db_root_password.sh" "$opt"
done

MABS_DIR="$work/mabs"
mkdir -p "$MABS_DIR/tools"
ln -s "$ROOT/include" "$MABS_DIR/include"
cp "$ROOT/tools/mabs.sh" "$MABS_DIR/tools/mabs.sh"
for opt in -l -c -t -T -L --log --iplist --config --sshtimeout --fttimeout --bwlimit; do
  expect_guard "mabs.sh $opt" "invalid arguments" "$MABS_DIR/tools" \
    bash ./mabs.sh "$opt"
done

# conn_port reports "false" instead of hanging on a trailing option.
# shellcheck source=/dev/null
. "$ROOT/include/ip_detect.sh"
_conn_host=$(conn_port --host)
_conn_port=$(conn_port --port)
[ "$_conn_host" = "false" ] && [ "$_conn_port" = "false" ] \
  && ok "conn_port rejects --host/--port without a value" \
  || ko "conn_port missing-value returned [${_conn_host}]/[$_conn_port]"
unset _conn_host _conn_port

echo "== upgrade.sh version branches remain bounds-checked =="
for opt in --nginx --tengine --openresty --db --php --redis --memcached \
           --allocator --phpmyadmin; do
  branch=$(awk -v pat="    $opt)" '
    index($0, pat) == 1 { p = 1 }
    p { print }
    p && /^      ;;$/ { exit }
  ' "$ROOT/upgrade.sh")
  if printf '%s\n' "$branch" | grep -Fq '[[ $# -ge 2 ]]'; then
    ok "upgrade.sh $opt checks for an optional argument before using \$2"
  else
    ko "upgrade.sh $opt reads \$2 without a bounds check"
  fi
done

echo "== database passwords are not passed on command lines =="
_pw_hits=$(grep -rnE --include='*.sh' --exclude='test_*.sh' \
  '(mysql|mysqldump|mysqladmin)[^#]*(-p"|-p\$|--password)' "$ROOT" \
  | grep -v '/VeryNginx/' || true)
[ -z "$_pw_hits" ] \
  && ok "no shell script passes a MySQL password with -p/--password" \
  || ko "MySQL password still on argv: ${_pw_hits}"
_admin_hits=$(grep -rnE --include='*.sh' --exclude='test_*.sh' \
  'mysqladmin([[:space:]]+-[^[:space:]]+)*[[:space:]]+password([[:space:]]|$)' "$ROOT" \
  | grep -v '/VeryNginx/' || true)
[ -z "$_admin_hits" ] \
  && ok "no shell script uses mysqladmin password <new>" \
  || ko "mysqladmin password still present: ${_admin_hits}"
_sql_hits=$(grep -rnE --include='*.sh' --exclude='test_*.sh' \
  '(mysql|mariadb)[^#]*(-e|--execute)[^#]*(IDENTIFIED BY|SET PASSWORD)' "$ROOT" \
  | grep -v '/VeryNginx/' || true)
[ -z "$_sql_hits" ] \
  && ok "password-bearing SQL is not embedded in mysql -e arguments" \
  || ko "password-bearing SQL still on argv: ${_sql_hits}"
unset _pw_hits _admin_hits _sql_hits

echo "== reset_db_root_password uses env + stdin, never argv =="
eval "$(awk '/^Reset_Interaction_dbrootpwd\(\) \{/{p=1} p{print} p&&/^\}/{exit}' \
  "$ROOT/reset_db_root_password.sh")"
escape_password(){ printf '%s\n' "$1"; }
RDB_RUN="$work/rdb-run"
mkdir -p "$RDB_RUN/fakedb/bin"
cat > "$RDB_RUN/fakedb/bin/mysql" <<'EOF'
#!/bin/bash
printf 'argv:%s\n' "$*" >> "$RDB_ARGV_LOG"
printf 'env:%s\n' "${MYSQL_PWD:-}" >> "$RDB_ENV_LOG"
cat >> "$RDB_STDIN_LOG"
printf '\n---\n' >> "$RDB_STDIN_LOG"
exit 0
EOF
chmod +x "$RDB_RUN/fakedb/bin/mysql"
cat > "$RDB_RUN/options.conf" <<'EOF'
dbrootpwd='oldsecret'
EOF
RDB_ARGV_LOG="$work/rdb-argv.log"; export RDB_ARGV_LOG
RDB_ENV_LOG="$work/rdb-env.log"; export RDB_ENV_LOG
RDB_STDIN_LOG="$work/rdb-stdin.log"; export RDB_STDIN_LOG
: > "$RDB_ARGV_LOG"; : > "$RDB_ENV_LOG"; : > "$RDB_STDIN_LOG"
(
  cd "$RDB_RUN" || exit 1
  db_install_dir="$RDB_RUN/fakedb"
  New_dbrootpwd="newsecret"
  dbrootpwd="oldsecret"
  CMSG=""; CEND=""; CFAILURE=""
  Reset_Interaction_dbrootpwd >/dev/null 2>&1 || exit 1
  [ "${status_Localhost}" -eq 0 ] && [ "${status_127}" -eq 0 ] || exit 1
)
_rdb_rc=$?
[ "$_rdb_rc" -eq 0 ] \
  && ok "Reset_Interaction_dbrootpwd completes with the fake mysql client" \
  || ko "Reset_Interaction_dbrootpwd failed (rc=$_rdb_rc)"
if grep -qE 'oldsecret|newsecret' "$RDB_ARGV_LOG"; then
  ko "Reset_Interaction_dbrootpwd leaked a password into mysql argv"
else
  ok "Reset_Interaction_dbrootpwd keeps both passwords out of mysql argv"
fi
grep -qx 'env:oldsecret' "$RDB_ENV_LOG" \
  && ok "Reset_Interaction_dbrootpwd authenticates via MYSQL_PWD" \
  || ko "Reset_Interaction_dbrootpwd did not use MYSQL_PWD"
grep -q 'IDENTIFIED BY.*newsecret' "$RDB_STDIN_LOG" \
  && ok "Reset_Interaction_dbrootpwd sends the new password over stdin" \
  || ko "Reset_Interaction_dbrootpwd did not send the new password over stdin"
grep -q "^dbrootpwd='newsecret'$" "$RDB_RUN/options.conf" \
  && ok "Reset_Interaction_dbrootpwd updates options.conf" \
  || ko "Reset_Interaction_dbrootpwd did not update options.conf"
unset RDB_ARGV_LOG RDB_ENV_LOG RDB_STDIN_LOG _rdb_rc

echo "== health_check --fix starts every installed service =="
eval "$(awk '/^check_services\(\) \{/{p=1} p{print} p&&/^\}/{exit}' \
  "$ROOT/health_check.sh")"
check_header(){ :; }
check_pass(){ :; }
check_fail(){ :; }
check_warn(){ :; }
SVC_ROOT="$work/services"
mkdir -p "$SVC_ROOT/nginx/sbin" "$SVC_ROOT/tengine/sbin" \
  "$SVC_ROOT/openresty/nginx/sbin" "$SVC_ROOT/php/sbin" "$SVC_ROOT/php/bin" \
  "$SVC_ROOT/mysql/bin" "$SVC_ROOT/pgsql/bin" "$SVC_ROOT/redis/bin" \
  "$SVC_ROOT/memcached/bin"
: > "$SVC_ROOT/nginx/sbin/nginx"
: > "$SVC_ROOT/tengine/sbin/nginx"
: > "$SVC_ROOT/openresty/nginx/sbin/nginx"
: > "$SVC_ROOT/php/sbin/php-fpm"
printf '#!/bin/sh\necho "PHP 8.5.0"\n' > "$SVC_ROOT/php/bin/php"
: > "$SVC_ROOT/mysql/bin/mysqld"
printf '#!/bin/sh\nexit 0\n' > "$SVC_ROOT/mysql/bin/mysql"
: > "$SVC_ROOT/pgsql/bin/pg_ctl"
: > "$SVC_ROOT/redis/bin/redis-server"
: > "$SVC_ROOT/memcached/bin/memcached"
chmod +x "$SVC_ROOT/php/bin/php" "$SVC_ROOT/mysql/bin/mysql"

run_services_case() {
  local label=$1 expected=$2
  local nginx_dir=$3 tengine_dir=$4 openresty_dir=$5 php_dir=$6
  local mysql_dir=$7 pgsql_dir=$8 redis_dir=$9 memcached_dir=${10}
  local log="$work/svc-start.log" got want no_svc="$work/no-svc"
  : > "$log"
  [ -n "$nginx_dir" ] || nginx_dir=$no_svc
  [ -n "$tengine_dir" ] || tengine_dir=$no_svc
  [ -n "$openresty_dir" ] || openresty_dir=$no_svc
  [ -n "$php_dir" ] || php_dir=$no_svc
  [ -n "$mysql_dir" ] || mysql_dir=$no_svc
  [ -n "$pgsql_dir" ] || pgsql_dir=$no_svc
  [ -n "$redis_dir" ] || redis_dir=$no_svc
  [ -n "$memcached_dir" ] || memcached_dir=$no_svc
  (
    # shellcheck source=/dev/null
    . "$ROOT/include/components.sh"
    nginx_install_dir=$nginx_dir
    tengine_install_dir=$tengine_dir
    openresty_install_dir=$openresty_dir
    php_install_dir=$php_dir
    mysql_install_dir=$mysql_dir
    mariadb_install_dir=$no_svc
    pgsql_install_dir=$pgsql_dir
    redis_install_dir=$redis_dir
    memcached_install_dir=$memcached_dir
    fix_mode="--fix"
    svc_start(){ printf '%s\n' "$1" >> "$log"; }
    svc_is_active(){ return 1; }
    pgrep(){ return 1; }
    check_services >/dev/null
  )
  got=$(sort "$log" | tr '\n' ' ')
  want=$(printf '%s\n' $expected | sort | tr '\n' ' ')
  if [ "$got" = "$want" ]; then
    ok "health_check --fix starts the expected services for $label"
  else
    ko "health_check --fix for $label started [${got}], expected [${want}]"
  fi
}
run_services_case "Nginx" "nginx" \
  "$SVC_ROOT/nginx" "" "" "" "" "" "" ""
run_services_case "Tengine" "nginx" \
  "" "$SVC_ROOT/tengine" "" "" "" "" "" ""
run_services_case "OpenResty" "nginx" \
  "" "" "$SVC_ROOT/openresty" "" "" "" "" ""
run_services_case "all services" \
  "nginx php-fpm mysqld postgresql redis-server memcached" \
  "$SVC_ROOT/nginx" "" "" "$SVC_ROOT/php" "$SVC_ROOT/mysql" \
  "$SVC_ROOT/pgsql" "$SVC_ROOT/redis" "$SVC_ROOT/memcached"

# Debian/Ubuntu postgresql.service is oneshot (RemainAfterExit=yes): systemd
# reports active even after the postgres cluster stopped. Must check pgrep too.
pg_svc_fail_log="$work/pg-svc-fail.log"
: > "$pg_svc_fail_log"
(
  # shellcheck source=/dev/null
  . "$ROOT/include/components.sh"
  no_svc="$work/no-svc"
  nginx_install_dir=$no_svc
  php_install_dir=$no_svc
  mysql_install_dir=$no_svc
  mariadb_install_dir=$no_svc
  pgsql_install_dir="$SVC_ROOT/pgsql"
  redis_install_dir=$no_svc
  memcached_install_dir=$no_svc
  svc_is_active(){ return 0; }
  pgrep(){ return 1; }
  check_fail(){ printf '%s\n' "$1" >> "$pg_svc_fail_log"; }
  check_services >/dev/null
)
grep -q 'PostgreSQL: not running' "$pg_svc_fail_log" \
  && ok "PostgreSQL reports not running when oneshot unit is active but postgres process is gone" \
  || ko "PostgreSQL trusted active(exited) meta-unit without a postgres process"

echo "== health_check MySQL probe uses MYSQL_PWD =="
eval "$(awk '/^check_functional\(\) \{/{p=1} p{print} p&&/^\}/{exit}' \
  "$ROOT/health_check.sh")"
HC_DIR="$work/hc-functional"
mkdir -p "$HC_DIR/mysql/bin"
cat > "$HC_DIR/mysql/bin/mysql" <<'EOF'
#!/bin/bash
printf 'argv:%s\n' "$*" >> "$HC_ARGV_LOG"
printf 'env:%s\n' "${MYSQL_PWD:-}" >> "$HC_ENV_LOG"
exit 0
EOF
chmod +x "$HC_DIR/mysql/bin/mysql"
HC_ARGV_LOG="$work/hc-argv.log"; export HC_ARGV_LOG
HC_ENV_LOG="$work/hc-env.log"; export HC_ENV_LOG
HC_PASS_LOG="$work/hc-pass.log"; export HC_PASS_LOG
: > "$HC_ARGV_LOG"; : > "$HC_ENV_LOG"; : > "$HC_PASS_LOG"
(
  check_header(){ :; }
  check_pass(){ printf 'PASS %s\n' "$1" >> "$HC_PASS_LOG"; }
  check_warn(){ :; }
  check_fail(){ :; }
  ss(){ return 1; }
  mysql_install_dir="$HC_DIR/mysql"
  mariadb_install_dir="$HC_DIR/no-maria"
  php_install_dir="$HC_DIR/no-php"
  redis_install_dir="$HC_DIR/no-redis"
  web_install_dir="$HC_DIR/no-web"
  dbrootpwd="hcpwsecret"
  check_functional >/dev/null 2>&1
)
if grep -q 'hcpwsecret' "$HC_ARGV_LOG"; then
  ko "health_check leaked the database password into mysql argv"
else
  ok "health_check keeps the database password out of mysql argv"
fi
grep -qx 'env:hcpwsecret' "$HC_ENV_LOG" && grep -qF 'PASS MySQL connection: ok' "$HC_PASS_LOG" \
  && ok "health_check connects with MYSQL_PWD and reports success" \
  || ko "health_check did not use MYSQL_PWD for its connection probe"
unset HC_ARGV_LOG HC_ENV_LOG HC_PASS_LOG

echo "== backup.sh failure handling and qiniu temp files =="
BACKUP_FN_SRC="$work/backup-functions.sh"
: > "$BACKUP_FN_SRC"
for fn in get_items has_local_backup get_cloud_commands cloud_delete_old \
          create_web_archive web_cloud_backup; do
  awk -v fn="$fn" '
    index($0, fn "() {") == 1 { p = 1; print; next }
    p && $0 ~ /^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { exit }
    p { print }
  ' "$ROOT/backup.sh" >> "$BACKUP_FN_SRC"
done
# shellcheck source=/dev/null
. "$BACKUP_FN_SRC"
CMSG=""; CEND=""; CWARNING=""; CFAILURE=""; CERROR=""

BK_FAKEBIN="$work/bk-fakebin"
mkdir -p "$BK_FAKEBIN"
cat > "$BK_FAKEBIN/ossutil" <<'EOF'
#!/bin/bash
printf 'ossutil:%s\n' "$*" >> "$BK_CLOUD_LOG"
exit "${OSSUTIL_RC:-0}"
EOF
cat > "$BK_FAKEBIN/qshell" <<'EOF'
#!/bin/bash
printf 'qshell:%s\n' "$*" >> "$QSHELL_LOG"
case "$1" in
  listbucket)
    [ "${QSHELL_FAIL:-}" = "list" ] && exit 1
    printf 'dummy\n' > "$3"
    ;;
  batchdelete)
    [ "${QSHELL_FAIL:-}" = "batch" ] && exit 1
    ;;
esac
exit 0
EOF
chmod +x "$BK_FAKEBIN/ossutil" "$BK_FAKEBIN/qshell"
PATH="$BK_FAKEBIN:$PATH"
BK_CLOUD_LOG="$work/bk-cloud.log"; export BK_CLOUD_LOG
QSHELL_LOG="$work/qshell.log"; export QSHELL_LOG
: > "$BK_CLOUD_LOG"; : > "$QSHELL_LOG"

wwwroot_dir="$work/wwwroot"
backup_dir="$work/backup"
mkdir -p "$wwwroot_dir/site1" "$backup_dir"
printf 'hello\n' > "$wwwroot_dir/site1/index.html"
expired_days=7
backup_failed=0
backup_destination="local"
website_name="site1"

_archive_err="$work/archive.err"
_archive_out=$(create_web_archive missing 2>"$_archive_err")
_archive_rc=$?
if [ "$_archive_rc" -ne 0 ] && [ -z "$_archive_out" ] \
  && grep -q 'not exist' "$_archive_err"; then
  ok "create_web_archive reports missing sites on stderr only"
else
  ko "create_web_archive wrote [${_archive_out}] to stdout (rc=$_archive_rc)"
fi

_archive_out=$(create_web_archive site1 2>"$_archive_err")
_archive_rc=$?
if [ "$_archive_rc" -eq 0 ] && [ -f "$_archive_out" ] && [ ! -s "$_archive_err" ]; then
  ok "create_web_archive writes a valid archive path to stdout"
else
  ko "create_web_archive failed for site1 (rc=$_archive_rc out=[${_archive_out}])"
fi
rm -f "$_archive_out"

: > "$BK_CLOUD_LOG"
backup_failed=0
website_name="missing"
web_cloud_backup oss bucket >/dev/null 2>"$work/webcloud.err"
if [ "$backup_failed" -eq 1 ] && [ ! -s "$BK_CLOUD_LOG" ] \
  && grep -q 'not exist' "$work/webcloud.err"; then
  ok "web_cloud_backup flags failure and uploads nothing for a missing site"
else
  ko "web_cloud_backup mishandled a missing site (failed=${backup_failed}, uploads=$(cat "$BK_CLOUD_LOG"))"
fi
website_name="site1"

: > "$QSHELL_LOG"
cloud_delete_old qiniu bucket >/dev/null 2>"$work/qiniu-ok.err"
_qiniu_rc=$?
_qtmp=$(awk '/^qshell:listbucket /{print $4}' "$QSHELL_LOG")
if [ "$_qiniu_rc" -eq 0 ] && [ -n "$_qtmp" ] \
  && [[ "$_qtmp" == /tmp/lnmp-qiniu.* ]] && [ ! -e "$_qtmp" ] \
  && grep -qF "batchdelete -force bucket $_qtmp" "$QSHELL_LOG"; then
  ok "qiniu cleanup uses a private temp file and removes it"
else
  ko "qiniu cleanup temp handling failed (rc=$_qiniu_rc tmp=[$_qtmp])"
fi

: > "$QSHELL_LOG"
export QSHELL_FAIL=list
cloud_delete_old qiniu bucket >/dev/null 2>"$work/qiniu-list.err"
_qiniu_rc=$?
unset QSHELL_FAIL
_qtmp=$(awk '/^qshell:listbucket /{print $4}' "$QSHELL_LOG")
if [ "$_qiniu_rc" -ne 0 ] && grep -q 'listbucket failed' "$work/qiniu-list.err" \
  && [ -n "$_qtmp" ] && [ ! -e "$_qtmp" ]; then
  ok "qiniu listbucket failure is returned and its temp file removed"
else
  ko "qiniu listbucket failure not handled (rc=$_qiniu_rc tmp=[$_qtmp])"
fi

: > "$QSHELL_LOG"
export QSHELL_FAIL=batch
cloud_delete_old qiniu bucket >/dev/null 2>"$work/qiniu-batch.err"
_qiniu_rc=$?
unset QSHELL_FAIL
_qtmp=$(awk '/^qshell:listbucket /{print $4}' "$QSHELL_LOG")
if [ "$_qiniu_rc" -ne 0 ] && grep -q 'batchdelete failed' "$work/qiniu-batch.err" \
  && [ -n "$_qtmp" ] && [ ! -e "$_qtmp" ]; then
  ok "qiniu batchdelete failure is returned and its temp file removed"
else
  ko "qiniu batchdelete failure not handled (rc=$_qiniu_rc tmp=[$_qtmp])"
fi

: > "$QSHELL_LOG"
backup_failed=0
export QSHELL_FAIL=list
web_cloud_backup qiniu bucket >/dev/null 2>"$work/webcloud-qiniu.err"
unset QSHELL_FAIL
if [ "$backup_failed" -eq 1 ] && grep -q 'old-backup cleanup failed' "$work/webcloud-qiniu.err"; then
  ok "web_cloud_backup reports a qiniu cleanup failure"
else
  ko "web_cloud_backup ignored a qiniu cleanup failure"
fi

echo ""
echo "Hardening tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
