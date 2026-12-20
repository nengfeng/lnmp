#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
# Description: Unified PHP extension install/uninstall functions
#
# Extension registry - maps extension names to their script files and install functions.
# Format: ext_script|install_func|uninstall_func [extra_install_func]
#
# Some extensions (imagick) require installing a base library first,
# then the PECL extension. The extra_install_func handles that.

declare -A EXT_SCRIPTS=(
  [ioncube]="ioncube.sh|Install_ionCube|Uninstall_ionCube"
  [imagick]="ImageMagick.sh|Install_ImageMagick|Install_pecl_imagick|Uninstall_ImageMagick|Uninstall_pecl_imagick"
  [fileinfo]="pecl_fileinfo.sh|Install_pecl_fileinfo|Uninstall_pecl_fileinfo"
  [imap]="pecl_imap.sh|Install_pecl_imap|Uninstall_pecl_imap"
  [ldap]="pecl_ldap.sh|Install_pecl_ldap|Uninstall_pecl_ldap"
  [phalcon]="pecl_phalcon.sh|Install_pecl_phalcon|Uninstall_pecl_phalcon"
  [yaf]="pecl_yaf.sh|Install_pecl_yaf|Uninstall_pecl_yaf"
  [redis]="redis.sh|Install_pecl_redis|Uninstall_pecl_redis"
  [memcached]="memcached.sh|Install_pecl_memcached|Uninstall_pecl_memcached"
  [memcache]="memcached.sh|Install_pecl_memcache|Uninstall_pecl_memcache"
  [mongodb]="pecl_mongodb.sh|Install_pecl_mongodb|Uninstall_pecl_mongodb"
  [pgsql]="pecl_pgsql.sh|Install_pecl_pgsql|Uninstall_pecl_pgsql"
  [swoole]="pecl_swoole.sh|Install_pecl_swoole|Uninstall_pecl_swoole"
  [xdebug]="pecl_xdebug.sh|Install_pecl_xdebug|Uninstall_pecl_xdebug"
)

# Extension name to flag variable mapping
declare -A EXT_FLAGS=(
  [ioncube]=pecl_ioncube
  [imagick]=pecl_imagick
  [fileinfo]=pecl_fileinfo
  [imap]=pecl_imap
  [ldap]=pecl_ldap
  [phalcon]=pecl_phalcon
  [yaf]=pecl_yaf
  [redis]=pecl_redis
  [memcached]=pecl_memcached
  [memcache]=pecl_memcache
  [mongodb]=pecl_mongodb
  [pgsql]=pecl_pgsql
  [swoole]=pecl_swoole
  [xdebug]=pecl_xdebug
)

# Ordered list used by the install/uninstall menus and by the batch runners.
# Associative arrays have no stable order; iterating EXT_SCRIPTS directly made
# installation order depend on the shell's hash order.
EXT_ORDER=(
  ioncube
  imagick
  fileinfo
  imap
  ldap
  phalcon
  yaf
  redis
  memcached
  memcache
  mongodb
  pgsql
  swoole
  xdebug
)

# Menu label overrides; extensions without an entry use their key.
declare -A EXT_LABEL=(
  [pgsql]="pgsql (requires PostgreSQL)"
)

ext_label() {
  printf '%s' "${EXT_LABEL[$1]:-$1}"
}

ext_count() {
  printf '%s\n' "${#EXT_ORDER[@]}"
}

# Print the extension name for a 1-based menu number.
ext_name_at() {
  local n=$1
  [[ "${n}" =~ ^[0-9]+$ ]] || return 1
  [ "${n}" -ge 1 ] && [ "${n}" -le "${#EXT_ORDER[@]}" ] || return 1
  printf '%s\n' "${EXT_ORDER[$((n - 1))]}"
}

# Print the numbered extension menu. $1 is "Install" or "Uninstall".
ext_print_menu() {
  local verb=${1:-Install} i ext
  for i in "${!EXT_ORDER[@]}"; do
    ext=${EXT_ORDER[$i]}
    printf '\t%s%2d%s. %s %s\n' "${CMSG}" "$((i + 1))" "${CEND}" "${verb}" "$(ext_label "${ext}")"
  done
}

# Set extension flags from a space-separated list of menu numbers.
ext_set_from_numbers() {
  local nums=${1//,/ } n ext flag
  for n in ${nums}; do
    ext=$(ext_name_at "${n}") || continue
    flag=${EXT_FLAGS[$ext]:-}
    [ -n "${flag}" ] && printf -v "${flag}" 1
  done
}

# Set extension flags from a comma/space-separated list of names.
ext_set_from_names() {
  local names=$1 name flag
  local -a _names=()
  read -ra _names <<< "${names//,/ }"
  for name in "${_names[@]}"; do
    flag=${EXT_FLAGS[$name]:-}
    [ -n "${flag}" ] && printf -v "${flag}" 1
  done
}

# Extract a source archive into a clean directory. A failed build leaves
# generated *.dep/dependency files behind; extracting the next attempt on top
# of them makes make chase stale paths (e.g. PHP 8.6's new
# main/streams/php_stream_errors.h after a rollback to 8.5 headers).
# Usage: ext_extract_src <archive> <top-dir>
ext_extract_src() {
  local archive=$1 dir=$2
  rm -rf -- "${dir}"
  tar xzf "${archive}"
}

# Install a single PHP extension
# Usage: install_php_ext <ext_name>
install_php_ext() {
  local ext_name=$1
  local spec="${EXT_SCRIPTS[$ext_name]}"
  [ -z "$spec" ] && return

  local script=$(echo "$spec" | cut -d'|' -f1)
  local func1=$(echo "$spec" | cut -d'|' -f2)
  local func2=$(echo "$spec" | cut -d'|' -f3)

  # shellcheck disable=SC1090  # ${script} is built from EXT_SCRIPTS
  # Absolute path: callers may be in src/ (upgrade) or the repo root (install).
  . "${current_dir}/include/${script}"
  local rc
  ${func1} 2>&1 | tee -a ${current_dir}/install.log
  rc=${PIPESTATUS[0]}
  [ ${rc} -ne 0 ] && return ${rc}
  # Only call func2 if it's an install function (starts with Install_)
  if [[ -n "$func2" && "$func2" == Install_* ]]; then
    ${func2} 2>&1 | tee -a ${current_dir}/install.log
    rc=${PIPESTATUS[0]}
    [ ${rc} -ne 0 ] && return ${rc}
  fi
  # Explicit success: a trailing '[ ... ] && return' list evaluates to 1
  # when the condition is false and would leak as the function's status
  return 0
}

# Uninstall a single PHP extension
# Usage: uninstall_php_ext <ext_name>
uninstall_php_ext() {
  local ext_name=$1
  local spec="${EXT_SCRIPTS[$ext_name]}"
  [ -z "$spec" ] && return

  local script=$(echo "$spec" | cut -d'|' -f1)

  # shellcheck disable=SC1090  # ${script} is built from EXT_SCRIPTS
  . "${current_dir}/include/${script}"
  # Uninstall functions may appear at any field; only run fields named Uninstall_*
  local i=1
  while true; do
    local func=$(echo "$spec" | cut -d'|' -f${i})
    [ -z "$func" ] && break
    [[ "$func" == Uninstall_* ]] && ${func}
    i=$((i+1))
  done
}

# Check if extension flag is set
# Usage: ext_enabled <ext_name>
# Returns 0 if enabled, 1 if not
ext_enabled() {
  local flag_name="${EXT_FLAGS[$1]}"
  [ -z "$flag_name" ] && return 1
  [[ "${!flag_name}" == 1 ]]
}

# Install all enabled PHP extensions
# Stops at the first failure and returns its exit code
# Usage: install_enabled_exts [log_prefix]
install_enabled_exts() {
  local rc=0
  for ext in "${EXT_ORDER[@]}"; do
    if ext_enabled "$ext"; then
      install_php_ext "$ext"
      rc=$?
      [ ${rc} -ne 0 ] && return ${rc}
    fi
  done
  return 0
}

# Uninstall all enabled PHP extensions
# Usage: uninstall_enabled_exts
uninstall_enabled_exts() {
  for ext in "${EXT_ORDER[@]}"; do
    if ext_enabled "$ext"; then
      uninstall_php_ext "$ext"
    fi
  done
}

# Reload PHP-FPM after extension changes
# Usage: reload_php_fpm
reload_php_fpm() {
  [ -e "${php_install_dir}/sbin/php-fpm" ] && svc_reload php-fpm yes
  [[ -n "${mphp_ver}" && -e "${php_install_dir}${mphp_ver}/sbin/php-fpm" ]] && svc_reload php${mphp_ver}-fpm yes
}
