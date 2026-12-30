#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for include/upgrade_script.sh (self-upgrade integrity).
# Run: tools/test_upgrade_script.sh (called by tools/test_offline.sh)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# shellcheck source=test_lib.sh
. "$(cd "$(dirname "$0")" && pwd)/test_lib.sh"

FAKE_BIN="$work/bin"
mkdir -p "$FAKE_BIN"

cat > "$FAKE_BIN/curl" <<'EOF'
#!/bin/bash
url=""; out=""; src_flag=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    --connect-timeout|-m) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
printf 'curl %s\n' "$url" >> "$FAKE_CALL_LOG"
case "$url" in
  *sha256sum.txt*)
    [ "${FAKE_SHA_FAIL:-0}" = 1 ] && exit 22
    [ -n "${FAKE_SHA_FILE:-}" ] && [ -f "${FAKE_SHA_FILE}" ] || exit 22
    cp "${FAKE_SHA_FILE}" "$out" ;;
  *md5sum.txt*)
    [ "${FAKE_MD5_FAIL:-0}" = 1 ] && exit 22
    [ -n "${FAKE_MD5_FILE:-}" ] && [ -f "${FAKE_MD5_FILE}" ] || exit 22
    cp "${FAKE_MD5_FILE}" "$out" ;;
  *) exit 22 ;;
esac
EOF

cat > "$FAKE_BIN/wget" <<'EOF'
#!/bin/bash
url=""; out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -O) out=$2; shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
printf 'wget %s\n' "$url" >> "$FAKE_CALL_LOG"
case "$url" in
  *releases/latest/download/lnmp.tar.gz*)
    [ "${FAKE_TARBALL_FAIL:-0}" = 1 ] && exit 1
    [ -n "${FAKE_TARBALL_FILE:-}" ] && [ -f "${FAKE_TARBALL_FILE}" ] || exit 1
    cp "${FAKE_TARBALL_FILE}" "$out" ;;
  *) exit 1 ;;
esac
EOF
cat > "$FAKE_BIN/cp" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_CP_LOG:-/dev/null}"
if [ -n "${FAKE_CP_FAIL_MATCH:-}" ] && [[ "$*" == *"${FAKE_CP_FAIL_MATCH}"* ]]; then
  exit 1
fi
exec /bin/cp "$@"
EOF
chmod +x "$FAKE_BIN/curl" "$FAKE_BIN/wget" "$FAKE_BIN/cp"

# Build a release-shaped archive (top-level 'lnmp/', like git archive --prefix).
make_release() {
  local out=$1 marker=$2
  rm -rf "$work/src"
  mkdir -p "$work/src/lnmp"
  printf '#!/bin/bash\n' > "$work/src/lnmp/install.sh"
  printf 'script_md5=\nscript_sha256=\n' > "$work/src/lnmp/options.conf"
  printf '%s\n' "$marker" > "$work/src/lnmp/released.txt"
  tar -czf "$out" -C "$work/src" lnmp
}

release_tgz="$work/release.tar.gz"
make_release "$release_tgz" "released-new"
rel_sha=$(sha256sum "$release_tgz" | awk '{print $1}')
rel_md5=$(md5sum "$release_tgz" | awk '{print $1}')
sha_manifest="$work/sha256sum.txt"
md5_manifest="$work/md5sum.txt"
printf '%s  lnmp.tar.gz\n' "$rel_sha" > "$sha_manifest"
printf '%s  lnmp.tar.gz\n' "$rel_md5" > "$md5_manifest"

make_site() {
  local dir=$1 marker=$2
  rm -rf "$dir"
  mkdir -p "$dir"
  printf 'keep me\n' > "$dir/existing.txt"
  printf "dbrootpwd='p&ss|word'\nscript_md5=oldmd5\nscript_sha256=oldsha\n" > "$dir/options.conf"
  [ -n "$marker" ] && printf '%s\n' "$marker" > "$dir/marker.txt"
}

run_upgrade() {
  local site=$1 log=$2
  (
    cd "$site" || exit 99
    export PATH="$FAKE_BIN:$PATH"
    export FAKE_CALL_LOG="$log"
    export FAKE_CP_LOG="$work/cp.log"
    : >> "$FAKE_CP_LOG"
    current_dir="$site"
    # upgrade.sh sources options.conf before calling Upgrade_Script
    # shellcheck disable=SC1091
    . "$site/options.conf"
    GITHUB_ACCELERATOR_URL=""
    CSUCCESS=""; CWARNING=""; CFAILURE=""; CEND=""
    php_install_dir="$site/no-php"
    svc_daemon_reload() { :; }
    php_supported_tags() { :; }
    # shellcheck source=/dev/null
    . "$ROOT/include/upgrade_script.sh"
    Upgrade_Script
  ) >"$work/last.out" 2>&1
}

echo "== self-upgrade verifies the release asset checksum before applying =="

# 1. Valid release archive: verifies SHA256, applies, records checksums.
site="$work/site-ok"; make_site "$site" ""
log="$work/ok.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz"
  run_upgrade "$site" "$log"
); then
  if [ -f "$site/released.txt" ] \
     && grep -qx "script_sha256=${rel_sha}" "$site/options.conf" \
     && grep -qx "script_md5=${rel_md5}" "$site/options.conf" \
     && grep -qx "dbrootpwd='p&ss|word'" "$site/options.conf" \
     && grep -q 'releases/latest/download/lnmp.tar.gz' "$log" \
     && ! grep -q 'archive/main.tar.gz' "$log"; then
    ok "valid release archive is verified and applied (settings preserved, checksums recorded)"
  else
    ko "valid release upgrade did not apply/verify correctly: $(tail -5 "$work/last.out" | tr '\n' ' ')"
  fi
else
  ko "valid release upgrade failed (rc=$?): $(tail -5 "$work/last.out" | tr '\n' ' ')"
fi

# 2. Tampered archive: refused before extraction/overlay, tree untouched.
site="$work/site-tamper"; make_site "$site" "original"
printf 'tampered content\n' > "$work/tampered.tar.gz"
log="$work/tamper.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$work/tampered.tar.gz"
  run_upgrade "$site" "$log"
); then
  ko "tampered release archive was accepted"
else
  if grep -qx 'original' "$site/marker.txt" \
     && [ ! -e "$site/released.txt" ] \
     && grep -qx 'script_sha256=oldsha' "$site/options.conf" \
     && grep -q 'mismatch' "$work/last.out"; then
    ok "tampered release archive is refused with the installed tree untouched"
  else
    ko "tampered archive path modified the installed tree or missed the mismatch error"
  fi
fi

# 3. Already up to date: matching SHA256 skips the download entirely.
site="$work/site-latest"; make_site "$site" ""
sed -i "s/^script_sha256=.*/script_sha256=${rel_sha}/" "$site/options.conf"
log="$work/latest.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" \
    FAKE_MD5_FILE="$md5_manifest" FAKE_TARBALL_FILE="$release_tgz"
  run_upgrade "$site" "$log"
); then
  if ! grep -q '^wget ' "$log" && ! [ -e "$site/released.txt" ]; then
    ok "an already-current script_sha256 skips the download"
  else
    ko "up-to-date check still downloaded the release archive"
  fi
else
  ko "up-to-date upgrade returned non-zero"
fi

# 4. Manifest unavailable: refuse to upgrade instead of applying unverified bytes.
site="$work/site-nomanifest"; make_site "$site" "original"
log="$work/nomanifest.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FAIL=1 FAKE_MD5_FAIL=1 FAKE_TARBALL_FILE="$release_tgz"
  run_upgrade "$site" "$log"
); then
  ko "upgrade proceeded without any checksum manifest"
else
  if ! grep -q '^wget ' "$log" \
     && grep -qx 'original' "$site/marker.txt" \
     && grep -q 'unverified' "$work/last.out"; then
    ok "missing manifests refuse the upgrade before downloading"
  else
    ko "missing-manifest path downloaded or modified files"
  fi
fi

# 5. Legacy md5-only manifest still verifies and records script_md5.
site="$work/site-md5"; make_site "$site" ""
sed -i "s/^script_sha256=.*/script_sha256=/" "$site/options.conf"
log="$work/md5.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FAIL=1 FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz"
  run_upgrade "$site" "$log"
); then
  if [ -f "$site/released.txt" ] \
     && grep -qx "script_md5=${rel_md5}" "$site/options.conf" \
     && grep -qx 'script_sha256=' "$site/options.conf"; then
    ok "legacy md5-only manifest verifies and records script_md5"
  else
    ko "md5-only upgrade did not record script_md5 correctly"
  fi
else
  ko "md5-only upgrade failed: $(tail -5 "$work/last.out" | tr '\n' ' ')"
fi

# 6. Copy failure during overlay rolls back newly copied files and keeps old pin.
site="$work/site-cpfail"; make_site "$site" "original"
printf 'old options\n' > "$site/old-only.txt"
log="$work/cpfail.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz" FAKE_CP_FAIL_MATCH="$site/released.txt"
  run_upgrade "$site" "$log"
); then
  ko "upgrade returned success when overlaying a release file failed"
else
  if grep -qx 'original' "$site/marker.txt" \
     && [ ! -e "$site/released.txt" ] \
     && [ ! -e "$site/install.sh" ] \
     && grep -qx "script_md5=oldmd5" "$site/options.conf" \
     && grep -qx "script_sha256=oldsha" "$site/options.conf" \
     && [ -f "$site/old-only.txt" ] \
     && grep -q 'rolled back' "$work/last.out"; then
    ok "overlay copy failure rolls back new files and keeps the old pin"
  else
    ko "overlay copy failure left mixed files or updated the pin: $(tail -4 "$work/last.out" | tr '\n' ' ')"
  fi
fi

test_summary "Self-upgrade tests" || exit 1
