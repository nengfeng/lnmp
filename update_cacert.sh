#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Refresh the bundled CA bundle (src/cacert.pem) from curl.se.
#
# curl.se publishes the bundle together with cacert.pem.sha256. This script
# downloads the checksum first, verifies the downloaded bundle against it
# before replacing src/cacert.pem, and records the bundle's Mozilla date in
# versions.txt (cacert_updated=). version-drift.yml runs it with --apply, so
# upstream CA updates arrive as a reviewed PR instead of waiting for someone
# to notice. Dry-run by default.
#
# Usage:
#   ./update_cacert.sh            # check, report drift, write nothing
#   ./update_cacert.sh --apply    # download, verify and replace src/cacert.pem

set -u

current_dir=$(dirname "$(readlink -f "$0")")
cd "${current_dir}" || exit 1

CACERT_FILE="${CACERT_FILE:-src/cacert.pem}"
VERSIONS_FILE="${VERSIONS_FILE:-versions.txt}"
CACERT_URL="${CACERT_URL:-https://curl.se/ca/cacert.pem}"
CACERT_SHA_URL="${CACERT_SHA_URL:-https://curl.se/ca/cacert.pem.sha256}"

apply_changes="n"
case "${1:-}" in
  --apply) apply_changes="y" ;;
  ""|--check) ;;
  -h|--help)
    echo "Usage: $0 [--apply]"
    exit 0
    ;;
  *)
    echo "Unknown argument: $1" >&2
    echo "Usage: $0 [--apply]" >&2
    exit 2
    ;;
esac

# Fetch a URL to a file. curl is preferred (the installer depends on it);
# wget is a fallback for minimal environments.
fetch() {
  local url=$1 out=$2
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --connect-timeout 10 --max-time 120 -o "${out}" "${url}" 2>/dev/null \
      && [ -s "${out}" ]
    return $?
  fi
  if command -v wget >/dev/null 2>&1; then
    wget -q -T 30 -t 3 -O "${out}" "${url}" 2>/dev/null && [ -s "${out}" ]
    return $?
  fi
  return 1
}

work=$(mktemp -d) || {
  echo "ERROR: could not create a temporary directory" >&2
  exit 1
}
trap 'rm -rf "${work}"' EXIT

if ! fetch "${CACERT_SHA_URL}" "${work}/cacert.sha256"; then
  echo "ERROR: cannot fetch ${CACERT_SHA_URL}" >&2
  exit 1
fi
remote_sha=$(awk '$2 == "cacert.pem" || $2 == "*cacert.pem" { print $1; exit }' "${work}/cacert.sha256" | tr -d '\r')
remote_sha=${remote_sha,,}
if [[ ! "${remote_sha}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "ERROR: invalid sha256 manifest from ${CACERT_SHA_URL}" >&2
  exit 1
fi

local_sha=""
if [ -s "${CACERT_FILE}" ]; then
  local_sha=$(sha256sum "${CACERT_FILE}" | awk '{print $1}')
fi

if [ "${local_sha}" = "${remote_sha}" ]; then
  echo "CA bundle is up to date (${CACERT_FILE} sha256 ${remote_sha})."
  exit 0
fi

echo "CA bundle update available: ${local_sha:-missing} -> ${remote_sha}"
if [ "${apply_changes}" != "y" ]; then
  echo "Run '$0 --apply' to download, verify and replace ${CACERT_FILE}."
  exit 0
fi

if ! fetch "${CACERT_URL}" "${work}/cacert.pem"; then
  echo "ERROR: cannot download ${CACERT_URL}" >&2
  exit 1
fi
actual_sha=$(sha256sum "${work}/cacert.pem" | awk '{print $1}')
if [ "${actual_sha}" != "${remote_sha}" ]; then
  echo "ERROR: downloaded CA bundle failed SHA256 verification (expected ${remote_sha}, got ${actual_sha})" >&2
  exit 1
fi
cert_count=$(grep -c '^-----BEGIN CERTIFICATE-----' "${work}/cacert.pem" || true)
if ! grep -q 'Bundle of CA Root Certificates' "${work}/cacert.pem" \
   || [ "${cert_count:-0}" -lt 50 ]; then
  echo "ERROR: downloaded file does not look like a CA bundle (${cert_count:-0} certificates)" >&2
  exit 1
fi

remote_date=$(sed -n 's/^## Certificate data from Mozilla as of: \(.*\)$/\1/p' "${work}/cacert.pem" | head -n 1 | tr -d '\r')
remote_date_iso=""
if [ -n "${remote_date}" ]; then
  remote_date_iso=$(date -u -d "${remote_date}" +%Y-%m-%d 2>/dev/null || true)
fi

mkdir -p "$(dirname "${CACERT_FILE}")" || {
  echo "ERROR: cannot create directory for ${CACERT_FILE}" >&2
  exit 1
}
tmp_dest="${CACERT_FILE}.tmp.$$"
if ! cp "${work}/cacert.pem" "${tmp_dest}" || ! mv "${tmp_dest}" "${CACERT_FILE}"; then
  rm -f "${tmp_dest}"
  echo "ERROR: failed to replace ${CACERT_FILE}" >&2
  exit 1
fi

if [ -n "${remote_date_iso}" ] && [ -f "${VERSIONS_FILE}" ]; then
  if grep -q '^cacert_updated=' "${VERSIONS_FILE}"; then
    sed -i "s/^cacert_updated=.*/cacert_updated=${remote_date_iso}/" "${VERSIONS_FILE}"
  else
    printf '\n# CA bundle date (Mozilla)\ncacert_updated=%s\n' "${remote_date_iso}" >> "${VERSIONS_FILE}"
  fi
fi

echo "Updated ${CACERT_FILE} to Mozilla ${remote_date_iso:-bundle} (sha256 ${actual_sha})."
exit 0
