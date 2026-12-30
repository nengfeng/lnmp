#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Validate the values loaded from options.conf before an install or upgrade
# starts downloading/building anything. Prints every offending key and returns
# non-zero when any check fails.

_validate_abs_dir() {
  local key=$1 value=$2
  case "${value}" in
    /*) ;;
    *)
      echo "  ${key}: '${value}' must be an absolute path" >&2
      return 1
      ;;
  esac
  case "${value}" in
    /)
      echo "  ${key}: '/' is not a valid component directory" >&2
      return 1
      ;;
    */../*|*/..|*/./*|*/.|*//*)
      echo "  ${key}: '${value}' must not contain '..', '.' or '//'" >&2
      return 1
      ;;
    *[!A-Za-z0-9._/-]*)
      echo "  ${key}: '${value}' contains unsafe characters" >&2
      return 1
      ;;
  esac
  return 0
}

_validate_comma_tokens() {
  local key=$1 value=$2 allowed=$3 token
  [ -n "${value}" ] || return 0
  local IFS=','
  for token in ${value}; do
    if [ -z "${token}" ]; then
      echo "  ${key}: empty item in '${value}'" >&2
      return 1
    fi
    case ",${allowed}," in
      *",${token},"*) ;;
      *)
        echo "  ${key}: unsupported value '${token}' (allowed: ${allowed})" >&2
        return 1
        ;;
    esac
  done
  return 0
}

validate_options() {
  local rc=0 var value

  for var in \
    nginx_install_dir tengine_install_dir openresty_install_dir \
    mysql_install_dir mariadb_install_dir pgsql_install_dir php_install_dir \
    nodejs_install_dir pureftpd_install_dir memcached_install_dir redis_install_dir \
    openssl_install_dir imagick_install_dir curl_install_dir freetype_install_dir \
    mysql_data_dir mariadb_data_dir pgsql_data_dir wwwroot_dir wwwlogs_dir backup_dir; do
    value=${!var:-}
    if [ -z "${value}" ]; then
      echo "  ${var}: must not be empty" >&2
      rc=1
      continue
    fi
    _validate_abs_dir "${var}" "${value}" || rc=1
  done

  if [ -n "${verynginx_install_dir:-}" ]; then
    _validate_abs_dir "verynginx_install_dir" "${verynginx_install_dir}" || rc=1
  fi

  for var in run_user run_group timezone; do
    value=${!var:-}
    if [ -z "${value}" ]; then
      echo "  ${var}: must not be empty" >&2
      rc=1
    elif [[ ! "${value}" =~ ^[A-Za-z0-9_+./-]+$ ]]; then
      echo "  ${var}: '${value}' contains invalid characters" >&2
      rc=1
    fi
  done

  if [ -n "${allocator_option:-}" ] && [[ ! "${allocator_option}" =~ ^[1-3]$ ]]; then
    echo "  allocator_option: '${allocator_option}' must be 1, 2 or 3" >&2
    rc=1
  fi
  if [ -n "${server_scenario:-}" ] && [[ ! "${server_scenario}" =~ ^(vps|dedicated)$ ]]; then
    echo "  server_scenario: '${server_scenario}' must be vps or dedicated" >&2
    rc=1
  fi
  if [ -n "${expired_days:-}" ] && [[ ! "${expired_days}" =~ ^[1-9][0-9]*$ ]]; then
    echo "  expired_days: '${expired_days}' must be a positive integer" >&2
    rc=1
  fi
  if [ -n "${web_archive_max_mb:-}" ] && [[ ! "${web_archive_max_mb}" =~ ^[1-9][0-9]*$ ]]; then
    echo "  web_archive_max_mb: '${web_archive_max_mb}' must be a positive integer" >&2
    rc=1
  fi

  # Passwords are intentionally NOT character-restricted here: options.conf
  # may come from an older release, a manual edit, or a migrated host whose
  # existing root password contains characters new installs reject. The CLI/
  # input_password restriction applies only when choosing a NEW password;
  # rejecting legacy values here would block upgrade.sh (and --script self-
  # upgrade) before it could even start. upgrade_script.sh's options merge is
  # explicitly designed to preserve such values (e.g. dbrootpwd='p&ss|word').

  _validate_comma_tokens "backup_destination" "${backup_destination:-}" \
    "local,remote,oss,cos,upyun,qiniu,s3,gdrive,dropbox" || rc=1
  _validate_comma_tokens "backup_content" "${backup_content:-}" "db,web" || rc=1

  if [ -n "${MIRROR_MODE:-}" ] && [[ ! "${MIRROR_MODE}" =~ ^(auto|china|official)$ ]]; then
    echo "  MIRROR_MODE: '${MIRROR_MODE}' must be auto, china or official" >&2
    rc=1
  fi
  if [ -n "${MIRROR_BASE_URL:-}" ] && [[ ! "${MIRROR_BASE_URL}" =~ ^https://[^[:space:]]+$ ]]; then
    echo "  MIRROR_BASE_URL: '${MIRROR_BASE_URL}' must be an https URL" >&2
    rc=1
  fi
  if [ -n "${VERIFY_CHECKSUM:-}" ] && [[ ! "${VERIFY_CHECKSUM}" =~ ^(yes|no)$ ]]; then
    echo "  VERIFY_CHECKSUM: '${VERIFY_CHECKSUM}' must be yes or no" >&2
    rc=1
  fi
  if [ -n "${GH_DIRECT_ENABLED:-}" ] && [[ ! "${GH_DIRECT_ENABLED}" =~ ^(auto|y|n)$ ]]; then
    echo "  GH_DIRECT_ENABLED: '${GH_DIRECT_ENABLED}' must be auto, y or n" >&2
    rc=1
  fi

  if [ -n "${script_md5:-}" ] && [[ ! "${script_md5}" =~ ^[0-9a-fA-F]{32}$ ]]; then
    echo "  script_md5: '${script_md5}' is not a 32-char MD5 hash" >&2
    rc=1
  fi
  if [ -n "${script_sha256:-}" ] && [[ ! "${script_sha256}" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "  script_sha256: '${script_sha256}' is not a 64-char SHA256 hash" >&2
    rc=1
  fi

  return "${rc}"
}
