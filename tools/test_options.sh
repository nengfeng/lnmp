#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for include/components.sh and include/options-validate.sh.
# Run: tools/test_options.sh (called by tools/test_offline.sh)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

echo "== component catalog helpers =="
# shellcheck source=/dev/null
. "$ROOT/options.conf"
# shellcheck source=/dev/null
. "$ROOT/include/components.sh"
mkdir -p "$work/redis/bin"
: > "$work/redis/bin/redis-server"
redis_install_dir="$work/redis"
[ "$(component_label redis)" = "Redis" ] \
  && [ "$(component_service redis)" = "redis-server" ] \
  && [ "$(component_kind redis)" = "generic" ] \
  && ok "catalog resolves Redis metadata" \
  || ko "catalog returned wrong Redis metadata"
component_installed redis \
  && ok "component_installed detects an installed component" \
  || ko "component_installed missed an installed component"
memcached_install_dir="$work/no-memcached"
if component_installed memcached; then
  ko "component_installed accepted a missing component"
else
  ok "component_installed rejects a missing component"
fi
[ "$(component_bin_path nginx)" = "/usr/local/nginx/sbin/nginx" ] \
  && [ "$(component_service openresty)" = "nginx" ] \
  && ok "catalog resolves web server paths/services" \
  || ko "catalog web server resolution failed"
for c in nginx tengine openresty php mysql mariadb postgresql redis memcached pureftpd; do
  [ -n "${COMPONENT_DIR_VAR[$c]:-}" ] || { ko "catalog row missing: ${c}"; break; }
done
[ "${#COMPONENT_ORDER[@]}" -ge 10 ] \
  && ok "catalog covers the expected component set" \
  || ko "catalog is missing components (${#COMPONENT_ORDER[@]})"

echo "== options.conf validation =="
# shellcheck source=/dev/null
. "$ROOT/options.conf"
# shellcheck source=/dev/null
. "$ROOT/include/options-validate.sh"

validate_options >"$work/valid.out" 2>&1 \
  && ok "shipped options.conf validates" \
  || ko "shipped options.conf failed validation: $(tr '\n' ' ' < "$work/valid.out")"

expect_invalid() {
  local label=$1 mutation=$2
  (
    # shellcheck source=/dev/null
    . "$ROOT/options.conf"
    # shellcheck source=/dev/null
    . "$ROOT/include/options-validate.sh"
    eval "${mutation}"
    validate_options >"$work/invalid.out" 2>&1
  ) && ko "validate_options accepted ${label}" \
    || ok "validate_options rejects ${label}"
}

expect_invalid "relative install dir" "nginx_install_dir=relative/nginx"
expect_invalid "root directory" "php_install_dir=/"
expect_invalid "path traversal" "mysql_data_dir=/data/../etc"
expect_invalid "unsafe path chars" "wwwroot_dir='/data/www root'"
expect_invalid "bad allocator option" "allocator_option=9"
expect_invalid "bad server scenario" "server_scenario=weird"
expect_invalid "non-positive expired_days" "expired_days=0"
expect_invalid "non-numeric web_archive_max_mb" "web_archive_max_mb=big"
expect_invalid "empty run_user" "run_user="
expect_invalid "password with forbidden char" "dbrootpwd='bad+pw'"
expect_invalid "unknown backup destination" "backup_destination=local,bogus"
expect_invalid "unknown backup content" "backup_content=db,files"
expect_invalid "bad MIRROR_MODE" "MIRROR_MODE=fast"
expect_invalid "HTTP mirror URL" "MIRROR_BASE_URL=http://mirror.example"
expect_invalid "bad VERIFY_CHECKSUM" "VERIFY_CHECKSUM=maybe"
expect_invalid "malformed script_md5" "script_md5=nothex"
expect_invalid "malformed script_sha256" "script_sha256=abc"

echo ""
echo "Options/component tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
