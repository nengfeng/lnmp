#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for include/components.sh and include/options-validate.sh.
# Run: tools/test_options.sh (called by tools/test_offline.sh)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# shellcheck source=test_lib.sh
. "$(cd "$(dirname "$0")" && pwd)/test_lib.sh"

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

# Version probes via the catalog (one implementation for health_check/upgrade).
mkdir -p "$work/ver-php/bin" "$work/ver-mysql/bin" "$work/ver-redis/bin" "$work/ver-nginx/sbin"
printf '#!/bin/sh\necho "PHP 8.5.14 (cli)"\n' > "$work/ver-php/bin/php"
printf '#!/bin/sh\necho "mysql  Ver 9.7.4 for Linux"\n' > "$work/ver-mysql/bin/mysql"
printf '#!/bin/sh\necho "Redis server v=8.12.2 sha=0000"\n' > "$work/ver-redis/bin/redis-server"
printf '#!/bin/sh\necho "nginx version: nginx/1.30.9" >&2\n' > "$work/ver-nginx/sbin/nginx"
chmod +x "$work/ver-php/bin/php" "$work/ver-mysql/bin/mysql" \
  "$work/ver-redis/bin/redis-server" "$work/ver-nginx/sbin/nginx"
php_install_dir="$work/ver-php"; mysql_install_dir="$work/ver-mysql"
redis_install_dir="$work/ver-redis"; nginx_install_dir="$work/ver-nginx"
[ "$(component_version php)" = "8.5.14" ] \
  && [ "$(component_version mysql)" = "9.7.4" ] \
  && [ "$(component_version redis)" = "8.12.2" ] \
  && [ "$(component_version nginx)" = "1.30.9" ] \
  && ok "component_version parses php/mysql/redis/nginx versions" \
  || ko "component_version returned [$(component_version php)][$(component_version mysql)][$(component_version redis)][$(component_version nginx)]"

mkdir -p "$work/ver-mariadb/bin" "$work/ver-pgdg/bin"
printf '#!/bin/sh\necho "mysql  Ver 15.1 Distrib 10.11.6-MariaDB, for Linux (x86_64) using readline 5.1"\n' > "$work/ver-mariadb/bin/mysql"
printf '#!/bin/sh\necho "psql (PostgreSQL) 17.2 (Debian 17.2-1.pgdg120+1)"\n' > "$work/ver-pgdg/bin/psql"
chmod +x "$work/ver-mariadb/bin/mysql" "$work/ver-pgdg/bin/psql"
mariadb_install_dir="$work/ver-mariadb"; pgsql_install_dir="$work/ver-pgdg"
[ "$(component_version mariadb)" = "10.11.6-MariaDB" ] \
  && [ "$(component_version postgresql)" = "17.2" ] \
  && ok "component_version extracts MariaDB Distrib version and PGDG psql version" \
  || ko "component_version misparsed mariadb=[$(component_version mariadb)] postgresql=[$(component_version postgresql)]"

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
# Legacy/hand-written passwords must not block upgrade.sh/self-upgrade.
if (
  # shellcheck source=/dev/null
  . "$ROOT/options.conf"
  # shellcheck source=/dev/null
  . "$ROOT/include/options-validate.sh"
  dbrootpwd='p&ss|word'
  dbpostgrespwd='a+b|c&d'
  validate_options >"$work/legacy.out" 2>&1
); then
  ok "validate_options accepts legacy passwords containing + | &"
else
  ko "validate_options rejected a legacy password: $(tr '\n' ' ' < "$work/legacy.out")"
fi
expect_invalid "unknown backup destination" "backup_destination=local,bogus"
expect_invalid "unknown backup content" "backup_content=db,files"
expect_invalid "bad MIRROR_MODE" "MIRROR_MODE=fast"
expect_invalid "HTTP mirror URL" "MIRROR_BASE_URL=http://mirror.example"
expect_invalid "bad VERIFY_CHECKSUM" "VERIFY_CHECKSUM=maybe"
expect_invalid "malformed script_md5" "script_md5=nothex"
expect_invalid "malformed script_sha256" "script_sha256=abc"

test_summary "Options/component tests" || exit 1
