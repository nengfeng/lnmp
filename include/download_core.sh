#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Shared download primitives for the install path (include/download.sh) and
# the offline prefetcher (download_sources.sh).
#
# This file deliberately has no dependency on common.sh: it only uses the
# gh_direct helpers when they are already loaded, and returns status codes so
# each caller can keep its own logging and failure policy.

if [ -n "${_DOWNLOAD_CORE_SH_LOADED:-}" ]; then
  return 0
fi
_DOWNLOAD_CORE_SH_LOADED=1

# Probe an archive's integrity. A mirror can return 200 with an HTML error
# page; "non-empty" is not enough.
dc_archive_integrity_ok() {
  local file_name="$1"
  case "${file_name}" in
    *.tar.gz|*.tgz)
      command -v gzip >/dev/null 2>&1 || return 0
      gzip -t "${file_name}" 2>/dev/null
      ;;
    *.tar.xz)
      command -v xz >/dev/null 2>&1 || return 0
      xz -t "${file_name}" 2>/dev/null
      ;;
    *.tar.bz2)
      command -v bzip2 >/dev/null 2>&1 || return 0
      bzip2 -t "${file_name}" 2>/dev/null
      ;;
    *) return 0 ;;
  esac
}

# Align a GitHub archive's top-level dir with the expected build dir.
dc_align_archive_top_dir() {
  local file_name="$1"
  local expected_dir="${2:-}"

  [ -n "${expected_dir}" ] || return 0
  command -v tar >/dev/null 2>&1 || return 0
  tar -tzf "${file_name}" >/dev/null 2>&1 || return 0

  local probe_dir
  probe_dir=$(tar -tzf "${file_name}" 2>/dev/null | head -1 | cut -d'/' -f1)
  [ -n "${probe_dir}" ] || return 0
  [ "${probe_dir}" = "${expected_dir}" ] && return 0

  local work=".repack_${file_name}_$$"
  rm -rf "${work}"
  mkdir -p "${work}"
  if tar -xzf "${file_name}" -C "${work}" 2>/dev/null \
     && mv "${work}/${probe_dir}" "${work}/${expected_dir}" 2>/dev/null \
     && tar -czf "${work}/${file_name}" -C "${work}" "${expected_dir}" 2>/dev/null; then
    mv -f "${work}/${file_name}" "${file_name}"
    rm -rf "${work}"
    echo "${CMSG:-}Repacked ${file_name} to expected top-level dir '${expected_dir}'...${CEND:-}"
    return 0
  fi
  rm -rf "${work}"
  return 1
}

# HEAD-like probe. wget exit 8 means an HTTP error (including 404).
dc_url_available() {
  local url="$1"
  wget -q --spider --timeout=15 --tries=1 "$url" 2>/dev/null
  return $?
}

# Build a GitHub accelerator URL. Empty output means no accelerator.
dc_github_accelerator_url() {
  local url="$1"
  [[ "${url}" == "https://github.com/"* ]] || return 0
  if command -v gh_accelerator_list >/dev/null 2>&1; then
    local first
    first=$(gh_accelerator_list | head -1)
    [ -n "$first" ] && printf '%s\n' "${first}/${url}"
    return 0
  fi
  local accelerator="${GITHUB_ACCELERATOR_URL:-}"
  [ -n "$accelerator" ] && printf '%s\n' "${accelerator%/}/${url}"
  return 0
}

# Probe a URL's transfer speed with a short ranged curl sample.
dc_url_speed_curl() {
  local url="$1"
  local sample_bytes="${2:-${GITHUB_SPEED_SAMPLE_BYTES:-2097152}}"
  local max_time="${3:-${GITHUB_SPEED_TEST_SECONDS:-10}}"
  local range_end=$((sample_bytes - 1))

  command -v curl >/dev/null 2>&1 || return 1

  local raw
  raw=$(curl --connect-timeout 5 -m "${max_time}" -sS -L -o /dev/null -r "0-${range_end}" -w '%{speed_download}' "${url}" 2>/dev/null || true)
  [ -n "${raw}" ] || return 1

  printf '%d\n' "${raw%.*}"
}

dc_github_speed_min_bytes() {
  local min_kbps="${GITHUB_SPEED_MIN_KBPS:-256}"
  printf '%d\n' "$((min_kbps * 1024))"
}

# Append a codeload equivalent for every GitHub archive URL in the array
# named by $1. Release-asset URLs are left alone.
dc_github_codeload_urls() {
  command -v github_codeload_url >/dev/null 2>&1 || return 0
  local -n _dc_codeload_urls=$1
  local _dc_u _dc_c _dc_x _dc_found
  for _dc_u in "${_dc_codeload_urls[@]}"; do
    _dc_c=$(github_codeload_url "${_dc_u}")
    [ -n "${_dc_c}" ] || continue
    _dc_found="no"
    for _dc_x in "${_dc_codeload_urls[@]}"; do
      [ "${_dc_x}" = "${_dc_c}" ] && _dc_found="yes" && break
    done
    [ "${_dc_found}" = "no" ] && _dc_codeload_urls+=( "${_dc_c}" )
  done
}

# Append accelerator fallbacks for every GitHub URL in the array named by $1.
dc_github_accelerator_urls() {
  local -n _dc_accel_urls=$1
  local _dc_acc _dc_u
  if command -v gh_accelerator_urls_for >/dev/null 2>&1; then
    for _dc_u in "${_dc_accel_urls[@]}"; do
      for _dc_acc in $(gh_accelerator_urls_for "${_dc_u}"); do
        local _dc_found="no"
        local _dc_x
        for _dc_x in "${_dc_accel_urls[@]}"; do
          [ "${_dc_x}" = "${_dc_acc}" ] && _dc_found="yes" && break
        done
        [ "${_dc_found}" = "no" ] && _dc_accel_urls+=( "${_dc_acc}" )
      done
    done
    return 0
  fi
  for _dc_acc in $(for _dc_u in "${_dc_accel_urls[@]}"; do dc_github_accelerator_url "${_dc_u}"; done); do
    local _dc_found="no"
    local _dc_x
    for _dc_x in "${_dc_accel_urls[@]}"; do
      [ "${_dc_x}" = "${_dc_acc}" ] && _dc_found="yes" && break
    done
    [ "${_dc_found}" = "no" ] && _dc_accel_urls+=( "${_dc_acc}" )
  done
}

dc_is_accelerator_url() {
  local url="$1"
  if command -v gh_is_accelerator_url >/dev/null 2>&1; then
    gh_is_accelerator_url "$url"
    return
  fi
  case "$url" in
    "${GITHUB_ACCELERATOR_URL%/}/"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Transfer one URL to one output file.
# Usage: dc_transfer <url> <output> <log_file> [max_retries]
# Returns 0 on success, 8 on HTTP error, 1 on other failure.
# Sets GH_TARBALL_SOURCE.
dc_transfer() {
  local url="$1" out="$2" log_file="$3" max_retries="${4:-3}"
  local prefer_pinned="n" is_github="n"
  local attempt=1 rc

  GH_TARBALL_SOURCE="github"
  : "${DC_PINNED_ATTEMPTED:=n}"
  : "${DC_ACCELERATOR_CHOSEN:=n}"

  if command -v gh_direct_preferred >/dev/null 2>&1 && gh_direct_preferred; then
    prefer_pinned="y"
  fi
  case "${url}" in
    https://github.com/*|https://raw.githubusercontent.com/*) is_github="y" ;;
  esac

  # If the pinned path is slow, prefer a faster accelerator. Only the first
  # GitHub URL needs this probe; codeload/accelerator candidates are already
  # concrete URLs.
  if [ "${prefer_pinned}" = "y" ] && [ "${is_github}" = "y" ] \
     && [ -n "${GITHUB_ACCELERATOR_URL:-}" ] \
     && command -v gh_direct_speed_probe >/dev/null 2>&1; then
    local min_speed pinned_speed accel_url="" accel_speed=0
    min_speed=$(dc_github_speed_min_bytes)
    pinned_speed=$(gh_direct_speed_probe "${url}" "${GH_DIRECT_SPEED_SAMPLE_BYTES:-524288}" "${GH_DIRECT_SPEED_TEST_SECONDS:-8}" || true)
    if [ -n "${pinned_speed}" ] && [ "${pinned_speed}" -lt "${min_speed}" ]; then
      if command -v gh_fastest_accelerator >/dev/null 2>&1; then
        local info
        info=$(gh_fastest_accelerator "${url}" "${min_speed}" || true)
        accel_url="${info%% *}"
        accel_speed="${info##* }"
        case "${accel_speed}" in
          ''|*[!0-9]*) accel_speed=0 ;;
        esac
      else
        accel_url=$(dc_github_accelerator_url "${url}")
        accel_speed=$(dc_url_speed_curl "${accel_url}" "${GH_DIRECT_SPEED_SAMPLE_BYTES:-524288}" "${GH_DIRECT_SPEED_TEST_SECONDS:-8}" || true)
      fi
      if [ -n "${accel_url}" ] && [ "${accel_speed}" -ge "${pinned_speed}" ]; then
        echo "${CMSG:-}Pinned path looks slow (${pinned_speed} B/s < ${min_speed} B/s); switching to the accelerator (${accel_speed} B/s)${CEND:-}"
        url="${accel_url}"
        is_github="n"
        GH_TARBALL_SOURCE="accelerator"
        DC_ACCELERATOR_CHOSEN="y"
      fi
    fi
  fi

  # Pinned first when the network is in China (or the caller forced it).
  if [ "${is_github}" = "y" ] && [ "${prefer_pinned}" = "y" ] \
     && command -v gh_direct_download >/dev/null 2>&1; then
    DC_PINNED_ATTEMPTED="y"
    if gh_direct_download "${url}" "${out}" && [ -s "${out}" ]; then
      echo "${CMSG:-}Fetched through a pinned address (no poisoned DNS involved)${CEND:-}"
      GH_TARBALL_SOURCE="github"
      return 0
    fi
    rm -f "${out}"
  fi

  while [ "${attempt}" -le "${max_retries}" ]; do
    if [ "${max_retries}" -gt 1 ]; then
      echo "Attempt ${attempt} of ${max_retries}..."
    fi
    wget \
      --timeout=60 \
      --tries=3 \
      --waitretry=10 \
      --progress=bar:force \
      -c \
      -O "${out}" \
      "${url}" 2>&1 | tee -a "${log_file}"
    rc=${PIPESTATUS[0]}

    if [ "${rc}" -eq 8 ] || [ "${rc}" -eq 22 ]; then
      return 8
    fi
    if [ "${rc}" -eq 0 ] && [ -s "${out}" ]; then
      if dc_is_accelerator_url "${url}"; then
        GH_TARBALL_SOURCE="accelerator"
      else
        GH_TARBALL_SOURCE="github"
      fi
      return 0
    fi

    echo "${CWARNING:-}Download attempt ${attempt} from ${url} failed${CEND:-}"
    if [ "${attempt}" -lt "${max_retries}" ]; then
      local delay=$((10 * attempt))
      echo "Waiting ${delay} seconds before retry..."
      sleep "${delay}"
    fi
    attempt=$((attempt + 1))
  done

  # Overseas rescue: the direct path failed, try the pinned address once.
  # Skip if the pinned path was already tried for this URL (mainland first
  # attempt, or the speed probe's pinned fetch); retrying it only burns time.
  if [ "${DC_PINNED_ATTEMPTED}" != "y" ] && [ "${is_github}" = "y" ] \
     && command -v gh_direct_download >/dev/null 2>&1; then
    DC_PINNED_ATTEMPTED="y"
    rm -f "${out}"
    if gh_direct_download "${url}" "${out}" && [ -s "${out}" ]; then
      GH_TARBALL_SOURCE="github"
      return 0
    fi
    rm -f "${out}"
  fi

  return 1
}
