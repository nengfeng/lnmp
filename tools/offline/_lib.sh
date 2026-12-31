#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Shared stub environment for the tools/offline/*.sh suites.
#
# Extracted from the former monolithic tools/test_offline.sh so each suite can
# run standalone (fast local feedback) while tools/test_offline.sh runs them
# all for CI. No network, no real build: the external commands are stubbed and
# the shell LOGIC is asserted. Source this file first in every suite.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

# ---- stubs / fixtures ----
current_dir="$work"
mkdir -p "$current_dir/src"
: > "$current_dir/download.log"
WGET_LOG="$work/wget.log"
CMSG=""; CEND=""; CWARNING=""; CSUCCESS=""; CFAILURE=""; CERROR=""; CYELLOW=""; CGREEN=""
# wget stub: record the call to a FILE (it runs in a pipeline subshell, so a
# global counter would be lost) and write a valid gzip to the -O target.
# WGET_FAIL_PAT makes any call whose arguments contain that text fail with
# wget's HTTP-error code (8), which is how an unavailable mirror behaves.
WGET_FAIL_PAT=""
wget(){ local args="$*"; echo "$args" >> "$WGET_LOG"; local out=""; while [ $# -gt 0 ]; do case "$1" in -O) out="$2";; esac; shift; done; if [ -n "${WGET_FAIL_PAT}" ]; then case "$args" in *"${WGET_FAIL_PAT}"*) return 8;; esac; fi; [ -n "$out" ] && printf 'x' | gzip > "$out"; return 0; }
wget_calls(){ [ -f "$WGET_LOG" ] && wc -l < "$WGET_LOG" || echo 0; }
die_hard(){ echo "STUB die_hard: $*" >&2; exit 43; }
fail_msg(){ echo "STUB fail_msg: $*" >&2; }

# source the units under test, then re-stub the hard exitters
. "$ROOT/include/download.sh"
. "$ROOT/include/common.sh"
. "$ROOT/include/web-common.sh"
. "$ROOT/include/check_sw.sh"
die_hard(){ echo "STUB die_hard: $*" >&2; exit 43; }
fail_msg(){ echo "STUB fail_msg: $*" >&2; }

cd "$current_dir/src"

# Sourced from $ROOT because upgrade_web.sh and upgrade_db.sh carry their own
# RELATIVE `. include/...` lines, which only resolve when cwd is the repo root.
# Suites covering web/php/db units source tools/offline/_units.sh.
_unit_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_units.sh"

# Print the suite summary and exit non-zero on any failure.
offline_summary(){
  local label=$1
  echo ""
  echo "${label}: $PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ] && { echo "ALL PASS"; exit 0; } || { echo "FAILURES"; exit 1; }
}
