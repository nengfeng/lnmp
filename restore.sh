#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
# Description: Restore databases, websites and VeryNginx configuration from the
#              archives that backup.sh / tools/db_bk.sh / tools/website_bk.sh
#              wrote into ${backup_dir}.
#
# Restore is destructive by definition, so every step is fail-closed:
#   * an archive is proven complete (tar -t) and proven to contain ONLY the
#     expected payload BEFORE anything is extracted or dropped;
#   * a MySQL/MariaDB dump must carry mysqldump's "-- Dump completed" footer;
#   * the current state is snapshotted first (db_bk.sh for databases, a
#     timestamped copy under ${backup_dir}/prerestore/ for sites and VeryNginx)
#     so a restore can itself be undone;
#   * passwords travel through MYSQL_PWD / PGPASSWORD, never on argv;
#   * a non-interactive run (cron, CI) must pass --yes, exactly like
#     uninstall.sh refuses a silent uninstall.

export PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin

# Check if user is root
[ "$(id -u)" != "0" ] && { echo "Error: You must be root to run this script"; exit 1; }

current_dir=$(dirname "$(readlink -f "$0")")
# The caller's cwd, so a relative --file still resolves after the pushd below.
orig_cwd=$(pwd)
pushd "${current_dir}/tools" > /dev/null || exit 1
. ../options.conf
. ../include/color.sh
. ../include/common.sh
. ../include/check_dir.sh
. ../include/verynginx.sh

Show_Help() {
  echo
  echo "Usage: $0  command ...[parameters]....
  --help, -h                  Show this help message
  --list, -l                  List the archives available in ${backup_dir}
  --db [name]                 Restore one database (newest archive by default)
  --web [site]                Restore one website (newest archive, or its mirror)
  --verynginx                 Restore the VeryNginx config/rules snapshot
  --file [path]               Use this archive instead of the newest one
  --drop-db                   Drop and recreate the database before importing
                              (required to restore PostgreSQL over an existing
                              database: pg_dump emits no DROP statements)
  --skip-prerestore           Do not snapshot the current state first
  --dry-run                   Print what would happen, change nothing
  --yes, -y                   Confirm the restore (required when not a terminal)
  "
}

# ============================================
# State
# ============================================

restore_failed=0
assume_yes=0
dry_run=0
drop_db=0
skip_prerestore=0
explicit_file=""

# Staging directories are removed on ANY exit path (die, an early return, a
# signal), so a failed restore never leaves a copy of a dump behind.
restore_stage_dirs=()
restore_cleanup() {
  local d
  for d in "${restore_stage_dirs[@]}"; do
    [ -n "${d}" ] && [ -d "${d}" ] && rm -rf -- "${d}"
  done
  restore_stage_dirs=()
}
trap restore_cleanup EXIT

# Sets RESTORE_STAGE instead of printing it: a command substitution would run
# in a subshell and the directory would never be registered for cleanup.
RESTORE_STAGE=""
new_stage_dir() {
  RESTORE_STAGE=$(mktemp -d "${TMPDIR:-/tmp}/lnmp-restore.XXXXXX") || return 1
  restore_stage_dirs+=("${RESTORE_STAGE}")
  return 0
}

# ============================================
# Helpers
# ============================================

die() {
  echo "${CFAILURE}$*${CEND}" >&2
  exit 1
}

# A database or site name is interpolated into paths and into SQL, so keep it
# to the conservative set the backup tools can actually have produced.
is_safe_name() {
  case "$1" in
    ''|.|..) return 1 ;;
    *[!A-Za-z0-9._-]*) return 1 ;;
    *) return 0 ;;
  esac
}

require_value() {
  # require_value <option> <count-of-remaining-args>
  [ "$2" -ge 2 ] || die "$1 requires a value"
}

confirm() {
  # confirm <question>
  if [ "${assume_yes}" -eq 1 ]; then
    return 0
  fi
  if [ ! -t 0 ]; then
    die "Refusing to restore non-interactively without --yes."
  fi
  local answer
  read -r -p "$1 [y/N] " answer
  case "${answer}" in
    y|Y|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

# Reject anything that would escape the staging directory: absolute members and
# any '..' component. A backup archive is attacker-interesting input (it can be
# downloaded from cloud storage), so this runs BEFORE extraction.
archive_is_safe() {
  # archive_is_safe <archive> <allowed-prefix-or-empty>
  local archive=$1 prefix=$2 member normalized
  [ -f "${archive}" ] || { echo "  not a file: ${archive}" >&2; return 1; }
  [ -s "${archive}" ] || { echo "  empty archive: ${archive}" >&2; return 1; }
  # tar -t proves the gzip stream is structurally complete; a truncated write
  # loses the last bytes, which is exactly what a partial download produces.
  if ! tar -tzf "${archive}" > /dev/null 2>&1; then
    echo "  archive is not a complete gzip tar: ${archive}" >&2
    return 1
  fi
  while IFS= read -r member; do
    [ -n "${member}" ] || continue
    case "${member}" in
      /*) echo "  absolute member rejected: ${member}" >&2; return 1 ;;
    esac
    normalized="${member#./}"
    case "/${normalized}/" in
      */../*) echo "  parent-directory member rejected: ${member}" >&2; return 1 ;;
    esac
    if [ -n "${prefix}" ]; then
      case "${normalized}" in
        "${prefix}"|"${prefix}"/*) ;;
        *) echo "  unexpected member outside ${prefix}/: ${member}" >&2; return 1 ;;
      esac
    fi
  done < <(tar -tzf "${archive}" 2>/dev/null)
  archive_links_are_safe "${archive}" || return 1
  return 0
}

# A member NAME can be perfectly innocent while its link TARGET escapes the
# staging directory - and a later member writing through that link then lands
# outside it. Symlinks and hardlinks are therefore checked separately.
archive_links_are_safe() {
  # archive_links_are_safe <archive>
  local archive=$1 line target
  while IFS= read -r line; do
    case "${line}" in
      l*|h*) ;;
      *) continue ;;
    esac
    case "${line}" in
      *" -> "*) target="${line##* -> }" ;;
      *" link to "*) target="${line##* link to }" ;;
      *) continue ;;
    esac
    case "${target}" in
      /*) echo "  absolute link target rejected: ${target}" >&2; return 1 ;;
    esac
    case "/${target}/" in
      */../*) echo "  parent-directory link target rejected: ${target}" >&2; return 1 ;;
    esac
  done < <(tar -tvzf "${archive}" 2>/dev/null)
  return 0
}

# Newest archive matching a prefix. Names carry a sortable timestamp
# (DB_<name>_YYYYmmdd_HHMMSS.tgz / Web_<site>_YYYYmmdd_HH.tgz), so a lexical
# sort is a chronological sort - and it avoids parsing `ls -t` output.
newest_archive() {
  # newest_archive <glob>
  local match
  match=$(find "${backup_dir}" -maxdepth 1 -type f -name "$1" -print 2>/dev/null | sort | tail -n 1)
  [ -n "${match}" ] || return 1
  printf '%s\n' "${match}"
}

list_archives() {
  echo "${CMSG}Backup directory:${CEND} ${backup_dir}"
  [ -d "${backup_dir}" ] || { echo "${CWARNING}(does not exist)${CEND}"; return 0; }

  echo
  echo "${CMSG}Database archives${CEND}"
  local found=0 f
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    found=1
    printf '  %s\n' "${f##*/}"
  done < <(find "${backup_dir}" -maxdepth 1 -type f -name 'DB_*.tgz' -print 2>/dev/null | sort)
  [ "${found}" -eq 1 ] || echo "  (none)"

  found=0
  echo
  echo "${CMSG}Website archives${CEND}"
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    found=1
    printf '  %s\n' "${f##*/}"
  done < <(find "${backup_dir}" -maxdepth 1 -type f -name 'Web_*.tgz' -print 2>/dev/null | sort)
  [ "${found}" -eq 1 ] || echo "  (none)"

  found=0
  echo
  echo "${CMSG}Website mirrors (sites too large to archive)${CEND}"
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    found=1
    printf '  %s/\n' "${f##*/}"
  done < <(find "${backup_dir}" -maxdepth 1 -mindepth 1 -type d \
            -not -name 'verynginx' -not -name 'prerestore' -print 2>/dev/null | sort)
  [ "${found}" -eq 1 ] || echo "  (none)"

  found=0
  echo
  echo "${CMSG}VeryNginx snapshots${CEND}"
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    found=1
    printf '  %s\n' "${f##*/}"
  done < <(find "${backup_dir}/verynginx" -maxdepth 1 -mindepth 1 -type d -print 2>/dev/null | sort)
  [ "${found}" -eq 1 ] || echo "  (none)"
}

# ============================================
# Database restore
# ============================================

db_exists() {
  # db_exists <engine> <name>
  local engine=$1 name=$2
  if [ "${engine}" == "pgsql" ]; then
    PGPASSWORD="${dbpostgrespwd}" "${pgsql_install_dir}/bin/psql" -h 127.0.0.1 -U postgres \
      -d postgres -tAc "SELECT datname FROM pg_database" 2>/dev/null | grep -Fxq "${name}"
  else
    MYSQL_PWD="${dbrootpwd}" "${db_install_dir}/bin/mysql" -uroot -N -B \
      -e "SHOW DATABASES" 2>/dev/null | grep -Fxq "${name}"
  fi
}

# Send one statement over stdin: keeps DDL off argv (and off `ps`), and keeps
# the hardening guard "password-bearing SQL is not embedded in mysql -e" true.
db_exec() {
  # db_exec <engine> <database-or-empty> <sql>
  local engine=$1 database=$2 sql=$3
  if [ "${engine}" == "pgsql" ]; then
    if [ -n "${database}" ]; then
      PGPASSWORD="${dbpostgrespwd}" "${pgsql_install_dir}/bin/psql" -h 127.0.0.1 -U postgres \
        -d "${database}" -v ON_ERROR_STOP=1 -q > /dev/null 2>&1 <<< "${sql}"
    else
      PGPASSWORD="${dbpostgrespwd}" "${pgsql_install_dir}/bin/psql" -h 127.0.0.1 -U postgres \
        -d postgres -v ON_ERROR_STOP=1 -q > /dev/null 2>&1 <<< "${sql}"
    fi
  else
    if [ -n "${database}" ]; then
      MYSQL_PWD="${dbrootpwd}" "${db_install_dir}/bin/mysql" -uroot "${database}" > /dev/null 2>&1 <<< "${sql}"
    else
      MYSQL_PWD="${dbrootpwd}" "${db_install_dir}/bin/mysql" -uroot > /dev/null 2>&1 <<< "${sql}"
    fi
  fi
}

# Read the character set / collation of an existing MySQL database so a
# --drop-db restore recreates it the way it was, instead of silently resetting
# it to the server default.
mysql_db_charset() {
  # mysql_db_charset <name> -> "<charset> <collation>" or empty
  local name=$1 out
  out=$(MYSQL_PWD="${dbrootpwd}" "${db_install_dir}/bin/mysql" -uroot -N -B 2>/dev/null <<< \
    "SELECT default_character_set_name, default_collation_name FROM information_schema.schemata WHERE schema_name = '${name}'")
  [ -n "${out}" ] || return 1
  printf '%s\n' "${out}"
}

restore_db() {
  local name=$1
  is_safe_name "${name}" || die "Refusing an unsafe database name: ${name}"

  local engine
  engine=$(detect_backup_engine "${db_install_dir}" "${pgsql_install_dir}") || true
  [ "${engine}" == "none" ] && die "No supported database engine found (set db/pgsql install dirs in options.conf)."

  local archive
  if [ -n "${explicit_file}" ]; then
    archive="${explicit_file}"
  else
    archive=$(newest_archive "DB_${name}_*.tgz") \
      || die "No archive for database ${name} in ${backup_dir} (expected DB_${name}_*.tgz)."
  fi
  echo "${CMSG}Database:${CEND} ${name} (${engine})"
  echo "${CMSG}Archive:${CEND}  ${archive}"

  if ! archive_is_safe "${archive}" ""; then
    die "Archive ${archive} failed verification; nothing was changed."
  fi

  # Exactly one .sql member, and it must be this database's dump. A mixed or
  # mislabelled archive would otherwise import the wrong schema.
  local members sql_member="" member count=0
  members=$(tar -tzf "${archive}" 2>/dev/null)
  while IFS= read -r member; do
    [ -n "${member}" ] || continue
    count=$((count + 1))
    case "${member#./}" in
      DB_"${name}"_*.sql) sql_member="${member#./}" ;;
      *) die "Archive ${archive} contains an unexpected member: ${member}" ;;
    esac
  done <<< "${members}"
  [ "${count}" -eq 1 ] && [ -n "${sql_member}" ] \
    || die "Archive ${archive} must contain exactly one DB_${name}_*.sql member."

  local stage
  new_stage_dir || die "mktemp failed"
  stage="${RESTORE_STAGE}"
  if ! tar -xzf "${archive}" -C "${stage}" 2>/dev/null; then
    die "Failed to extract ${archive}."
  fi
  local sql="${stage}/${sql_member}"
  [ -s "${sql}" ] || die "Extracted dump is empty: ${sql_member}"

  # Same truncation guard db_bk.sh applies on the way out: mysqldump always
  # ends with a "-- Dump completed" comment, so a missing footer means the
  # write never finished. pg_dump has no footer (see db_bk.sh) - it writes
  # through the redirect, so a truncated file cannot be told apart here and
  # the archive check above is the only defence.
  if [ "${engine}" == "mysql" ] && ! tail -n 5 "${sql}" | grep -q -- "-- Dump completed"; then
    die "Dump ${sql_member} is truncated (no 'Dump completed' footer); nothing was changed."
  fi

  local exists=0
  db_exists "${engine}" "${name}" && exists=1

  if [ "${engine}" == "pgsql" ] && [ "${exists}" -eq 1 ] && [ "${drop_db}" -eq 0 ]; then
    die "PostgreSQL dumps carry no DROP statements: restoring over the existing database ${name} needs --drop-db."
  fi

  if [ "${dry_run}" -eq 1 ]; then
    echo "${CMSG}[dry-run]${CEND} would import ${sql_member} into ${name} (exists=${exists}, drop_db=${drop_db})"
    return 0
  fi

  confirm "Restore ${name} from ${archive##*/}? Current contents will be overwritten." \
    || die "Aborted; nothing was changed."

  # Snapshot first: a restore must be undoable, and db_bk.sh is the same code
  # path that produced the archive being restored.
  if [ "${exists}" -eq 1 ] && [ "${skip_prerestore}" -eq 0 ]; then
    echo "${CMSG}Pre-restore snapshot of ${name}...${CEND}"
    if ! ./db_bk.sh "${name}"; then
      die "Pre-restore backup of ${name} failed (see ${backup_dir}/db.log); aborting so the current data is kept."
    fi
  fi

  if [ "${exists}" -eq 0 ]; then
    echo "${CMSG}Creating database ${name}...${CEND}"
    if [ "${engine}" == "pgsql" ]; then
      db_exec pgsql "" "CREATE DATABASE \"${name}\"" || die "Failed to create database ${name}."
    else
      db_exec mysql "" "CREATE DATABASE IF NOT EXISTS \`${name}\`" || die "Failed to create database ${name}."
    fi
  elif [ "${drop_db}" -eq 1 ]; then
    echo "${CMSG}Dropping and recreating ${name}...${CEND}"
    if [ "${engine}" == "pgsql" ]; then
      # Terminate the other sessions first, otherwise DROP DATABASE fails.
      db_exec pgsql "" "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${name}' AND pid <> pg_backend_pid()" || true
      db_exec pgsql "" "DROP DATABASE IF EXISTS \"${name}\"" || die "Failed to drop database ${name}."
      db_exec pgsql "" "CREATE DATABASE \"${name}\"" || die "Failed to recreate database ${name}."
    else
      local charset="" collation="" create_sql
      charset=$(mysql_db_charset "${name}") || charset=""
      create_sql="CREATE DATABASE \`${name}\`"
      if [ -n "${charset}" ]; then
        # mysql -N -B prints "<charset>\t<collation>"; read keeps this off the
        # positional parameters (set -- would clobber the function's own $1).
        read -r charset collation <<< "${charset}"
        if [ -n "${charset}" ] && [ -n "${collation}" ]; then
          create_sql="${create_sql} DEFAULT CHARACTER SET ${charset} COLLATE ${collation}"
        fi
      fi
      db_exec mysql "" "DROP DATABASE IF EXISTS \`${name}\`" || die "Failed to drop database ${name}."
      db_exec mysql "" "${create_sql}" || die "Failed to recreate database ${name}."
    fi
  fi

  echo "${CMSG}Importing ${sql_member}...${CEND}"
  local rc=0
  if [ "${engine}" == "pgsql" ]; then
    PGPASSWORD="${dbpostgrespwd}" "${pgsql_install_dir}/bin/psql" -h 127.0.0.1 -U postgres \
      -d "${name}" -v ON_ERROR_STOP=1 -q -f "${sql}" > /dev/null 2>&1 || rc=$?
  else
    MYSQL_PWD="${dbrootpwd}" "${db_install_dir}/bin/mysql" -uroot "${name}" < "${sql}" > /dev/null 2>&1 || rc=$?
  fi
  if [ "${rc}" -ne 0 ]; then
    echo "${CFAILURE}Import into ${name} failed (rc=${rc}).${CEND}"
    echo "${CWARNING}A pre-restore snapshot is in ${backup_dir} (unless --skip-prerestore was used).${CEND}"
    restore_failed=1
    return 1
  fi
  echo "${CSUCCESS}Database ${name} restored from ${archive##*/}.${CEND}"
  return 0
}

# ============================================
# Website restore
# ============================================

restore_web() {
  local site=$1
  is_safe_name "${site}" || die "Refusing an unsafe site name: ${site}"

  local archive="" mirror=""
  if [ -n "${explicit_file}" ]; then
    archive="${explicit_file}"
  else
    archive=$(newest_archive "Web_${site}_*.tgz") || archive=""
    [ -z "${archive}" ] && [ -d "${backup_dir}/${site}" ] && mirror="${backup_dir}/${site}"
    [ -z "${archive}" ] && [ -z "${mirror}" ] \
      && die "No archive or mirror for site ${site} in ${backup_dir}."
  fi

  local target="${wwwroot_dir}/${site}"
  echo "${CMSG}Website:${CEND} ${site}"
  echo "${CMSG}Target:${CEND}  ${target}"
  if [ -n "${archive}" ]; then
    echo "${CMSG}Archive:${CEND} ${archive}"
  else
    echo "${CMSG}Mirror:${CEND}  ${mirror}"
  fi

  local stage=""
  if [ -n "${archive}" ]; then
    # Every member must live under ./<site>/ - a site archive that also carried
    # another site's files would otherwise overwrite them.
    if ! archive_is_safe "${archive}" "${site}"; then
      die "Archive ${archive} failed verification; nothing was changed."
    fi
    new_stage_dir || die "mktemp failed"
    stage="${RESTORE_STAGE}"
    if ! tar -xzf "${archive}" -C "${stage}" 2>/dev/null; then
      die "Failed to extract ${archive}."
    fi
    [ -d "${stage}/${site}" ] || die "Archive ${archive} does not contain a ${site}/ directory."
  fi

  if [ "${dry_run}" -eq 1 ]; then
    echo "${CMSG}[dry-run]${CEND} would replace ${target} with ${archive:-${mirror}}"
    return 0
  fi

  confirm "Restore ${site} into ${target}? The current directory will be replaced." \
    || die "Aborted; nothing was changed."

  local stamp moved_aside=""
  stamp=$(date +%Y%m%d_%H%M%S)
  if [ -e "${target}" ]; then
    if [ "${skip_prerestore}" -eq 0 ]; then
      moved_aside="${backup_dir}/prerestore/${site}_${stamp}"
      mkdir -p "${backup_dir}/prerestore" || die "Failed to create ${backup_dir}/prerestore."
      echo "${CMSG}Moving the current site to ${moved_aside}...${CEND}"
      if ! mv -- "${target}" "${moved_aside}"; then
        die "Failed to move ${target} aside; nothing was changed."
      fi
    else
      echo "${CMSG}Removing the current site (--skip-prerestore)...${CEND}"
      rm -rf -- "${target}" || die "Failed to remove ${target}; nothing was changed."
    fi
  fi

  local rc=0
  mkdir -p -- "${wwwroot_dir}" || die "Failed to create ${wwwroot_dir}."
  if [ -n "${archive}" ]; then
    mv -- "${stage}/${site}" "${target}" || rc=$?
  else
    mkdir -p -- "${target}" || rc=$?
    if [ "${rc}" -eq 0 ]; then
      if command -v rsync > /dev/null 2>&1; then
        rsync -a --delete "${mirror}/" "${target}/" || rc=$?
      else
        cp -a -- "${mirror}/." "${target}/" || rc=$?
      fi
    fi
  fi

  if [ "${rc}" -ne 0 ]; then
    echo "${CFAILURE}Failed to put ${site} back in place.${CEND}"
    if [ -n "${moved_aside}" ] && [ -e "${moved_aside}" ]; then
      echo "${CWARNING}Rolling back to ${moved_aside}...${CEND}"
      rm -rf -- "${target}"
      mv -- "${moved_aside}" "${target}" || echo "${CFAILURE}Rollback failed: restore ${moved_aside} by hand.${CEND}"
    fi
    restore_failed=1
    return 1
  fi

  echo "${CSUCCESS}Website ${site} restored${moved_aside:+ (previous copy kept at ${moved_aside})}.${CEND}"
  return 0
}

# ============================================
# VeryNginx restore
# ============================================

restore_verynginx() {
  local vn_dir snap
  vn_dir=$(get_verynginx_dir) || vn_dir=""
  [ -n "${vn_dir}" ] || die "VeryNginx is not installed (no prefix could be resolved)."
  vn_dir=$(_verynginx_safe_prefix "${vn_dir}") || die "Refusing an unsafe VeryNginx prefix: ${vn_dir}"

  if [ -n "${explicit_file}" ]; then
    snap="${explicit_file}"
  else
    snap=$(find "${backup_dir}/verynginx" -maxdepth 1 -mindepth 1 -type d -print 2>/dev/null | sort | tail -n 1)
    [ -n "${snap}" ] || die "No VeryNginx snapshot under ${backup_dir}/verynginx."
  fi

  echo "${CMSG}VeryNginx prefix:${CEND} ${vn_dir}"
  echo "${CMSG}Snapshot:${CEND}        ${snap}"

  local rel
  for rel in configs/config.json configs/waf-rules.json; do
    [ -f "${snap}/${rel}" ] || die "Snapshot ${snap} is missing ${rel}; nothing was changed."
  done

  # A rules file that is not valid JSON would make nginx/Lua fail at reload
  # time, after the live config has already been overwritten.
  if command -v python3 > /dev/null 2>&1; then
    for rel in configs/config.json configs/waf-rules.json; do
      python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "${snap}/${rel}" 2>/dev/null \
        || die "Snapshot file ${snap}/${rel} is not valid JSON; nothing was changed."
    done
  else
    echo "${CWARNING}python3 not found: snapshot JSON was not validated.${CEND}"
  fi

  if [ "${dry_run}" -eq 1 ]; then
    echo "${CMSG}[dry-run]${CEND} would copy configs/{config,waf-rules}.json into ${vn_dir} and reload nginx"
    return 0
  fi

  confirm "Restore the VeryNginx configuration from ${snap##*/}?" \
    || die "Aborted; nothing was changed."

  local pre=""
  if [ "${skip_prerestore}" -eq 0 ]; then
    pre=$(verynginx_backup_configs "${backup_dir}") \
      || die "Pre-restore VeryNginx snapshot failed; aborting so the current config is kept."
    echo "${CMSG}Pre-restore snapshot:${CEND} ${pre}"
  fi

  local rc=0
  for rel in configs/config.json configs/waf-rules.json; do
    cp -p -- "${snap}/${rel}" "${vn_dir}/${rel}" || rc=1
  done
  if [ "${rc}" -ne 0 ]; then
    echo "${CFAILURE}Failed to copy the VeryNginx configuration.${CEND}"
    [ -n "${pre}" ] && _verynginx_restore_snapshot "${pre}" "${vn_dir}"
    restore_failed=1
    return 1
  fi

  if ! _verynginx_reload_nginx; then
    echo "${CFAILURE}nginx reload failed after restoring the VeryNginx configuration.${CEND}"
    if [ -n "${pre}" ]; then
      echo "${CWARNING}Rolling back to ${pre}...${CEND}"
      _verynginx_restore_snapshot "${pre}" "${vn_dir}"
      _verynginx_reload_nginx || echo "${CFAILURE}Rollback reload failed: inspect nginx by hand.${CEND}"
    fi
    restore_failed=1
    return 1
  fi

  echo "${CSUCCESS}VeryNginx configuration restored from ${snap##*/}.${CEND}"
  return 0
}

# Copy a verynginx_backup_configs() snapshot back over the live prefix.
_verynginx_restore_snapshot() {
  local snap=$1 vn_dir=$2 rel
  for rel in configs/config.json configs/waf-rules.json; do
    [ -f "${snap}/${rel}" ] || continue
    cp -p -- "${snap}/${rel}" "${vn_dir}/${rel}" \
      || echo "${CFAILURE}Failed to restore ${rel} from ${snap}.${CEND}" >&2
  done
}

# ============================================
# Argument parsing
# ============================================

if [ $# -eq 0 ]; then
  Show_Help
  exit 1
fi

target_kind=""
target_name=""

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      Show_Help; exit 0
      ;;
    -l|--list)
      list_archives
      exit 0
      ;;
    --db)
      require_value "$1" $#
      [ -n "${target_kind}" ] && die "Only one of --db / --web / --verynginx may be given."
      target_kind=db; target_name=$2; shift 2
      ;;
    --web)
      require_value "$1" $#
      [ -n "${target_kind}" ] && die "Only one of --db / --web / --verynginx may be given."
      target_kind=web; target_name=$2; shift 2
      ;;
    --verynginx)
      [ -n "${target_kind}" ] && die "Only one of --db / --web / --verynginx may be given."
      target_kind=verynginx; shift
      ;;
    --file)
      require_value "$1" $#
      explicit_file=$2; shift 2
      ;;
    --drop-db)
      drop_db=1; shift
      ;;
    --skip-prerestore)
      skip_prerestore=1; shift
      ;;
    --dry-run)
      dry_run=1; shift
      ;;
    -y|--yes)
      assume_yes=1; shift
      ;;
    *)
      echo "${CFAILURE}Unknown option: $1${CEND}" >&2
      Show_Help
      exit 1
      ;;
  esac
done

[ -n "${target_kind}" ] || { echo "${CFAILURE}Nothing to restore: pass --db, --web or --verynginx.${CEND}" >&2; Show_Help; exit 1; }

# The script runs from tools/, so resolve a relative --file against the
# directory the operator actually typed it in. --verynginx takes a snapshot
# DIRECTORY, the other two take an archive.
if [ -n "${explicit_file}" ]; then
  case "${explicit_file}" in
    /*) ;;
    *) explicit_file="${orig_cwd}/${explicit_file}" ;;
  esac
  if [ "${target_kind}" == "verynginx" ]; then
    [ -d "${explicit_file}" ] || die "Snapshot directory not found: ${explicit_file}"
  else
    [ -f "${explicit_file}" ] || die "Archive not found: ${explicit_file}"
  fi
fi

case "${target_kind}" in
  db) restore_db "${target_name}" ;;
  web) restore_web "${target_name}" ;;
  verynginx) restore_verynginx ;;
esac

if [ "${restore_failed}" -ne 0 ]; then
  echo "${CFAILURE}Restore finished with failures.${CEND}"
  exit 1
fi
exit 0
