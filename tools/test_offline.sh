#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Offline logic tests for the LNMP installer. No network, no real build.
# Orchestrator only: each domain lives in its own tools/offline/*.sh suite
# (stub environment shared via tools/offline/_lib.sh), so any suite can also
# be run directly for fast local feedback. CI runs this aggregate.
# Run: tools/test_offline.sh   (exits non-zero if any suite fails)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
rc=0

# Domain suites, in the historical order of the former monolith. The db suite
# delegates to tools/test_db_install.sh + tools/test_db_upgrade.sh, the web
# suite to tools/test_vhost.sh / test_web_build.sh / test_verynginx.sh, the
# download suite to tools/test_download_core.sh, and the meta suite to
# tools/test_hardening.sh / test_prepare_release.sh / test_upgrade_script.sh /
# test_cacert_update.sh / test_update_checksums.sh / test_options.sh /
# test_version_utils.sh / test_restore.sh.
for suite in download deps services php db web meta; do
  echo "== offline suite: ${suite} =="
  if bash "$ROOT/tools/offline/${suite}.sh"; then
    :
  else
    rc=1
  fi
done

echo ""
[ "$rc" -eq 0 ] && { echo "ALL OFFLINE SUITES PASS"; exit 0; } || { echo "OFFLINE SUITE FAILURES"; exit 1; }
