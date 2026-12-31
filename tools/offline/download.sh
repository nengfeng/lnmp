#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# download/GitHub-source logic (Download_src, pinned rescue, PGP prefetch, download_sources)
# Extracted from the former monolithic tools/test_offline.sh; runs standalone
# and is executed by tools/test_offline.sh for CI.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_lib.sh"

echo "== Download_src =="
printf 'x' | gzip > myfile.tar.gz
rm -f "$WGET_LOG"; src_url="http://bogus.invalid/x.tar.gz"; src_url_fallback=""; src_expected_dir=""
Download_src myfile.tar.gz >/dev/null 2>&1
[ "$(wget_calls)" -eq 0 ] && ok "valid cached file is not re-downloaded" || ko "expected no re-download (wget called $(wget_calls)x)"

rm -f "$WGET_LOG"; printf 'not a gzip' > myfile.tar.gz
Download_src myfile.tar.gz >/dev/null 2>&1
[ "$(wget_calls)" -ge 1 ] && ok "corrupt cache is re-downloaded" || ko "corrupt file did not trigger re-download"
gzip -t myfile.tar.gz >/dev/null 2>&1 && ok "re-downloaded file is a valid gzip" || ko "re-downloaded file is corrupt"

echo "== GitHub path selection (overseas vs mainland) =="
# The pinned-address machinery exists for mainland networks. Overseas it is a
# rescue, not the first move: trying it first costs resolution probes on every
# file and, on a host behind a proxy, can be the difference between a working
# download and a broken one.
OUTIP_STATE=CA; gh_direct_preferred; _rc=$?
[ "$_rc" -ne 0 ] && ok "overseas (CA) -> direct path first" || ko "overseas still prefers the pinned path"
OUTIP_STATE=CN; gh_direct_preferred && ok "mainland (CN) -> pinned path first" || ko "mainland does not prefer the pinned path"
OUTIP_STATE="unknown"; gh_direct_preferred && ok "unknown location keeps the China-safe default" || ko "unknown location lost the fallback"
OUTIP_STATE=CA; GH_DIRECT_ENABLED=y; gh_direct_preferred && ok "GH_DIRECT_ENABLED=y forces the pinned path" || ko "explicit y ignored"
GH_DIRECT_ENABLED=n; gh_direct_preferred && ko "explicit n ignored" || ok "GH_DIRECT_ENABLED=n refuses the pinned path"

echo "== github_codeload_url (include/gh_direct.sh) =="
_cc=$(github_codeload_url "https://github.com/openresty/lua-resty-core/archive/v0.1.35rc3.tar.gz")
[ "${_cc}" = "https://codeload.github.com/openresty/lua-resty-core/tar.gz/v0.1.35rc3" ] \
  && ok "archive tag maps to codeload" || ko "archive tag mapping was [${_cc}]"
_cc=$(github_codeload_url "https://github.com/google/ngx_brotli/archive/refs/heads/master.tar.gz")
[ "${_cc}" = "https://codeload.github.com/google/ngx_brotli/tar.gz/refs/heads/master" ] \
  && ok "archive branch maps to codeload" || ko "archive branch mapping was [${_cc}]"
_cc=$(github_codeload_url "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.49/pcre2-10.49.tar.gz")
[ -z "${_cc}" ] && ok "release asset is not rewritten" || ko "release asset was rewritten to [${_cc}]"
_cc=$(github_codeload_url "https://example.com/owner/repo/archive/v1.tar.gz")
[ -z "${_cc}" ] && ok "non-GitHub URL is ignored" || ko "non-GitHub URL was rewritten to [${_cc}]"
_cu=( "https://github.com/openresty/lua-resty-core/archive/v0.1.35rc3.tar.gz" )
github_codeload_urls _cu
[ "${#_cu[@]}" -eq 2 ] && [ "${_cu[1]}" = "https://codeload.github.com/openresty/lua-resty-core/tar.gz/v0.1.35rc3" ] \
  && ok "codeload fallback is appended to the source list" || ko "codeload fallback list was [${_cu[*]}]"
unset GH_DIRECT_ENABLED OUTIP_STATE

echo "== set_src_url: a mirror selection keeps the official URL as fallback =="
# Mirrors lag behind upstream releases. If the mirror is chosen and the
# official URL is not recorded, a mirror 404 becomes a failed install
# (OpenResty's old mirror URL always 404s; MariaDB/Node lag on new tags).
USE_CHINA_MIRROR=y
set_src_url "https://official.invalid/x.tar.gz" "https://mirror.invalid/x.tar.gz"
[ "$src_url" = "https://mirror.invalid/x.tar.gz" ] && [ "$src_url_fallback" = "https://official.invalid/x.tar.gz" ] \
  && ok "mirror chosen -> official URL kept as fallback" || ko "fallback lost (src=$src_url fb=$src_url_fallback)"
USE_CHINA_MIRROR=n
set_src_url "https://official.invalid/x.tar.gz" "https://mirror.invalid/x.tar.gz"
[ "$src_url" = "https://official.invalid/x.tar.gz" ] && [ -z "$src_url_fallback" ] \
  && ok "official chosen -> no needless fallback" || ko "official selection wrong (src=$src_url fb=$src_url_fallback)"
unset USE_CHINA_MIRROR

echo "== Download_src: an unavailable mirror falls back to the official URL =="
rm -f "$WGET_LOG" x.tar.gz
WGET_FAIL_PAT="mirror.invalid"
src_url="https://mirror.invalid/x.tar.gz"
src_url_fallback="https://official.invalid/x.tar.gz"
src_expected_dir=""
Download_src x.tar.gz >/dev/null 2>&1
_rc=$?
WGET_FAIL_PAT=""
[ "$_rc" -eq 0 ] && ok "fallback source completed the download" || ko "fallback was not used (rc=$_rc)"
grep -q "mirror.invalid" "$WGET_LOG" && grep -q "official.invalid" "$WGET_LOG" \
  && ok "both the mirror and the official URL were tried" || ko "one of the two sources was not tried"

echo "== Download_src: HTTP error still gets one pinned rescue =="
# dc_transfer returns 8 immediately on an HTTP error; Download_src must still
# make the old final pinned attempt for a GitHub URL.
_ghd_saved=$(declare -f gh_direct_download)
gh_direct_download(){ printf 'x' | gzip > "$2"; echo "$1 $2" >> "$WGET_LOG"; return 0; }
rm -f "$WGET_LOG" x.tar.gz
WGET_FAIL_PAT="github.com"
OUTIP_STATE=CA; GH_DIRECT_ENABLED=n
src_url="https://github.com/owner/repo/archive/v1.tar.gz"; src_url_fallback=""; src_expected_dir=""
Download_src x.tar.gz >/dev/null 2>&1
_rc=$?
WGET_FAIL_PAT=""
unset OUTIP_STATE GH_DIRECT_ENABLED
eval "$_ghd_saved"
[ "$_rc" -eq 0 ] && [ -s x.tar.gz ] && grep -q 'github.com' "$WGET_LOG" \
  && ok "HTTP error on GitHub still gets a pinned rescue" \
  || ko "pinned rescue after HTTP error failed (rc=$_rc)"
unset _ghd_saved


# ---- PGP verification in download_sources.sh (asc branch) ----
# Real gpg with an isolated GNUPGHOME and a throwaway key, exercising the
# ACTUAL verify_checksum from download_sources.sh (sourced in a subshell; its
# main() is guarded so sourcing runs no downloads). Four outcomes are pinned:
# good signature passes, tampered file fails, missing key fails, gpg missing
# fails - the pre-download path must verify exactly as strictly as the
# install path does.
pgp_dir="$work/pgp"
mkdir -p "$pgp_dir/gnupg" "$pgp_dir/src" "$pgp_dir/keys"
chmod 700 "$pgp_dir/gnupg"
export GNUPGHOME="$pgp_dir/gnupg"
gpg --batch --passphrase '' --quick-gen-key "lnmp-offline-test <offline@test.invalid>" rsa2048 sign never >/dev/null 2>&1   && ok "throwaway gpg key generated" || ko "could not generate a throwaway gpg key"
printf 'payload-line
' > "$pgp_dir/src/artifact.tar.gz"
gpg --batch --yes --output "$pgp_dir/src/artifact.tar.gz.asc" --detach-sign "$pgp_dir/src/artifact.tar.gz" >/dev/null 2>&1   && ok "test artifact signed" || ko "could not sign the test artifact"
gpg --armor --export "offline@test.invalid" > "$pgp_dir/keys/test.asc" 2>/dev/null   && [ -s "$pgp_dir/keys/test.asc" ] && ok "public key exported for the keys/ fixture" || ko "could not export the public key"

pgp_run() {  # pgp_run <gnupghome> <keydir> -> rc of verify_checksum (asc)
  # SC2030/SC2031 below: re-exporting GNUPGHOME inside the subshell is the
  # point of this helper - every PGP case needs its own keyring, and the
  # caller's GNUPGHOME must come back untouched. shellcheck reads the
  # subshell as an accidental write; it is deliberate isolation.
  # shellcheck disable=SC2030,SC2031
  (
    set +e
    export GNUPGHOME="$1"
    cd "$ROOT" || exit 97
    . ./download_sources.sh >/dev/null 2>&1
    set +e
    LOG_FILE=/dev/null
    VERIFY_CHECKSUM=yes
    PGP_KEYS_DIR="$2"
    SRC_DIR="$pgp_dir/src"
    if [ "$2" != "nokeys" ]; then
      import_pgp_keys "$2" >/dev/null 2>&1 || exit 98
    fi
    verify_checksum "$SRC_DIR/artifact.tar.gz" "$SRC_DIR/artifact.tar.gz.asc" "asc" "artifact.tar.gz" >/dev/null 2>&1
  )
}

# pgp_run re-exports GNUPGHOME inside a subshell (see the function above);
# reading $GNUPGHOME at the call sites below is therefore intentional, not a
# lost write. SC2031 is a false positive at all three.
# shellcheck disable=SC2031
pgp_run "$GNUPGHOME" "$pgp_dir/keys"; pgp_rc=$?; [ "$pgp_rc" -eq 0 ]   && ok "good signature verifies (rc 0)" || ko "good signature rejected (rc=$pgp_rc)"

printf 'tampered
' >> "$pgp_dir/src/artifact.tar.gz"
# shellcheck disable=SC2031
pgp_run "$GNUPGHOME" "$pgp_dir/keys"; pgp_rc=$?; [ "$pgp_rc" -ne 0 ]   && ok "tampered file is rejected (BAD signature)" || ko "tampered file PASSED verification"
# restore the pristine artifact for the remaining cases
printf 'payload-line
' > "$pgp_dir/src/artifact.tar.gz"

pgp_dir_empty="$work/pgp-empty-keys"
mkdir -p "$pgp_dir_empty"
# shellcheck disable=SC2031
pgp_run "$GNUPGHOME" "$pgp_dir_empty"; pgp_rc=$?; [ "$pgp_rc" -ne 0 ]   && ok "missing keys/ directory fails verification" || ko "missing keys/ directory PASSED verification"

pgp_run "$work/pgp/no-such-home" "$pgp_dir/keys"; pgp_rc=$?; [ "$pgp_rc" -ne 0 ]   && ok "signer key not in keyring fails verification (gpg exit 2)" || ko "unverifiable signature PASSED"

# Same reasoning as pgp_run above: a throwaway keyring for the
# "gpg is missing" case, isolated on purpose.
# shellcheck disable=SC2031
(
  set +e
  export GNUPGHOME="$GNUPGHOME"
    cd "$ROOT" || exit 97
    . ./download_sources.sh >/dev/null 2>&1
    set +e
    LOG_FILE=/dev/null
    command(){ if [ "$1" = "-v" ] && [ "$2" = "gpg" ]; then return 1; else builtin command "$@"; fi; }
    SRC_DIR="$pgp_dir/src"
    verify_checksum "$SRC_DIR/artifact.tar.gz" "$SRC_DIR/artifact.tar.gz.asc" "asc" "artifact.tar.gz" >/dev/null 2>&1
)
pgp_rc=$?
[ "$pgp_rc" -ne 0 ] && ok "missing gpg fails verification instead of passing" || ko "missing gpg PASSED verification"
unset GNUPGHOME

echo "== offline prefetch covers every installable database version =="
# The gap: sources.conf carried mariadb123/mariadb118 but nothing for 11.4 or
# 10.11, mysql-src was pinned to 9.7, and one "postgresql" key resolved to
# pgsql19_ver - so db_option 6/7, a source build of MySQL 8.4/8.0, and
# pgsql_option 2/3/4 left nothing to pre-download, and an offline install then
# died on a missing source. The check is two-sided on purpose: a key with no
# get_version case, or the reverse, only fails at download time.
set +e
. "$ROOT/download_sources.sh" >/dev/null 2>&1
set +e
# download_sources.sh derives VERSIONS_FILE from $0, which points at this test
# script (tools/), so point it at the real versions.txt before loading.
VERSIONS_FILE="$ROOT/versions.txt"
load_versions >/dev/null 2>&1
. "$ROOT/versions.txt"

echo "== _ds_expand_row (download_sources.sh) =="
_save_mirror="${MIRROR_BASE_URL:-}"; _save_acc="${GITHUB_ACCELERATOR_URL:-}"
_save_ai="${SYS_ARCH_I:-}"; _save_an="${SYS_ARCH_N:-}"
_save_am="${SYS_ARCH_M:-}"; _save_glibc="${GLIBC_TAG:-}"
MIRROR_BASE_URL="https://mirror.test"; GITHUB_ACCELERATOR_URL="https://acc.test"
SYS_ARCH_I=x86-64; SYS_ARCH_N=x64; SYS_ARCH_M=x86_64; GLIBC_TAG=glibc2.28
_ds_row=$(_ds_expand_row 'demo|https://github.com/o/r/releases/download/v{ver}/demo-{arch_m}.tar.gz|${MIRROR_BASE_URL}/demo-{arch_m}.tar.gz|demo-{ver}-{arch_m}.tar.gz|${GITHUB_ACCELERATOR_URL}/sum/{ver}|sha256|${GITHUB_ACCELERATOR_URL}/fallback-{ver}.tgz|demo-{ver}')
_ds_want='demo|https://github.com/o/r/releases/download/v{ver}/demo-x86_64.tar.gz|https://mirror.test/demo-x86_64.tar.gz|demo-{ver}-x86_64.tar.gz|https://acc.test/sum/{ver}|sha256|https://acc.test/fallback-{ver}.tgz|demo-{ver}'
[ "$_ds_row" = "$_ds_want" ] \
  && ok "_ds_expand_row expands mirror/arch tokens only in the expected fields" \
  || ko "_ds_expand_row produced [$_ds_row]"
_ds_row=$(_ds_expand_row 'plain|https://a/{ver}||file-{ver}.tgz||||')
[ "$_ds_row" = 'plain|https://a/{ver}||file-{ver}.tgz||||' ] \
  && ok "_ds_expand_row preserves empty fields" \
  || ko "_ds_expand_row altered empty fields: [$_ds_row]"
_ds_skip=y
for _ds_bad in '# comment|x' '' 'no-pipe-line'; do
  if _ds_expand_row "$_ds_bad" >/dev/null 2>&1; then _ds_skip=n; fi
done
[ "$_ds_skip" = y ] && ok "_ds_expand_row skips comments, blank and malformed rows" \
  || ko "_ds_expand_row accepted a comment/blank/malformed row"
_ds_row=$(_ds_expand_row "$(grep -m1 '^mariadb123|' "$ROOT/sources.conf")")
if printf '%s' "$_ds_row" | grep -qE '\$\{MIRROR_BASE_URL\}|\{arch_[inm]\}|\{glibc_tag\}'; then
  ko "real mariadb123 row still has unexpanded tokens: [$_ds_row]"
else
  ok "real sources.conf row expands mirror/arch tokens"
fi
MIRROR_BASE_URL="$_save_mirror"; GITHUB_ACCELERATOR_URL="$_save_acc"
SYS_ARCH_I="$_save_ai"; SYS_ARCH_N="$_save_an"
SYS_ARCH_M="$_save_am"; GLIBC_TAG="$_save_glibc"
unset _save_mirror _save_acc _save_ai _save_an _save_am _save_glibc _ds_row _ds_want _ds_skip _ds_bad

echo "== prefetch: a non-GitHub component actually reaches wget =="
# Regression (9178bb1): download_file guarded its only wget call with
# "! -s part && wget_rc -ne 0". wget_rc starts at 0 and a non-GitHub URL never
# enters the pinned branch, so the guard was false and wget was never called:
# nginx/php/MariaDB/Node.js all "failed" with "(wget exit code: 0)" without
# sending a single request.
_prefetch_dir="$work/prefetch-src"
mkdir -p "$_prefetch_dir"
SRC_DIR="$_prefetch_dir"
LOG_FILE="$work/prefetch.log"
OUTIP_STATE=CA; export OUTIP_STATE
rm -f "$WGET_LOG"
download_file "https://nginx.org/download/nginx-0.0.0.tar.gz" "nginx-0.0.0.tar.gz" "" "" >/dev/null 2>&1
_rc=$?
[ "$_rc" -eq 0 ] && ok "non-GitHub download_file succeeds" || ko "non-GitHub download_file failed (rc=$_rc)"
[ "$(grep -c 'nginx-0.0.0.tar.gz' "$WGET_LOG" 2>/dev/null)" -ge 1 ] \
  && ok "wget was invoked for a non-GitHub URL" || ko "wget skipped again (the wget_rc gate regression)"
[ -s "$_prefetch_dir/nginx-0.0.0.tar.gz" ] && ok "file landed in SRC_DIR" || ko "downloaded file missing"
unset OUTIP_STATE

_pf(){  # _pf <component> <expected version>
  local comp=$1 want=$2 keys got
  keys=$(grep -c "^${comp}|" "$ROOT/sources.conf")
  got=$(get_version "$comp")
  if [ "${keys:-0}" -ge 1 ] && [ "${got}" = "${want}" ]; then
    ok "${comp} -> ${want}"
  else
    ko "${comp}: sources.conf keys=${keys}, get_version=[${got}], want=[${want}]"
  fi
}

# MySQL: binary and source (db_option 1-3, dbinstallmethod 1/2)
_pf mysql97     "${mysql97_ver}"
_pf mysql84     "${mysql84_ver}"
_pf mysql80     "${mysql80_ver}"
_pf mysql2610   "${mysql2610_ver}"
_pf mysql-src   "${mysql97_ver}"
_pf mysql84-src "${mysql84_ver}"
_pf mysql80-src "${mysql80_ver}"

# MariaDB: binary and source (db_option 4-7, dbinstallmethod 1/2)
_pf mariadb123      "${mariadb123_ver}"
_pf mariadb118      "${mariadb118_ver}"
_pf mariadb         "${mariadb118_ver}"
_pf mariadb114      "${mariadb114_ver}"
_pf mariadb1011     "${mariadb1011_ver}"
_pf mariadb-src     "${mariadb118_ver}"
_pf mariadb114-src  "${mariadb114_ver}"
_pf mariadb1011-src "${mariadb1011_ver}"

# PostgreSQL source builds (db_option 8, pgsqlinstallmethod 2, pgsql_option 1-4)
_pf postgresql   "${pgsql19_ver}"
_pf postgresql19 "${pgsql19_ver}"
_pf postgresql18 "${pgsql18_ver}"
_pf postgresql17 "${pgsql17_ver}"
_pf postgresql16 "${pgsql16_ver}"
unset -f _pf

echo "== download_common: every name resolves, and a database is included =="
# --common is what include/download.sh points at when a download fails, so it
# has to stand on its own: every component it names must reach a real
# sources.conf key with a version, and at least one must be a database. A
# "common" set with no database cannot install the M in LNMP, which is why
# following that hint used to fail a second time on the very same file.
_common_list=$(sed -n '/^download_common() {/,/^}/p' "$ROOT/download_sources.sh" | grep -oE '"[a-z0-9._-]+"' | tr -d '"')
_missing=""
_n=0
while IFS= read -r _c; do
  [ -z "${_c}" ] && continue
  _n=$((_n + 1))
  if ! grep -q "^${_c}|" "$ROOT/sources.conf"; then
    _missing="${_missing} ${_c}(no sources.conf key)"
  elif [ -z "$(get_version "${_c}")" ]; then
    _missing="${_missing} ${_c}(no version)"
  fi
done <<< "${_common_list}"
if [ -z "${_missing}" ] && [ "${_n}" -gt 0 ]; then
  ok "--common: all ${_n} components resolve to a sources.conf key and a version"
else
  ko "--common: parsed ${_n} components, problems:${_missing:- list came back empty}"
fi
if echo "${_common_list}" | grep -qE '^(mysql|mariadb|postgresql)'; then
  ok "--common includes a database component"
else
  ko "--common contains no database, so it cannot produce a working LNMP: ${_common_list}"
fi
unset _common_list _missing _n _c


echo "== download_sources default PHP matches the install menu default =="
# install.sh defaults the interactive menu to PHP 8.5 (option 3), so the
# --common prefetch must resolve "php" to the same branch. It used to point at
# php84_ver and silently pre-downloaded a version the default install did not
# ask for.
_php_default_var=php85_ver
_php_default=${!_php_default_var}
[ "$(get_version php)" = "${_php_default}" ] \
  && ok "download_sources 'php' -> ${_php_default} (menu default)" \
  || ko "download_sources 'php' -> [$(get_version php)], want [${_php_default}]"
unset _php_default_var _php_default

echo "== download core helpers (include/download_core.sh) =="
if bash "$ROOT/tools/test_download_core.sh"; then
  ok "download-core helper tests passed"
else
  ko "download-core helper tests failed"
fi

offline_summary "download/GitHub-source logic (Download_src, pinned rescue, PGP prefetch, download_sources)"
