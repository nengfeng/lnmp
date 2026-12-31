#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for update_cacert.sh and upgrade.sh's Upgrade_Cacert.
# Run: tools/test_cacert_update.sh (called by tools/test_offline.sh)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# shellcheck source=test_lib.sh
. "$(cd "$(dirname "$0")" && pwd)/test_lib.sh"

FAKE_BIN="$work/bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/curl" <<'EOF'
#!/bin/bash
url=""; out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    --retry|--connect-timeout|--max-time|-T) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
printf 'curl %s\n' "$url" >> "$FAKE_CACERT_LOG"
case "$url" in
  *cacert.pem.sha256)
    [ "${FAKE_SHA_FAIL:-0}" = 1 ] && exit 22
    [ -n "${FAKE_SHA_MANIFEST:-}" ] && [ -f "${FAKE_SHA_MANIFEST}" ] || exit 22
    cp "${FAKE_SHA_MANIFEST}" "$out"
    ;;
  *cacert.pem)
    [ "${FAKE_CACERT_FAIL:-0}" = 1 ] && exit 22
    [ -n "${FAKE_CACERT_BODY:-}" ] && [ -f "${FAKE_CACERT_BODY}" ] || exit 22
    cp "${FAKE_CACERT_BODY}" "$out"
    ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$FAKE_BIN/curl"

# Build a fixture bundle that passes the structural checks.
bundle="$work/new-cacert.pem"
{
  printf '##\n## Bundle of CA Root Certificates\n##\n'
  printf '## Certificate data from Mozilla as of: Thu Dec  3 04:12:02 2026 GMT\n##\n'
  i=0
  while [ "$i" -lt 60 ]; do
    printf -- '-----BEGIN CERTIFICATE-----\nMIIB%s\n-----END CERTIFICATE-----\n' "$i"
    i=$((i + 1))
  done
} > "$bundle"
new_sha=$(sha256sum "$bundle" | awk '{print $1}')
sha_manifest="$work/cacert.pem.sha256"
printf '%s  cacert.pem\n' "$new_sha" > "$sha_manifest"
tampered="$work/tampered-cacert.pem"
printf 'not a bundle\n' > "$tampered"

make_site() {
  local dir=$1
  rm -rf "$dir"
  mkdir -p "$dir/src" "$dir/include"
  cp "$ROOT/update_cacert.sh" "$dir/update_cacert.sh"
  # update_cacert.sh sources the shared fetch/verify primitives from include/.
  cp "$ROOT/include/download-verify.sh" "$dir/include/download-verify.sh"
  printf 'old bundle\n' > "$dir/src/cacert.pem"
  printf 'curl_ver=8.24.0\ncacert_updated=2026-10-20\n' > "$dir/versions.txt"
}

run_update() {
  local site=$1 log=$2
  shift 2
  (
    cd "$site" || exit 99
    export PATH="$FAKE_BIN:$PATH"
    export FAKE_CACERT_LOG="$log"
    export FAKE_SHA_MANIFEST="$sha_manifest"
    export FAKE_CACERT_BODY="${FAKE_CACERT_BODY_OVERRIDE:-$bundle}"
    bash ./update_cacert.sh "$@"
  ) >"$work/out.txt" 2>&1
}

echo "== update_cacert.sh verifies the curl.se sha256 manifest =="

# 1. Dry-run reports drift without touching files.
site="$work/site-dry"; make_site "$site"
log="$work/dry.log"; : > "$log"
if run_update "$site" "$log" && grep -qx 'old bundle' "$site/src/cacert.pem" \
  && grep -q 'update available' "$work/out.txt"; then
  ok "dry-run reports an available CA bundle update without writing"
else
  ko "dry-run did not report drift correctly: $(tail -3 "$work/out.txt" | tr '\n' ' ')"
fi

# 2. --apply verifies and replaces the bundle, recording the Mozilla date.
site="$work/site-apply"; make_site "$site"
log="$work/apply.log"; : > "$log"
if run_update "$site" "$log" --apply \
  && cmp -s "$site/src/cacert.pem" "$bundle" \
  && grep -qx 'cacert_updated=2026-12-03' "$site/versions.txt" \
  && grep -q 'cacert.pem.sha256' "$log"; then
  ok "--apply verifies the download against cacert.pem.sha256 and replaces src/cacert.pem"
else
  ko "--apply did not update/verify correctly: $(tail -3 "$work/out.txt" | tr '\n' ' ')"
fi

# 3. Tampered bundle is rejected and leaves the old file in place.
site="$work/site-tamper"; make_site "$site"
log="$work/tamper.log"; : > "$log"
if FAKE_CACERT_BODY_OVERRIDE="$tampered" run_update "$site" "$log" --apply; then
  ko "update_cacert.sh accepted a bundle whose sha256 did not match"
else
  if grep -qx 'old bundle' "$site/src/cacert.pem" \
     && grep -qx 'cacert_updated=2026-10-20' "$site/versions.txt" \
     && grep -q 'failed SHA256 verification' "$work/out.txt"; then
    ok "a bundle that fails SHA256 verification is rejected with the old file intact"
  else
    ko "tampered bundle path modified local files or missed the checksum error"
  fi
fi

# 4. Already up to date: matching sha256 reports up-to-date without downloading the bundle.
site="$work/site-latest"; make_site "$site"
cp "$bundle" "$site/src/cacert.pem"
log="$work/latest.log"; : > "$log"
if run_update "$site" "$log" --apply \
  && grep -q 'up to date' "$work/out.txt" \
  && ! grep -q 'curl https://curl.se/ca/cacert.pem$' "$log"; then
  ok "an up-to-date bundle skips the bundle download"
else
  ko "up-to-date check did not behave correctly: $(tail -3 "$work/out.txt" | tr '\n' ' ')"
fi

# 5. Manifest unavailable: fail instead of guessing.
site="$work/site-nosha"; make_site "$site"
log="$work/nosha.log"; : > "$log"
if (
  cd "$site" || exit 99
  export PATH="$FAKE_BIN:$PATH" FAKE_CACERT_LOG="$log" FAKE_SHA_FAIL=1
  bash ./update_cacert.sh --apply
) >"$work/out.txt" 2>&1; then
  ko "update_cacert.sh succeeded without fetching the checksum manifest"
else
  ok "missing checksum manifest fails the update"
fi

echo "== upgrade.sh Upgrade_Cacert verifies and reports failures =="
# Upgrade_Cacert now uses the shared fetch/verify primitives; production
# upgrade.sh sources them before calling the function, so mirror that here.
# shellcheck source=/dev/null
. "$ROOT/include/download-verify.sh"
eval "$(awk '/^Upgrade_Cacert\(\) \{/{p=1} p{print} p&&/^\}/{exit}' "$ROOT/upgrade.sh")"

run_upgrade_cacert() {
  local site=$1 log=$2
  (
    export PATH="$FAKE_BIN:$PATH"
    export FAKE_CACERT_LOG="$log"
    export FAKE_SHA_MANIFEST="$sha_manifest"
    export FAKE_CACERT_BODY="${FAKE_CACERT_BODY_OVERRIDE:-$bundle}"
    current_dir="$site"
    openssl_install_dir="$site/openssl"
    CMSG=""; CSUCCESS=""; CFAILURE=""; CEND=""
    Upgrade_Cacert
  ) >"$work/out.txt" 2>&1
}

# 6. Valid bundle updates src/cacert.pem and the OpenSSL cert.pem copy.
site="$work/site-up"; make_site "$site"; mkdir -p "$site/openssl"
log="$work/up.log"; : > "$log"
if run_upgrade_cacert "$site" "$log" \
  && cmp -s "$site/src/cacert.pem" "$bundle" \
  && cmp -s "$site/openssl/cert.pem" "$bundle"; then
  ok "Upgrade_Cacert verifies the bundle and updates src/OpenSSL copies"
else
  ko "Upgrade_Cacert failed on a valid bundle: $(tail -3 "$work/out.txt" | tr '\n' ' ')"
fi

# 7. Mismatching bundle fails and returns non-zero, keeping the old file.
site="$work/site-up-bad"; make_site "$site"; mkdir -p "$site/openssl"
log="$work/upbad.log"; : > "$log"
if FAKE_CACERT_BODY_OVERRIDE="$tampered" run_upgrade_cacert "$site" "$log"; then
  ko "Upgrade_Cacert returned success for a mismatching bundle"
else
  if grep -qx 'old bundle' "$site/src/cacert.pem" \
     && [ ! -e "$site/openssl/cert.pem" ] \
     && grep -q 'SHA256 verification' "$work/out.txt"; then
    ok "Upgrade_Cacert rejects a mismatching bundle with non-zero status"
  else
    ko "Upgrade_Cacert failure path modified files or missed the checksum error"
  fi
fi

test_summary "CA bundle update tests" || exit 1
