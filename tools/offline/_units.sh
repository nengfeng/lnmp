#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Source the web/php/db units under test from the repo root (their own
# relative `. include/...` lines only resolve there), then restore the stub
# hard-exitters exactly as the download/common sourcing in _lib.sh does.
# Used by the deps/web/php/db suites.
pushd "$ROOT" > /dev/null || exit 97
. ./include/db-common.sh
. ./include/php-common.sh
. ./include/upgrade_web.sh     # re-pulls include/common.sh
. ./include/upgrade_php.sh
. ./include/upgrade_db.sh      # re-pulls include/db-common.sh
popd > /dev/null
die_hard(){ echo "STUB die_hard: $*" >&2; exit 43; }
fail_msg(){ echo "STUB fail_msg: $*" >&2; }
