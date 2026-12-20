#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
#

export PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
# 'clear' needs TERM and prints a warning without one (CI, cron, containers)
if [ -n "${TERM}" ]; then
  clear
fi
printf "
#######################################################################
#                              Uninstall                              #
#######################################################################
"
# Check if user is root
[ "$(id -u)" != "0" ] && { echo "${CFAILURE}Error: You must be root to run this script${CEND}"; exit 1; }

current_dir=$(dirname "$(readlink -f $0)")
pushd ${current_dir} > /dev/null
. ./options.conf
. ./include/color.sh
. ./include/common.sh
. ./include/ext-common.sh
. ./include/get_char.sh
. ./include/check_dir.sh

Show_Help() {
  echo
  echo "Usage: $0  command ...[parameters]....
  --quiet, -q                   quiet operation (skip prompts)
  --yes, -y                     confirm uninstall (required in quiet mode)
  --all                         Uninstall All
  --web                         Uninstall Nginx/Tengine/OpenResty
  --mysql                       Uninstall MySQL/MariaDB
  --postgresql                  Uninstall PostgreSQL
  --mongodb                     Uninstall MongoDB
  --php                         Uninstall PHP (PATH: ${php_install_dir})
  --mphp_ver [8${PHP_MINOR_MIN}~8${PHP_MINOR_MAX}]            Uninstall another PHP version (PATH: ${php_install_dir}\${mphp_ver})
  --allphp                      Uninstall all PHP
  --phpcache                    Uninstall PHP opcode cache
  --php_extensions [ext name]   Uninstall PHP extensions, include ioncube,
                                imagick,fileinfo,imap,ldap,phalcon,
                                yaf,redis,memcached,memcache,mongodb,pgsql,swoole,xdebug
  --pureftpd                    Uninstall PureFtpd
  --redis                       Uninstall Redis-server
  --memcached                   Uninstall Memcached-server
  --phpmyadmin                  Uninstall phpMyAdmin
  --nodejs                      Uninstall Nodejs (PATH: ${nodejs_install_dir})
  "
}

ARG_NUM=$#
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      Show_Help; exit 0
      ;;
    -q|--quiet)
      quiet_flag=y
      shift 1
      ;;
    --yes|-y)
      uninstall_flag=y
      shift 1
      ;;
    --all)
      all_flag=y
      web_flag=y
      mysql_flag=y
      postgresql_flag=y
      mongodb_flag=y
      allphp_flag=y
      nodejs_flag=y
      pureftpd_flag=y
      redis_flag=y
      memcached_flag=y
      phpmyadmin_flag=y
      shift 1
      ;;
    --web)
      web_flag=y; shift 1
      ;;
    --mysql)
      mysql_flag=y; shift 1
      ;;
    --postgresql)
      postgresql_flag=y; shift 1
      ;;
    --mongodb)
      mongodb_flag=y; shift 1
      ;;
    --php)
      php_flag=y; shift 1
      ;;
    --mphp_ver)
      mphp_ver=$2; mphp_flag=y; shift 2
      [[ ! "${mphp_ver}" =~ ^8[${PHP_MINOR_MIN}-${PHP_MINOR_MAX}]$ ]] && { echo "${CWARNING}mphp_ver input error! Please only input number 8${PHP_MINOR_MIN}~${PHP_MINOR_MAX}${CEND}"; exit 1; }
      ;;
    --allphp)
      allphp_flag=y; shift 1
      ;;
    --phpcache)
      phpcache_flag=y; shift 1
      ;;
    --php_extensions)
      php_extensions=$2; shift 2
      [ -n "$(echo ${php_extensions} | grep -w ioncube)" ] && pecl_ioncube=1
      [ -n "$(echo ${php_extensions} | grep -w imagick)" ] && pecl_imagick=1
  
      [ -n "$(echo ${php_extensions} | grep -w fileinfo)" ] && pecl_fileinfo=1
      [ -n "$(echo ${php_extensions} | grep -w imap)" ] && pecl_imap=1
      [ -n "$(echo ${php_extensions} | grep -w ldap)" ] && pecl_ldap=1
      [ -n "$(echo ${php_extensions} | grep -w phalcon)" ] && pecl_phalcon=1
      [ -n "$(echo ${php_extensions} | grep -w yaf)" ] && pecl_yaf=1
      [ -n "$(echo ${php_extensions} | grep -w redis)" ] && pecl_redis=1
      [ -n "$(echo ${php_extensions} | grep -w memcached)" ] && pecl_memcached=1
      [ -n "$(echo ${php_extensions} | grep -w memcache)" ] && pecl_memcache=1
      [ -n "$(echo ${php_extensions} | grep -w mongodb)" ] && pecl_mongodb=1
      [ -n "$(echo ${php_extensions} | grep -w pgsql)" ] && pecl_pgsql=1
      [ -n "$(echo ${php_extensions} | grep -w swoole)" ] && pecl_swoole=1
      [ -n "$(echo ${php_extensions} | grep -w xdebug)" ] && pecl_xdebug=1
      ;;
    --nodejs)
      nodejs_flag=y; shift 1
      ;;
    --pureftpd)
      pureftpd_flag=y; shift 1
      ;;
    --redis)
      redis_flag=y; shift 1
      ;;
    --memcached)
      memcached_flag=y; shift 1
      ;;
    --phpmyadmin)
      phpmyadmin_flag=y; shift 1
      ;;
    --)
      shift
      ;;
    *)
      echo "${CWARNING}ERROR: unknown argument! ${CEND}" && Show_Help && exit 1
      ;;
  esac
done

# Remove an install directory from the PATH export in /etc/profile.
# add_to_path() prepends every prefix on the SAME 'export PATH=' line, so
# the entry has to be removed by string substitution. Deleting the whole
# line (':<dir>:d') also dropped the PATH of nginx/php/mysql - i.e.
# uninstalling nginx made the php and mysql binaries unavailable too.
# Usage: remove_from_path <dir>
remove_from_path() {
  local dir=$1
  [ -z "${dir}" ] && return 0
  [ -e /etc/profile ] || return 0
  sed -i "s@${dir}:@@g" /etc/profile
}

Uninstall_status() {
  if [ "${quiet_flag}" != 'y' ]; then
    while :; do echo
      read -e -p "Do you want to uninstall? [y/n]: " uninstall_flag
      if [[ ! ${uninstall_flag} =~ ^[y,n]$ ]]; then
        echo "${CWARNING}input error! Please only input 'y' or 'n'${CEND}"
      else
        break
      fi
    done
  elif [ "${uninstall_flag}" != 'y' ]; then
    # quiet mode must be confirmed explicitly, otherwise a stray -q wipes data with no prompt
    echo "${CFAILURE}Quiet mode requires an explicit confirmation: pass --yes to uninstall.${CEND}"
    exit 1
  fi
}

Print_Warn() {
  echo
  echo "${CWARNING}You will uninstall lnmp, Please backup your configure files and DB data! ${CEND}"
}

Print_web() {
  [ -d "${nginx_install_dir}" ] && echo "${nginx_install_dir}"
  [ -d "${tengine_install_dir}" ] && echo "${tengine_install_dir}"
  [ -d "${openresty_install_dir}" ] && echo "${openresty_install_dir}"
  [ -e "/etc/init.d/nginx" ] && echo /etc/init.d/nginx
  [ -e "/lib/systemd/system/nginx.service" ] && echo /lib/systemd/system/nginx.service
  [ -e "/etc/logrotate.d/nginx" ] && echo /etc/logrotate.d/nginx
}

Uninstall_Web() {
  # Nginx: stop+disable service BEFORE removing binary so systemd can't respawn it
  [ -d "${nginx_install_dir}" ] && {
    svc_stop nginx > /dev/null 2>&1
    [ -e "/lib/systemd/system/nginx.service" ] && { svc_disable nginx > /dev/null 2>&1; rm -f /lib/systemd/system/nginx.service; }
    rm -rf "${nginx_install_dir}" /etc/init.d/nginx /etc/logrotate.d/nginx
    remove_from_path "${nginx_install_dir}/sbin"
    echo "${CMSG}Nginx uninstall completed! ${CEND}"
  }
  # Tengine
  [ -d "${tengine_install_dir}" ] && {
    svc_stop nginx > /dev/null 2>&1
    [ -e "/lib/systemd/system/nginx.service" ] && { svc_disable nginx > /dev/null 2>&1; rm -f /lib/systemd/system/nginx.service; }
    rm -rf "${tengine_install_dir}" /etc/init.d/nginx /etc/logrotate.d/nginx
    remove_from_path "${tengine_install_dir}/sbin"
    echo "${CMSG}Tengine uninstall completed! ${CEND}"
  }
  # OpenResty
  [ -d "${openresty_install_dir}" ] && {
    svc_stop nginx > /dev/null 2>&1
    [ -e "/lib/systemd/system/nginx.service" ] && { svc_disable nginx > /dev/null 2>&1; rm -f /lib/systemd/system/nginx.service; }
    rm -rf "${openresty_install_dir}" /etc/init.d/nginx /etc/logrotate.d/nginx
    remove_from_path "${openresty_install_dir}/nginx/sbin"
    echo "${CMSG}OpenResty uninstall completed! ${CEND}"
  }
  # Fallback: service file may remain if all install dirs were already removed manually
  [ -e "/lib/systemd/system/nginx.service" ] && { svc_disable nginx > /dev/null 2>&1; rm -f /lib/systemd/system/nginx.service; }
  # Clean up LuaJIT and lua libraries (no longer needed after web server removal)
  if [ ! -d "${nginx_install_dir}" ] && [ ! -d "${tengine_install_dir}" ] && [ ! -d "${openresty_install_dir}" ]; then
    rm -f /usr/local/lib/libluajit-5.1.so*
    rm -rf /usr/local/lib/lua /usr/local/include/luajit-2.1
    # /usr/local/share/lua is a shared system location (luarocks and other Lua
    # software live there too), so only drop the 5.1 symlink this project created,
    # and the parent only if it is now empty.
    [ -h "/usr/local/share/lua/5.1" ] && rm -f "/usr/local/share/lua/5.1"
    rmdir /usr/local/share/lua 2>/dev/null
    rm -f /etc/ld.so.conf.d/luajit.conf
    ldconfig 2>/dev/null
  fi
   if [ -e "${wwwroot_dir}" ]; then
    if [ "${quiet_flag}" == 'y' ]; then move_www=y; else read -e -p "Move ${wwwroot_dir} to ${wwwroot_dir}_bak? (y/n): " move_www; fi
    [[ "${move_www}" == "y" ]] && /bin/mv "${wwwroot_dir}" "${wwwroot_dir}_$(date +%Y%m%d%H)"
  fi
  sed -i 's@^website_name=.*@website_name=@' ./options.conf
  sed -i 's@^backup_content=.*@backup_content=@' ./options.conf
}

Print_MySQL() {
  [ -e "/etc/logrotate.d/mysql" ] && echo /etc/logrotate.d/mysql
  [ -e "${db_install_dir}" ] && echo ${db_install_dir}
  [ -e "/etc/init.d/mysqld" ] && echo /etc/init.d/mysqld
  [ -e "/etc/my.cnf" ] && echo /etc/my.cnf
}

Print_PostgreSQL() {
  [ -e "${pgsql_install_dir}" ] && echo ${pgsql_install_dir}
  [ -e "/etc/init.d/postgresql" ] && echo /etc/init.d/postgresql
  [ -e "/lib/systemd/system/postgresql.service" ] && echo /lib/systemd/system/postgresql.service
}

Print_MongoDB() {
  [ -e "${mongo_install_dir}" ] && echo ${mongo_install_dir}
  [ -e "/etc/init.d/mongod" ] && echo /etc/init.d/mongod
  [ -e "/lib/systemd/system/mongod.service" ] && echo /lib/systemd/system/mongod.service
  [ -e "/etc/mongod.conf" ] && echo /etc/mongod.conf
}

Uninstall_MySQL() {
  # uninstall mysql,mariadb
  if [ -d "${db_install_dir}/support-files" ]; then
    svc_stop mysqld > /dev/null 2>&1
    rm -rf "${db_install_dir}" /etc/init.d/mysqld /etc/my.cnf /etc/logrotate.d/mysql*
    # Remove systemd units so a broken mysqld is not re-triggered on boot
    [ -e "/lib/systemd/system/mysqld.service" ] && \
      { svc_disable mysqld > /dev/null 2>&1; rm -f /lib/systemd/system/mysqld.service; }
    [ -e "/lib/systemd/system/mariadb.service" ] && \
      { svc_disable mariadb > /dev/null 2>&1; rm -f /lib/systemd/system/mariadb.service; }
    # Remove ld.so.conf.d entries for mysql/mariadb
    rm -f /etc/ld.so.conf.d/*mysql*.conf /etc/ld.so.conf.d/*mariadb*.conf
    id -u mysql >/dev/null 2>&1 ; [ $? -eq 0 ] && userdel mysql
    if [ -e "${db_data_dir}" ]; then
      if [ "${quiet_flag}" == 'y' ]; then move_db=y; else read -e -p "Move ${db_data_dir} to ${db_data_dir}_bak? (y/n): " move_db; fi
      [[ "${move_db}" == "y" ]] && /bin/mv "${db_data_dir}" "${db_data_dir}_$(date +%Y%m%d%H)"
    fi
    sed -i 's@^dbrootpwd=.*@dbrootpwd=@' ./options.conf
    remove_from_path "${db_install_dir}/bin"
    echo "${CMSG}MySQL uninstall completed! ${CEND}"
  fi
}

Uninstall_PostgreSQL() {
  # uninstall postgresql
  if [ -e "${pgsql_install_dir}/bin/psql" ]; then
    svc_stop postgresql > /dev/null 2>&1
    rm -rf "${pgsql_install_dir}" /etc/init.d/postgresql
    [ -e "/lib/systemd/system/postgresql.service" ] && { svc_disable postgresql > /dev/null 2>&1; rm -f /lib/systemd/system/postgresql.service; }
    [ -e "${php_install_dir}/etc/php.d/07-pgsql.ini" ] && rm -f "${php_install_dir}/etc/php.d/07-pgsql.ini"
    id -u postgres >/dev/null 2>&1 ; [ $? -eq 0 ] && userdel postgres
    if [ -e "${pgsql_data_dir}" ]; then
      if [ "${quiet_flag}" == 'y' ]; then move_pg=y; else read -e -p "Move ${pgsql_data_dir} to ${pgsql_data_dir}_bak? (y/n): " move_pg; fi
      [[ "${move_pg}" == "y" ]] && /bin/mv "${pgsql_data_dir}" "${pgsql_data_dir}_$(date +%Y%m%d%H)"
    fi
    sed -i 's@^dbpostgrespwd=.*@dbpostgrespwd=@' ./options.conf
    remove_from_path "${pgsql_install_dir}/bin"
    echo "${CMSG}PostgreSQL uninstall completed! ${CEND}"
  fi
}

Uninstall_MongoDB() {
  # uninstall mongodb
  if [ -e "${mongo_install_dir}/bin/mongo" ]; then
    svc_stop mongod > /dev/null 2>&1
    rm -rf "${mongo_install_dir}" /etc/mongod.conf /etc/init.d/mongod /tmp/mongo*.sock
    [ -e "/lib/systemd/system/mongod.service" ] && { svc_disable mongod > /dev/null 2>&1; rm -f /lib/systemd/system/mongod.service; }
    [ -e "${php_install_dir}/etc/php.d/07-mongo.ini" ] && rm -f "${php_install_dir}/etc/php.d/07-mongo.ini"
    [ -e "${php_install_dir}/etc/php.d/07-mongodb.ini" ] && rm -f "${php_install_dir}/etc/php.d/07-mongodb.ini"
    id -u mongod >/dev/null 2>&1 ; [ $? -eq 0 ] && userdel mongod
    if [ -e "${mongo_data_dir}" ]; then
      if [ "${quiet_flag}" == 'y' ]; then move_mongo=y; else read -e -p "Move ${mongo_data_dir} to ${mongo_data_dir}_bak? (y/n): " move_mongo; fi
      [[ "${move_mongo}" == "y" ]] && /bin/mv "${mongo_data_dir}" "${mongo_data_dir}_$(date +%Y%m%d%H)"
    fi
    sed -i 's@^dbmongopwd=.*@dbmongopwd=@' ./options.conf
    remove_from_path "${mongo_install_dir}/bin"
    echo "${CMSG}MongoDB uninstall completed! ${CEND}"
  fi
}

Print_PHP() {
  [ -e "${php_install_dir}" ] && echo ${php_install_dir}
  [ -e "/etc/init.d/php-fpm" ] && echo /etc/init.d/php-fpm
  [ -e "/lib/systemd/system/php-fpm.service" ] && echo /lib/systemd/system/php-fpm.service
}

Print_MPHP() {
  [ -e "${php_install_dir}${mphp_ver}" ] && echo ${php_install_dir}${mphp_ver}
  [ -e "/etc/init.d/php${mphp_ver}-fpm" ] && echo /etc/init.d/php${mphp_ver}-fpm
  [ -e "/lib/systemd/system/php${mphp_ver}-fpm.service" ] && echo /lib/systemd/system/php${mphp_ver}-fpm.service
}

Print_ALLPHP() {
  [ -e "${php_install_dir}" ] && echo ${php_install_dir}
  [ -e "/etc/init.d/php-fpm" ] && echo /etc/init.d/php-fpm
  [ -e "/lib/systemd/system/php-fpm.service" ] && echo /lib/systemd/system/php-fpm.service
  for php_ver in $(php_supported_tags); do
    [ -e "${php_install_dir}${php_ver}" ] && echo ${php_install_dir}${php_ver}
    [ -e "/etc/init.d/php${php_ver}-fpm" ] && echo /etc/init.d/php${php_ver}-fpm
    [ -e "/lib/systemd/system/php${php_ver}-fpm.service" ] && echo /lib/systemd/system/php${php_ver}-fpm.service
  done
  [ -e "${imagick_install_dir}" ] && echo ${imagick_install_dir}
  [ -e "${curl_install_dir}" ] && echo ${curl_install_dir}
  [ -e "${freetype_install_dir}" ] && echo ${freetype_install_dir}
}

Uninstall_PHP() {
  [ -e "/etc/init.d/php-fpm" ] && { svc_stop php-fpm > /dev/null 2>&1; rm -f /etc/init.d/php-fpm /etc/logrotate.d/php-fpm; }
  [ -e "/lib/systemd/system/php-fpm.service" ] && { svc_stop php-fpm > /dev/null 2>&1; svc_disable php-fpm > /dev/null 2>&1; rm -f /lib/systemd/system/php-fpm.service; }
  [ -e "${php_install_dir}" ] && { rm -rf ${php_install_dir}; echo "${CMSG}PHP uninstall completed! ${CEND}"; }
  remove_from_path "${php_install_dir}/bin"
}

Uninstall_MPHP() {
  [ -e "/etc/init.d/php${mphp_ver}-fpm" ] && { svc_stop php${mphp_ver}-fpm > /dev/null 2>&1; rm -f /etc/init.d/php${mphp_ver}-fpm; }
  [ -e "/lib/systemd/system/php${mphp_ver}-fpm.service" ] && { svc_stop php${mphp_ver}-fpm > /dev/null 2>&1; svc_disable php${mphp_ver}-fpm > /dev/null 2>&1; rm -f /lib/systemd/system/php${mphp_ver}-fpm.service; }
  [ -e "${php_install_dir}${mphp_ver}" ] && { rm -rf ${php_install_dir}${mphp_ver}; echo "${CMSG}PHP${mphp_ver} uninstall completed! ${CEND}"; }
  # mphp install added its bin dir to the shared export PATH line
  remove_from_path "${php_install_dir}${mphp_ver}/bin"
}

Uninstall_ALLPHP() {
  [ -e "/etc/init.d/php-fpm" ] && { svc_stop php-fpm > /dev/null 2>&1; rm -f /etc/init.d/php-fpm; }
  [ -e "/lib/systemd/system/php-fpm.service" ] && { svc_stop php-fpm > /dev/null 2>&1; svc_disable php-fpm > /dev/null 2>&1; rm -f /lib/systemd/system/php-fpm.service; }
  [ -e "${php_install_dir}" ] && { rm -rf ${php_install_dir}; echo "${CMSG}PHP uninstall completed! ${CEND}"; }
  remove_from_path "${php_install_dir}/bin"
  for php_ver in $(php_supported_tags); do
    [ -e "/etc/init.d/php${php_ver}-fpm" ] && { svc_stop php${php_ver}-fpm > /dev/null 2>&1; rm -f /etc/init.d/php${php_ver}-fpm; }
    [ -e "/lib/systemd/system/php${php_ver}-fpm.service" ] && { svc_stop php${php_ver}-fpm > /dev/null 2>&1; svc_disable php${php_ver}-fpm > /dev/null 2>&1; rm -f /lib/systemd/system/php${php_ver}-fpm.service; }
    [ -e "${php_install_dir}${php_ver}" ] && { rm -rf ${php_install_dir}${php_ver}; echo "${CMSG}PHP${php_ver} uninstall completed! ${CEND}"; }
    remove_from_path "${php_install_dir}${php_ver}/bin"
  done
  [ -e "${imagick_install_dir}" ] && rm -rf ${imagick_install_dir}
  [ -e "${curl_install_dir}" ] && rm -rf ${curl_install_dir}
  [ -e "${freetype_install_dir}" ] && rm -rf ${freetype_install_dir}
}

Uninstall_PHPcache() {
  . include/zendopcache.sh
  . include/apcu.sh
  Uninstall_ZendOPcache
  Uninstall_APCU
  # reload php
  [ -e "${php_install_dir}/sbin/php-fpm" ] && { svc_reload php-fpm; }
  [[ -n "${mphp_ver}" && -e "${php_install_dir}${mphp_ver}/sbin/php-fpm" ]] && { svc_reload php${mphp_ver}-fpm; }
}

Uninstall_PHPext() {
  uninstall_enabled_exts
  reload_php_fpm
}

Menu_PHPext() {
  while :; do
    echo 'Please select uninstall PHP extensions:'
    printf "%b" "\t${CMSG} 0${CEND}. Do not uninstall\n"
    printf "%b" "\t${CMSG} 1${CEND}. Uninstall ioncube\n"
    printf "%b" "\t${CMSG} 2${CEND}. Uninstall imagick\n"
    printf "%b" "\t${CMSG} 3${CEND}. Uninstall fileinfo\n"
    printf "%b" "\t${CMSG} 4${CEND}. Uninstall imap\n"
    printf "%b" "\t${CMSG} 5${CEND}. Uninstall ldap\n"
    printf "%b" "\t${CMSG} 6${CEND}. Uninstall phalcon\n"
    printf "%b" "\t${CMSG} 7${CEND}. Uninstall yaf\n"
    printf "%b" "\t${CMSG} 8${CEND}. Uninstall redis\n"
    printf "%b" "\t${CMSG} 9${CEND}. Uninstall memcached\n"
    printf "%b" "\t${CMSG}10${CEND}. Uninstall memcache\n"
    printf "%b" "\t${CMSG}11${CEND}. Uninstall mongodb\n"
    printf "%b" "\t${CMSG}12${CEND}. Uninstall swoole\n"
    printf "%b" "\t${CMSG}13${CEND}. Uninstall xdebug\n"
    printf "%b" "\t${CMSG}14${CEND}. Uninstall pgsql\n"
    read -e -p "Please input a number:(Default 0 press Enter) " phpext_option
    phpext_option=${phpext_option:-0}
    [ "${phpext_option}" = '0' ] && break
    array_phpext=()
    # read -a, not ( ${phpext_option} ): an unquoted expansion would also
    # split on glob characters the user might type (SC2206)
    read -ra array_phpext <<< "${phpext_option}"
    array_all=(1 2 3 4 5 6 7 8 9 10 11 12 13 14)
    for v in ${array_phpext[@]}
    do
      [ -z "$(echo ${array_all[@]} | grep -w ${v})" ] && phpext_flag=1
    done
    if [[ "${phpext_flag}" == 1 ]]; then
      unset phpext_flag
      echo; echo "${CWARNING}input error! Please only input number 0~14${CEND}"; echo
      continue
    else
      [ -n "$(echo ${array_phpext[@]} | grep -w 1)" ] && pecl_ioncube=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 2)" ] && pecl_imagick=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 3)" ] && pecl_fileinfo=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 4)" ] && pecl_imap=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 5)" ] && pecl_ldap=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 6)" ] && pecl_phalcon=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 7)" ] && pecl_yaf=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 8)" ] && pecl_redis=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 9)" ] && pecl_memcached=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 10)" ] && pecl_memcache=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 11)" ] && pecl_mongodb=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 12)" ] && pecl_swoole=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 13)" ] && pecl_xdebug=1
      [ -n "$(echo ${array_phpext[@]} | grep -w 14)" ] && pecl_pgsql=1
      break
    fi
  done
}

Print_PureFtpd() {
  [ -e "${pureftpd_install_dir}" ] && echo ${pureftpd_install_dir}
  [ -e "/etc/init.d/pureftpd" ] && echo /etc/init.d/pureftpd
  [ -e "/lib/systemd/system/pureftpd.service" ] && echo /lib/systemd/system/pureftpd.service
}

Uninstall_PureFtpd() {
  [ -e "${pureftpd_install_dir}" ] && { svc_stop pureftpd > /dev/null 2>&1; rm -rf ${pureftpd_install_dir} /etc/init.d/pureftpd; echo "${CMSG}Pureftpd uninstall completed! ${CEND}"; }
  [ -e "/lib/systemd/system/pureftpd.service" ] && { svc_disable pureftpd > /dev/null 2>&1; rm -f /lib/systemd/system/pureftpd.service; }
}

Print_Redis_server() {
  [ -e "${redis_install_dir}" ] && echo ${redis_install_dir}
  [ -e "/etc/init.d/redis-server" ] && echo /etc/init.d/redis-server
  [ -e "/lib/systemd/system/redis-server.service" ] && echo /lib/systemd/system/redis-server.service
}

Uninstall_Redis_server() {
  [ -e "${redis_install_dir}" ] && { svc_stop redis-server > /dev/null 2>&1; rm -rf ${redis_install_dir} /etc/init.d/redis-server /usr/local/bin/redis-*; echo "${CMSG}Redis uninstall completed! ${CEND}"; }
  [ -e "/lib/systemd/system/redis-server.service" ] && { svc_disable redis-server > /dev/null 2>&1; rm -f /lib/systemd/system/redis-server.service; }
}

Print_Memcached_server() {
  [ -e "${memcached_install_dir}" ] && echo ${memcached_install_dir}
  [ -e "/etc/init.d/memcached" ] && echo /etc/init.d/memcached
  [ -e "/usr/bin/memcached" ] && echo /usr/bin/memcached
  [ -e "/lib/systemd/system/memcached.service" ] && echo /lib/systemd/system/memcached.service
}

Uninstall_Memcached_server() {
  [ -e "${memcached_install_dir}" ] && { svc_stop memcached > /dev/null 2>&1; rm -rf ${memcached_install_dir} /etc/init.d/memcached /usr/bin/memcached; echo "${CMSG}Memcached uninstall completed! ${CEND}"; }
  [ -e "/lib/systemd/system/memcached.service" ] && { svc_disable memcached > /dev/null 2>&1; rm -f /lib/systemd/system/memcached.service; }
}

Print_phpMyAdmin() {
  [ -d "${wwwroot_dir}/default/phpMyAdmin" ] && echo ${wwwroot_dir}/default/phpMyAdmin
}

Uninstall_phpMyAdmin() {
  # phpMyAdmin is a re-downloadable web app, not user data — the
  # timestamped-backup treatment is reserved for the DB data directories.
  # Deleting it is the correct "uninstall" semantics; the global uninstall
  # confirmation (Uninstall_status) already guards against accidental runs.
  if [ -d "${wwwroot_dir}/default/phpMyAdmin" ]; then
    /bin/rm -rf "${wwwroot_dir}/default/phpMyAdmin"
    echo "${CMSG}phpMyAdmin uninstall completed!${CEND}"
  fi
}

Print_openssl() {
  [ -d "${openssl_install_dir}" ] && echo ${openssl_install_dir}
}

Uninstall_openssl() {
  [ -d "${openssl_install_dir}" ] && rm -rf ${openssl_install_dir}
}

Print_Nodejs() {
  [ -e "${nodejs_install_dir}" ] && echo ${nodejs_install_dir}
  [ -e "/etc/profile.d/nodejs.sh" ] && echo /etc/profile.d/nodejs.sh
}

Menu() {
while :; do
  printf "%b" "
What Are You Doing?
\t${CMSG} 0${CEND}. Uninstall All
\t${CMSG} 1${CEND}. Uninstall Nginx/Tengine/OpenResty
\t${CMSG} 2${CEND}. Uninstall MySQL/MariaDB
\t${CMSG} 3${CEND}. Uninstall PostgreSQL
\t${CMSG} 4${CEND}. Uninstall MongoDB
\t${CMSG} 5${CEND}. Uninstall all PHP
\t${CMSG} 6${CEND}. Uninstall PHP opcode cache
\t${CMSG} 7${CEND}. Uninstall PHP extensions
\t${CMSG} 8${CEND}. Uninstall PureFtpd
\t${CMSG} 9${CEND}. Uninstall Redis
\t${CMSG}10${CEND}. Uninstall Memcached
\t${CMSG}11${CEND}. Uninstall phpMyAdmin
\t${CMSG}12${CEND}. Uninstall Nodejs (PATH: ${nodejs_install_dir})
\t${CMSG} q${CEND}. Exit
"
  echo
  read -e -p "Please input the correct option: " Number
  if [[ ! "${Number}" =~ ^[0-9,q]$|^1[0-2]$ ]]; then
    echo "${CWARNING}input error! Please only input 0~12 and q${CEND}"
  else
    case "$Number" in
    0)
      Print_Warn
      Print_web
      Print_MySQL
      Print_PostgreSQL
      Print_MongoDB
      Print_ALLPHP
      Print_PureFtpd
      Print_Redis_server
      Print_Memcached_server
      Print_openssl
      Print_phpMyAdmin
      Print_Nodejs
      Uninstall_status
      if [[ "${uninstall_flag}" == y ]]; then
        Uninstall_Web
        Uninstall_MySQL
        Uninstall_PostgreSQL
        Uninstall_MongoDB
        Uninstall_ALLPHP
        Uninstall_PureFtpd
        Uninstall_Redis_server
        Uninstall_Memcached_server
        Uninstall_openssl
        Uninstall_phpMyAdmin
        . include/nodejs.sh; Uninstall_Nodejs
      else
        exit
      fi
      ;;
    1)
      Print_Warn
      Print_web
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_Web || exit
      ;;
    2)
      Print_Warn
      Print_MySQL
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_MySQL || exit
      ;;
    3)
      Print_Warn
      Print_PostgreSQL
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_PostgreSQL || exit
      ;;
    4)
      Print_Warn
      Print_MongoDB
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_MongoDB || exit
      ;;
    5)
      Print_ALLPHP
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_ALLPHP || exit
      ;;
    6)
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_PHPcache || exit
      ;;
    7)
      Menu_PHPext
      [ "${phpext_option}" != '0' ] && Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_PHPext || exit
      ;;
    8)
      Print_PureFtpd
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_PureFtpd || exit
      ;;
    9)
      Print_Redis_server
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_Redis_server || exit
      ;;
    10)
      Print_Memcached_server
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_Memcached_server || exit
      ;;
    11)
      Print_phpMyAdmin
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && Uninstall_phpMyAdmin || exit
      ;;
    12)
      Print_Nodejs
      Uninstall_status
      [[ "${uninstall_flag}" == y ]] && { . include/nodejs.sh; Uninstall_Nodejs; } || exit
      ;;
    q)
      exit
      ;;
    esac
  fi
done
}

if [ ${ARG_NUM} -eq 0 ]; then
  Menu
else
  [[ "${web_flag}" == y ]] && Print_web
  [[ "${mysql_flag}" == y ]] && Print_MySQL
  [[ "${postgresql_flag}" == y ]] && Print_PostgreSQL
  [[ "${mongodb_flag}" == y ]] && Print_MongoDB
  if [[ "${allphp_flag}" == y ]]; then
    Print_ALLPHP
  else
    [[ "${php_flag}" == y ]] && Print_PHP
    [[ "${mphp_flag}" == y ]] && [ "${phpcache_flag}" != 'y' ] && [ -z "${php_extensions}" ] && Print_MPHP
  fi
  [[ "${pureftpd_flag}" == y ]] && Print_PureFtpd
  [[ "${redis_flag}" == y ]] && Print_Redis_server
  [[ "${memcached_flag}" == y ]] && Print_Memcached_server
  [[ "${phpmyadmin_flag}" == y ]] && Print_phpMyAdmin
  [[ "${nodejs_flag}" == y ]] && Print_Nodejs
  [[ "${all_flag}" == y ]] && Print_openssl
  Uninstall_status
  if [[ "${uninstall_flag}" == y ]]; then
    [[ "${web_flag}" == y ]] && Uninstall_Web
    [[ "${mysql_flag}" == y ]] && Uninstall_MySQL
    [[ "${postgresql_flag}" == y ]] && Uninstall_PostgreSQL
    [[ "${mongodb_flag}" == y ]] && Uninstall_MongoDB
    if [[ "${allphp_flag}" == y ]]; then
      Uninstall_ALLPHP
    else
      [[ "${php_flag}" == y ]] && Uninstall_PHP
      [[ "${phpcache_flag}" == y ]] && Uninstall_PHPcache
      [ -n "${php_extensions}" ] && Uninstall_PHPext
      [[ "${mphp_flag}" == y ]] && [ "${phpcache_flag}" != 'y' ] && [ -z "${php_extensions}" ] && Uninstall_MPHP
      [[ "${mphp_flag}" == y ]] && [[ "${phpcache_flag}" == y ]] && Uninstall_PHPcache
      [[ "${mphp_flag}" == y ]] && [ -n "${php_extensions}" ] && Uninstall_PHPext
    fi
    [[ "${pureftpd_flag}" == y ]] && Uninstall_PureFtpd
    [[ "${redis_flag}" == y ]] && Uninstall_Redis_server
    [[ "${memcached_flag}" == y ]] && Uninstall_Memcached_server
    [[ "${phpmyadmin_flag}" == y ]] && Uninstall_phpMyAdmin
    [[ "${nodejs_flag}" == y ]] && { . include/nodejs.sh; Uninstall_Nodejs; }
    [[ "${all_flag}" == y ]] && Uninstall_openssl
  fi
fi
# Selective uninstalls (e.g. --redis alone) end on test compounds that
# evaluate false; without an explicit exit they reported rc 1 on success.
exit 0
