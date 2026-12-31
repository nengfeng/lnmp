#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Self-upgrade of the LNMP scripts.
#
# The package applied here must be the published release artifact
# (releases/latest/download/lnmp.tar.gz), not a rolling `main` branch archive:
# md5sum.txt / sha256sum.txt pin the bytes released by release.yml, so only the
# release asset can actually be verified against them. The checksum is checked
# before extraction or any user file is touched; a mismatch, missing manifest
# or an unavailable download leaves the installed tree untouched.

# Shared fetch/verify/atomic-install primitives (include/download-verify.sh).
# Sourced the same way include/download.sh sources gh_direct.sh: an if/else
# rather than a && chain, so a missing file cannot return non-zero under
# callers running with `set -e`.
if [ -z "${_DOWNLOAD_VERIFY_SH_LOADED:-}" ]; then
  _download_verify_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
  if [ -n "$_download_verify_dir" ] && [ -f "${_download_verify_dir}/download-verify.sh" ]; then
    . "${_download_verify_dir}/download-verify.sh"
  else
    echo "LNMP upgrade: include/download-verify.sh is missing; self-upgrade will be refused." >&2
  fi
fi

_upgrade_manifest_value() {
  local manifest=$1 name=$2
  awk -v f="${name}" '$1 !~ /^#/ && $2 == f { print $1; exit }' "${manifest}"
}

# Fetch a small text manifest from GitHub, with accelerator fallback.
_UPGRADE_FETCH_SOURCE=""
_UPGRADE_DOWNLOAD_SOURCE=""

_upgrade_fetch_text() {
  local url=$1 out=$2 source=$3
  case "${source}" in
    direct)
      curl --connect-timeout 3 -m 10 -fsS "${url}" -o "${out}" 2>/dev/null && [ -s "${out}" ]
      ;;
    *)
      curl --connect-timeout 5 -m 20 -fsS "${url}" -o "${out}" 2>/dev/null && [ -s "${out}" ]
      ;;
  esac
}

# Tracked wrapper used by Upgrade_Script: routes through the shared
# accelerator fallback and records where the manifest came from.
_upgrade_fetch_manifest() {
  local rc=0
  dv_github_fetch _upgrade_fetch_text "$@" || rc=$?
  _UPGRADE_FETCH_SOURCE="${_DV_FETCH_SOURCE}"
  return "${rc}"
}

# Download the release archive, with accelerator fallback.
_upgrade_wget_asset() {
  local url=$1 out=$2
  command -v wget >/dev/null 2>&1 || return 1
  wget -qc "${url}" -O "${out}" 2>/dev/null && [ -s "${out}" ]
}

# Tracked wrapper used by Upgrade_Script; _UPGRADE_DOWNLOAD_SOURCE stays the
# single source record for the archive.
_upgrade_download_asset() {
  local rc=0
  dv_github_fetch _upgrade_wget_asset "$@" || rc=$?
  _UPGRADE_DOWNLOAD_SOURCE="${_DV_FETCH_SOURCE}"
  return "${rc}"
}

_upgrade_set_conf_value() {
  local key=$1 value=$2 file=${3:-./options.conf}
  [ -n "${value}" ] || return 0
  if grep -q "^${key}=" "${file}"; then
    sed -i "s@^${key}=.*@${key}=${value}@" "${file}" || return 1
  else
    printf '%s=%s\n' "${key}" "${value}" >> "${file}" || return 1
  fi
  grep -q "^${key}=${value}$" "${file}" || return 1
  return 0
}

# Populated while an overlay is active; used by both failure handling and the
# EXIT/signal traps so an interrupted copy can never leave a half-upgraded tree.
_UPGRADE_ROLLBACK_ACTIVE=0
_UPGRADE_ROLLBACK_DONE=0
_UPGRADE_OVERLAY_DONE=0
_UPGRADE_BACKUP_DIR=""
_UPGRADE_EXISTED_LIST=""
_UPGRADE_NEW_LIST=""

_upgrade_rollback_overlay() {
  [ "${_UPGRADE_ROLLBACK_DONE}" -eq 0 ] || return 0
  _UPGRADE_ROLLBACK_DONE=1
  local rel dst_file backup_file rc=0
  while IFS= read -r rel; do
    [ -n "${rel}" ] || continue
    rm -f "${current_dir}/${rel}" "${current_dir}/${rel}.lnmp-tmp.$$" 2>/dev/null || rc=1
  done < "${_UPGRADE_NEW_LIST}"
  while IFS= read -r rel; do
    [ -n "${rel}" ] || continue
    dst_file="${current_dir}/${rel}"
    backup_file="${_UPGRADE_BACKUP_DIR}/${rel}"
    dv_atomic_replace "${backup_file}" "${dst_file}" || rc=1
  done < "${_UPGRADE_EXISTED_LIST}"
  return "${rc}"
}

_upgrade_exit_trap() {
  local rc=$?
  trap '' HUP INT TERM
  if [ "${_UPGRADE_ROLLBACK_ACTIVE}" -eq 1 ] && [ "${_UPGRADE_OVERLAY_DONE}" -eq 0 ]; then
    _upgrade_rollback_overlay || true
  fi
  [ -n "${UPGRADE_TMP_DIR:-}" ] && rm -rf "${UPGRADE_TMP_DIR}"
  return "${rc}"
}

Upgrade_Script() {
  if ! command -v dv_github_fetch >/dev/null 2>&1 || ! command -v dv_verify_file >/dev/null 2>&1; then
    echo "${CFAILURE}LNMP upgrade failed: include/download-verify.sh is missing. Your files were not modified.${CEND}"
    return 1
  fi
  pushd "${current_dir}" > /dev/null || return 1
  # Test seam for the container self-upgrade drill (tools/container/script_smoke.sh):
  # LNMP_UPGRADE_RELEASE_URL / LNMP_UPGRADE_MANIFEST_BASE point the fetch at a
  # local HTTP server that serves a package plus its manifests, so the real
  # end-to-end path (fetch -> verify -> merge -> overlay) runs against a
  # controlled package instead of the published release. Same trust model as
  # GITHUB_ACCELERATOR_URL: whoever sets the variable controls the bytes, so
  # the shipped tree never sets them.
  local release_url="${LNMP_UPGRADE_RELEASE_URL:-https://github.com/nengfeng/lnmp/releases/latest/download/lnmp.tar.gz}"
  local manifest_base="${LNMP_UPGRADE_MANIFEST_BASE:-https://raw.githubusercontent.com/nengfeng/lnmp/main}"
  local latest_md5="" latest_sha="" sha_src="" md5_src="" verify_by="sha256"
  local sha_file md5_file new_root

  UPGRADE_TMP_DIR=$(mktemp -d /tmp/lnmp_upgrade.XXXXXX) || {
    echo "${CFAILURE}LNMP upgrade failed: could not create a temporary directory. Your files were not modified.${CEND}"
    popd > /dev/null
    return 1
  }
  _UPGRADE_ROLLBACK_ACTIVE=0
  _UPGRADE_ROLLBACK_DONE=0
  _UPGRADE_OVERLAY_DONE=0
  trap '_upgrade_exit_trap' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  sha_file="${UPGRADE_TMP_DIR}/sha256sum.txt"
  md5_file="${UPGRADE_TMP_DIR}/md5sum.txt"
  if _upgrade_fetch_manifest "${manifest_base}/sha256sum.txt" "${sha_file}"; then
    latest_sha=$(_upgrade_manifest_value "${sha_file}" "lnmp.tar.gz")
    sha_src="${_UPGRADE_FETCH_SOURCE}"
  fi
  if _upgrade_fetch_manifest "${manifest_base}/md5sum.txt" "${md5_file}"; then
    latest_md5=$(_upgrade_manifest_value "${md5_file}" "lnmp.tar.gz")
    md5_src="${_UPGRADE_FETCH_SOURCE}"
  fi

  # Reject malformed values before they are used in comparisons or options.conf.
  dv_hash_is_valid "${latest_sha:-}" sha256 || latest_sha=""
  dv_hash_is_valid "${latest_md5:-}" md5 || latest_md5=""
  if [ -z "${latest_sha}" ] && [ -z "${latest_md5}" ]; then
    echo "${CFAILURE}LNMP upgrade failed: could not fetch md5sum.txt/sha256sum.txt, refusing an unverified upgrade. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  fi

  if { [ -n "${latest_sha}" ] && [ "${script_sha256:-}" = "${latest_sha}" ]; } \
     || { [ -z "${latest_sha}" ] && [ -n "${latest_md5}" ] && [ "${script_md5:-}" = "${latest_md5}" ]; }; then
    echo "${CWARNING}Your LNMP already has the latest version or does not need to be upgraded! ${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 0
  fi

  [ ! -e README.md ] && ois_flag=n

  # Download and verify BEFORE extracting; user files are only touched after
  # the archive matches the published checksum.
  if ! _upgrade_download_asset "${release_url}" "${UPGRADE_TMP_DIR}/lnmp.tar.gz"; then
    echo "${CFAILURE}LNMP upgrade failed: could not download the release package (${release_url}). Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  fi

  # Never let the same untrusted accelerator supply BOTH the tarball and the
  # checksum used to verify it. Fall back to a direct-sourced checksum when one
  # exists; otherwise refuse.
  if [ "${_UPGRADE_DOWNLOAD_SOURCE}" = "accelerator" ]; then
    if [ -n "${latest_sha}" ] && [ "${sha_src}" = "direct" ]; then
      verify_by="sha256"
    elif [ -n "${latest_md5}" ] && [ "${md5_src}" = "direct" ]; then
      verify_by="md5"
      latest_sha=""
    else
      echo "${CFAILURE}LNMP upgrade failed: release package and checksum were both fetched through GITHUB_ACCELERATOR_URL; refusing an unverified upgrade. Your files were not modified.${CEND}"
      rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
    fi
  elif [ -n "${latest_sha}" ]; then
    verify_by="sha256"
  else
    verify_by="md5"
  fi

  # rc 2 = malformed expected digest (manifest drift), rc 3 = mismatch; both
  # must abort before extraction. Keep the user-facing messages stable.
  local expected_sum="${latest_sha}"
  [ "${verify_by}" = "md5" ] && expected_sum="${latest_md5}"
  local verify_rc=0
  dv_verify_file "${UPGRADE_TMP_DIR}/lnmp.tar.gz" "${verify_by}" "${expected_sum}" || verify_rc=$?
  if [ "${verify_rc}" -ne 0 ]; then
    local actual_sum
    actual_sum=$(dv_hash "${UPGRADE_TMP_DIR}/lnmp.tar.gz" "${verify_by}")
    if [ "${verify_by}" = "sha256" ]; then
      echo "${CFAILURE}LNMP upgrade failed: package SHA256 mismatch (expected ${expected_sum:-<none>}, got ${actual_sum:-<none>}). Your files were not modified.${CEND}"
    else
      echo "${CFAILURE}LNMP upgrade failed: package MD5 mismatch (expected ${expected_sum:-<none>}, got ${actual_sum:-<none>}). Your files were not modified.${CEND}"
    fi
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  fi

  if ! tar xzf "${UPGRADE_TMP_DIR}/lnmp.tar.gz" -C "${UPGRADE_TMP_DIR}/"; then
    echo "${CFAILURE}LNMP upgrade failed: could not extract the package. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  fi

  # GitHub branch archives extract to a single top-level dir named <repo>-<ref>;
  # release archives use the git-archive prefix 'lnmp'. Detect whichever is
  # present rather than hardcoding, and verify it looks like a real tree before
  # touching any user files.
  new_root=$(find "${UPGRADE_TMP_DIR}" -mindepth 1 -maxdepth 1 -type d -print -quit)
  if [ -z "${new_root}" ] || [ ! -f "${new_root}/install.sh" ] || [ ! -f "${new_root}/options.conf" ]; then
    echo "${CFAILURE}LNMP upgrade failed: could not locate the extracted tree. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  fi

  # Merge user settings into the NEW options.conf, then overlay the tree.
  # Use delete-and-append, NOT `sed s|||`: the sed replacement field expands
  # '&' to the whole match and '|' terminates the substitution - quoted
  # passwords like dbrootpwd='p&ss|word' (written by install.sh) get
  # corrupted. Read in the current shell (not a pipe subshell) and write each
  # filtered file atomically; options.conf holds passwords so keep it 0600.
  /bin/cp -a ./options.conf "./options.conf.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
  local Key Value line conf_tmp="${UPGRADE_TMP_DIR}/options.conf.merge" merge_failed=0 grc=0
  while IFS= read -r line || [ -n "${line}" ]; do
    case "${line}" in ''|\#*) continue ;; esac
    [[ "${line}" == *=* ]] || continue
    Key="${line%%=*}"; Value="${line#*=}"
    [[ "${Key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    # rc=1 just means the key is absent from the release file; rc>=2 is a
    # read/IO error and the (possibly empty or truncated) temp file must not
    # be promoted over the release options.conf.
    grc=0
    grep -v "^${Key}=" "${new_root}/options.conf" > "${conf_tmp}" 2>/dev/null || grc=$?
    if [ "${grc}" -gt 1 ]; then
      merge_failed=1
      break
    fi
    if ! mv -f "${conf_tmp}" "${new_root}/options.conf" \
       || ! printf '%s=%s\n' "${Key}" "${Value}" >> "${new_root}/options.conf"; then
      merge_failed=1
      break
    fi
  done < ./options.conf
  if [ "${merge_failed}" -ne 0 ]; then
    echo "${CFAILURE}LNMP upgrade failed: could not merge settings into options.conf. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  fi
  # Record the pin in the staged options.conf BEFORE overlaying: if the copy
  # step fails or is interrupted, rollback restores the old tree and old pin.
  if ! _upgrade_set_conf_value script_md5 "${latest_md5}" "${new_root}/options.conf" \
     || ! _upgrade_set_conf_value script_sha256 "${latest_sha}" "${new_root}/options.conf" \
     || ! chmod 600 "${new_root}/options.conf"; then
    echo "${CFAILURE}LNMP upgrade failed: could not stage checksum values in options.conf. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  fi

  # Preflight: back up every existing target file the release will replace.
  # Only files present in the release are backed up (existing src/ downloads
  # and other user files are never copied), so a full or broken target tree
  # can be restored if any later copy fails.
  local backup_dir="${UPGRADE_TMP_DIR}/backup"
  local rel_list="${UPGRADE_TMP_DIR}/release-files.list"
  local existed_list="${UPGRADE_TMP_DIR}/existed.list"
  local new_list="${UPGRADE_TMP_DIR}/new.list"
  local rel dst_file backup_file copy_failed=0 rollback_failed=0
  mkdir -p "${backup_dir}" && : > "${existed_list}" && : > "${new_list}" || {
    echo "${CFAILURE}LNMP upgrade failed: could not create the rollback backup directory. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  }
  if ! (cd "${new_root}" && find . -mindepth 1 -not -path './.*' \( -type f -o -type l \) -print \
        | sed 's@^\./@@' | sort) > "${rel_list}"; then
    echo "${CFAILURE}LNMP upgrade failed: could not enumerate release files. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  fi
  while IFS= read -r rel; do
    [ -n "${rel}" ] || continue
    dst_file="${current_dir}/${rel}"
    if [ -d "${dst_file}" ] && [ ! -L "${dst_file}" ]; then
      echo "${CFAILURE}LNMP upgrade failed: ${rel} is a directory on this system but a file in the release. Your files were not modified.${CEND}"
      rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
    fi
    if [ -e "${dst_file}" ] || [ -L "${dst_file}" ]; then
      backup_file="${backup_dir}/${rel}"
      if ! mkdir -p "$(dirname "${backup_file}")" \
         || ! cp -a "${dst_file}" "${backup_file}"; then
        echo "${CFAILURE}LNMP upgrade failed: could not back up ${rel}. Your files were not modified.${CEND}"
        rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
      fi
      printf '%s\n' "${rel}" >> "${existed_list}"
    else
      printf '%s\n' "${rel}" >> "${new_list}"
    fi
  done < "${rel_list}"

  # Overlay each file via a sibling temp file + atomic rename so a running
  # process or a concurrent reader never sees a truncated script. Every EXIT
  # path (copy error, INT/TERM/HUP, or set -e caller) rolls back from backup.
  _UPGRADE_BACKUP_DIR="${backup_dir}"
  _UPGRADE_EXISTED_LIST="${existed_list}"
  _UPGRADE_NEW_LIST="${new_list}"
  _UPGRADE_ROLLBACK_DONE=0
  _UPGRADE_ROLLBACK_ACTIVE=1
  while IFS= read -r rel; do
    [ -n "${rel}" ] || continue
    dst_file="${current_dir}/${rel}"
    if ! dv_atomic_replace "${new_root}/${rel}" "${dst_file}"; then
      copy_failed=1
      break
    fi
  done < "${rel_list}"

  if [ "${copy_failed}" -eq 0 ] && ! chmod 600 "${current_dir}/options.conf"; then
    copy_failed=1
  fi
  if [ "${copy_failed}" -ne 0 ]; then
    trap '' HUP INT TERM
    _upgrade_rollback_overlay && rollback_failed=0 || rollback_failed=1
    _UPGRADE_ROLLBACK_ACTIVE=0
    echo "${CFAILURE}LNMP upgrade failed while copying files; changes were rolled back. Your existing tree was kept.${CEND}"
    if [ "${rollback_failed}" -ne 0 ]; then
      echo "${CFAILURE}WARNING: rollback could not restore every backed-up file; review ${current_dir} or reinstall.${CEND}" >&2
    fi
    rm -rf "${UPGRADE_TMP_DIR}"; trap - EXIT HUP INT TERM; popd > /dev/null; return 1
  fi
  _UPGRADE_OVERLAY_DONE=1
  _UPGRADE_ROLLBACK_ACTIVE=0

  rm -rf "${UPGRADE_TMP_DIR}"
  trap - EXIT HUP INT TERM
  [[ "${ois_flag}" == "n" ]] && rm -f ss.sh LICENSE README.md
  if [ -e "${php_install_dir}/sbin/php-fpm" ]; then
    [ -n "$(grep ^cgi.fix_pathinfo=0 "${php_install_dir}/etc/php.ini")" ] && sed -i 's@^cgi.fix_pathinfo.*@;&@' "${php_install_dir}/etc/php.ini"
    for php_ver in $(php_supported_tags); do
      [ -e "/usr/local/php${php_ver}/etc/php.ini" ] && sed -i 's@^cgi.fix_pathinfo=0@;&@' "/usr/local/php${php_ver}/etc/php.ini" 2>/dev/null
    done
  fi
  [ -e "/lib/systemd/system/php-fpm.service" ] && { sed -i 's@^PrivateTmp.*@#&@g' /lib/systemd/system/php-fpm.service; svc_daemon_reload; }
  echo
  echo "${CSUCCESS}Congratulations! LNMP upgrade successful! ${CEND}"
  echo
  popd > /dev/null
  return 0
}
