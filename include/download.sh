#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# Direct GitHub downloads through an un-poisoned address.
# See include/gh_direct.sh for why this exists and how it is used.
if [ -n "${_GH_DIRECT_SH_LOADED:-}" ]; then
  :
else
  _GH_DIRECT_SH_LOADED=1
  _gh_direct_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
  # Written as an if/else rather than a chain of && so that a missing file
  # cannot return non-zero from this line: several callers run with `set -e`,
  # where a non-zero status here would abort the whole install.
  if [ -n "$_gh_direct_dir" ] && [ -f "${_gh_direct_dir}/gh_direct.sh" ]; then
    . "${_gh_direct_dir}/gh_direct.sh"
  fi
fi

if [ -n "${_gh_direct_dir:-}" ] && [ -f "${_gh_direct_dir}/download_core.sh" ]; then
  . "${_gh_direct_dir}/download_core.sh"
fi

# Enhanced download function with retry, mirror failover and timeout
# Usage: Download_src [output_filename]
# Requires: src_url variable must be set before calling
# Optional caller-set variables:
#   src_url_fallback   space-separated alternate URLs (same target filename)
#   src_expected_dir   expected top-level dir of the archive; a fallback-sourced
#                      archive whose top-level dir differs is re-packed to match
#                      (e.g. GitHub auto-tag archives unpack to <repo>-<tag>)

# Thin wrappers keep the historical names used by callers and tests.
_archive_integrity_ok() { dc_archive_integrity_ok "$@"; }
align_archive_top_dir() { dc_align_archive_top_dir "$@"; }
github_accelerator_url() { dc_github_accelerator_url "$@"; }
github_codeload_urls() { dc_github_codeload_urls "$@"; }
github_accelerator_urls() { dc_github_accelerator_urls "$@"; }

Download_src() {
  # Usage: Download_src [output_filename]
  # If output_filename is provided, download to that name; otherwise use URL basename
  local file_name="${src_url##*/}"
  if [ -n "$1" ]; then
    file_name="$1"
  fi

  # 这个包是从哪儿来的：GitHub 直连还是加速器。
  # 后面校验校验和时要用：包和校验和都来自同一个加速器时，SHA256 就是拿它
  # 自己跟它自己比，被篡改的包一样能过——那种组合必须直接拒绝。
  GH_TARBALL_SOURCE="github"

  # Check if file already exists and has content
  if [ -s "${file_name}" ]; then
    # Integrity probe for cached archives: a truncated file from a previous
    # interrupted download must not be trusted ("non-empty != complete")
    if ! _archive_integrity_ok "${file_name}"; then
      echo "${CWARNING}[${file_name}] is corrupted (truncated?), re-downloading${CEND}"
      rm -f "${file_name}"
      Download_src "$@"
      return $?
    fi
    # Align the cached archive too, not only a fresh download: a cache left
    # un-repacked (by an older build, the pinned-address path, or a
    # hand-placed GitHub auto-tag archive) would otherwise keep failing the
    # build step forever. Idempotent: an already-matching archive only pays
    # for one listing.
    if ! align_archive_top_dir "${file_name}" "${src_expected_dir:-}"; then
      echo "${CWARNING}[${file_name}] could not be aligned to its expected top-level dir; if the build complains about a missing dir, delete it and re-download${CEND}"
    fi
    echo "[${CMSG}${file_name}${CEND}] found"
    return 0
  fi

    # Candidate sources, in order: the primary src_url plus any fallbacks.
  local urls=( "${src_url}" )
  if [ -n "${src_url_fallback:-}" ]; then
    local _fb
    read -ra _fb <<< "${src_url_fallback}"
    urls+=( "${_fb[@]}" )
  fi

  # GitHub archives have a byte-identical codeload equivalent; try it before
  # the third-party accelerator. Release assets are not rewritten (codeload
  # cannot serve them).
  github_codeload_urls urls

  # GitHub Releases/archives are common in this installer. In mainland China
  # the official GitHub URL may be slow or blocked, so add a configurable
  # accelerator as a final fallback instead of burning the install on GitHub.
  github_accelerator_urls urls

  # Multiple sources: fewer retries each so we fail over quickly. A single
  # source keeps the original generous budget.
  local max_retries=10
  if [ "${#urls[@]}" -gt 1 ]; then
    max_retries=3
  fi

  local last_url=""
  local i url rc
  DC_PINNED_ATTEMPTED="n"
  DC_ACCELERATOR_CHOSEN="n"
  for i in "${!urls[@]}"; do
    url="${urls[i]}"
    last_url="${url}"

    if [ "${i}" -eq 0 ]; then
      echo "${CMSG}Downloading ${file_name}...${CEND}"
    else
      echo "${CMSG}Primary source unavailable - trying fallback: ${url}${CEND}"
    fi

    rc=0
    dc_transfer "${url}" "${file_name}" "${current_dir}/download.log" "${max_retries}" || rc=$?
    if [ "${rc}" -eq 8 ]; then
      echo "${CWARNING}Download source returned HTTP error, skipping retries: ${url}${CEND}"
      rm -f "${file_name}"
      continue
    fi
    if [ "${rc}" -ne 0 ]; then
      echo "${CWARNING}Source ${url} exhausted after ${max_retries} attempts; trying next source...${CEND}"
      if [ "${i}" -lt $(( ${#urls[@]} - 1 )) ]; then
        rm -f "${file_name}"
      fi
      continue
    fi

    # A mirror returning 200 OK + an HTML error page yields a non-empty
    # file that is not a valid archive; probe it before trusting the size.
    if ! _archive_integrity_ok "${file_name}"; then
      echo "${CWARNING}Downloaded ${file_name} failed integrity probe (mirror returned HTML?), discarding...${CEND}"
      rm -f "${file_name}"
    elif ! align_archive_top_dir "${file_name}" "${src_expected_dir:-}"; then
      # A failed alignment must not be trusted as a download: the build
      # step would fail with "did not produce ...", so discard and retry.
      echo "${CWARNING}Downloaded ${file_name} failed top-level dir alignment, discarding...${CEND}"
      rm -f "${file_name}"
    else
      echo "${CSUCCESS}Successfully downloaded ${file_name} (source: ${url})${CEND}"
      return 0
    fi
  done

  # If every source failed without a pinned attempt (for example a 404 or an
  # HTML error page that passed wget), make one last pinned attempt. This is
  # the old Download_src rescue path; dc_transfer already tries pinned for the
  # ordinary network failures, so skip it when that happened.
  if [ "${DC_PINNED_ATTEMPTED}" != "y" ] && [ "${DC_ACCELERATOR_CHOSEN}" != "y" ] \
     && [[ "${urls[0]}" == "https://github.com/"* || "${urls[0]}" == "https://raw.githubusercontent.com/"* ]] \
     && command -v gh_direct_download >/dev/null 2>&1; then
    echo "${CMSG}Direct sources failed; retrying through a pinned address...${CEND}"
    rm -f "${file_name}"
    if gh_direct_download "${urls[0]}" "${file_name}" \
       && _archive_integrity_ok "${file_name}" \
       && align_archive_top_dir "${file_name}" "${src_expected_dir:-}"; then
      echo "[${CMSG}${file_name}${CEND}] fetched via a pinned address"
      return 0
    fi
    rm -f "${file_name}"
  fi

  # All sources failed
  echo ""
  echo "${CFAILURE}========================================${CEND}"
  echo "${CFAILURE}Download failed from all ${#urls[@]} source(s); last: ${last_url}${CEND}"
  echo "${CFAILURE}========================================${CEND}"
  echo "URL (primary): ${src_url}"
  [ -n "${src_url_fallback:-}" ] && echo "URLs (fallback): ${src_url_fallback}"
  echo "File: ${file_name}"
  echo ""
  echo "Possible solutions:"
  echo "1. Check your network connection"
  echo "2. Try manual download: wget ${src_url}"
  echo "3. Use pre-download: ./download_sources.sh --common"
  echo "4. Check download log: ${current_dir}/download.log"
  echo ""

  die_hard "Auto download failed! Please manually download ${src_url} into the src/ directory."
}
