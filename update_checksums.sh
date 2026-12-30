#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Refresh the repository's pinned component checksums.
#
# WHY
# ---
# The expected checksum of every component is published next to the component,
# on GitHub. That is fine for detecting a corrupted download, but it is not
# tamper evidence: when a third-party accelerator is in the path, the same
# accelerator can serve the tarball AND the checksum file, and the SHA256
# comparison then verifies the accelerator against itself. A mirror that
# substitutes both files passes the check.
#
# Pinning the expected values in the repository breaks that circle. The pin is
# part of the source tree — reviewed, version-controlled, and changeable only
# by someone with the repository — and the network is then only responsible
# for delivering bytes that must match it.
#
# The cost is that a pin has to be refreshed when a version moves. That is
# what this script is for: it reads the published checksum files and rewrites
# the pin. Run it after update_versions.sh has moved a version.
#
# Usage:
#   ./update_checksums.sh            # refresh the pin
#   ./update_checksums.sh --check    # report drift, write nothing
#
# The pin file is component_checksums.txt, in the same "sha256  filename"
# shape sha256sum produces, so it can be checked with `sha256sum -c` and
# edited by hand.

set -u

current_dir=$(dirname "$(readlink -f "$0")")
cd "${current_dir}"

export PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin

. ./include/color.sh 2>/dev/null || true
. ./include/gh_direct.sh 2>/dev/null || true
# The component list below is derived from versions.txt so that a version
# bump (update_versions.sh / the drift workflow) moves the pin sources
# automatically - a hardcoded copy went stale on the first bump and then
# silently downgraded every install of the new version to unpinned
# verification.
. ./versions.txt

PIN_FILE="./component_checksums.txt"
CHECK_ONLY="n"
[[ "${1:-}" == "--check" ]] && CHECK_ONLY="y"

# The components whose checksums are published as a release file. The URL is
# the release's checksum file; the entry we keep is the tarball inside it.
#
# format: <url of the checksum file>|<name of the tarball inside it>
# URLs use the version from versions.txt so the pin follows the version.
COMPONENTS=(
  "https://github.com/openssl/openssl/releases/download/openssl-${openssl_ver}/openssl-${openssl_ver}.tar.gz.sha256|openssl-${openssl_ver}.tar.gz"
  "https://github.com/openresty/luajit2/archive/refs/tags/v${luajit2_ver}.tar.gz|luajit2-${luajit2_ver}.tar.gz"
  "https://github.com/openresty/lua-nginx-module/archive/refs/tags/v${lua_nginx_module_ver}.tar.gz|lua-nginx-module-${lua_nginx_module_ver}.tar.gz"
  "https://github.com/openresty/lua-resty-core/archive/refs/tags/v${lua_resty_core_ver}.tar.gz|lua-resty-core-${lua_resty_core_ver}.tar.gz"
  "https://nginx.org/download/nginx-${nginx_ver}.tar.gz|nginx-${nginx_ver}.tar.gz"
  "https://github.com/nghttp2/nghttp2/releases/download/v${nghttp2_ver}/nghttp2-${nghttp2_ver}.tar.gz|nghttp2-${nghttp2_ver}.tar.gz"
  "https://libzip.org/download/libzip-${libzip_ver}.tar.gz|libzip-${libzip_ver}.tar.gz"
)

# A download that returned 200 is still not necessarily the archive: a mirror
# or CDN error page can be saved as a short file. Hashing that body would put
# an error string into the repository's trust anchor (this happened for nginx
# when its old openresty/nginx tag URL started returning 404).
_downloaded_archive_ok() {
  local file_name="$1"
  case "${file_name}" in
    *.tar.gz|*.tgz) gzip -t "${file_name}" 2>/dev/null ;;
    *.tar.bz2) bzip2 -t "${file_name}" 2>/dev/null ;;
    *.tar.xz) xz -t "${file_name}" 2>/dev/null ;;
    *) return 0 ;;
  esac
}

# Fetch a file through a pinned address when possible.
fetch() {
  local url="$1" out="$2"
  local ok=1
  if gh_direct_download "$url" "$out" 2>/dev/null && [ -s "$out" ]; then
    _downloaded_archive_ok "$out" && ok=0
  fi
  if [ "$ok" -ne 0 ]; then
    rm -f "$out"
    if curl -sL --connect-timeout 10 -m 120 -o "$out" "$url" 2>/dev/null && [ -s "$out" ]; then
      _downloaded_archive_ok "$out" || { rm -f "$out"; return 1; }
    else
      rm -f "$out"
      return 1
    fi
  fi
  return 0
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

new_pin="$work/pin.txt"
: > "$new_pin"
pin_failed=0

for entry in "${COMPONENTS[@]}"; do
  url="${entry%%|*}"
  name="${entry##*|}"

  # A release checksum file (.sha256 / SHASUMS256) usually names the tarball
  # itself; an archive URL has no checksum file, so the tarball is fetched and
  # hashed directly.
  sum=""
  if [[ "$url" == *".sha256" || "$url" == *"SHASUMS256" ]]; then
    if fetch "$url" "$work/sums.txt"; then
      sum=$(grep -iE "  ${name//./\\.}$|\*${name//./\\.}$" "$work/sums.txt" | awk '{print $1}' | head -1)
    fi
  fi

  if [ -z "$sum" ]; then
    # No published checksum for this one: fetch the file and hash it. The
    # result is only as trustworthy as the download, which is why this is the
    # fallback and not the primary path.
    if fetch "$url" "$work/$name"; then
      sum=$(sha256sum "$work/$name" | awk '{print $1}')
      echo "  (no published checksum for ${name}; hashed the download)"
    fi
  fi

  if [ -n "$sum" ]; then
    printf '%s  %s\n' "$sum" "$name" >> "$new_pin"
    echo "  ${name}  ${sum}"
  else
    echo "  ${name}  (could not obtain a checksum)" >&2
    pin_failed=1
  fi
done

if [ "$CHECK_ONLY" = "y" ]; then
  echo
  echo "--- 与现有 pin 的差异 ---"
  if [ -f "$PIN_FILE" ]; then
    diff <(sort "$PIN_FILE") <(sort "$new_pin") || true
  else
    echo "  (还没有 pin 文件)"
  fi
  if [ "$pin_failed" -ne 0 ]; then
    echo "ERROR: could not obtain every component checksum; pin check incomplete" >&2
    exit 1
  fi
  exit 0
fi

if [ "$pin_failed" -ne 0 ]; then
  echo "ERROR: could not obtain every component checksum; ${PIN_FILE} was NOT modified" >&2
  exit 1
fi

cp "$new_pin" "$PIN_FILE"
echo
echo "已更新 ${PIN_FILE}"
exit 0
