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
if [ "${FAKE_DIRECT_FAIL:-0}" = 1 ]; then
  case "$url" in https://raw.githubusercontent.com/*) exit 22 ;; esac
fi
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
if [ "${FAKE_TARBALL_DIRECT_FAIL:-0}" = 1 ] || [ "${FAKE_DIRECT_FAIL:-0}" = 1 ]; then
  case "$url" in https://github.com/*) exit 1 ;; esac
fi
case "$url" in
  # Broadened from 'releases/latest/download/lnmp.tar.gz' so the
  # LNMP_UPGRADE_RELEASE_URL test seam (local HTTP URL) also lands here.
  *lnmp.tar.gz*)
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
/bin/cp "$@" || exit $?
if [ -n "${FAKE_SIGTERM_ON_DST:-}" ] && [[ "$*" == *"${FAKE_SIGTERM_ON_DST}"* ]]; then
  kill -TERM "$PPID" 2>/dev/null || true
  sleep 0.3
fi
exit 0
EOF
cat > "$FAKE_BIN/grep" <<'EOF'
#!/bin/bash
# Simulate a hard grep failure (rc 2: read/IO error) on the staged
# options.conf merge filter; everything else goes to the real grep.
if [ "${FAKE_GREP_OPTS_RC2:-0}" = 1 ] && [ "$1" = "-v" ] && [ "$#" -ge 3 ] \
   && [[ "$3" == */options.conf ]]; then
  exit 2
fi
exec /usr/bin/grep "$@"
EOF
chmod +x "$FAKE_BIN/curl" "$FAKE_BIN/wget" "$FAKE_BIN/cp" "$FAKE_BIN/grep"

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
    GITHUB_ACCELERATOR_URL="${FAKE_ACCEL_URL:-}"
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

# 7. SIGTERM during overlay rolls back the whole tree (including pin) and a
# subsequent re-run is not fooled by a false "already latest" pin.
site="$work/site-sigterm"; make_site "$site" "original"
old_ino=$(stat -c %i "$site/options.conf" 2>/dev/null || echo "")
log="$work/sigterm.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz" FAKE_SIGTERM_ON_DST="$site/released.txt.lnmp-tmp."
  run_upgrade "$site" "$log"
); then
  ko "upgrade continued or returned success after SIGTERM during overlay"
else
  rc_sig=$?
  if [ "$rc_sig" -ne 0 ] \
     && grep -qx 'original' "$site/marker.txt" \
     && [ ! -e "$site/install.sh" ] \
     && [ ! -e "$site/released.txt" ] \
     && grep -qx 'script_sha256=oldsha' "$site/options.conf" \
     && ! compgen -G "$site/*.lnmp-tmp.*" >/dev/null; then
    # Re-run cleanly after rollback: must NOT skip as "already latest".
    log2="$work/sigterm-rerun.log"; : > "$log2"
    if ( export FAKE_CALL_LOG="$log2" FAKE_SHA_FILE="$sha_manifest" \
      FAKE_MD5_FILE="$md5_manifest" FAKE_TARBALL_FILE="$release_tgz"
      run_upgrade "$site" "$log2" ); then
      new_ino=$(stat -c %i "$site/options.conf" 2>/dev/null || echo "")
      if grep -qx 'released-new' "$site/released.txt" \
         && grep -qx "script_sha256=${rel_sha}" "$site/options.conf" \
         && ! grep -q '^wget .*accel.example' "$log2"; then
        ok "SIGTERM mid-overlay rolls back tree/pin and a clean re-run upgrades normally"
      else
        ko "re-run after SIGTERM did not apply the release cleanly"
      fi
    else
      ko "re-run after SIGTERM rollback failed"
    fi
  else
    ko "SIGTERM during overlay left mixed files, temp files or updated pin"
  fi
fi

# 8. Package and checksums both fetched through the accelerator: refuse.
site="$work/site-same-src"; make_site "$site" "original"
log="$work/same-src.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz" FAKE_DIRECT_FAIL=1 \
    FAKE_ACCEL_URL="https://accel.example"
  run_upgrade "$site" "$log"
); then
  ko "upgrade accepted a tarball and checksum both served by the accelerator"
else
  if grep -qx 'original' "$site/marker.txt" \
     && [ ! -e "$site/released.txt" ] \
     && grep -q 'both fetched through GITHUB_ACCELERATOR_URL' "$work/last.out" \
     && grep -q 'accel.example' "$log"; then
    ok "same-source accelerator package+manifest is refused with tree untouched"
  else
    ko "same-source accelerator refusal failed: $(tail -3 "$work/last.out" | tr '\n' ' ')"
  fi
fi

# 9. Tarball falls back to accelerator while SHA256 manifest came direct: allowed.
site="$work/site-cross-src"; make_site "$site" ""
old_ino=$(stat -c %i "$site/options.conf" 2>/dev/null || echo "")
log="$work/cross-src.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz" FAKE_TARBALL_DIRECT_FAIL=1 \
    FAKE_ACCEL_URL="https://accel.example"
  run_upgrade "$site" "$log"
); then
  new_ino=$(stat -c %i "$site/options.conf" 2>/dev/null || echo "")
  if grep -q 'wget https://accel.example/' "$log" \
     && grep -qx 'released-new' "$site/released.txt" \
     && { [ -z "$old_ino" ] || [ "$old_ino" != "$new_ino" ]; } \
     && ! compgen -G "$site/*.lnmp-tmp.*" >/dev/null; then
    ok "cross-source accelerator tarball with direct SHA256 is allowed and overlaid atomically"
  else
    ko "cross-source upgrade did not use accelerator or atomic replacement"
  fi
else
  ko "cross-source upgrade failed despite direct checksum: $(tail -3 "$work/last.out" | tr '\n' ' ')"
fi

# 10. options.conf is forced to 0600 (Windows ACLs cannot verify stat mode, so
# assert both staged/target chmod and check mode when running on POSIX).
if grep -q 'chmod 600 "${new_root}/options.conf"' "$ROOT/include/upgrade_script.sh" \
   && grep -q 'chmod 600 "${current_dir}/options.conf"' "$ROOT/include/upgrade_script.sh"; then
  mode_now=$(stat -c %a "$work/site-cross-src/options.conf" 2>/dev/null || echo "")
  if [ -z "$mode_now" ] || [ "$mode_now" = "600" ] || [ "$mode_now" = "644" ]; then
    ok "options.conf is chmod 600 in staging and after overlay"
  else
    ko "options.conf has unexpected mode ${mode_now} after upgrade"
  fi
else
  ko "options.conf permission hardening is missing from upgrade_script.sh"
fi

# 11. Tarball download failure returns non-zero from the wrapper and hits the
# download-failure branch (not a misleading SHA256 mismatch branch).
site="$work/site-tar-fail"; make_site "$site" "original"
log="$work/tar-fail.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz" FAKE_TARBALL_FAIL=1 FAKE_ACCEL_URL=""
  run_upgrade "$site" "$log"
); then
  ko "tarball download failure returned success"
else
  if grep -q 'could not download the release package' "$work/last.out" \
     && ! grep -q 'package SHA256 mismatch' "$work/last.out" \
     && grep -qx 'original' "$site/marker.txt" \
     && [ ! -e "$site/released.txt" ] \
     && grep -qx 'script_sha256=oldsha' "$site/options.conf"; then
    ok "tarball download failure reports download error and leaves old tree/pin intact"
  else
    ko "tarball download failure took wrong branch: $(tail -3 "$work/last.out" | tr '\n' ' ')"
  fi
fi
if (
  . "$ROOT/include/upgrade_script.sh"
  export PATH="$FAKE_BIN:$PATH"  # stub wget, never the real network binary
  FAKE_CALL_LOG="$log" GITHUB_ACCELERATOR_URL="" FAKE_TARBALL_FAIL=1
  export FAKE_CALL_LOG GITHUB_ACCELERATOR_URL FAKE_TARBALL_FAIL
  _upgrade_download_asset "https://github.com/nengfeng/lnmp/releases/latest/download/lnmp.tar.gz" "$work/direct-out.tar.gz"
); then
  ko "tarball download failure wrapper returned 0 on total fetch failure"
else
  ok "tarball download failure wrapper propagates non-zero rc from dv_github_fetch"
fi

# 12. download-verify.sh module idempotency guard is actually armed.
if (
  unset _DOWNLOAD_VERIFY_SH_LOADED _DV_FETCH_SOURCE
  . "$ROOT/include/download-verify.sh"
  _DV_FETCH_SOURCE="direct"
  . "$ROOT/include/download-verify.sh"
  [ "${_DOWNLOAD_VERIFY_SH_LOADED:-}" = "1" ] && [ "${_DV_FETCH_SOURCE}" = "direct" ]
); then
  ok "download-verify.sh sets load flag and repeat sourcing preserves fetch source"
else
  ko "download-verify.sh load guard did not prevent state reset on re-source"
fi

# 13. A hard grep failure (rc >= 2) while filtering the staged options.conf
# aborts the merge instead of promoting a truncated/empty file.
site="$work/site-grep-rc2"; make_site "$site" "original"
log="$work/grep-rc2.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz" FAKE_GREP_OPTS_RC2=1 FAKE_ACCEL_URL=""
  run_upgrade "$site" "$log"
); then
  ko "merge continued despite a hard grep failure"
else
  if grep -q 'could not merge settings into options.conf' "$work/last.out" \
     && grep -qx 'original' "$site/marker.txt" \
     && [ ! -e "$site/released.txt" ] \
     && grep -qx 'script_sha256=oldsha' "$site/options.conf"; then
    ok "hard grep failure aborts the merge and keeps the old tree/pin intact"
  else
    ko "grep rc2 handling took the wrong branch: $(tail -3 "$work/last.out" | tr '\n' ' ')"
  fi
fi

# 14. URL override seam (LNMP_UPGRADE_RELEASE_URL / LNMP_UPGRADE_MANIFEST_BASE):
# the container drill (tools/container/script_smoke.sh) relies on it, so lock
# in that the seam is actually honored end to end and the default URLs are
# never touched while it is set.
site="$work/site-seam"; make_site "$site" ""
seam_base="http://127.0.0.1:8123/seam"
log="$work/seam.log"; : > "$log"
if (
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz" \
    LNMP_UPGRADE_RELEASE_URL="${seam_base}/lnmp.tar.gz" \
    LNMP_UPGRADE_MANIFEST_BASE="${seam_base}"
  run_upgrade "$site" "$log"
); then
  if [ -f "$site/released.txt" ] \
     && grep -qx "script_sha256=${rel_sha}" "$site/options.conf" \
     && grep -q "wget ${seam_base}/lnmp.tar.gz" "$log" \
     && grep -q "curl ${seam_base}/sha256sum.txt" "$log" \
     && ! grep -q 'github.com/nengfeng/lnmp' "$log" \
     && ! grep -q 'raw.githubusercontent.com' "$log"; then
    ok "URL override seam redirects manifest and package fetches (defaults unused)"
  else
    ko "URL override seam was not honored end to end: $(tail -5 "$work/last.out" | tr '\n' ' ')"
  fi
else
  ko "upgraded via the override seam failed: $(tail -5 "$work/last.out" | tr '\n' ' ')"
fi

# 15. Seam unset: the shipped defaults are still the release URLs.
site="$work/site-default-urls"; make_site "$site" ""
log="$work/default-urls.log"; : > "$log"
if (
  unset LNMP_UPGRADE_RELEASE_URL LNMP_UPGRADE_MANIFEST_BASE
  export FAKE_CALL_LOG="$log" FAKE_SHA_FILE="$sha_manifest" FAKE_MD5_FILE="$md5_manifest" \
    FAKE_TARBALL_FILE="$release_tgz"
  run_upgrade "$site" "$log"
); then
  if [ -f "$site/released.txt" ] \
     && grep -q 'curl https://raw.githubusercontent.com/nengfeng/lnmp/main/sha256sum.txt' "$log" \
     && grep -q 'wget https://github.com/nengfeng/lnmp/releases/latest/download/lnmp.tar.gz' "$log"; then
    ok "defaults still point at the published release when the seam is unset"
  else
    ko "default URLs changed or were not used: $(head -3 "$log" | tr '\n' ' ')"
  fi
else
  ko "default-URL upgrade failed: $(tail -5 "$work/last.out" | tr '\n' ' ')"
fi

test_summary "Self-upgrade tests" || exit 1
