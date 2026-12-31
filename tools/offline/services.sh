#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# PGP diagnostics (verify_pgp_signature) and svc_start liveness
# Extracted from the former monolithic tools/test_offline.sh; runs standalone
# and is executed by tools/test_offline.sh for CI.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_lib.sh"

echo "== check_download.sh PGP diagnostics (verify_pgp_signature) =="
# The install path now ships PGP keys in keys/ and imports them before
# checkDownload, so a gpg exit >= 2 (signer key not in keyring) is abnormal
# and must FAIL the component, not silently skip. On both failure paths the
# diagnostic lines gpg emits must reach the log - without them a friend's
# install dies with no explanation. The real verify_pgp_signature code path
# is driven offline with gpg stubbed; each stub emits the exact lines real
# gpg would for that outcome, keeping "tail -n 3" under test.
pgp_fix="$work/pgpfix"
mkdir -p "$pgp_fix/src"
printf 'payload\n' > "$pgp_fix/src/artifact.tar.gz"
: > "$pgp_fix/src/artifact.tar.gz.asc"
if command -v gpg >/dev/null 2>&1; then
  # The real function from the file under test
  . "$ROOT/include/check_download.sh" >/dev/null 2>&1
  # verify_pgp_signature no-ops unless VERIFY_CHECKSUM=yes - arm it for the
  # whole block, restore after.
  _pgp_verify_saved="${VERIFY_CHECKSUM-}"
  VERIFY_CHECKSUM=yes
  # Case 1: verified signature -> rc 0, no diagnostic emitted
  gpg(){ echo "gpg: Signature from LNMP PGP Fixture <pgpfix@test.invalid>"; echo "gpg: Good signature"; return 0; }
  out=$(cd "$pgp_fix/src" && verify_pgp_signature artifact.tar.gz "https://example.invalid/sig.asc" "pgpfix" 2>&1); rc=$?
  [ $rc -eq 0 ] && ok "good signature verifies (rc 0)" || ko "good signature failed: $out"
  # Case 2: BAD signature -> rc 1, gpg's diagnostic lines are shown
  gpg(){ echo "gpg: Signature made ..."; echo "gpg: Checking trust..."; echo "gpg: There is no assurance the signature is genuine"; return 1; }
  out=$(cd "$pgp_fix/src" && verify_pgp_signature artifact.tar.gz "https://example.invalid/sig.asc" "pgpfix" 2>&1); rc=$?
  [ $rc -ne 0 ] && ok "BAD signature fails the component" || ko "BAD signature accepted"
  case "$out" in *"There is no assurance"*) ok "BAD-signature failure shows gpg diagnostic" ;; *) ko "BAD-signature failure lost the gpg diagnostic: $out" ;; esac
  # Case 3: signer key not in keyring (gpg exit 2) -> rc 1, diagnostic shown
  gpg(){ echo "gpg: Can't check signature: No public key"; return 2; }
  out=$(cd "$pgp_fix/src" && verify_pgp_signature artifact.tar.gz "https://example.invalid/sig.asc" "pgpfix" 2>&1); rc=$?
  [ $rc -ne 0 ] && ok "unverifiable signature (gpg exit 2) fails, not skips" || ko "gpg exit 2 was skipped"
  case "$out" in *"No public key"*) ok "exit-2 failure shows gpg diagnostic (keyring gate is visible)" ;; *) ko "exit-2 failure lost the gpg diagnostic: $out" ;; esac
  VERIFY_CHECKSUM="${_pgp_verify_saved}"
  unset _pgp_verify_saved
  # Drop the stub so the pre-download PGP block below can use the real gpg
  # binary - a left-behind function would shadow /usr/bin/gpg and break it.
  unset -f gpg
else
  echo "  [SKIP] gpg unavailable, PGP diagnostics not exercised"
fi

echo "== svc_start liveness for Type=simple units =="
# The installer used to accept any unit whose `systemctl start` returned 0, but
# systemd reports a Type=simple unit as started the moment the process is forked
# -- so a service that died on the spot (missing .so, unusable config) was
# recorded as installed and the installer printed its success banner. Both
# php-fpm.service and the generated mysqld.service are Type=simple, and the
# latter sets Restart=on-failure, which parks a crashed unit in
# "activating/auto-restart" rather than "failed".
# systemd is stubbed here so the whole state table is covered deterministically
# in milliseconds; the container smoke job exercises the real thing.
sleep(){ :; }                       # the settle delay is not the logic under test
has_systemd(){ return 0; }
SVC_RC=0; IS_ACTIVE_RC=0; UNIT_TYPE=simple; UNIT_STATE=active; UNIT_SUB=running

_svc(){ return "${SVC_RC}"; }
systemctl(){
  case "$*" in
    "show -p Type --value "*)                printf '%s\n' "${UNIT_TYPE}" ;;
    "show -p ActiveState,SubState "*)        printf 'ActiveState=%s\nSubState=%s\n' "${UNIT_STATE}" "${UNIT_SUB}" ;;
    *"is-active"*)                           return "${IS_ACTIVE_RC}" ;;
    *)                                       return 0 ;;
  esac
}

UNIT_TYPE=simple;  svc_unit_is_simple probe && ok "Type=simple is gated for re-check"   || ko "simple not gated"
UNIT_TYPE='exec';  svc_unit_is_simple probe && ok "Type=exec is gated for re-check"     || ko "exec not gated"
UNIT_TYPE=notify;  svc_unit_is_simple probe && ko "notify wrongly gated"                || ok "notify is not gated"
UNIT_TYPE=forking; svc_unit_is_simple probe && ko "forking wrongly gated"               || ok "forking is not gated"
UNIT_TYPE="";      svc_unit_is_simple probe && ko "empty Type wrongly gated"            || ok "unknown Type is not gated"

# A Type=simple unit that stays up must still be accepted (a false failure here
# would abort every install).
UNIT_TYPE=simple; UNIT_STATE=active; UNIT_SUB=running; SVC_RC=0
svc_start probe >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "live Type=simple unit is accepted" || ko "live Type=simple unit rejected (rc=$rc)"

# ... one that died -> systemd leaves it failed -> must be rejected
UNIT_STATE=failed; UNIT_SUB=failed
svc_start probe >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "dead Type=simple unit is rejected" || ko "dead Type=simple unit accepted"

# ... one that is crash-looping under Restart= is parked in activating/auto-restart
UNIT_STATE=activating; UNIT_SUB=auto-restart
svc_start probe >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "unit queued for auto-restart is rejected" || ko "auto-restart unit accepted"

# ... but merely still activating (e.g. ExecStartPre) is not a death
UNIT_STATE=activating; UNIT_SUB=start
svc_start probe >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "still-activating unit is not treated as dead" || ko "activating unit rejected (rc=$rc)"

# Type=forking/notify: systemd validates those itself, so no re-check may run.
# The stubbed unit is dead, yet the old contract (trust the start status) holds.
UNIT_TYPE=forking; UNIT_STATE=inactive; UNIT_SUB=dead; SVC_RC=0
svc_start probe >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "forking unit keeps its old behaviour (no re-check)" || ko "forking unit got the Type=simple re-check"

# ... the pre-existing branch must survive: start timed out but process is alive
UNIT_TYPE=forking; UNIT_STATE=active; UNIT_SUB=running; SVC_RC=1; IS_ACTIVE_RC=0
svc_start probe >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "slow forking start that is really running still succeeds" || ko "running-but-timed-out service rejected (rc=$rc)"

# Without systemd the SysV `service` status is already meaningful -> skip re-check
has_systemd(){ return 1; }
UNIT_TYPE=simple; UNIT_STATE=failed; UNIT_SUB=failed; SVC_RC=0
svc_start probe >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "no systemd -> re-check is skipped" || ko "re-check ran without systemd"


offline_summary "PGP diagnostics (verify_pgp_signature) and svc_start liveness"
