#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Shared helpers for offline test scripts (tools/test_*.sh).
#
# Usage from a test script:
#   . "$(cd "$(dirname "$0")" && pwd)/test_lib.sh"
#   ok "..." / ko "..."
#   test_summary "Suite name" || exit 1

TEST_PASS=0
TEST_FAIL=0

ok() {
  echo "  [PASS] $1"
  TEST_PASS=$((TEST_PASS + 1))
}

ko() {
  echo "  [FAIL] $1"
  TEST_FAIL=$((TEST_FAIL + 1))
}

test_summary() {
  local name=${1:-Tests}
  echo ""
  echo "${name}: ${TEST_PASS} passed, ${TEST_FAIL} failed"
  [ "${TEST_FAIL}" -eq 0 ]
}
