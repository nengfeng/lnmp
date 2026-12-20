#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
#

export PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
#set -e
set -o pipefail

# Record start time
startTime=$(date +%s)

# 'clear' needs TERM and prints a warning without one (CI, cron, containers)
if [ -n "${TERM}" ]; then
  clear
fi
printf "
#######################################################################
#                              Install                                #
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
init_allocator
. ./include/ip_detect.sh
. ./include/check_os.sh
. ./include/check_dir.sh
. ./include/download.sh
. ./include/get_char.sh
. ./include/ext-common.sh

dbrootpwd=$(< /dev/urandom tr -dc A-Za-z0-9 | head -c16)
dbpostgrespwd=$(< /dev/urandom tr -dc A-Za-z0-9 | head -c16)
dbinstallmethod=1
pgsqlinstallmethod=1
pgsql_ver=""
preflight_flag=n

version() {
  echo "version: 1.7.11"
  echo "updated date: 2026-12-20"
}

Show_Help() {
  version
  echo "Usage: $0  command ...[parameters]....
  --version, -v, -V           Show version info
  --help, -h                  Show this help
  --nginx_option [1-3]        Install Nginx server version
  --php_option [1-${PHP_OPTION_MAX}]         Install PHP version
  --mphp_ver [8${PHP_MINOR_MIN}~8${PHP_MINOR_MAX}]          Install another PHP version (PATH: ${php_install_dir}\${mphp_ver})
  --mphp_addons               Only install another PHP addons
  --phpcache_option [1-2]     Install PHP opcode cache, default: 1 opcache
  --php_extensions [ext name] Install PHP extensions, include ioncube,
                              imagick,fileinfo,imap,ldap,phalcon,
                              yaf,redis,memcached,memcache,mongodb,pgsql,swoole,xdebug
  --nodejs                    Install Nodejs
  --db_option [1-9]           Install DB version
  --dbinstallmethod [1-2]     DB install method, default: 1 binary install
  --pgsqlinstallmethod [1-2]  PostgreSQL install method, default: 1 APT repository
  --pgsql_ver [version]       PostgreSQL version, default: latest (19.x)
  --dbrootpwd [password]      DB super password
  --pureftpd                  Install Pure-Ftpd
  --redis                     Install Redis
  --memcached                 Install Memcached
  --phpmyadmin                Install phpMyAdmin
  --ssh_port [No.]            SSH port
  --firewall                  Enable firewall
  --md5sum                    Check md5sum
  --reboot                    Restart the server after installation
  --preflight                 Validate this distro can satisfy the installer's
                              dependencies (apt package resolution) and exit
                              without downloading or compiling anything.
                              Not read-only: it installs the dependency
                              packages. Intended for CI/dry runs.
  "
}
ARG_NUM=$#

# Parse PHP extension names from comma/space-separated string
# Usage: parse_php_extensions "imagick,redis,swoole"
parse_php_extensions() {
  local exts=$1
  [ -n "$(echo ${exts} | grep -w ioncube)" ] && pecl_ioncube=1
  [ -n "$(echo ${exts} | grep -w imagick)" ] && pecl_imagick=1

  [ -n "$(echo ${exts} | grep -w fileinfo)" ] && pecl_fileinfo=1
  [ -n "$(echo ${exts} | grep -w imap)" ] && pecl_imap=1
  [ -n "$(echo ${exts} | grep -w ldap)" ] && pecl_ldap=1
  [ -n "$(echo ${exts} | grep -w phalcon)" ] && pecl_phalcon=1
  [ -n "$(echo ${exts} | grep -w yaf)" ] && pecl_yaf=1
  [ -n "$(echo ${exts} | grep -w redis)" ] && pecl_redis=1
  [ -n "$(echo ${exts} | grep -w memcached)" ] && pecl_memcached=1
  [ -n "$(echo ${exts} | grep -w memcache)" ] && pecl_memcache=1
  [ -n "$(echo ${exts} | grep -w mongodb)" ] && pecl_mongodb=1
  [ -n "$(echo ${exts} | grep -w pgsql)" ] && pecl_pgsql=1
  [ -n "$(echo ${exts} | grep -w swoole)" ] && pecl_swoole=1
  [ -n "$(echo ${exts} | grep -w xdebug)" ] && pecl_xdebug=1
}

# Set PHP extension flags from number list
# Usage: set_php_ext_from_numbers "2 8 9"
set_php_ext_from_numbers() {
  local nums=$1
  [ -n "$(echo ${nums} | grep -w 1)" ]  && pecl_ioncube=1
  [ -n "$(echo ${nums} | grep -w 2)" ]  && pecl_imagick=1
  [ -n "$(echo ${nums} | grep -w 3)" ]  && pecl_fileinfo=1
  [ -n "$(echo ${nums} | grep -w 4)" ]  && pecl_imap=1
  [ -n "$(echo ${nums} | grep -w 5)" ]  && pecl_ldap=1
  [ -n "$(echo ${nums} | grep -w 6)" ]  && pecl_phalcon=1
  [ -n "$(echo ${nums} | grep -w 7)" ]  && pecl_yaf=1
  [ -n "$(echo ${nums} | grep -w 8)" ]  && pecl_redis=1
  [ -n "$(echo ${nums} | grep -w 9)" ]  && pecl_memcached=1
  [ -n "$(echo ${nums} | grep -w 10)" ] && pecl_memcache=1
  [ -n "$(echo ${nums} | grep -w 11)" ] && pecl_mongodb=1
  [ -n "$(echo ${nums} | grep -w 12)" ] && pecl_swoole=1
  [ -n "$(echo ${nums} | grep -w 13)" ] && pecl_xdebug=1
  [ -n "$(echo ${nums} | grep -w 14)" ] && pecl_pgsql=1
}

# Parse command-line arguments (pure bash, no eval)
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        Show_Help; exit 0
        ;;
      -v|-V|--version)
        version; exit 0
        ;;
      --nginx_option)
        nginx_option=$2; shift 2
        [[ ! ${nginx_option} =~ ^[1-3]$ ]] && { echo "${CWARNING}nginx_option input error! Please only input number 1~3${CEND}"; exit 1; }
        [ -e "${nginx_install_dir}/sbin/nginx" ] && { echo "${CWARNING}Nginx already installed! ${CEND}"; unset nginx_option; }
        [ -e "${tengine_install_dir}/sbin/nginx" ] && { echo "${CWARNING}Tengine already installed! ${CEND}"; unset nginx_option; }
        [ -e "${openresty_install_dir}/nginx/sbin/nginx" ] && { echo "${CWARNING}OpenResty already installed! ${CEND}"; unset nginx_option; }
        ;;
      --php_option)
        php_option=$2; shift 2
        [[ ! ${php_option} =~ ^[1-${PHP_OPTION_MAX}]$ ]] && { echo "${CWARNING}php_option input error! Please only input number 1~${PHP_OPTION_MAX}${CEND}"; exit 1; }
        [ -e "${php_install_dir}/bin/phpize" ] && { echo "${CWARNING}PHP already installed! ${CEND}"; unset php_option; }
        ;;
      --mphp_ver)
        mphp_ver=$2; mphp_flag=y; shift 2
        [[ ! "${mphp_ver}" =~ ^8[${PHP_MINOR_MIN}-${PHP_MINOR_MAX}]$ ]] && { echo "${CWARNING}mphp_ver input error! Please only input number 8${PHP_MINOR_MIN}~8${PHP_MINOR_MAX}${CEND}"; exit 1; }
        ;;
      --mphp_addons)
        mphp_addons_flag=y; shift 1
        ;;
      --phpcache_option)
        phpcache_option=$2; shift 2
        ;;
      --php_extensions)
        php_extensions=$2; shift 2
        parse_php_extensions "${php_extensions}"
        ;;
      --nodejs)
        nodejs_flag=y; shift 1
        [ -e "${nodejs_install_dir}/bin/node" ] && { echo "${CWARNING}Nodejs already installed! ${CEND}"; unset nodejs_flag; }
        ;;
      --db_option)
        db_option=$2; shift 2
        if [[ "${db_option}" =~ ^[1-9]$ ]]; then
          if [[ "${db_option}" == 8 ]]; then
            [ -e "${pgsql_install_dir}/bin/psql" ] && { echo "${CWARNING}PostgreSQL already installed! ${CEND}"; unset db_option; }
          else
            [ -d "${db_install_dir}/support-files" ] && { echo "${CWARNING}MySQL already installed! ${CEND}"; unset db_option; }
          fi
        else
          echo "${CWARNING}db_option input error! Please only input number 1~9${CEND}"
          exit 1
        fi
        [[ "${db_option}" == 9 ]] && echo "${CWARNING}MySQL 26.10 is an Innovation release for testing only; it is not an LTS branch and supports binary install only.${CEND}"
        ;;
      --dbrootpwd)
        dbrootpwd=$2; dbpostgrespwd="${dbrootpwd}"; shift 2
        case "${dbrootpwd}" in
          *'+'*|*'|'*|*'&'*)
            echo "${CWARNING}dbrootpwd cannot contain + or | or & ${CEND}"
            exit 1
            ;;
        esac
        ;;
      --dbinstallmethod)
        dbinstallmethod=$2; shift 2
        [[ ! ${dbinstallmethod} =~ ^[1-2]$ ]] && { echo "${CWARNING}dbinstallmethod input error! Please only input number 1~2${CEND}"; exit 1; }
        ;;
      --pgsqlinstallmethod)
        pgsqlinstallmethod=$2; shift 2
        [[ ! ${pgsqlinstallmethod} =~ ^[1-2]$ ]] && { echo "${CWARNING}pgsqlinstallmethod input error! Please only input number 1~2${CEND}"; exit 1; }
        ;;
      --pgsql_ver)
        pgsql_ver=$2; shift 2
        ;;
      --pureftpd)
        pureftpd_flag=y; shift 1
        [ -e "${pureftpd_install_dir}/sbin/pure-ftpwho" ] && { echo "${CWARNING}Pure-FTPd already installed! ${CEND}"; unset pureftpd_flag; }
        ;;
      --redis)
        redis_flag=y; shift 1
        [ -e "${redis_install_dir}/bin/redis-server" ] && { echo "${CWARNING}redis-server already installed! ${CEND}"; unset redis_flag; }
        ;;
      --memcached)
        memcached_flag=y; shift 1
        [ -e "${memcached_install_dir}/bin/memcached" ] && { echo "${CWARNING}memcached-server already installed! ${CEND}"; unset memcached_flag; }
        ;;
      --phpmyadmin)
        phpmyadmin_flag=y; shift 1
        [ -d "${wwwroot_dir}/default/phpMyAdmin" ] && { echo "${CWARNING}phpMyAdmin already installed! ${CEND}"; unset phpmyadmin_flag; }
        ;;
      --ssh_port)
        ssh_port=$2; shift 2
        ;;
      --firewall)
        firewall_flag=y; shift 1
        ;;
      --md5sum)
        md5sum_flag=y; shift 1
        ;;
      --preflight)
        preflight_flag=y; shift 1
        ;;
      --reboot)
        reboot_flag=y; shift 1
        ;;
      --)
        shift
        ;;
      *)
        echo "${CWARNING}ERROR: unknown argument: $1 ${CEND}" && Show_Help && exit 1
        ;;
    esac
  done
}

parse_args "$@"

# Documented default (see --help): opcode cache = Zend OPcache. Without this,
# a non-interactive run without --phpcache_option left phpcache_option empty,
# which on PHP 8.5 writes opcache.enable=0 (built-in opcache off by default).
phpcache_option=${phpcache_option:-1}

# Run an install step with logging to install.log and abort the whole
# install on failure (the old pipeline never checked the exit code, so a
# failed MySQL/PHP compile was followed by a bogus "Congratulations").
# Usage: run_step <step_name> <command...>
#
# The step must run in the CURRENT shell, not in a subshell: a pipeline
# ('cmd | tee') executes cmd in a subshell, so any global variable a step
# assigns is lost (mphp.sh assigns php_install_dir that way). We therefore
# redirect the step's stdout/stderr into a FIFO drained by tee, which
# keeps the step in the current shell while still duplicating the output.
run_step() {
  local step_name=$1; shift
  local rc=0
  local fifo="${current_dir}/.run_step.$$"
  rm -f "${fifo}"
  if mkfifo -m 600 "${fifo}" 2>/dev/null; then
    tee -a ${current_dir}/install.log < "${fifo}" &
    local tee_pid=$!
    "$@" > "${fifo}" 2>&1
    rc=$?
    wait ${tee_pid} 2>/dev/null
    rm -f "${fifo}"
  else
    # No FIFO available: fall back to a pipeline. The exit code and the
    # log still work, variables set by this step are lost.
    "$@" 2>&1 | tee -a ${current_dir}/install.log
    rc=${PIPESTATUS[0]}
  fi
  if [ ${rc} -ne 0 ]; then
    echo
    echo "${CFAILURE}Install ${step_name} failed (exit ${rc})! Aborting. See ${current_dir}/install.log for details. ${CEND}"
    exit ${rc}
  fi
  return 0
}

# Check md5sum (only for tarball installations)
[ -e "${current_dir}.tar.gz" ] && tool_file=${current_dir}.tar.gz
[ -e "${current_dir}-full.tar.gz" ] && tool_file=${current_dir}-full.tar.gz
if [[ ${ARG_NUM} == 0 ]] && [ ! -e "${HOME}/.lnmp" ] && [ -n "${tool_file}" ]; then
  confirm "Do you want to check md5sum?" md5sum_flag n
fi
if [[ "${md5sum_flag}" == y ]] && [ -n "${tool_file}" ]; then
  tool_file_name=${tool_file##*/}
  if [ -e "${tool_file}" ]; then
    now_script_md5=$(md5sum "${tool_file}" | awk '{print $1}')
    md5_url="https://raw.githubusercontent.com/nengfeng/lnmp/main/md5sum.txt"
    # 先试固定干净 IP 直连：raw.githubusercontent.com 与 github.com 一样
    # 会被污染，而这正是脚本自身校验和清单的来源。
    md5_tmp=""
    if [ "${GH_DIRECT_ENABLED:-y}" != "n" ]; then
      # Not "local": this is top level, not inside a function. Bash refuses
      # "local" outside a function — it prints an error, returns 1, and
      # leaves the variable unset, which silently disabled the pinned
      # download below.
      _md5_pin_file="${TMPDIR:-/tmp}/lnmp_md5sum.$$"
      if gh_direct_download "${md5_url}" "${_md5_pin_file}" 2>/dev/null && [ -s "${_md5_pin_file}" ]; then
        md5_tmp=$(cat "${_md5_pin_file}")
      fi
      rm -f "${_md5_pin_file}"
    fi
    [ -n "${md5_tmp}" ] || md5_tmp=$(curl --connect-timeout 3 -m 5 -fsS "${md5_url}" 2>/dev/null || true)
    if [ -z "${md5_tmp}" ] && [ -n "${GITHUB_ACCELERATOR_URL:-}" ]; then
      md5_tmp=$(curl --connect-timeout 3 -m 5 -fsS "${GITHUB_ACCELERATOR_URL%/}/${md5_url}" 2>/dev/null || true)
    fi
    latest_script_md5=$(printf '%s\n' "${md5_tmp}" | awk -v f="${tool_file_name}" '$2==f {print $1}')
    if [ -z "${latest_script_md5}" ]; then
      echo "${CWARNING}Warning: unable to verify md5 online (no entry for ${tool_file_name} or network failure), skipping.${CEND}"
    elif [ "${now_script_md5}" != "${latest_script_md5}" ]; then
      echo "${CFAILURE}Error: The md5 value of the installation package does not match the official website, please download again, url: https://github.com/nengfeng/lnmp${CEND}"
      exit 1
    else
      echo "${CSUCCESS}MD5 verification passed (${now_script_md5}).${CEND}"
    fi
    # MD5 alone is not tamper-evidence. The release workflow also records
    # sha256sum.txt; verify it in addition whenever an entry exists, so the
    # check tightens automatically for artifacts published after v1.7.2
    # without breaking older packages that only have an md5 entry.
    sha_url="https://raw.githubusercontent.com/nengfeng/lnmp/main/sha256sum.txt"
    sha_tmp=""
    if [ "${GH_DIRECT_ENABLED:-y}" != "n" ]; then
      _sha_pin_file="${TMPDIR:-/tmp}/lnmp_sha256sum.$$"
      if gh_direct_download "${sha_url}" "${_sha_pin_file}" 2>/dev/null && [ -s "${_sha_pin_file}" ]; then
        sha_tmp=$(cat "${_sha_pin_file}")
      fi
      rm -f "${_sha_pin_file}"
    fi
    [ -n "${sha_tmp}" ] || sha_tmp=$(curl --connect-timeout 3 -m 5 -fsS "${sha_url}" 2>/dev/null || true)
    if [ -z "${sha_tmp}" ] && [ -n "${GITHUB_ACCELERATOR_URL:-}" ]; then
      sha_tmp=$(curl --connect-timeout 3 -m 5 -fsS "${GITHUB_ACCELERATOR_URL%/}/${sha_url}" 2>/dev/null || true)
    fi
    latest_script_sha=$(printf '%s\n' "${sha_tmp}" | awk -v f="${tool_file_name}" '$2==f {print $1}')
    if [ -n "${latest_script_sha}" ]; then
      now_script_sha=$(sha256sum "${tool_file}" | awk '{print $1}')
      if [ "${now_script_sha}" != "${latest_script_sha}" ]; then
        echo "${CFAILURE}Error: The sha256 value of the installation package does not match the official website, please download again, url: https://github.com/nengfeng/lnmp${CEND}"
        exit 1
      fi
      echo "${CSUCCESS}SHA256 verification passed (${now_script_sha}).${CEND}"
    fi
  else
    echo "${CFAILURE}Error: ${tool_file} does not exist${CEND}"
    exit 1
  fi
fi

# Use default SSH port 22. If you use another SSH port on your server
if [ -e "/etc/ssh/sshd_config" ]; then
  [ -z "$(grep ^Port /etc/ssh/sshd_config)" ] && now_ssh_port=22 || now_ssh_port=$(grep ^Port /etc/ssh/sshd_config | awk '{print $2}' | head -1)
  if [[ ${ARG_NUM} == 0 ]]; then
    input_string "Please input SSH port" ssh_port "${now_ssh_port}"
  fi
  ssh_port=${ssh_port:-${now_ssh_port}}
  # Numeric check FIRST: [[ arithmetic comparison would accept bash
  # base-notation like 2#1024 and write "Port 2#1024" into sshd_config,
  # which sshd rejects and the SSH service does not come back up.
  if [[ "${ssh_port}" == "22" ]] || [[ "${ssh_port}" =~ ^[0-9]+$ && "${ssh_port}" -gt 1024 && "${ssh_port}" -lt 65535 ]]; then
    :
  else
    echo "${CWARNING}input error! Input range: 22,1025~65534${CEND}"
    exit 1
  fi

  if [[ -z "$(grep ^Port /etc/ssh/sshd_config)" && "${ssh_port}" != '22' ]]; then
    sed -i "s@^#Port.*@&\nPort ${ssh_port}@" /etc/ssh/sshd_config
  elif [ -n "$(grep ^Port /etc/ssh/sshd_config)" ]; then
    sed -i "s@^Port.*@Port ${ssh_port}@" /etc/ssh/sshd_config
  fi
fi

if [[ ${ARG_NUM} == 0 ]]; then
  if [ ! -e "${HOME}/.lnmp" ]; then
    confirm "Do you want to enable firewall?" firewall_flag n
  fi

  # Web server
  confirm "Do you want to install Web server?" web_flag n
  if [[ "${web_flag}" == y ]]; then
    echo 'Please select Nginx server:'
    printf "%b" "	${CMSG}1${CEND}. Install Nginx\n"
    printf "%b" "	${CMSG}2${CEND}. Install Tengine\n"
    printf "%b" "	${CMSG}3${CEND}. Install OpenResty\n"
    printf "%b" "	${CMSG}4${CEND}. Do not install\n"
    select_number "Please input a number" nginx_option 1 4 1
    if [ "${nginx_option}" != '4' ]; then
      check_installed file "${nginx_install_dir}/sbin/nginx" "Nginx" || unset nginx_option
      check_installed file "${tengine_install_dir}/sbin/nginx" "Tengine" || unset nginx_option
      check_installed file "${openresty_install_dir}/nginx/sbin/nginx" "OpenResty" || unset nginx_option
    fi
  fi

  # Database
  confirm "Do you want to install Database?" db_flag n
  if [[ "${db_flag}" == y ]]; then
    echo 'Please select a version of the Database:'
    printf "%b" "	${CMSG}1${CEND}. Install MySQL-9.7\n"
    printf "%b" "	${CMSG}2${CEND}. Install MySQL-8.4\n"
    printf "%b" "	${CMSG}3${CEND}. Install MySQL-8.0\n"
    printf "%b" "	${CMSG}4${CEND}. Install MariaDB-12.3\n"
    printf "%b" "	${CMSG}5${CEND}. Install MariaDB-11.8\n"
    printf "%b" "	${CMSG}6${CEND}. Install MariaDB-11.4\n"
    printf "%b" "	${CMSG}7${CEND}. Install MariaDB-10.11\n"
    printf "%b" "	${CMSG}8${CEND}. Install PostgreSQL\n"
    printf "%b" "	${CMSG}9${CEND}. Install MySQL-26.10 (Innovation, experimental)\n"
    select_number "Please input a number" db_option 1 9 1

    if [[ "${db_option}" == 9 ]]; then
      echo "${CWARNING}MySQL 26.10 is an Innovation release for testing only; it is not an LTS branch and supports binary install only.${CEND}"
    fi

    if [[ "${db_option}" == 8 ]]; then
      check_installed file "${pgsql_install_dir}/bin/psql" "PostgreSQL" || unset db_option
    else
      check_installed dir "${db_install_dir}/support-files" "MySQL/MariaDB" || unset db_option
    fi

    if [ -n "${db_option}" ]; then
      # DB password
      if [[ "${db_option}" == 8 ]]; then
        input_password "Please input the postgres password" dbpwd "${dbpostgrespwd}" 5
        dbpostgrespwd=${dbpwd}
      else
        input_password "Please input the root password of MySQL" dbpwd "${dbrootpwd}" 5
        dbrootpwd=${dbpwd}
      fi

      # Install method (MySQL/MariaDB only)
        if [[ "${db_option}" =~ ^[1-7]$ ]]; then
        echo "Please choose installation of the database:"
        printf "%b" "	${CMSG}1${CEND}. Install database from binary package.\n"
        printf "%b" "	${CMSG}2${CEND}. Install database from source package.\n"
        select_number "Please input a number" dbinstallmethod 1 2 1

        echo "Please select server scenario for database tuning:"
        printf "%b" "	${CMSG}1${CEND}. VPS (Resource-limited virtual server)\n"
        printf "%b" "	${CMSG}2${CEND}. Dedicated Server (Resource-abundant dedicated server)\n"
        select_number "Please input a number" scenario_option 1 2 1
        if [[ "${scenario_option}" == 1 ]]; then
          server_scenario='vps'
        else
          server_scenario='dedicated'
        fi
        sed -i "s@^server_scenario=.*@server_scenario=${server_scenario}@" ./options.conf
      fi

      # MySQL 26.10 is an experimental binary-only option.
      if [[ "${db_option}" == 9 ]]; then
        if [[ "${dbinstallmethod}" != 1 ]]; then
          echo "${CWARNING}MySQL 26.10 experimental option supports binary install only; forcing dbinstallmethod=1.${CEND}"
        fi
        dbinstallmethod=1
      fi

      # PostgreSQL version
      if [[ "${db_option}" == 8 ]]; then
        echo 'Please select a version of the PostgreSQL:'
        printf "%b" "	${CMSG}1${CEND}. Install PostgreSQL-19\n"
        printf "%b" "	${CMSG}2${CEND}. Install PostgreSQL-18\n"
        printf "%b" "	${CMSG}3${CEND}. Install PostgreSQL-17\n"
        printf "%b" "	${CMSG}4${CEND}. Install PostgreSQL-16\n"
        select_number "Please input a number" pgsql_option 1 4 1
        case "${pgsql_option}" in
          1) pgsql_ver=${pgsql19_ver} ;;
          2) pgsql_ver=${pgsql18_ver} ;;
          3) pgsql_ver=${pgsql17_ver} ;;
          4) pgsql_ver=${pgsql16_ver} ;;
        esac

        echo "Please choose installation of PostgreSQL:"
        printf "%b" "	${CMSG}1${CEND}. Install from APT repository (Recommended).\n"
        printf "%b" "	${CMSG}2${CEND}. Install from source compilation.\n"
        select_number "Please input a number" pgsqlinstallmethod 1 2 1
      fi
    fi
  fi

  # PHP
  confirm "Do you want to install PHP?" php_flag n
  if [[ "${php_flag}" == y ]]; then
    check_installed file "${php_install_dir}/bin/phpize" "PHP" || unset php_option
    if [ -z "${php_option}" ] && [ ! -e "${php_install_dir}/bin/phpize" ]; then
      echo 'Please select a version of the PHP:'
      _n=0
      for _tag in $(php_supported_tags); do
        _n=$((_n + 1))
        printf "%b" "	${CMSG}${_n}${CEND}. Install php-$(php_dotted_for_tag "${_tag}")
"
      done
      # Default to 8.5 (option 3): newest branch with broad extension support.
      select_number "Please input a number" php_option 1 ${PHP_OPTION_MAX} 3
    fi

    # PHP opcode cache
    _php_tag=$(php_tag_for_option "${php_option}") || _php_tag=""
    if [ -n "${_php_tag}" ] && [ "$(( 10#${_php_tag#8} ))" -ge "${PHP_OPCACHE_BUILTIN_MINOR}" ]; then
      # Zend OPcache is built in since 8.5 (PHP_OPCACHE_BUILTIN_MINOR):
      # nothing to compile or install, it is toggled via opcache.enable in
      # php.d/02-opcache.ini. Skip the selection menu and just say so.
      phpcache_flag=y
      if [[ "${phpcache_option}" == "1" ]]; then
        echo "${CMSG}PHP $(php_dotted_for_tag "${_php_tag}") includes Zend OPcache built-in - no extra install step; it is enabled by default (opcache.enable=1 in php.d/02-opcache.ini).${CEND}"
      else
        echo "${CMSG}PHP $(php_dotted_for_tag "${_php_tag}") includes Zend OPcache built-in; APCU will be installed and the built-in opcache disabled via php.d/02-opcache.ini.${CEND}"
      fi
    else
      confirm "Do you want to install opcode cache of the PHP?" phpcache_flag y
      if [[ "${phpcache_flag}" == y ]]; then
        echo 'Please select a opcode cache of the PHP:'
        printf "%b" "	${CMSG}1${CEND}. Install Zend OPcache\n"
        printf "%b" "	${CMSG}2${CEND}. Install APCU\n"
        select_number "Please input a number" phpcache_option 1 2 1
      else
        # user declined: keep the global default (1) from forcing
        # --enable-opcache / the opcache ini into a PHP build the user
        # explicitly asked to have no opcode cache
        phpcache_option=
      fi
    fi

    # PHP extensions
    echo
    echo 'Please select PHP extensions:'
    printf "%b" "	${CMSG} 0${CEND}. Do not install\n"
    printf "%b" "	${CMSG} 1${CEND}. Install ioncube\n"
    printf "%b" "	${CMSG} 2${CEND}. Install imagick\n"
    printf "%b" "	${CMSG} 3${CEND}. Install fileinfo\n"
    printf "%b" "	${CMSG} 4${CEND}. Install imap\n"
    printf "%b" "	${CMSG} 5${CEND}. Install ldap\n"
    printf "%b" "	${CMSG} 6${CEND}. Install phalcon\n"
    printf "%b" "	${CMSG} 7${CEND}. Install yaf\n"
    printf "%b" "	${CMSG} 8${CEND}. Install redis\n"
    printf "%b" "	${CMSG} 9${CEND}. Install memcached\n"
    printf "%b" "	${CMSG}10${CEND}. Install memcache\n"
    printf "%b" "	${CMSG}11${CEND}. Install mongodb\n"
    printf "%b" "	${CMSG}12${CEND}. Install swoole\n"
    printf "%b" "	${CMSG}13${CEND}. Install xdebug\n"
    printf "%b" "	${CMSG}14${CEND}. Install pgsql (when PostgreSQL is installed)\n"
    read -e -p "Please input numbers (Default '2 8 9', space-separated): " phpext_option
    phpext_option=${phpext_option:-'2 8 9'}
    if [ "${phpext_option}" != '0' ]; then
      set_php_ext_from_numbers "${phpext_option}"
    fi
  fi

  # Optional components
  confirm "Do you want to install Nodejs?" nodejs_flag n
  [[ "${nodejs_flag}" == y ]] && check_installed file "${nodejs_install_dir}/bin/node" "Nodejs" || unset nodejs_flag

  confirm "Do you want to install Pure-FTPd?" pureftpd_flag n
  [[ "${pureftpd_flag}" == y ]] && check_installed file "${pureftpd_install_dir}/sbin/pure-ftpwho" "Pure-FTPd" || unset pureftpd_flag

  if [[ ${php_option} =~ ^[1-${PHP_OPTION_MAX}]$ ]] || [ -e "${php_install_dir}/bin/phpize" ]; then
    confirm "Do you want to install phpMyAdmin?" phpmyadmin_flag n
    [[ "${phpmyadmin_flag}" == y ]] && check_installed dir "${wwwroot_dir}/default/phpMyAdmin" "phpMyAdmin" || unset phpmyadmin_flag
  fi

  confirm "Do you want to install redis-server?" redis_flag n
  [[ "${redis_flag}" == y ]] && check_installed file "${redis_install_dir}/bin/redis-server" "redis-server" || unset redis_flag

  confirm "Do you want to install memcached-server?" memcached_flag n
  [[ "${memcached_flag}" == y ]] && check_installed file "${memcached_install_dir}/bin/memcached" "memcached" || unset memcached_flag
fi

if [[ ${nginx_option} =~ ^[1-3]$ ]]; then
  [ ! -d "${wwwroot_dir}/default" ] && mkdir -p "${wwwroot_dir}/default"
  [ ! -d "${wwwlogs_dir}" ] && mkdir -p "${wwwlogs_dir}"
fi
# Create www user before setting permissions (nginx/php-fpm runs as www)
# SC2119 is a false positive: create_run_user takes optional $1/$2 that
# default to ${run_user}/${run_group}; this call site means "use the
# configured values", not "forward the script's arguments".
# shellcheck disable=SC2119
[[ ${nginx_option} =~ ^[1-3]$ ]] && create_run_user
# Set improved permissions for /data to enhance security
setup_web_directory_permissions

# install wget gcc curl
if [ ! -e "${HOME}/.lnmp" ]; then
  downloadDepsSrc=1
  # Keep debconf from picking an interactive frontend: without this it warns and
  # walks Dialog -> Readline -> Teletype in CI/containers, and can block an
  # unattended install on a real box.
  export DEBIAN_FRONTEND=noninteractive
  apt-get -y update > /dev/null
  apt-get -y install wget gcc curl gnupg > /dev/null
fi

# get the IP information
IPADDR=$(ip_local)
OUTIP_STATE=$(ip_state)

# openSSL
. ./include/openssl.sh

# Check download source packages
. ./include/check_download.sh

# Set PHP version for download
php_ver_to_use=""
if _php_tag=$(php_tag_for_option "${php_option}"); then
  php_ver_to_use=$(php_ver_for_tag "${_php_tag}")
fi
# Multi-PHP secondary version
mphp_php_ver=""
[ -n "${mphp_ver}" ] && mphp_php_ver=$(php_ver_for_tag "${mphp_ver}")

[[ "${armplatform}" == "y" && "${db_option}" != 9 ]] && dbinstallmethod=2
# PostgreSQL non-interactive defaults (interactive menu sets these at runtime)
[[ "${db_option}" == 8 && -z "${pgsql_ver}" ]] && pgsql_ver=${pgsql19_ver}
# Check memory + disk BEFORE downloading: a box with <5GB free otherwise
# downloads everything and dies mid-`make` with 'No space left on device',
# unrelated to the real cause. Skipped in --preflight (that only validates
# deps, and its CI containers may legitimately be small).
[[ "${preflight_flag}" == y ]] || run_step check_system_resources check_system_resources
# Import the bundled upstream PGP keys BEFORE the download stage runs its
# signature checks (gpg was installed above). Best-effort: a missing gpg or
# key file leaves verify_pgp_signature's "gpg not available" skip path in
# charge, so this can never hard-fail an install by itself.
if [ "${preflight_flag}" != y ] && command -v gpg >/dev/null 2>&1; then
  gpg --import "${current_dir}/keys/"*.asc >/dev/null 2>&1 || true
fi
# --preflight only validates that this distro can satisfy the dependencies;
# skip every download so the run never touches the network beyond apt.
[[ "${preflight_flag}" == y ]] || run_step checkDownload checkDownload

# get OS Memory
. ./include/memory.sh

if [ ! -e "${HOME}/.lnmp" ]; then
  # Check binary dependencies packages
  . ./include/check_sw.sh
  case "${Family}" in
    "debian")
      run_step installDepsDebian installDepsDebian
      # Preflight stops at the dependency stage: the init scripts mutate the
      # running system (ufw/sysctl/limits) and are out of scope for a
      # resolve-only run, and installDepsBySrc needs downloaded tarballs.
      [[ "${preflight_flag}" == y ]] || run_step include/init_Debian.sh . include/init_Debian.sh
      ;;
    "ubuntu")
      run_step installDepsUbuntu installDepsUbuntu
      [[ "${preflight_flag}" == y ]] || run_step include/init_Ubuntu.sh . include/init_Ubuntu.sh
      ;;
  esac
  if [[ "${preflight_flag}" == y ]]; then
    echo "${CSUCCESS}Preflight OK: dependency packages resolved and installed on ${Family}.${CEND}"
    exit 0
  fi
  # Install dependencies from source package
  run_step installDepsBySrc installDepsBySrc
fi

# Preflight on an already-initialised host (~/.lnmp present) has nothing left
# to resolve here; report success instead of falling through to a real install.
if [[ "${preflight_flag}" == y ]]; then
  echo "${CSUCCESS}Preflight OK: dependencies already present (~/.lnmp), nothing to do.${CEND}"
  exit 0
fi

# start Time
startTime=$(date +%s)

# openSSL
run_step Install_openSSL Install_openSSL

# Memory allocator (tcmalloc / jemalloc / none)
if [[ ${nginx_option} =~ ^[1-3]$ ]] || [[ "${db_option}" =~ ^[1-9]$ ]]; then
  case "${allocator_option}" in
    2)
      . include/tcmalloc.sh
      run_step Install_Tcmalloc Install_Tcmalloc
      ;;
    3)
      . include/jemalloc.sh
      run_step Install_Jemalloc Install_Jemalloc
      ;;
  esac
fi

# Database
case "${db_option}" in
  1)
    . include/mysql-9.7.sh
    run_step Install_MySQL97 Install_MySQL97
    ;;
  2)
    . include/mysql-8.4.sh
    run_step Install_MySQL84 Install_MySQL84
    ;;
  3)
    . include/mysql-8.0.sh
    run_step Install_MySQL80 Install_MySQL80
    ;;
  4)
    . include/mariadb-12.3.sh
    run_step Install_MariaDB123 Install_MariaDB123
    ;;
  5)
    . include/mariadb-11.8.sh
    run_step Install_MariaDB118 Install_MariaDB118
    ;;
  6)
    . include/mariadb-11.4.sh
    run_step Install_MariaDB114 Install_MariaDB114
    ;;
  7)
    . include/mariadb-10.11.sh
    run_step Install_MariaDB1011 Install_MariaDB1011
    ;;
  8)
    . include/postgresql.sh
    run_step Install_PostgreSQL Install_PostgreSQL
    ;;
  9)
    . include/mysql-26.10.sh
    run_step Install_MySQL2610 Install_MySQL2610
    ;;
esac

# PHP
if _php_tag=$(php_tag_for_option "${php_option}"); then
  . include/php.sh
  run_step "Install_PHP${_php_tag}" Install_PHP "$(php_ver_for_tag "${_php_tag}")" "${php_with_ssl}"
fi

PHP_addons() {
  # PHP opcode cache
  case "${phpcache_option}" in
    1)
      . include/zendopcache.sh
      run_step Install_ZendOPcache Install_ZendOPcache
      ;;
    2)
      . include/apcu.sh
      run_step Install_APCU Install_APCU
      ;;
  esac

  # pecl_pgsql depends on PostgreSQL; enable it in the unified registry when
  # the server is present so install and uninstall use one extension list.
  [ -e "${pgsql_install_dir}/bin/psql" ] && pecl_pgsql=1

  # Install all enabled PHP extensions (unified)
  run_step install_enabled_exts install_enabled_exts
}

[ "${mphp_addons_flag}" != 'y' ] && PHP_addons

if [[ "${mphp_flag}" == y ]]; then
  . include/mphp.sh
  main_php_install_dir=${php_install_dir}
  # Install_MPHP retargets php_install_dir at the extra PHP
  # (${php_install_dir}${mphp_ver}) so that PHP_addons below installs the
  # extensions for it. Restore it afterwards: phpMyAdmin, redis and
  # memcached are installed later and must target the main PHP.
  run_step Install_MPHP Install_MPHP
  PHP_addons
  php_install_dir=${main_php_install_dir}
fi

# Ensure web server source tarballs exist, download if missing
if [[ "${nginx_option}" =~ ^[1-3]$ ]]; then
  mkdir -p "${current_dir}/src"

  _dl() {
    local expected="$1" url="$2" china_url="${3:-}"
    local official_url="${url}"
    # Prefer the China mirror when one exists (get_mirror_url reads
    # USE_CHINA_MIRROR, which checkDownload has already initialised).
    [ -n "${china_url}" ] && url=$(get_mirror_url "${url}" "${china_url}" "${USE_CHINA_MIRROR}")
    # Reuse Download_src for its retry, integrity probe (gzip -t on cached
    # files) and unified die_hard failure path. It writes to the cwd, so run
    # it from src/; clear the caller-set globals so a previous component's
    # fallback/repack settings do not leak in.
    pushd "${current_dir}/src" > /dev/null || return 1
    src_url="${url}"
    src_url_fallback=""
    [ "${src_url}" != "${official_url}" ] && src_url_fallback="${official_url}"
    src_expected_dir=""
    Download_src "${expected}"
    local rc=$?
    popd > /dev/null
    return ${rc}
  }

  case "${nginx_option}" in
    1) _dl "nginx-${nginx_ver}.tar.gz" "https://nginx.org/download/nginx-${nginx_ver}.tar.gz" || exit 1 ;;
    2) _dl "tengine-${tengine_ver}.tar.gz" "https://tengine.taobao.org/download/tengine-${tengine_ver}.tar.gz" || exit 1 ;;
    3) _dl "openresty-${openresty_ver}.tar.gz" "https://openresty.org/download/openresty-${openresty_ver}.tar.gz" || exit 1 ;;
  esac
  # OpenSSL is official-only: major China mirrors do not provide upstream OpenSSL releases.
  _dl "openssl-${openssl_ver}.tar.gz" "https://github.com/openssl/openssl/releases/download/openssl-${openssl_ver}/openssl-${openssl_ver}.tar.gz" || exit 1
  _dl "pcre2-${pcre_ver}.tar.gz" "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-${pcre_ver}/pcre2-${pcre_ver}.tar.gz" || exit 1
  # Lua deps are now handled by check_download.sh; these _dl calls are a fallback only.
fi

# Nginx server
case "${nginx_option}" in
  1)
    . include/nginx.sh
    run_step Install_Nginx Install_Nginx
    ;;
  2)
    . include/tengine.sh
    run_step Install_Tengine Install_Tengine
    ;;
  3)
    . include/openresty.sh
    run_step Install_OpenResty Install_OpenResty
    ;;
esac

# Nodejs
if [[ "${nodejs_flag}" == y ]]; then
  . include/nodejs.sh
  run_step Install_Nodejs Install_Nodejs
fi

# Pure-FTPd
if [[ "${pureftpd_flag}" == y ]]; then
  . include/pureftpd.sh
  run_step Install_PureFTPd Install_PureFTPd
fi

# phpMyAdmin
if [[ "${phpmyadmin_flag}" == y ]]; then
  . include/phpmyadmin.sh
  run_step Install_phpMyAdmin Install_phpMyAdmin
fi

# redis
if [[ "${redis_flag}" == y ]]; then
  . include/redis.sh
  run_step Install_redis_server Install_redis_server
fi

# memcached
if [[ "${memcached_flag}" == y ]]; then
  . include/memcached.sh
  run_step Install_memcached_server Install_memcached_server
fi

# index example
if [ -d "${wwwroot_dir}/default" ]; then
  . include/demo.sh
  run_step DEMO DEMO
fi

# get web_install_dir and db_install_dir
. include/check_dir.sh

# Starting DB
# Back up a distro-supplied /etc/mysql before this install writes its own. The
# timestamp keeps the move idempotent: with a fixed /etc/mysql_bk name a second
# run moved the directory *into* the existing backup as /etc/mysql_bk/mysql.
if [ -d "/etc/mysql" ]; then
  /bin/mv "/etc/mysql" "/etc/mysql_$(date +%Y%m%d%H%M%S)"
fi
[ -d "${db_install_dir}/support-files" ] && ! svc_is_active mysqld && svc_start mysqld

# reload php
[ -e "${php_install_dir}/sbin/php-fpm" ] && svc_reload php-fpm yes
[[ -n "${mphp_ver}" && -e "${php_install_dir}/sbin/php-fpm" ]] && svc_reload php${mphp_ver}-fpm yes

endTime=$(date +%s)
((installTimeSec=$endTime-$startTime))
((installTimeMin=installTimeSec/60))
((installTimeSec=installTimeSec%60))
echo "####################Congratulations########################"
if [ $installTimeMin -ge 60 ]; then
  ((installTimeHr=installTimeMin/60))
  ((installTimeMin=installTimeMin%60))
  echo "Total Install Time: ${CQUESTION}${installTimeHr}h ${installTimeMin}m ${installTimeSec}s${CEND}"
else
  echo "Total Install Time: ${CQUESTION}${installTimeMin}m ${installTimeSec}s${CEND}"
fi
[[ "${nginx_option}" =~ ^[1-3]$ ]] && printf "%b" "\n$(printf "%-32s" "Nginx install dir":)${CMSG}${web_install_dir}${CEND}\n"
    [[ "${db_option}" =~ ^[1-79]$ ]] && printf "%b" "\n$(printf "%-32s" "Database install dir:")${CMSG}${db_install_dir}${CEND}\n"
    [[ "${db_option}" =~ ^[1-79]$ ]] && echo "$(printf "%-32s" "Database data dir:")${CMSG}${db_data_dir}${CEND}"
    [[ "${db_option}" =~ ^[1-79]$ ]] && echo "$(printf "%-32s" "Database user:")${CMSG}root${CEND}"
    [[ "${db_option}" =~ ^[1-79]$ ]] && echo "$(printf "%-32s" "Database password:")${CMSG}${dbrootpwd}${CEND}"
[[ "${db_option}" == 8 ]] && printf "%b" "\n$(printf "%-32s" "PostgreSQL install dir:")${CMSG}${pgsql_install_dir}${CEND}\n"
[[ "${db_option}" == 8 ]] && echo "$(printf "%-32s" "PostgreSQL data dir:")${CMSG}${pgsql_data_dir}${CEND}"
[[ "${db_option}" == 8 ]] && echo "$(printf "%-32s" "PostgreSQL user:")${CMSG}postgres${CEND}"
[[ "${db_option}" == 8 ]] && echo "$(printf "%-32s" "postgres password:")${CMSG}${dbpostgrespwd}${CEND}"
[[ "${php_option}" =~ ^[1-${PHP_OPTION_MAX}]$ ]] && printf "%b" "\n$(printf "%-32s" "PHP install dir:")${CMSG}${php_install_dir}${CEND}\n"
[[ "${phpcache_option}" == 1 ]] && echo "$(printf "%-32s" "Opcache Control Panel URL:")${CMSG}http://127.0.0.1/ocp.php${CEND} (localhost only)"
[[ "${phpcache_option}" == 2 ]] && echo "$(printf "%-32s" "APC Control Panel URL:")${CMSG}http://127.0.0.1/apc.php${CEND} (localhost only)"
[[ "${pureftpd_flag}" == y ]] && printf "%b" "\n$(printf "%-32s" "Pure-FTPd install dir:")${CMSG}${pureftpd_install_dir}${CEND}\n"
[[ "${pureftpd_flag}" == y ]] && echo "$(printf "%-32s" "Create FTP virtual script:")${CMSG}./pureftpd_vhost.sh${CEND}"
[[ "${phpmyadmin_flag}" == y ]] && printf "%b" "\n$(printf "%-32s" "phpMyAdmin dir:")${CMSG}${wwwroot_dir}/default/phpMyAdmin${CEND}\n"
[[ "${phpmyadmin_flag}" == y ]] && echo "$(printf "%-32s" "phpMyAdmin Control Panel URL:")${CMSG}http://${IPADDR}/phpMyAdmin${CEND}"
[[ "${redis_flag}" == y ]] && printf "%b" "\n$(printf "%-32s" "redis install dir:")${CMSG}${redis_install_dir}${CEND}\n"
[[ "${memcached_flag}" == y ]] && printf "%b" "\n$(printf "%-32s" "memcached install dir:")${CMSG}${memcached_install_dir}${CEND}\n"
if [[ ${nginx_option} =~ ^[1-3]$ ]]; then
  printf "%b" "\n$(printf "%-32s" "Index URL:")${CMSG}http://${IPADDR}/${CEND}\n"
fi

# Security notice about what the installer leaves on the default site. The
# probe pages (phpinfo/ocp/xprober/apc.php) are restricted to localhost by
# the stock config (config/nginx.conf); webgrind and phpMyAdmin ARE publicly
# reachable and need an explicit decision from the operator in production.
_probe_pages=()
for _p in phpinfo.php ocp.php xprober.php apc.php; do
  if [ -e "${wwwroot_dir}/default/${_p}" ]; then _probe_pages+=("${_p}"); fi
done
if [ "${#_probe_pages[@]}" -gt 0 ]; then
  echo
  echo "${CMSG}Probe pages installed (localhost-only via the default-site ACL):${CEND}"
  for _p in "${_probe_pages[@]}"; do echo "    - http://127.0.0.1/${_p}"; done
  echo "  Reach them remotely with an SSH tunnel, e.g.:"
  echo "    ssh -L 8080:127.0.0.1:80 user@$(hostname -I | awk '{print $1}')"
  echo "  Delete what you do not need:"
  _rmargs=""
  for _p in "${_probe_pages[@]}"; do _rmargs="${_rmargs} ${wwwroot_dir}/default/${_p}"; done
  echo "    rm -f${_rmargs}"
fi
_public_panels=()
[ -d "${wwwroot_dir}/default/webgrind" ] && _public_panels+=("webgrind")
if [ "${#_public_panels[@]}" -gt 0 ] || [ "${phpmyadmin_flag}" == y ]; then
  echo
  echo "${CWARNING}==============================================================${CEND}"
  echo "${CWARNING}  SECURITY NOTICE - publicly reachable debug tools${CEND}"
  echo "${CWARNING}==============================================================${CEND}"
  if [ "${#_public_panels[@]}" -gt 0 ]; then
    echo "  These are PUBLICLY reachable (no localhost ACL applies):"
    for _p in "${_public_panels[@]}"; do echo "    - ${wwwroot_dir}/default/${_p}"; done
    echo "  In production, delete them (keep only what your application needs):"
    _rmargs=""
    for _p in "${_public_panels[@]}"; do _rmargs="${_rmargs} ${wwwroot_dir}/default/${_p}"; done
    echo "    rm -rf${_rmargs}"
  fi
  if [ "${phpmyadmin_flag}" == y ]; then
    echo "  phpMyAdmin is installed and publicly reachable at:"
    echo "    ${wwwroot_dir}/default/phpMyAdmin   ( http://${IPADDR}/phpMyAdmin )"
    echo "  Rename it to a non-default name, or move it out of the web root, and move it back only when you need it:"
    echo "    mv ${wwwroot_dir}/default/phpMyAdmin ${wwwroot_dir}/default/PHPMA.bak   # hide"
    echo "    mv ${wwwroot_dir}/default/PHPMA.bak   ${wwwroot_dir}/default/phpMyAdmin # restore"
  fi
  echo
fi

if [[ ${ARG_NUM} == 0 ]]; then
  echo "${CMSG}Please restart the server and see if the services start up fine.${CEND}"
  # health_check.sh existed but nothing pointed at it: the README's command
  # list did not mention it and neither did this summary, so a fresh install
  # gave no way to learn the stack could be verified (or auto-repaired) in
  # one command.
  echo "${CMSG}Then run ./health_check.sh to verify services, ports, functional tests, backups and resources (add --fix to auto-restart failed services).${CEND}"
  confirm "Do you want to restart OS?" reboot_flag n
fi
# NOTE: keep this an `if` statement, not `<test> && reboot`.  As the last
# command in the script, `[[ ... ]] && reboot` makes the whole script exit 1
# whenever no reboot is requested (non-interactive runs, or answering "no"),
# which makes every automated install look like a failure.
if [[ "${reboot_flag}" == y ]]; then
  reboot
fi
exit 0
