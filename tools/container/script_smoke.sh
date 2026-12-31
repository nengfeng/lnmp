#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
#
# Script-layer drill: exercises `upgrade.sh --script` end to end against a
# local HTTP server -- the one upgrade chain upgrade_smoke.sh never touches.
# All the self-upgrade logic (fetch -> checksum verify -> options.conf merge
# -> atomic overlay) previously only had fake-curl offline proof; this runs
# the REAL fetchers (curl/wget) and the REAL overlay against real bytes.
#
# Runs INSIDE a plain container (no systemd needed: the --script path starts
# no services), repo mounted at /work (the working directory). The package,
# manifests and a tampered twin are pre-built on the runner and served over
# localhost; the container reaches the runner's server through --network
# host, which is why the default base URL is 127.0.0.1:8123.
#
# Positive case: package = pristine release tree + one marker file; the
# "installed" site = the same tree with an old checksum pin and a
# dbrootpwd containing +|& (the historical "upgrade.sh refused to start"
# trigger). After the drill the marker must exist, the pin must match the
# package, the special password must have survived the merge, and
# options.conf must be 0600.
#
# Negative case: same manifests, tampered tarball bytes. The upgrade must
# refuse with the site completely untouched (no marker, old pin intact).
#
# Exit status: 0 only if every assertion passes.

set -uo pipefail

if [ "$(id -u)" != "0" ]; then
  echo "script-drift must run as root inside the container" >&2
  exit 1
fi

for f in /work/upgrade.sh /work/tools/container/script_smoke.sh /work/stage/lnmp/options.conf; do
  if [ ! -f "$f" ]; then
    echo "script-drift must run from /work with the runner-built tree in stage/ ($f missing)" >&2
    exit 1
  fi
done

BASE="${SCRIPT_SMOKE_URL_BASE:-http://127.0.0.1:8123}"
WORK=/work
DRIFT_DIR=/opt/script-drift

FAILED=0
PASS=0
stage() { printf '\n=== %s ===\n' "$*"; }
ok() { printf '  PASS  %s\n' "$*"; PASS=$((PASS + 1)); }
bad() {
  printf '  FAIL  %s\n' "$*"
  FAILED=$((FAILED + 1))
}

# Read one value out of options.conf without sourcing it (same rationale as
# smoke.sh: keep this script's global namespace independent of the install's).
opt() { sed -n "s/^$1=//p" "$2" | tail -n 1; }

# Build an "installed" site: pristine release tree + user settings that the
# upgrade must preserve. Old pins use valid-format digests that cannot match
# the package, so the upgrade takes the download path (never "already latest").
make_site() {
  local site=$1
  rm -rf "${site}"
  mkdir -p "${site}"
  cp -a /work/stage/lnmp/. "${site}/"
  # The runner adds the package-only marker to stage/lnmp before packing it;
  # remove it from the "installed" site so its presence can prove an overlay.
  rm -f "${site}/upgrade_marker.txt"
  sed -i "s@^dbrootpwd=.*@dbrootpwd='p\&ss|word'@" "${site}/options.conf"
  sed -i "s@^script_md5=.*@script_md5=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa@" "${site}/options.conf"
  sed -i "s@^script_sha256=.*@script_sha256=$(printf 'b%.0s' $(seq 64))@" "${site}/options.conf"
}

pkg_sha=$(awk '$2 == "lnmp.tar.gz" { print $1 }' /work/pkg/ok/sha256sum.txt)
pkg_md5=$(awk '$2 == "lnmp.tar.gz" { print $1 }' /work/pkg/ok/md5sum.txt)
if [ -z "${pkg_sha}" ] || [ -z "${pkg_md5}" ]; then
  echo "runner-built manifests are empty; aborting" >&2
  exit 1
fi

mkdir -p "${DRIFT_DIR}"

# ----------------------------------------------------------- 1/2 positive run
stage "1/2 upgrade.sh --script with a verified local package"
site_ok="${DRIFT_DIR}/site-ok"
make_site "${site_ok}"
cd "${site_ok}" || exit 1
# Run the site's OWN upgrade.sh: upgrade.sh derives current_dir from $0,
# so invoking ${WORK}/upgrade.sh would overlay the checkout at /work instead
# of the installed site under /opt/script-drift.
env \
  LNMP_UPGRADE_RELEASE_URL="${BASE}/ok/lnmp.tar.gz" \
  LNMP_UPGRADE_MANIFEST_BASE="${BASE}/ok" \
  bash ./upgrade.sh --script > "${WORK}/script-drift-ok.log" 2>&1
rc=$?
if [ "${rc}" -eq 0 ]; then
  ok "upgrade.sh --script exited 0"
else
  bad "upgrade.sh --script exited ${rc}"
  tail -n 30 "${WORK}/script-drift-ok.log"
fi

if [ -f "${site_ok}/upgrade_marker.txt" ] \
   && [ "$(cat "${site_ok}/upgrade_marker.txt" 2>/dev/null)" = "script-smoke-package" ]; then
  ok "package-only marker file was overlaid into the installed tree"
else
  bad "overlay did not apply the package tree (marker missing)"
fi

if [ "$(opt script_sha256 "${site_ok}/options.conf")" = "${pkg_sha}" ] \
   && [ "$(opt script_md5 "${site_ok}/options.conf")" = "${pkg_md5}" ]; then
  ok "options.conf records the package checksum pins"
else
  bad "checksum pins were not recorded: script_sha256=$(opt script_sha256 "${site_ok}/options.conf")"
fi

if grep -Fqx "dbrootpwd='p&ss|word'" "${site_ok}/options.conf"; then
  ok "dbrootpwd with +|& survived the options.conf merge verbatim"
else
  bad "special-character dbrootpwd was corrupted or dropped by the merge"
fi

mode_now=$(stat -c %a "${site_ok}/options.conf" 2>/dev/null || echo "")
if [ "${mode_now}" = "600" ]; then
  ok "options.conf is 0600 after the upgrade"
else
  bad "options.conf mode is ${mode_now:-<none>}, expected 600"
fi

[ -f "${site_ok}/install.sh" ] && ok "installed tree still holds install.sh" \
  || bad "install.sh vanished from the installed tree"

# ----------------------------------------------------------- 2/2 negative run
stage "2/2 tampered package under matching manifests is refused"
site_bad="${DRIFT_DIR}/site-bad"
make_site "${site_bad}"
cd "${site_bad}" || exit 1
env \
  LNMP_UPGRADE_RELEASE_URL="${BASE}/bad/lnmp.tar.gz" \
  LNMP_UPGRADE_MANIFEST_BASE="${BASE}/bad" \
  bash ./upgrade.sh --script > "${WORK}/script-drift-bad.log" 2>&1
rc=$?
if [ "${rc}" -ne 0 ]; then
  ok "upgrade.sh --script refused the tampered package (exit ${rc})"
else
  bad "upgrade.sh --script ACCEPTED a package whose bytes did not match the manifest"
fi

if grep -q 'mismatch' "${WORK}/script-drift-bad.log"; then
  ok "refusal reports a checksum mismatch"
else
  bad "refusal log does not mention a mismatch: $(tail -n 3 "${WORK}/script-drift-bad.log" | tr '\n' ' ')"
fi

if [ ! -e "${site_bad}/upgrade_marker.txt" ] \
   && [ "$(opt script_sha256 "${site_bad}/options.conf")" = "$(printf 'b%.0s' $(seq 64))" ] \
   && grep -Fqx "dbrootpwd='p&ss|word'" "${site_bad}/options.conf"; then
  ok "the installed tree is untouched after the refusal"
else
  bad "the refused upgrade modified the installed tree"
fi

if ! ls "${site_bad}"/*.lnmp-tmp.* >/dev/null 2>&1; then
  ok "no leftover temp files after the refusal"
else
  bad "leftover .lnmp-tmp.* files after the refusal"
fi

# ----------------------------------------------------------------------- done
echo
if [ "${FAILED}" -eq 0 ]; then
  echo "=== SCRIPT DRIFT OK: ${PASS} assertion(s) passed ==="
  exit 0
fi
echo "=== SCRIPT DRIFT FAILED: ${FAILED} assertion(s) ==="
exit 1
