#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline unit tests for include/version-utils.sh (called by tools/test_offline.sh).

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=test_lib.sh
. "$(cd "$(dirname "$0")" && pwd)/test_lib.sh"

# shellcheck source=/dev/null
. "$ROOT/include/version-utils.sh"

check_lt() {
  local a=$1 b=$2 want=$3 label=$4
  if version_lt "$a" "$b"; then got=yes; else got=no; fi
  [ "$got" = "$want" ] && ok "$label" || ko "$label (version_lt $a $b -> $got, want $want)"
}

check_lt "8.5.3" "8.5.4" yes "version_lt detects a patch bump"
check_lt "8.5.3" "8.5.3" no "version_lt treats equal versions as not less"
check_lt "8.6.1" "8.5.14" no "version_lt does not invert a rollback"
check_lt "0.1.35rc3" "0.1.35rc4" yes "version_lt keeps raw sort -V behavior for rc tags"

check_class() {
  local a=$1 b=$2 want=$3 label=$4
  local got
  got=$(classify_update "$a" "$b")
  [ "$got" = "$want" ] && ok "$label" || ko "$label (got $got, want $want)"
}

check_class "8.5.3" "8.5.3" same "classify_update same"
check_class "8.5.3" "8.5.4" minor "classify_update patch/minor"
check_class "9.7.2" "10.0.0" major "classify_update major"
check_class "8.4.10" "8.6.1" minor "classify_update same first number stays minor"
check_class "9.7.2" "8.4.11" older "classify_update rollback is not major"
check_class "8.5.14" "8.5.3" older "classify_update downgrade is older"

check_rc() {
  local a=$1 b=$2 want=$3 label=$4
  if ver_lt_rc "$a" "$b"; then got=yes; else got=no; fi
  [ "$got" = "$want" ] && ok "$label" || ko "$label (ver_lt_rc $a $b -> $got, want $want)"
}

check_rc "0.10.32rc5" "0.10.32rc4" no "ver_lt_rc new rc is not older than old rc"
check_rc "0.10.32rc4" "0.10.32rc5" yes "ver_lt_rc rc4 is older than rc5"
check_rc "0.10.32rc5" "0.10.32" yes "ver_lt_rc rc is older than its stable release"
check_rc "0.10.32" "0.10.32rc5" no "ver_lt_rc stable is not older than its rc"
check_rc "0.1.35rc3" "0.1.36rc1" yes "ver_lt_rc compares base versions across rc tags"
check_rc "0.10.32" "0.10.32" no "ver_lt_rc equal versions are not less"

grep -q '^\. ./include/version-utils.sh' "$ROOT/update_versions.sh" \
  && ok "update_versions.sh sources the shared version helpers" \
  || ko "update_versions.sh no longer sources include/version-utils.sh"

check_rc "0.10.32" "0.10.32rc4" no "ver_lt_rc stable is not older than rc4 on same base (self-upgrade pin case)"
check_rc "0.10.32rc4" "0.10.32" yes "ver_lt_rc rc4 upgrades to stable 0.10.32"
core_block=$(sed -n '/# --- lua-resty-core ---/,/# --- lua-resty-lrucache ---/p' "$ROOT/update_versions.sh")
ngx_core_block=$(sed -n '/matched_core=/,/fi/p' "$ROOT/update_versions.sh" | head -n 6)
if ! printf '%s\n%s\n' "$core_block" "$ngx_core_block" | grep -q 'version_lt "\$.*core' \
   && printf '%s\n' "$core_block" | grep -q 'ver_lt_rc'; then
  ok "lua-resty-core comparisons in update_versions.sh use rc-aware ver_lt_rc"
else
  ko "lua-resty-core block still uses stable-only version_lt for rc-capable tags"
fi

test_summary "Version-utils tests" || exit 1
