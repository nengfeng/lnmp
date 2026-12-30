#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for update_checksums.sh failure handling.
# Run: tools/test_update_checksums.sh (called by tools/test_offline.sh)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

FAKE_BIN="$work/bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/curl" <<'EOF'
#!/bin/bash
url=""; out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    --connect-timeout|-m) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
printf 'curl %s\n' "$url" >> "${FAKE_CURL_LOG:-/dev/null}"
if [ -n "${FAKE_FAIL_MATCH:-}" ] && [[ "$url" == *"${FAKE_FAIL_MATCH}"* ]]; then
  exit 22
fi
case "$url" in
  *.sha256)
    base=${url##*/}
    name=${base%.sha256}
    printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  %s\n' "$name" > "$out"
    ;;
  *)
    printf 'archive %s\n' "$url" | gzip -c > "$out"
    ;;
esac
EOF
chmod +x "$FAKE_BIN/curl"

make_site() {
  local dir=$1
  rm -rf "$dir"
  mkdir -p "$dir/include"
  cp "$ROOT/update_checksums.sh" "$dir/update_checksums.sh"
  sed -i '/^export PATH=/d' "$dir/update_checksums.sh"
  : > "$dir/include/color.sh"
  : > "$dir/include/gh_direct.sh"
  cat > "$dir/versions.txt" <<'EOF'
openssl_ver=1.0.0
luajit2_ver=1.0.0
lua_nginx_module_ver=1.0.0
lua_resty_core_ver=1.0.0
nginx_ver=1.0.0
nghttp2_ver=1.0.0
libzip_ver=1.0.0
EOF
  printf 'oldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldoldold  old.tar.gz\n' \
    > "$dir/component_checksums.txt"
}

run_update() {
  local site=$1 log=$2
  shift 2
  (
    cd "$site" || exit 99
    export PATH="$FAKE_BIN:$PATH"
    export FAKE_CURL_LOG="$log"
    bash ./update_checksums.sh "$@"
  ) >"$work/out.txt" 2>&1
}

echo "== update_checksums.sh refuses partial pins =="

# 1. Success: all checksums obtained -> pin file is replaced and exit 0.
site="$work/site-ok"; make_site "$site"
log="$work/ok.log"; : > "$log"
if run_update "$site" "$log" \
  && [ "$(wc -l < "$site/component_checksums.txt")" -eq 7 ] \
  && ! grep -q 'old.tar.gz' "$site/component_checksums.txt" \
  && grep -q 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  openssl-1.0.0.tar.gz' "$site/component_checksums.txt"; then
  ok "all checksums obtained refreshes component_checksums.txt"
else
  ko "successful refresh did not write the expected pin file: $(tail -3 "$work/out.txt" | tr '\n' ' ')"
fi

# 2. Failure: one component unavailable -> non-zero exit and old pin untouched.
site="$work/site-fail"; make_site "$site"
before=$(cat "$site/component_checksums.txt")
log="$work/fail.log"; : > "$log"
if (
  cd "$site" || exit 99
  export PATH="$FAKE_BIN:$PATH" FAKE_CURL_LOG="$log" FAKE_FAIL_MATCH=openssl
  bash ./update_checksums.sh
) >"$work/out.txt" 2>&1; then
  ko "update_checksums.sh returned success when a component checksum was unavailable"
else
  if [ "$(cat "$site/component_checksums.txt")" = "$before" ] \
     && grep -q 'was NOT modified' "$work/out.txt"; then
    ok "a failed fetch exits non-zero and leaves component_checksums.txt unchanged"
  else
    ko "failed fetch modified component_checksums.txt or missed the error"
  fi
fi

# 3. --check also reports failure with non-zero, without writing.
site="$work/site-check"; make_site "$site"
before=$(cat "$site/component_checksums.txt")
log="$work/check.log"; : > "$log"
if (
  cd "$site" || exit 99
  export PATH="$FAKE_BIN:$PATH" FAKE_CURL_LOG="$log" FAKE_FAIL_MATCH=nginx
  bash ./update_checksums.sh --check
) >"$work/out.txt" 2>&1; then
  ko "update_checksums.sh --check returned success on an incomplete fetch"
else
  if [ "$(cat "$site/component_checksums.txt")" = "$before" ]; then
    ok "--check fails on missing checksum and does not write"
  else
    ko "--check modified component_checksums.txt"
  fi
fi

echo ""
echo "Update-checksums tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
