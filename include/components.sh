#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Declarative component catalog - single source for component metadata used by
# entry points that discover installed components (health_check, and future
# consumers such as backup/uninstall/upgrade).
#
# Row format:
#   name|install_dir_var|binary_relpath|service_name|label|kind
#
# kind is used by health_check for component-specific probes (web/php/mysql);
# "generic" components only need installed/service checks.

COMPONENT_SPECS=(
  "nginx|nginx_install_dir|sbin/nginx|nginx|Nginx|web"
  "tengine|tengine_install_dir|sbin/nginx|nginx|Tengine|web"
  "openresty|openresty_install_dir|nginx/sbin/nginx|nginx|OpenResty|web"
  "php|php_install_dir|sbin/php-fpm|php-fpm|PHP|php"
  "mysql|mysql_install_dir|bin/mysqld|mysqld|MySQL|mysql"
  "mariadb|mariadb_install_dir|bin/mysqld|mysqld|MariaDB|mysql"
  "postgresql|pgsql_install_dir|bin/pg_ctl|postgresql|PostgreSQL|generic"
  "redis|redis_install_dir|bin/redis-server|redis-server|Redis|generic"
  "memcached|memcached_install_dir|bin/memcached|memcached|Memcached|generic"
  "pureftpd|pureftpd_install_dir|sbin/pure-ftpwho|pureftpd|Pure-FTPd|generic"
)

declare -A COMPONENT_DIR_VAR=()
declare -A COMPONENT_BIN=()
declare -A COMPONENT_SERVICE=()
declare -A COMPONENT_LABEL=()
declare -A COMPONENT_KIND=()
COMPONENT_ORDER=()
for _comp_spec in "${COMPONENT_SPECS[@]}"; do
  IFS='|' read -r _name _dir_var _bin _svc _label _kind <<< "${_comp_spec}"
  if [ -z "${_name}" ] || [ -z "${_dir_var}" ] || [ -z "${_bin}" ]; then
    echo "ERROR: malformed COMPONENT_SPECS row: ${_comp_spec}" >&2
    return 1 2>/dev/null || exit 1
  fi
  COMPONENT_ORDER+=("${_name}")
  COMPONENT_DIR_VAR["${_name}"]="${_dir_var}"
  COMPONENT_BIN["${_name}"]="${_bin}"
  COMPONENT_SERVICE["${_name}"]="${_svc}"
  COMPONENT_LABEL["${_name}"]="${_label}"
  COMPONENT_KIND["${_name}"]="${_kind}"
done
unset _comp_spec _name _dir_var _bin _svc _label _kind

component_label() {
  printf '%s' "${COMPONENT_LABEL[$1]:-}"
}

component_service() {
  printf '%s' "${COMPONENT_SERVICE[$1]:-}"
}

component_kind() {
  printf '%s' "${COMPONENT_KIND[$1]:-}"
}

component_dir() {
  local var=${COMPONENT_DIR_VAR[$1]:-}
  [ -n "${var}" ] || return 1
  printf '%s' "${!var:-}"
}

component_bin_path() {
  local dir
  dir=$(component_dir "$1") || return 1
  printf '%s/%s' "${dir}" "${COMPONENT_BIN[$1]:-}"
}

component_installed() {
  local bin
  bin=$(component_bin_path "$1") || return 1
  [ -e "${bin}" ]
}

# Print the installed component version (empty output + rc 1 when unknown or
# the binary probe fails). One implementation for health_check/upgrade.
component_version() {
  local name=$1 dir ver=""
  dir=$(component_dir "${name}") || return 1
  case "${name}" in
    nginx|tengine|openresty)
      ver=$("${dir}/${COMPONENT_BIN[${name}]}" -v 2>&1 | awk -F/ '{print $2}')
      ;;
    php)
      ver=$("${dir}/bin/php" -v 2>/dev/null | head -n 1 | awk '{print $2}')
      ;;
    mysql|mariadb)
      # MySQL: "mysql Ver 8.0.36 for Linux..." -> $3;
      # MariaDB: "mysql Ver 15.1 Distrib 10.11.6-MariaDB, for..." -> after Distrib.
      ver=$("${dir}/bin/mysql" -V 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="Distrib" && (i+1)<=NF){v=$(i+1); sub(/,$/,"",v); print v; exit} print $3; exit}')
      ;;
    postgresql)
      # "psql (PostgreSQL) 17.2 (Debian 17.2-1.pgdg...)" -> token after (PostgreSQL).
      ver=$("${dir}/bin/psql" --version 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="(PostgreSQL)" && (i+1)<=NF){print $(i+1); exit} print $NF; exit}')
      ;;
    redis)
      ver=$("${dir}/bin/redis-server" --version 2>/dev/null | awk -F= '{print $2}' | awk '{print $1}')
      ;;
    memcached)
      ver=$("${dir}/bin/memcached" -V 2>&1 | awk '{print $2}')
      ;;
    *)
      return 1
      ;;
  esac
  [ -n "${ver}" ] || return 1
  printf '%s' "${ver}"
}
