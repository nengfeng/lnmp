#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for include/download_core.sh. No network.
#
# Run: tools/test_download_core.sh
# Called by tools/test_offline.sh so the main suite stays the single entry point.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

CMSG=""; CEND=""; CWARNING=""
current_dir="$ROOT"
. "$ROOT/include/gh_direct.sh"
. "$ROOT/include/download_core.sh"
. "$ROOT/include/download-verify.sh"

WGET_LOG="$work/wget.log"
PIN_LOG="$work/pin.log"
: > "$WGET_LOG"; : > "$PIN_LOG"
WGET_RC=0
PREFER_PINNED_RC=1
PINNED_SPEED=""
ACCEL_URL=""
ACCEL_SPEED=0
PIN_RC=0

wget(){
  echo "$*" >> "$WGET_LOG"
  local out=""
  while [ $# -gt 0 ]; do
    case "$1" in -O) out="$2";; esac
    shift
  done
  [ "${WGET_RC}" -eq 0 ] || return "${WGET_RC}"
  [ -n "${out}" ] && printf 'x' | gzip > "${out}"
  return 0
}

gh_direct_preferred(){ return "${PREFER_PINNED_RC}"; }
gh_direct_download(){
  echo "$1 $2" >> "$PIN_LOG"
  [ "${PIN_RC}" -eq 0 ] || return "${PIN_RC}"
  printf 'x' | gzip > "$2"
  return 0
}
gh_direct_speed_probe(){ [ -n "${PINNED_SPEED}" ] && echo "${PINNED_SPEED}"; return 0; }
gh_fastest_accelerator(){ [ -n "${ACCEL_URL}" ] && echo "${ACCEL_URL} ${ACCEL_SPEED}"; return 0; }
gh_is_accelerator_url(){ case "$1" in *accel.invalid*) return 0;; *) return 1;; esac; }
gh_accelerator_urls_for(){ echo "https://accel.invalid/$1"; }
github_codeload_url(){
  case "$1" in
    https://github.com/*/archive/*)
      local rest="${1#https://github.com/}"
      local owner="${rest%%/*}"; rest="${rest#*/}"
      local repo="${rest%%/*}"; rest="${rest#*/}"
      rest="${rest#archive/}"
      rest="${rest%.tar.gz}"
      printf 'https://codeload.github.com/%s/%s/tar.gz/%s\n' "${owner}" "${repo}" "${rest}"
      ;;
  esac
}

src="$work/src"; mkdir -p "$src"; cd "$src" || exit 97

echo "== dc_archive_integrity_ok =="
printf 'x' | gzip > good.tar.gz
printf 'not gzip' > bad.tar.gz
dc_archive_integrity_ok good.tar.gz && ok "valid gzip accepted" || ko "valid gzip rejected"
dc_archive_integrity_ok bad.tar.gz && ko "corrupt gzip accepted" || ok "corrupt gzip rejected"
: > plain.txt
dc_archive_integrity_ok plain.txt && ok "non-archive is not probed" || ko "non-archive was rejected"

echo "== dc_align_archive_top_dir =="
mkdir -p repo-tag
: > repo-tag/file
tar czf auto.tar.gz repo-tag
dc_align_archive_top_dir auto.tar.gz repo >/dev/null 2>&1
[ "$(tar tzf auto.tar.gz | head -1)" = "repo/" ] \
  && ok "GitHub auto-tag archive is repacked to the expected dir" \
  || ko "top-level dir is [$(tar tzf auto.tar.gz | head -1)]"
dc_align_archive_top_dir auto.tar.gz repo >/dev/null 2>&1
[ "$(tar tzf auto.tar.gz | head -1)" = "repo/" ] \
  && ok "alignment is idempotent" || ko "second alignment changed the archive"

echo "== dc_transfer: non-GitHub URL =="
: > "$WGET_LOG"
WGET_RC=0
dc_transfer "https://example.invalid/x.tar.gz" out.tar.gz "$work/transfer.log" 1 >/dev/null 2>&1
rc=$?
[ "${rc}" -eq 0 ] && [ -s out.tar.gz ] && [ "$(wc -l < "$WGET_LOG")" -eq 1 ] \
  && ok "non-GitHub URL uses wget once" \
  || ko "non-GitHub transfer rc=${rc}, wget calls=$(wc -l < "$WGET_LOG")"

echo "== dc_transfer: HTTP error =="
: > "$WGET_LOG"
WGET_RC=8
dc_transfer "https://example.invalid/missing.tar.gz" missing.tar.gz "$work/transfer.log" 1 >/dev/null 2>&1
rc=$?
WGET_RC=0
[ "${rc}" -eq 8 ] && ok "HTTP error returns 8 without retrying" || ko "HTTP error rc=${rc}"

echo "== dc_transfer: pinned first =="
: > "$WGET_LOG"; : > "$PIN_LOG"
PREFER_PINNED_RC=0
dc_transfer "https://github.com/owner/repo/archive/v1.tar.gz" pinned.tar.gz "$work/transfer.log" 1 >/dev/null 2>&1
rc=$?
PREFER_PINNED_RC=1
[ "${rc}" -eq 0 ] && [ -s pinned.tar.gz ] && [ ! -s "$WGET_LOG" ] && [ -s "$PIN_LOG" ] \
  && ok "mainland path uses the pinned download before wget" \
  || ko "pinned-first rc=${rc}, wget=$(wc -l < "$WGET_LOG"), pin=$(wc -l < "$PIN_LOG")"

echo "== dc_transfer: accelerator switch =="
: > "$WGET_LOG"; : > "$PIN_LOG"
PREFER_PINNED_RC=0
PINNED_SPEED=1000
ACCEL_URL="https://accel.invalid/https://github.com/owner/repo/archive/v1.tar.gz"
ACCEL_SPEED=999999
GITHUB_ACCELERATOR_URL="https://accel.invalid"
dc_transfer "https://github.com/owner/repo/archive/v1.tar.gz" accel.tar.gz "$work/transfer.log" 1 >/dev/null 2>&1
rc=$?
PREFER_PINNED_RC=1
PINNED_SPEED=""
ACCEL_URL=""
ACCEL_SPEED=0
[ "${rc}" -eq 0 ] && [ -s accel.tar.gz ] && grep -q 'accel.invalid' "$WGET_LOG" \
  && ok "slow pinned path switches to a faster accelerator" \
  || ko "accelerator switch rc=${rc}, wget=[$(cat "$WGET_LOG")]"

echo "== dc_transfer: pinned first failure is not retried as rescue =="
: > "$WGET_LOG"; : > "$PIN_LOG"
PREFER_PINNED_RC=0
PIN_RC=1; WGET_RC=1
dc_transfer "https://github.com/owner/repo/archive/v1.tar.gz" pinfail.tar.gz "$work/transfer.log" 1 >/dev/null 2>&1
rc=$?
PREFER_PINNED_RC=1; PIN_RC=0; WGET_RC=0
[ "${rc}" -ne 0 ] && [ "$(wc -l < "$PIN_LOG")" -eq 1 ] \
  && ok "failed pinned-first attempt is not repeated as an overseas rescue" \
  || ko "pinned-first failure retried pinned (rc=${rc}, pin=$(wc -l < "$PIN_LOG"))"

echo "== dc_transfer: pinned rescue =="
: > "$WGET_LOG"; : > "$PIN_LOG"
DC_PINNED_ATTEMPTED=n; DC_ACCELERATOR_CHOSEN=n
WGET_RC=1
dc_transfer "https://github.com/owner/repo/archive/v1.tar.gz" rescue.tar.gz "$work/transfer.log" 1 >/dev/null 2>&1
rc=$?
WGET_RC=0
[ "${rc}" -eq 0 ] && [ -s rescue.tar.gz ] && [ -s "$PIN_LOG" ] \
  && ok "failed direct download is rescued by the pinned path" \
  || ko "pinned rescue rc=${rc}, pin=$(wc -l < "$PIN_LOG")"

echo "== dc_github_codeload_urls =="
_urls=( "https://github.com/openresty/lua-resty-core/archive/v0.1.35rc3.tar.gz" )
dc_github_codeload_urls _urls
[ "${#_urls[@]}" -eq 2 ] && [ "${_urls[1]}" = "https://codeload.github.com/openresty/lua-resty-core/tar.gz/v0.1.35rc3" ] \
  && ok "codeload fallback is appended" || ko "codeload list=[${_urls[*]}]"

echo "== dc_github_accelerator_urls =="
_urls=( "https://github.com/openresty/lua-resty-core/archive/v0.1.35rc3.tar.gz" )
dc_github_accelerator_urls _urls
[ "${#_urls[@]}" -eq 2 ] && [ "${_urls[1]}" = "https://accel.invalid/https://github.com/openresty/lua-resty-core/archive/v0.1.35rc3.tar.gz" ] \
  && ok "accelerator fallback is appended" || ko "accelerator list=[${_urls[*]}]"

echo ""
echo "== dv_* verify primitives (shared with the install/self-upgrade paths) =="

printf 'payload-for-hashing\n' > "$work/hash-target.bin"
expected_sha1=$(sha1sum "$work/hash-target.bin" | awk '{print $1}')
[ "$(dv_hash "$work/hash-target.bin" sha1)" = "$expected_sha1" ] \
  && ok "dv_hash computes sha1" || ko "dv_hash sha1 broken"
[ "$(dv_hash "$work/hash-target.bin" sha256)" = "$(sha256sum "$work/hash-target.bin" | awk '{print $1}')" ] \
  && ok "dv_hash computes sha256" || ko "dv_hash sha256 broken"
dv_hash "$work/hash-target.bin" crc32 >/dev/null 2>&1 && ko "dv_hash accepted an unknown algorithm" \
  || ok "dv_hash rejects an unknown algorithm"
_sum=$(printf '%064d' 0 | tr '0' 'a')
dv_hash_is_valid "$_sum" sha256 && dv_hash_is_valid "${_sum:0:40}" sha1 \
  && dv_hash_is_valid "${_sum:0:32}" md5 && ! dv_hash_is_valid "${_sum:0:40}" sha256 \
  && ok "dv_hash_is_valid length checks are per-algorithm" \
  || ko "dv_hash_is_valid length checks broken"

if command -v gpg >/dev/null 2>&1; then
  _tgnup="$work/gnupg"; mkdir -p "$_tgnup"; chmod 700 "$_tgnup"
  _tfile="$work/gpg-target.bin"; printf 'sign-me\n' > "$_tfile"
  # The verify calls below run in this shell, so the keyring must be
  # exported here, not only around the keygen/sign pair.
  export GNUPGHOME="$_tgnup"
  gpg --batch --pinentry-mode loopback --passphrase '' \
      --quick-generate-key "Lnmp CI <ci@lnmp.invalid>" ed25519 sign never >/dev/null 2>&1
  gpg --batch --pinentry-mode loopback --passphrase '' \
      --detach-sign --output "$work/gpg-target.sig" "$_tfile" >/dev/null 2>&1
  dv_gpg_verify "$work/gpg-target.sig" "$_tfile" \
    && ok "dv_gpg_verify accepts a good signature" || ko "dv_gpg_verify rejected a good signature"
  printf 'tampered\n' > "$_tfile"
  _grc=0; dv_gpg_verify "$work/gpg-target.sig" "$_tfile" || _grc=$?
  [ "$_grc" -eq 1 ] && [ -n "${_DV_GPG_DIAG}" ] \
    && ok "dv_gpg_verify relays a BAD signature as rc 1 with diagnostics" \
    || ko "dv_gpg_verify BAD-signature handling broken (rc=$_grc)"
  # A fresh keyring without the signer's key: gpg exits 2+.
  (
    export GNUPGHOME="$work/gnupg2"
    mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
    dv_gpg_verify "$work/gpg-target.sig" "$_tfile"
  ) >/dev/null 2>&1
  [ $? -ge 2 ] && ok "dv_gpg_verify relays an unverifiable signature as rc>=2" \
    || ko "dv_gpg_verify unverifiable-signature rc broken"
  unset GNUPGHOME
else
  ok "dv_gpg_verify cases skipped (gpg not available)"
fi

echo ""
echo "Download core tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
