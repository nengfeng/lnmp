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

_upgrade_manifest_value() {
  local manifest=$1 name=$2
  awk -v f="${name}" '$1 !~ /^#/ && $2 == f { print $1; exit }' "${manifest}"
}

# Fetch a small text manifest from GitHub, with accelerator fallback.
_upgrade_fetch_text() {
  local url=$1 out=$2
  curl --connect-timeout 3 -m 10 -fsS "${url}" -o "${out}" 2>/dev/null \
    && [ -s "${out}" ] && return 0
  rm -f "${out}"
  if [ -n "${GITHUB_ACCELERATOR_URL:-}" ]; then
    local accel="${GITHUB_ACCELERATOR_URL%/}/${url}"
    curl --connect-timeout 5 -m 20 -fsS "${accel}" -o "${out}" 2>/dev/null \
      && [ -s "${out}" ] && return 0
  fi
  rm -f "${out}"
  return 1
}

# Download the release archive, with accelerator fallback.
_upgrade_download_asset() {
  local url=$1 out=$2
  command -v wget >/dev/null 2>&1 || return 1
  wget -qc "${url}" -O "${out}" 2>/dev/null && [ -s "${out}" ] && return 0
  rm -f "${out}"
  if [ -n "${GITHUB_ACCELERATOR_URL:-}" ]; then
    local accel="${GITHUB_ACCELERATOR_URL%/}/${url}"
    wget -qc "${accel}" -O "${out}" 2>/dev/null && [ -s "${out}" ] && return 0
  fi
  rm -f "${out}"
  return 1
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

Upgrade_Script() {
  pushd "${current_dir}" > /dev/null || return 1
  local release_url="https://github.com/nengfeng/lnmp/releases/latest/download/lnmp.tar.gz"
  local manifest_base="https://raw.githubusercontent.com/nengfeng/lnmp/main"
  local latest_md5="" latest_sha=""
  local sha_file md5_file actual_sha="" actual_md5="" new_root

  UPGRADE_TMP_DIR=$(mktemp -d /tmp/lnmp_upgrade.XXXXXX) || {
    echo "${CFAILURE}LNMP upgrade failed: could not create a temporary directory. Your files were not modified.${CEND}"
    popd > /dev/null
    return 1
  }
  trap 'rm -rf "${UPGRADE_TMP_DIR}"' EXIT

  sha_file="${UPGRADE_TMP_DIR}/sha256sum.txt"
  md5_file="${UPGRADE_TMP_DIR}/md5sum.txt"
  if _upgrade_fetch_text "${manifest_base}/sha256sum.txt" "${sha_file}"; then
    latest_sha=$(_upgrade_manifest_value "${sha_file}" "lnmp.tar.gz")
  fi
  if _upgrade_fetch_text "${manifest_base}/md5sum.txt" "${md5_file}"; then
    latest_md5=$(_upgrade_manifest_value "${md5_file}" "lnmp.tar.gz")
  fi

  # Reject malformed values before they are used in comparisons or options.conf.
  if [ -n "${latest_sha}" ] && [[ ! "${latest_sha}" =~ ^[0-9a-fA-F]{64}$ ]]; then
    latest_sha=""
  fi
  if [ -n "${latest_md5}" ] && [[ ! "${latest_md5}" =~ ^[0-9a-fA-F]{32}$ ]]; then
    latest_md5=""
  fi
  if [ -z "${latest_sha}" ] && [ -z "${latest_md5}" ]; then
    echo "${CFAILURE}LNMP upgrade failed: could not fetch md5sum.txt/sha256sum.txt, refusing an unverified upgrade. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"
    trap - EXIT
    popd > /dev/null
    return 1
  fi

  if { [ -n "${latest_sha}" ] && [ "${script_sha256:-}" = "${latest_sha}" ]; } \
     || { [ -z "${latest_sha}" ] && [ -n "${latest_md5}" ] && [ "${script_md5:-}" = "${latest_md5}" ]; }; then
    echo "${CWARNING}Your LNMP already has the latest version or does not need to be upgraded! ${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"
    trap - EXIT
    popd > /dev/null
    return 0
  fi

  [ ! -e README.md ] && ois_flag=n

  # Download and verify BEFORE extracting; user files are only touched after
  # the archive matches the published checksum.
  if ! _upgrade_download_asset "${release_url}" "${UPGRADE_TMP_DIR}/lnmp.tar.gz"; then
    echo "${CFAILURE}LNMP upgrade failed: could not download the release package (${release_url}). Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"
    trap - EXIT
    popd > /dev/null
    return 1
  fi

  if [ -n "${latest_sha}" ]; then
    actual_sha=$(sha256sum "${UPGRADE_TMP_DIR}/lnmp.tar.gz" | awk '{print $1}')
    if [ "${actual_sha}" != "${latest_sha}" ]; then
      echo "${CFAILURE}LNMP upgrade failed: package SHA256 mismatch (expected ${latest_sha}, got ${actual_sha:-<none>}). Your files were not modified.${CEND}"
      rm -rf "${UPGRADE_TMP_DIR}"
      trap - EXIT
      popd > /dev/null
      return 1
    fi
  else
    actual_md5=$(md5sum "${UPGRADE_TMP_DIR}/lnmp.tar.gz" | awk '{print $1}')
    if [ "${actual_md5}" != "${latest_md5}" ]; then
      echo "${CFAILURE}LNMP upgrade failed: package MD5 mismatch (expected ${latest_md5}, got ${actual_md5:-<none>}). Your files were not modified.${CEND}"
      rm -rf "${UPGRADE_TMP_DIR}"
      trap - EXIT
      popd > /dev/null
      return 1
    fi
  fi

  if ! tar xzf "${UPGRADE_TMP_DIR}/lnmp.tar.gz" -C "${UPGRADE_TMP_DIR}/"; then
    echo "${CFAILURE}LNMP upgrade failed: could not extract the package. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"
    trap - EXIT
    popd > /dev/null
    return 1
  fi

  # GitHub branch archives extract to a single top-level dir named <repo>-<ref>;
  # release archives use the git-archive prefix 'lnmp'. Detect whichever is
  # present rather than hardcoding, and verify it looks like a real tree before
  # touching any user files.
  new_root=$(find "${UPGRADE_TMP_DIR}" -mindepth 1 -maxdepth 1 -type d -print -quit)
  if [ -z "${new_root}" ] || [ ! -f "${new_root}/install.sh" ] || [ ! -f "${new_root}/options.conf" ]; then
    echo "${CFAILURE}LNMP upgrade failed: could not locate the extracted tree. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"
    trap - EXIT
    popd > /dev/null
    return 1
  fi

  # Merge user settings into the NEW options.conf, then overlay the tree.
  # Use delete-and-append, NOT `sed s|||`: the sed replacement field expands
  # '&' to the whole match and '|' terminates the substitution - quoted
  # passwords like dbrootpwd='p&ss|word' (written by install.sh) get
  # corrupted. Keys absent from the new template (user-custom) are
  # preserved via the same append path. printf, not echo: echo eats
  # backslashes in values.
  /bin/cp -a ./options.conf "./options.conf.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
  grep -vE '^#|^$' ./options.conf | while IFS='=' read -r Key Value; do
    [[ "${Key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    [ -z "${Key}" ] && continue
    grep -v "^${Key}=" "${new_root}/options.conf" > "${new_root}/options.conf.new" 2>/dev/null \
      && mv "${new_root}/options.conf.new" "${new_root}/options.conf"
    printf '%s\n' "${Key}=${Value}" >> "${new_root}/options.conf"
  done
  # Record the pin in the staged options.conf BEFORE overlaying: if the copy
  # step fails, rollback restores the old tree and old pin together (writing
  # the pin after overlay could falsely mark a partially copied tree current).
  if ! _upgrade_set_conf_value script_md5 "${latest_md5}" "${new_root}/options.conf" \
     || ! _upgrade_set_conf_value script_sha256 "${latest_sha}" "${new_root}/options.conf"; then
    echo "${CFAILURE}LNMP upgrade failed: could not stage checksum values in options.conf. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"
    trap - EXIT
    popd > /dev/null
    return 1
  fi

  # Preflight: back up every existing target file the release will replace.
  # Only files present in the release are backed up (existing src/ downloads
  # and other user files are never copied), so a full or broken target tree
  # can be restored if any later copy fails.
  local backup_dir="${UPGRADE_TMP_DIR}/backup"
  local rel_list="${UPGRADE_TMP_DIR}/release-files.list"
  local existed_list="${UPGRADE_TMP_DIR}/existed.list"
  local new_list="${UPGRADE_TMP_DIR}/new.list"
  local rel src_file dst_file backup_file copy_failed=0 rollback_failed=0
  mkdir -p "${backup_dir}" && : > "${existed_list}" && : > "${new_list}" || {
    echo "${CFAILURE}LNMP upgrade failed: could not create the rollback backup directory. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"
    trap - EXIT
    popd > /dev/null
    return 1
  }
  if ! (cd "${new_root}" && find . -mindepth 1 -not -path './.*' \( -type f -o -type l \) -print \
        | sed 's@^\./@@' | sort) > "${rel_list}"; then
    echo "${CFAILURE}LNMP upgrade failed: could not enumerate release files. Your files were not modified.${CEND}"
    rm -rf "${UPGRADE_TMP_DIR}"
    trap - EXIT
    popd > /dev/null
    return 1
  fi
  while IFS= read -r rel; do
    [ -n "${rel}" ] || continue
    dst_file="${current_dir}/${rel}"
    if [ -e "${dst_file}" ] || [ -L "${dst_file}" ]; then
      backup_file="${backup_dir}/${rel}"
      if ! mkdir -p "$(dirname "${backup_file}")" \
         || ! cp -a "${dst_file}" "${backup_file}"; then
        echo "${CFAILURE}LNMP upgrade failed: could not back up ${rel}. Your files were not modified.${CEND}"
        rm -rf "${UPGRADE_TMP_DIR}"
        trap - EXIT
        popd > /dev/null
        return 1
      fi
      printf '%s\n' "${rel}" >> "${existed_list}"
    else
      printf '%s\n' "${rel}" >> "${new_list}"
    fi
  done < "${rel_list}"

  # Overlay file-by-file with checks; on any failure remove new files and
  # restore every backed-up file, keeping the old tree and old pin intact.
  while IFS= read -r rel; do
    [ -n "${rel}" ] || continue
    dst_file="${current_dir}/${rel}"
    if ! mkdir -p "$(dirname "${dst_file}")" \
       || ! cp -a "${new_root}/${rel}" "${dst_file}"; then
      copy_failed=1
      break
    fi
  done < "${rel_list}"

  if [ "${copy_failed}" -ne 0 ]; then
    while IFS= read -r rel; do
      [ -n "${rel}" ] || continue
      rm -f "${current_dir}/${rel}" 2>/dev/null || true
    done < "${new_list}"
    while IFS= read -r rel; do
      [ -n "${rel}" ] || continue
      dst_file="${current_dir}/${rel}"
      backup_file="${backup_dir}/${rel}"
      if ! mkdir -p "$(dirname "${dst_file}")" 2>/dev/null \
         || ! cp -a "${backup_file}" "${dst_file}"; then
        rollback_failed=1
      fi
    done < "${existed_list}"
    echo "${CFAILURE}LNMP upgrade failed while copying files; changes were rolled back. Your existing tree was kept.${CEND}"
    if [ "${rollback_failed}" -ne 0 ]; then
      echo "${CFAILURE}WARNING: rollback could not restore every backed-up file; review ${current_dir} or reinstall.${CEND}" >&2
    fi
    rm -rf "${UPGRADE_TMP_DIR}"
    trap - EXIT
    popd > /dev/null
    return 1
  fi

  rm -rf "${UPGRADE_TMP_DIR}"
  trap - EXIT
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
