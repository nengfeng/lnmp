#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
# Description: Upgrade script for LNMP stack components

export PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
# 'clear' needs TERM and prints a warning without one (CI, cron, containers)
if [ -n "${TERM}" ]; then
  clear
fi
printf "
#######################################################################
#                    Upgrade Software versions                        #
#######################################################################
"
# Check if user is root
[ "$(id -u)" != "0" ] && { echo "${CFAILURE}Error: You must be root to run this script${CEND}"; exit 1; }

current_dir=$(dirname "$(readlink -f "$0")")
pushd "${current_dir}" > /dev/null
. ./versions.txt
. ./options.conf
. ./include/color.sh
. ./include/common.sh
. ./include/components.sh
. ./include/options-validate.sh
validate_options || { echo "${CFAILURE}options.conf validation failed!${CEND}"; exit 1; }
init_allocator
. ./include/ip_detect.sh
. ./include/check_os.sh
. ./include/check_dir.sh
. ./include/verynginx.sh
. ./include/download.sh
. ./include/check_download.sh
. ./include/openssl.sh
. ./include/php-common.sh
. ./include/get_char.sh
. ./include/upgrade_web.sh
. ./include/upgrade_db.sh
. ./include/upgrade_php.sh
. ./include/upgrade_redis.sh
. ./include/upgrade_memcached.sh
. ./include/upgrade_phpmyadmin.sh
. ./include/upgrade_script.sh

# get the out ip country
OUTIP_STATE=$(ip_state)

# ============================================
# Helper Functions
# ============================================

# Check if a component is installed
# Usage: upgrade_target_installed <install_dir> <binary> <name>
#
# Deliberately NOT named check_installed: include/common.sh, which this script
# sources a few lines above, already defines check_installed with a DIFFERENT
# signature - (type, path, name), where the type argument selects between a
# file and a directory probe, and a return of 1 means "already installed,
# skip it". This one is (dir, binary, name) and a return of 1 means "not
# installed, skip the upgrade". Two opposite contracts on one name only
# worked because this definition happened to come later and shadowed the
# other; renaming removes the ordering dependency for good.
upgrade_target_installed() {
  local dir=$1 bin=$2 name=$3
  if [ ! -e "${dir}/${bin}" ]; then
    echo "${CWARNING}${name} is not installed${CEND}"
    return 1
  fi
  return 0
}

# Validate version format (X.Y.Z)
# Usage: validate_version <version> <name>
validate_version() {
  local ver=$1 name=$2
  if [ -n "${ver}" ] && [[ ! "${ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "${CFAILURE}Invalid version format for ${name}: ${ver} (expected X.Y.Z)${CEND}"
    return 1
  fi
  return 0
}

# Show current versions of installed components
show_versions() {
  echo "${CCYAN}Current Versions:${CEND}"
  [ -e "${nginx_install_dir}/sbin/nginx" ] && echo "  Nginx: $(${nginx_install_dir}/sbin/nginx -v 2>&1 | awk -F/ '{print $2}')"
  [ -e "${tengine_install_dir}/sbin/nginx" ] && echo "  Tengine: $(${tengine_install_dir}/sbin/nginx -v 2>&1 | awk -F/ '{print $2}')"
  [ -e "${openresty_install_dir}/nginx/sbin/nginx" ] && echo "  OpenResty: $(${openresty_install_dir}/nginx/sbin/nginx -v 2>&1 | awk -F/ '{print $2}')"
  [ -e "${php_install_dir}/bin/php" ] && echo "  PHP: $(${php_install_dir}/bin/php -v 2>/dev/null | head -1 | awk '{print $2}')"
  if [ -e "${mysql_install_dir}/bin/mysql" ]; then
    echo "  MySQL: $(${mysql_install_dir}/bin/mysql -V 2>/dev/null | awk '{print $3}')"
  elif [ -e "${mariadb_install_dir}/bin/mysql" ]; then
    echo "  MariaDB: $(${mariadb_install_dir}/bin/mysql -V 2>/dev/null | awk '{print $3}')"
  fi
  [ -e "${redis_install_dir}/bin/redis-server" ] && echo "  Redis: $(${redis_install_dir}/bin/redis-server --version 2>/dev/null | awk -F= '{print $2}' | awk '{print $1}')"
  [ -e "${memcached_install_dir}/bin/memcached" ] && echo "  Memcached: $(${memcached_install_dir}/bin/memcached -V 2>&1 | awk '{print $2}')"
  echo
}

# ============================================
# Upgrade Functions
# ============================================

# Update CA root certificates
# Verifies the downloaded bundle against curl.se's published
# cacert.pem.sha256 before replacing src/cacert.pem or the installed copies.
Upgrade_Cacert() {
  local work expected_sha actual_sha cert_count
  echo "${CMSG}Updating CA root certificates...${CEND}"

  work=$(mktemp -d /tmp/lnmp_cacert.XXXXXX) || {
    echo "${CFAILURE}Failed to create a temporary directory for CA update${CEND}"
    return 1
  }
  pushd "${current_dir}/src" > /dev/null || {
    rm -rf "${work}"
    echo "${CFAILURE}Source directory ${current_dir}/src does not exist${CEND}"
    return 1
  }

  echo "Downloading latest cacert.pem from curl.se..."
  if ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 120 \
         -o "${work}/cacert.pem.sha256" "https://curl.se/ca/cacert.pem.sha256" 2>/dev/null \
     || ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 120 \
         -o "${work}/cacert.pem" "https://curl.se/ca/cacert.pem" 2>/dev/null; then
    echo "${CFAILURE}Failed to download cacert.pem or its checksum from curl.se${CEND}"
    rm -rf "${work}"
    popd > /dev/null
    return 1
  fi

  expected_sha=$(awk '$2 == "cacert.pem" || $2 == "*cacert.pem" { print $1; exit }' "${work}/cacert.pem.sha256" | tr -d '\r')
  expected_sha=${expected_sha,,}
  actual_sha=$(sha256sum "${work}/cacert.pem" | awk '{print $1}')
  cert_count=$(grep -c '^-----BEGIN CERTIFICATE-----' "${work}/cacert.pem" || true)
  if [[ ! "${expected_sha}" =~ ^[0-9a-f]{64}$ ]] || [ "${actual_sha}" != "${expected_sha}" ]; then
    echo "${CFAILURE}cacert.pem failed SHA256 verification (expected ${expected_sha:-<missing>}, got ${actual_sha:-<none>})${CEND}"
    rm -rf "${work}"
    popd > /dev/null
    return 1
  fi
  if ! grep -q 'Bundle of CA Root Certificates' "${work}/cacert.pem" \
     || [ "${cert_count:-0}" -lt 50 ]; then
    echo "${CFAILURE}cacert.pem does not look like a CA bundle (${cert_count:-0} certificates)${CEND}"
    rm -rf "${work}"
    popd > /dev/null
    return 1
  fi

  # Backup old file
  [ -f cacert.pem ] && mv cacert.pem cacert.pem.bak

  # Use new file
  if ! mv "${work}/cacert.pem" cacert.pem; then
    echo "${CFAILURE}Failed to replace cacert.pem${CEND}"
    rm -rf "${work}"
    popd > /dev/null
    return 1
  fi

  # Update OpenSSL cert if installed
  if [ -d "${openssl_install_dir}" ]; then
    /bin/cp cacert.pem "${openssl_install_dir}/cert.pem"
    echo "${CSUCCESS}Updated ${openssl_install_dir}/cert.pem${CEND}"
  fi

  # Update system cert if exists
  if [ -f /etc/pki/tls/certs/ca-bundle.crt ]; then
    /bin/cp cacert.pem /etc/pki/tls/certs/ca-bundle.crt
  fi

  echo "${CSUCCESS}CA root certificates updated successfully!${CEND}"
  rm -rf "${work}"
  popd > /dev/null
  return 0
}

# ============================================
# Help & Menu
# ============================================

Show_Help() {
  echo
  echo "Usage: $0  command ...[version]....
  --help, -h                  Show this help message
  --version, -v               Show current component versions
  --nginx        [version]    Upgrade Nginx
  --tengine      [version]    Upgrade Tengine
  --openresty    [version]    Upgrade OpenResty
  --db           [version]    Upgrade MySQL/MariaDB
  --php          [version]    Upgrade PHP
  --redis        [version]    Upgrade Redis
  --memcached    [version]    Upgrade Memcached
  --phpmyadmin   [version]    Upgrade phpMyAdmin
  --allocator    [1|2|3]      Set memory allocator (1=none, 2=tcmalloc, 3=jemalloc)
  --script                    Upgrade scripts latest
  --acme.sh                   Upgrade acme.sh latest
  --cacert                    Update CA root certificates
  "
}

# Interactive upgrade menu
# Usage: Menu
# Description: Displays an interactive menu for selecting components to upgrade
Menu() {
  while :; do
    printf "%b" "
What Are You Doing?
\t${CMSG} 1${CEND}. Upgrade Nginx/Tengine/OpenResty
\t${CMSG} 2${CEND}. Upgrade MySQL/MariaDB
\t${CMSG} 3${CEND}. Upgrade PHP
\t${CMSG} 4${CEND}. Upgrade Redis
\t${CMSG} 5${CEND}. Upgrade Memcached
\t${CMSG} 6${CEND}. Upgrade phpMyAdmin
\t${CMSG} 7${CEND}. Upgrade scripts latest
\t${CMSG} 8${CEND}. Upgrade acme.sh latest
\t${CMSG} 9${CEND}. Update CA root certificates
\t${CMSG} q${CEND}. Exit
"
    echo
    read -e -p "Please input the correct option: " Upgrade_flag
    if [[ ! "${Upgrade_flag}" =~ ^[1-9,q]$ ]]; then
      echo "${CWARNING}input error! Please only input 1~9 and q${CEND}"
    else
      case "${Upgrade_flag}" in
        1)
          if upgrade_target_installed "${nginx_install_dir}/sbin" "nginx" "Nginx"; then Upgrade_Nginx && verynginx_post_upgrade_check || upgrade_failed=1; fi
          if upgrade_target_installed "${tengine_install_dir}/sbin" "nginx" "Tengine"; then Upgrade_Tengine && verynginx_post_upgrade_check || upgrade_failed=1; fi
          if upgrade_target_installed "${openresty_install_dir}/nginx/sbin" "nginx" "OpenResty"; then Upgrade_OpenResty && verynginx_post_upgrade_check || upgrade_failed=1; fi
          ;;
        2)
          Upgrade_DB || upgrade_failed=1
          ;;
        3)
          if upgrade_target_installed "${php_install_dir}/bin" "php" "PHP"; then Upgrade_PHP || upgrade_failed=1; fi
          ;;
        4)
          if upgrade_target_installed "${redis_install_dir}/bin" "redis-server" "Redis"; then Upgrade_Redis || upgrade_failed=1; fi
          ;;
        5)
          if upgrade_target_installed "${memcached_install_dir}/bin" "memcached" "Memcached"; then Upgrade_Memcached || upgrade_failed=1; fi
          ;;
        6)
          Upgrade_phpMyAdmin || upgrade_failed=1
          ;;
        7)
          Upgrade_Script || upgrade_failed=1
          ;;
        8)
          if [ -e "${HOME}/.acme.sh/acme.sh" ]; then
            "${HOME}/.acme.sh/acme.sh" --force --upgrade || upgrade_failed=1
            "${HOME}/.acme.sh/acme.sh" --version || upgrade_failed=1
          fi
          ;;
        9)
          Upgrade_Cacert || upgrade_failed=1
          ;;
        q)
          exit ${upgrade_failed:-0}
          ;;
        *)
          echo "${CWARNING}Invalid option!${CEND}"
          ;;
      esac
    fi
  done
}

# ============================================
# Main
# ============================================

ARG_NUM=$#
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      Show_Help; exit 0
      ;;
    -v|--version)
      show_versions; exit 0
      ;;
    --nginx)
      nginx_flag=y
      if [[ $# -ge 2 ]] && [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        NEW_nginx_ver=$2; shift 2
      else
        shift 1
      fi
      ;;
    --tengine)
      tengine_flag=y
      if [[ $# -ge 2 ]] && [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        NEW_tengine_ver=$2; shift 2
      else
        shift 1
      fi
      ;;
    --openresty)
      openresty_flag=y
      if [[ $# -ge 2 ]] && [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        NEW_openresty_ver=$2; shift 2
      else
        shift 1
      fi
      ;;
    --db)
      db_flag=y
      if [[ $# -ge 2 ]] && [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        NEW_db_ver=$2; shift 2
      else
        shift 1
      fi
      ;;
    --php)
      php_flag=y
      if [[ $# -ge 2 ]] && [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        NEW_php_ver=$2; shift 2
      else
        shift 1
      fi
      ;;
    --redis)
      redis_flag=y
      if [[ $# -ge 2 ]] && [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        NEW_redis_ver=$2; shift 2
      else
        shift 1
      fi
      ;;
    --memcached)
      memcached_flag=y
      if [[ $# -ge 2 ]] && [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        NEW_memcached_ver=$2; shift 2
      else
        shift 1
      fi
      ;;
    --allocator)
      if [[ $# -ge 2 ]] && [[ "$2" =~ ^[123]$ ]]; then
        allocator_option=$2; init_allocator; shift 2
      else
        shift 1
      fi
      ;;
    --phpmyadmin)
      phpmyadmin_flag=y
      if [[ $# -ge 2 ]] && [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        NEW_phpmyadmin_ver=$2; shift 2
      else
        shift 1
      fi
      ;;
    --script)
      NEW_Script_ver=latest; shift 1
      ;;
    --acme.sh)
      NEW_acme_ver=latest; shift 1
      ;;
    --cacert)
      cacert_flag=y; shift 1
      ;;
    --)
      shift
      ;;
    *)
      echo "${CWARNING}ERROR: unknown argument! ${CEND}" && Show_Help && exit 1
      ;;
  esac
done

# Validate version formats.
# Every variable the parser fills from $2 has to appear here. The parser's own
# per-option test is a PREFIX match - ^[0-9]+\.[0-9]+\.[0-9]+ with no trailing
# anchor - so it accepts "8.4.3.1"; validate_version's anchored pattern is the
# only layer that can reject that. --db and --phpmyadmin were missing, so
# `upgrade.sh --db 8.4.3.1` sailed past both layers and into the upgrade with
# a malformed version while `--nginx 1.28.2.1` was correctly refused.
validate_failed=0
[ -n "${NEW_nginx_ver}" ] && { validate_version "${NEW_nginx_ver}" "Nginx" || validate_failed=1; }
[ -n "${NEW_tengine_ver}" ] && { validate_version "${NEW_tengine_ver}" "Tengine" || validate_failed=1; }
[ -n "${NEW_openresty_ver}" ] && { validate_version "${NEW_openresty_ver}" "OpenResty" || validate_failed=1; }
[ -n "${NEW_db_ver}" ] && { validate_version "${NEW_db_ver}" "MySQL/MariaDB" || validate_failed=1; }
[ -n "${NEW_php_ver}" ] && { validate_version "${NEW_php_ver}" "PHP" || validate_failed=1; }
[ -n "${NEW_redis_ver}" ] && { validate_version "${NEW_redis_ver}" "Redis" || validate_failed=1; }
[ -n "${NEW_memcached_ver}" ] && { validate_version "${NEW_memcached_ver}" "Memcached" || validate_failed=1; }
[ -n "${NEW_phpmyadmin_ver}" ] && { validate_version "${NEW_phpmyadmin_ver}" "phpMyAdmin" || validate_failed=1; }
[ "${validate_failed}" -eq 1 ] && exit 1

upgrade_failed=0
if [[ "${ARG_NUM}" == 0 ]]; then
  Menu
else
  [[ "${nginx_flag}" == "y" ]] && { Upgrade_Nginx && verynginx_post_upgrade_check || upgrade_failed=1; }
  [[ "${tengine_flag}" == "y" ]] && { Upgrade_Tengine && verynginx_post_upgrade_check || upgrade_failed=1; }
  [[ "${openresty_flag}" == "y" ]] && { Upgrade_OpenResty && verynginx_post_upgrade_check || upgrade_failed=1; }
  [[ "${db_flag}" == "y" ]] && { Upgrade_DB || upgrade_failed=1; }
  [[ "${php_flag}" == "y" ]] && { Upgrade_PHP || upgrade_failed=1; }
  [[ "${redis_flag}" == "y" ]] && { Upgrade_Redis || upgrade_failed=1; }
  [[ "${memcached_flag}" == "y" ]] && { Upgrade_Memcached || upgrade_failed=1; }
  [[ "${phpmyadmin_flag}" == "y" ]] && { Upgrade_phpMyAdmin || upgrade_failed=1; }
  [[ "${NEW_Script_ver}" == "latest" ]] && { Upgrade_Script || upgrade_failed=1; }
  if [[ "${NEW_acme_ver}" == "latest" ]] && [ -e "${HOME}/.acme.sh/acme.sh" ]; then
    "${HOME}/.acme.sh/acme.sh" --force --upgrade || upgrade_failed=1
    "${HOME}/.acme.sh/acme.sh" --version || upgrade_failed=1
  fi
  [[ "${cacert_flag}" == "y" ]] && { Upgrade_Cacert || upgrade_failed=1; }
fi
exit ${upgrade_failed}
