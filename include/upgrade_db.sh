#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

. include/db-common.sh

# Roll back a failed in-place DB upgrade: move the old install/data dirs back
# into place (they were renamed to *_old_<ts> before the new tree was unpacked)
# and try to bring the old server back up. Called from the failure paths after
# the new server has been unpacked but failed to start or restore.
# Usage: rollback_db_upgrade install_dir data_dir ts
rollback_db_upgrade() {
  local install_dir=$1
  local data_dir=$2
  local ts=$3

  echo "${CSUCCESS}Rolling back to the previous ${DB} (${OLD_db_ver})...${CEND}"

  # Stop the (broken) new server first so its dirs can be moved out of the way.
  svc_stop mysqld 2>/dev/null
  local timeout=60
  while pidof mysqld mariadbd >/dev/null 2>&1; do
    [ $((timeout--)) -le 0 ] && { echo "${CFAILURE}Timeout waiting for the new ${DB} to stop during rollback${CEND}"; return 1; }
    sleep 1
  done

  # Drop the half-installed new tree and move the preserved old one back.
  rm -rf "${install_dir}" "${data_dir}"
  if [ -d "${install_dir}_old_${ts}" ]; then
    mv "${install_dir}_old_${ts}" "${install_dir}"
  else
    echo "${CFAILURE}Rollback failed: ${install_dir}_old_${ts} not found!${CEND}"
    return 1
  fi
  if [ -d "${data_dir}_old_${ts}" ]; then
    mv "${data_dir}_old_${ts}" "${data_dir}"
  else
    echo "${CFAILURE}Rollback failed: ${data_dir}_old_${ts} not found!${CEND}"
    return 1
  fi

  # Bring the previous server back up and confirm it is usable.
  svc_start mysqld
  if wait_for_db_ready "${install_dir}"; then
    echo "${CSUCCESS}Rollback complete: restored ${OLD_db_ver}.${CEND}"
    return 0
  fi
  echo "${CFAILURE}Rollback failed: previous ${DB} could not be restarted. The restored data is preserved at ${install_dir} / ${data_dir}.${CEND}"
  return 1
}

Upgrade_DB() {
  # PostgreSQL has no automated upgrade path in this script. Detect it BEFORE
  # the MySQL/MariaDB probe below: db_install_dir is never assigned on a
  # PostgreSQL-only host (include/check_dir.sh only ever fills it from a
  # MySQL/MariaDB tree), so that probe expanded to /bin/mysql and the user was
  # told "MySQL/MariaDB is not installed on your system!" while PostgreSQL was
  # sitting right there - indistinguishable from a box with no database at
  # all, and with no hint of what to do instead.
  # `-z` first: on a PostgreSQL-only host db_install_dir is EMPTY (check_dir.sh
  # only ever fills it from a MySQL/MariaDB tree), and an empty dir would expand
  # to /bin/mysql -- which a preinstalled mysql-client makes exist, hiding the
  # real situation and falling through to the MySQL password prompt below.
  if { [ -z "${db_install_dir}" ] || [ ! -e "${db_install_dir}/bin/mysql" ]; } && [ -e "${pgsql_install_dir}/bin/psql" ]; then
    local pg_cur
    pg_cur=$("${pgsql_install_dir}/bin/psql" --version 2>/dev/null | awk '{print $NF}')
    [ -z "${pg_cur}" ] && pg_cur="(version unknown)"
    echo "${CFAILURE}PostgreSQL ${pg_cur} is installed, but upgrade.sh --db only upgrades MySQL/MariaDB.${CEND}"
    echo "${CWARNING}Automated PostgreSQL upgrade is not implemented yet. Back up first with pg_dumpall, then use pg_upgrade (source install) or your distribution's pg_upgradecluster (APT install).${CEND}"
    exit 1
  fi
  pushd ${current_dir}/src > /dev/null
  { [ -z "${db_install_dir}" ] || [ ! -e "${db_install_dir}/bin/mysql" ]; } && echo "${CWARNING}MySQL/MariaDB is not installed on your system! ${CEND}" && exit 1
  [[ "${armplatform}" == y ]] && echo "${CWARNING}The arm architecture operating system does not support upgrading MySQL/MariaDB! ${CEND}" && exit 1

  # check db passwd.  Do not pass -p when the stored password is empty:
  # `mysql -uroot -p""` makes the client open its own interactive
  # "Enter password:" prompt, which the script cannot capture, and then the
  # password is not written back, so every later mysql/mysqldump call asks
  # again.  Prompt explicitly instead and persist the verified value.
  local db_pwd_args=()
  while :; do
    db_pwd_args=()
    [ -n "${dbrootpwd}" ] && db_pwd_args=(-p"${dbrootpwd}")
    if [ -n "${dbrootpwd}" ] && ${db_install_dir}/bin/mysql -uroot "${db_pwd_args[@]}" -e "quit" > /dev/null 2>&1; then
      break
    fi
    echo
    read -er -p "Please input the root password of database: " NEW_dbrootpwd || { echo "${CFAILURE}No interactive terminal available (stdin closed), aborting.${CEND}" && exit 1; }
    # Same restriction as input_password / --dbrootpwd: these characters
    # cannot survive the sed-based options.conf rewrite below
    case "${NEW_dbrootpwd}" in
      *'+'*|*'|'*|*'&'*)
        echo "${CWARNING}Database root password cannot contain + or | or &. Please re-enter.${CEND}"
        continue
        ;;
    esac
    db_pwd_args=()
    [ -n "${NEW_dbrootpwd}" ] && db_pwd_args=(-p"${NEW_dbrootpwd}")
    if ${db_install_dir}/bin/mysql -uroot "${db_pwd_args[@]}" -e "quit" >/dev/null 2>&1; then
      dbrootpwd=${NEW_dbrootpwd}
      local pwd_escaped=$(escape_password "${dbrootpwd}")
      sed -i "s+^dbrootpwd.*+dbrootpwd='${pwd_escaped}'+" ../options.conf
      chmod 600 ../options.conf
      break
    else
      echo "${CFAILURE}${DB} root password incorrect,Please enter again! ${CEND}"
    fi
  done

  OLD_db_ver_tmp=$(${db_install_dir}/bin/mysql -uroot -p"${dbrootpwd}" -e 'select version()\G;' | grep version | awk '{print $2}')
  if [[ -n "$(${db_install_dir}/bin/mysql -V | grep -i MariaDB)" ]]; then
    [[ "${OUTIP_STATE}"x == "CN"x ]] && DOWN_ADDR=https://mirrors.tuna.tsinghua.edu.cn/mariadb || DOWN_ADDR=https://archive.mariadb.org
    DB=MariaDB
    OLD_db_ver=$(echo ${OLD_db_ver_tmp} | awk -F'-' '{print $1}')
  else
    DOWN_ADDR=https://cdn.mysql.com/Downloads
    DB=MySQL
    OLD_db_ver=${OLD_db_ver_tmp%%-log}
  fi

  #backup
  echo
  echo "${CSUCCESS}Starting ${DB} backup${CEND}......"
  local DB_backup_file="DB_all_backup_$(date +"%Y%m%d").sql"
  ${db_install_dir}/bin/mysqldump -uroot -p"${dbrootpwd}" --opt --all-databases --routines --events > "${DB_backup_file}"
  if [ $? -eq 0 ] && [ -s "${DB_backup_file}" ]; then
    # Contains every database in plain text - keep it private
    chmod 600 "${DB_backup_file}"
    echo "${DB} backup success, Backup file: ${MSG}$(pwd)/${DB_backup_file}${CEND}"
  else
    rm -f "${DB_backup_file}"
    echo "${CFAILURE}${DB} backup failed (check password/disk space)! Upgrade aborted, your data is untouched.${CEND}"
    return 1
  fi

  #upgrade
  echo
  echo "Current ${DB} Version: ${CMSG}${OLD_db_ver}${CEND}"

  # Offer the latest patch release recorded in versions.txt for the installed
  # major.minor series, instead of only echoing the old installed version.
  local _db_series="$(echo ${OLD_db_ver} | awk -F. '{print $1"."$2}')"
  local Latest_db_ver="${OLD_db_ver}"
  case "${DB}" in
    MariaDB)
      case "${_db_series}" in
        12.3) Latest_db_ver=${mariadb123_ver} ;;
        11.8) Latest_db_ver=${mariadb118_ver} ;;
        11.4) Latest_db_ver=${mariadb114_ver} ;;
        10.11) Latest_db_ver=${mariadb1011_ver} ;;
      esac
      ;;
    MySQL)
      case "${_db_series}" in
        26.10) Latest_db_ver=${mysql2610_ver} ;;
        9.7) Latest_db_ver=${mysql97_ver} ;;
        8.4) Latest_db_ver=${mysql84_ver} ;;
        8.0) Latest_db_ver=${mysql80_ver} ;;
      esac
      ;;
  esac

  while :; do echo
    [ "${db_flag}" != 'y' ] && read -e -p "Please input upgrade ${DB} Version(Default: ${Latest_db_ver}): " NEW_db_ver
    NEW_db_ver=${NEW_db_ver:-${Latest_db_ver}}
    if [[ "$(echo ${NEW_db_ver} | awk -F. '{print $1"."$2}')" == "${_db_series}" ]]; then
      if [[ "${DB}" == MariaDB ]]; then
        DB_filename=mariadb-${NEW_db_ver}-linux-systemd-$SYS_ARCH_M
        DB_URL=${DOWN_ADDR}/mariadb-${NEW_db_ver}/bintar-linux-systemd-$SYS_ARCH_M/${DB_filename}.tar.gz
      elif [[ "${DB}" == MySQL ]]; then
        DB_filename=mysql-${NEW_db_ver}-linux-${mysql_binary_glibc_tag}-$SYS_ARCH_M
        DB_URL=${DOWN_ADDR}/MySQL-$(echo ${NEW_db_ver} | awk -F. '{print $1"."$2}')/${DB_filename}.tar.xz
      fi
      local db_archive_file=""
      for _f in "${DB_filename}".tar.?z; do
        [ -s "$_f" ] && db_archive_file="$_f" && break
      done
      [ -z "${db_archive_file}" ] && { wget -c "${DB_URL}" > /dev/null 2>&1 || rm -f "${DB_filename}.tar.gz" "${DB_filename}.tar.xz" 2>/dev/null; }
      for _f in "${DB_filename}".tar.?z; do
        [ -s "$_f" ] && db_archive_file="$_f" && break
      done
      if [ -n "${db_archive_file}" ]; then
        echo "Download [${CMSG}${db_archive_file}${CEND}] successfully! "
      else
        echo "${CWARNING}${DB} version does not exist! ${CEND}"
      fi
      break
    else
      echo "${CWARNING}input error! ${CEND}Please only input '${CMSG}${OLD_db_ver%.*}.xx${CEND}'"
      [[ "${db_flag}" == y ]] && exit
    fi
  done

  local db_archive_file=""
  for _f in "${DB_filename}".tar.?z; do
    [ -s "$_f" ] && db_archive_file="$_f" && break
  done
  if [ -z "${db_archive_file}" ]; then
    echo "Downloading ${CMSG}${DB_URL}${CEND}......"
    wget -c "${DB_URL}" > /dev/null 2>&1 || rm -f "${DB_filename}.tar.gz" "${DB_filename}.tar.xz" 2>/dev/null
  fi
  for _f in "${DB_filename}".tar.?z; do
    [ -s "$_f" ] && db_archive_file="$_f" && break
  done

  if [ -z "${db_archive_file}" ]; then
    echo "${CFAILURE}Archive not found and download failed! Upgrade aborted, nothing was changed.${CEND}"
    return 1
  fi
  echo "[${CMSG}${db_archive_file}${CEND}] found"
  if [ "${db_flag}" != 'y' ]; then
    echo "Press Ctrl+c to cancel or Press any key to continue..."
    char=$(get_char)
  fi
  if [[ "${DB}" == MariaDB ]]; then
      rm -rf ${DB_filename}
      echo "Extracting ${db_archive_file}......"
      if ! tar xzf "${db_archive_file}"; then
        echo "${CFAILURE}Extract failed: ${db_archive_file} is corrupted or truncated! Nothing was changed, please delete it and retry.${CEND}"
        return 1
      fi
      if [ ! -e "${DB_filename}/bin/mysqld" ] || [ ! -f "${DB_filename}/scripts/mysql_install_db" ]; then
        echo "${CFAILURE}Extracted tree incomplete (missing bin/mysqld or scripts/mysql_install_db)! Nothing was changed.${CEND}"
        return 1
      fi
      svc_stop mysqld
      local timeout=60
      while pidof mysqld mariadbd >/dev/null 2>&1; do
        [ $((timeout--)) -le 0 ] && { echo "${CFAILURE}Timeout waiting for MySQL to stop${CEND}"; return 1; }
        sleep 1
      done
      local db_ts=$(date +"%Y%m%d_%H%M%S")
      mv ${mariadb_install_dir}{,_old_${db_ts}}
      mv ${mariadb_data_dir}{,_old_${db_ts}}
      [ ! -d "${mariadb_install_dir}" ] && mkdir -p ${mariadb_install_dir}
      mkdir -p ${mariadb_data_dir};chown mysql:mysql -R ${mariadb_data_dir}
      mv ${DB_filename}/* ${mariadb_install_dir}/
      # Inject tcmalloc for MariaDB (use mariadbd-safe for 11.x+, mysqld_safe for older)
      local safe_script="${mariadb_install_dir}/bin/mariadbd-safe"
      [ ! -f "${safe_script}" ] && safe_script="${mariadb_install_dir}/bin/mysqld_safe"
      [ -f "${safe_script}" ] && [ -n "${allocator_so}" ] && sed -i 's@executing mysqld_safe@executing mysqld_safe\nexport LD_PRELOAD=/usr/local/lib/'"${allocator_so}"'@' ${safe_script}
      if ! ${mariadb_install_dir}/scripts/mysql_install_db --user=mysql --basedir=${mariadb_install_dir} --datadir=${mariadb_data_dir}; then
        echo "${CFAILURE}mysql_install_db failed! Rolling back.${CEND}"
        rollback_db_upgrade ${mariadb_install_dir} ${mariadb_data_dir} ${db_ts}
        return 1
      fi
      chown mysql:mysql -R ${mariadb_data_dir}
      svc_start mysqld
      if ! wait_for_db_ready ${mariadb_install_dir}; then
        echo "${CFAILURE}Database failed to start${CEND}"
        rollback_db_upgrade ${mariadb_install_dir} ${mariadb_data_dir} ${db_ts}
        return 1
      fi
      echo "Restoring data from ${DB_backup_file}......"
      if ! ${mariadb_install_dir}/bin/mysql < "${DB_backup_file}"; then
        echo "${CFAILURE}Data restore failed!${CEND}"
        rollback_db_upgrade ${mariadb_install_dir} ${mariadb_data_dir} ${db_ts}
        return 1
      fi
      svc_restart mysqld
      ${mariadb_install_dir}/bin/mysql -uroot -p"${dbrootpwd}" -e "drop database test;" >/dev/null 2>&1
      ${mariadb_install_dir}/bin/mysql -uroot -p"${dbrootpwd}" -e "reset master;" >/dev/null 2>&1
      # No mysql_upgrade: this is a dump+restore (logical) upgrade, so every
      # table is rebuilt by the new server, and MariaDB 10.4+ upgrades its
      # schema automatically on startup. mysql_upgrade is unneeded here.
      # Reset root user permissions (including root@'127.0.0.1')
      local root_cmd="mysql"
      [ -x "${mariadb_install_dir}/bin/mariadb" ] && root_cmd="mariadb"
      setup_mariadb_root ${mariadb_install_dir} ${dbrootpwd} ${root_cmd} y
      [ $? -eq 0 ] &&  echo "You have ${CMSG}successfully${CEND} upgrade from ${CMSG}${OLD_db_ver}${CEND} to ${CMSG}${NEW_db_ver}${CEND}"
    elif [[ "${DB}" == MySQL ]]; then
      rm -rf ${DB_filename}
      echo "Extracting ${db_archive_file}......"
      if ! tar xJf "${db_archive_file}"; then
        echo "${CFAILURE}Extract failed: ${db_archive_file} is corrupted or truncated! Nothing was changed, please delete it and retry.${CEND}"
        return 1
      fi
      if [ ! -f "${DB_filename}/bin/mysqld" ]; then
        echo "${CFAILURE}Extracted tree incomplete (missing bin/mysqld)! Nothing was changed.${CEND}"
        return 1
      fi
      svc_stop mysqld
      local timeout=60
      while pidof mysqld >/dev/null 2>&1; do
        [ $((timeout--)) -le 0 ] && { echo "${CFAILURE}Timeout waiting for MySQL to stop${CEND}"; return 1; }
        sleep 1
      done
      local db_ts=$(date +"%Y%m%d_%H%M%S")
      mv ${mysql_install_dir}{,_old_${db_ts}}
      mv ${mysql_data_dir}{,_old_${db_ts}}
      [ ! -d "${mysql_install_dir}" ] && mkdir -p ${mysql_install_dir}
      mkdir -p ${mysql_data_dir};chown mysql:mysql -R ${mysql_data_dir}
      mv ${DB_filename}/* ${mysql_install_dir}/
      [ -n "${allocator_so}" ] && sed -i 's@executing mysqld_safe@executing mysqld_safe\nexport LD_PRELOAD=/usr/local/lib/'"${allocator_so}"'@' ${mysql_install_dir}/bin/mysqld_safe
      sed -i "s@/usr/local/mysql@${mysql_install_dir}@g" ${mysql_install_dir}/bin/mysqld_safe
      # Guarded: a failed initialize (broken binary, permission issue) would
      # otherwise only surface as the later startup timeout - with the new tree
      # half in place and no clear cause.
      if ! ${mysql_install_dir}/bin/mysqld --initialize-insecure --user=mysql --basedir=${mysql_install_dir} --datadir=${mysql_data_dir}; then
        echo "${CFAILURE}mysqld initialization failed! Rolling back.${CEND}"
        rollback_db_upgrade ${mysql_install_dir} ${mysql_data_dir} ${db_ts}
        return 1
      fi

      chown mysql:mysql -R ${mysql_data_dir}
      [ -e "${mysql_install_dir}/my.cnf" ] && rm -rf ${mysql_install_dir}/my.cnf
      sed -i '/myisam_repair_threads/d' /etc/my.cnf
      svc_start mysqld
      if ! wait_for_db_ready ${mysql_install_dir}; then
        echo "${CFAILURE}Database failed to start${CEND}"
        rollback_db_upgrade ${mysql_install_dir} ${mysql_data_dir} ${db_ts}
        return 1
      fi
      echo "Restoring data from ${DB_backup_file}......"
      if ! ${mysql_install_dir}/bin/mysql < "${DB_backup_file}"; then
        echo "${CFAILURE}Data restore failed!${CEND}"
        rollback_db_upgrade ${mysql_install_dir} ${mysql_data_dir} ${db_ts}
        return 1
      fi
      svc_restart mysqld
      ${mysql_install_dir}/bin/mysql -uroot -p"${dbrootpwd}" -e "drop database test;" >/dev/null 2>&1
      ${mysql_install_dir}/bin/mysql -uroot -p"${dbrootpwd}" -e "reset master;" >/dev/null 2>&1
      # No mysql_upgrade: this is a dump+restore (logical) upgrade, so every
      # table is rebuilt by the new server, and MySQL 8.0.16+ upgrades its
      # schema automatically on startup. The binary is a no-op since 8.0.16
      # and was removed entirely in 8.4.
      # Reset root user permissions (including root@'127.0.0.1')
      setup_mysql_root ${mysql_install_dir} ${dbrootpwd} "" y
      [ $? -eq 0 ] &&  echo "You have ${CMSG}successfully${CEND} upgrade from ${CMSG}${OLD_db_ver}${CEND} to ${CMSG}${NEW_db_ver}${CEND}"
    fi
  popd > /dev/null
}
