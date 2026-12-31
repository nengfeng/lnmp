#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# Shared "fetch -> verify -> install atomically" primitives.
#
# Every code path that downloads something and must verify it before touching
# user files (self-upgrade, CA bundle refresh, future addons) used to grow its
# own copy of these bits. That is how verification drift starts: one path gets
# the same-source accelerator refusal, another silently trusts a hash it
# downloaded from the same mirror as the payload. Keep the security-relevant
# invariants in ONE place:
#
#   dv_hash            compute a sha256/md5 digest of a file
#   dv_hash_is_valid   is a digest string well-formed for the algorithm
#   dv_verify_file     compare a file against an expected digest
#   dv_fetch           plain URL fetch (curl preferred, wget fallback)
#   dv_github_fetch    GitHub fetch with accelerator fallback + source tracking
#   dv_atomic_replace  install a file via sibling temp + mv -f (never truncate)
#
# This module is self-contained: no colors, no die_hard, no other includes.
# Failures are return codes; callers print their own messages.

if [ -n "${_DOWNLOAD_VERIFY_SH_LOADED:-}" ]; then
  return 0 2>/dev/null || exit 0
fi

_DV_FETCH_SOURCE=""

# dv_hash <file> <algo>  -> prints the digest, rc 0
# rc 1: file missing or digest tool failed; rc 2: unknown algorithm.
dv_hash() {
  local file=$1 algo=$2 sum=""
  case "${algo}" in
    sha256) sum=$(sha256sum "${file}" 2>/dev/null) ;;
    sha1)   sum=$(sha1sum "${file}" 2>/dev/null) ;;
    md5)    sum=$(md5sum "${file}" 2>/dev/null) ;;
    *) return 2 ;;
  esac
  [ -n "${sum}" ] || return 1
  printf '%s\n' "${sum%% *}"
}

# dv_hash_is_valid <value> <algo>
# rc 0: well-formed digest for the algorithm; rc 1: empty/malformed.
dv_hash_is_valid() {
  local value=$1 algo=$2
  case "${algo}" in
    sha256) [[ "${value}" =~ ^[0-9a-fA-F]{64}$ ]] ;;
    sha1)   [[ "${value}" =~ ^[0-9a-fA-F]{40}$ ]] ;;
    md5)    [[ "${value}" =~ ^[0-9a-fA-F]{32}$ ]] ;;
    *) return 1 ;;
  esac
}

# dv_verify_file <file> <algo> <expected>
# rc 0: digest matches. rc 1: file missing or unreadable.
# rc 2: expected digest malformed. rc 3: digest mismatch.
dv_verify_file() {
  local file=$1 algo=$2 expected=$3 actual=""
  expected="${expected,,}"
  dv_hash_is_valid "${expected}" "${algo}" || return 2
  actual=$(dv_hash "${file}" "${algo}") || return 1
  [ "${actual}" = "${expected}" ] || return 3
  return 0
}

# dv_gpg_verify <sig_file> <file>
# Run gpg --verify and relay its exit status unchanged: 0 ok, 1 BAD
# signature, 2+ could not verify (e.g. signer key not in the keyring).
# On failure the last three gpg diagnostic lines are left in _DV_GPG_DIAG
# for the caller to route through its own logging; this primitive prints
# nothing itself.
dv_gpg_verify() {
  local sig=$1 file=$2 out rc
  _DV_GPG_DIAG=""
  out=$(gpg --verify "${sig}" "${file}" 2>&1) && rc=0 || rc=$?
  if [ "${rc}" -ne 0 ]; then
    _DV_GPG_DIAG=$(printf '%s\n' "${out}" | tail -n 3)
  fi
  return "${rc}"
}

# dv_fetch <url> <out>
# Plain fetch to a file. curl is preferred (the installer depends on it);
# wget is a fallback for minimal environments. rc 0 only when <out> is
# non-empty afterwards; a partial/failed download is removed.
dv_fetch() {
  local url=$1 out=$2
  rm -f "${out}"
  if command -v curl >/dev/null 2>&1; then
    if curl -fsSL --retry 3 --connect-timeout 10 --max-time 120 -o "${out}" "${url}" 2>/dev/null \
       && [ -s "${out}" ]; then
      return 0
    fi
  elif command -v wget >/dev/null 2>&1; then
    if wget -q -T 30 -t 3 -O "${out}" "${url}" 2>/dev/null && [ -s "${out}" ]; then
      return 0
    fi
  fi
  rm -f "${out}"
  return 1
}

# dv_github_fetch <fetch_fn> <url> <out>
# Try <fetch_fn> <url> <out> direct first; on failure retry through
# GITHUB_ACCELERATOR_URL when it is set. <fetch_fn> receives the source
# ("direct" / "accelerator") as its third argument so it can tune per-source
# behavior (timeouts, retries). Sets _DV_FETCH_SOURCE to
# "direct" / "accelerator" on success, "" on total failure, so callers can
# refuse the "same untrusted mirror supplied both payload and checksum"
# combination (see Upgrade_Script). A partial download is always removed.
dv_github_fetch() {
  local fn=$1 url=$2 out=$3 accel="${GITHUB_ACCELERATOR_URL:-}"
  _DV_FETCH_SOURCE=""
  rm -f "${out}"
  if "${fn}" "${url}" "${out}" "direct"; then
    _DV_FETCH_SOURCE="direct"
    return 0
  fi
  rm -f "${out}"
  accel="${accel%/}"
  if [ -n "${accel}" ] && "${fn}" "${accel}/${url}" "${out}" "accelerator"; then
    _DV_FETCH_SOURCE="accelerator"
    return 0
  fi
  rm -f "${out}"
  return 1
}

# dv_atomic_replace <src> <dst>
# Install <src> as <dst> through a sibling temp file + mv -f, so a running
# process or a concurrent reader never sees a truncated destination. Creates
# the destination directory when needed. rc 1 leaves no temp file behind.
dv_atomic_replace() {
  local src=$1 dst=$2 tmp
  # NB: split from `local tmp="${dst}..."` on purpose - bash evaluates every
  # assignment in one `local` statement before any of them takes effect, so a
  # same-statement reference to dst would read the caller's (unset) value.
  tmp="${dst}.lnmp-tmp.$$"
  [ -e "${src}" ] || return 1
  rm -f "${tmp}" 2>/dev/null || true
  mkdir -p "$(dirname "${dst}")" || return 1
  if cp -a "${src}" "${tmp}" && mv -f "${tmp}" "${dst}"; then
    return 0
  fi
  rm -f "${tmp}" 2>/dev/null || true
  return 1
}

_DOWNLOAD_VERIFY_SH_LOADED=1
