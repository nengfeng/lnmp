#!/bin/bash
# Author:  LNMP Installer
# SPDX-License-Identifier: Apache-2.0
# Description: 从官方源或国内镜像下载所有组件到 src 目录
# Usage: ./download_sources.sh [component1] [component2] ...
#        ./download_sources.sh --all
#        ./download_sources.sh --list
#
# Mirror Selection:
#   - Auto: Detect IP location automatically (default)
#   - MIRROR_MODE=china ./download_sources.sh ...  # Force use China mirrors
#   MIRROR_MODE=official ./download_sources.sh ... # Force use official sources
#
# Checksum Verification:
#   - Automatically verify SHA256/SHA1/MD5 checksums when available
#   - PGP signatures (.asc) require gnupg and imported keys

set -e

# ============================================
# 初始化
# ============================================
# The directory of THIS file — not of the script that invoked it.
#
# $0 is the CALLER's name when this file is sourced, and the offline test
# suite sources it from tools/. With $0 the paths pointed at
# tools/include/..., the two includes below were not there, and because
# "set -e" is on, the failed include took the test script down with it:
# the suite stopped dead at "offline prefetch covers every installable
# database version" with no further output.
#
# BASH_SOURCE[0] is this file in both cases: run directly and sourced.
SCRIPT_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
SRC_DIR="${SCRIPT_DIR}/src"
VERSIONS_FILE="${SCRIPT_DIR}/versions.txt"
SOURCES_FILE="${SCRIPT_DIR}/sources.conf"
LOG_FILE="${SCRIPT_DIR}/download.log"

# 颜色定义
RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
BLUE='\033[34m'
CYAN='\033[36m'
NC='\033[0m'

# 镜像模式: auto, china, official
MIRROR_MODE="${MIRROR_MODE:-auto}"

# 是否验证校验码
VERIFY_CHECKSUM="${VERIFY_CHECKSUM:-yes}"
# Where the bundled upstream PGP public keys live. Derived from the script
# location; overridable so the offline tests (which source this file from
# tools/test_offline.sh, where $0-based derivation points elsewhere) can
# point at their own fixture keyring.
PGP_KEYS_DIR="${PGP_KEYS_DIR:-${SCRIPT_DIR}/keys}"

# Machine architecture token for binary tarball names (x86_64 / aarch64)
SYS_ARCH_M=$(uname -m)

# 检测系统架构
detect_arch() {
  local arch=$(uname -m)
  case $arch in
    x86_64|amd64)
      SYS_ARCH="amd64"
      SYS_ARCH_I="x86-64"   # ioncube 格式
      SYS_ARCH_N="x64"      # nodejs 格式
      ;;
    aarch64|arm64)
      SYS_ARCH="arm64"
      SYS_ARCH_I="aarch64"  # ioncube 格式
      SYS_ARCH_N="arm64"    # nodejs 格式
      ;;
    *)
      echo "Unsupported architecture: $arch" >&2
      exit 1
      ;;
  esac
}
detect_arch

# 镜像基础 URL（从 options.conf 加载，或使用默认值）
if [ -f "${SCRIPT_DIR}/options.conf" ]; then
  . "${SCRIPT_DIR}/options.conf"
fi
MIRROR_BASE_URL="${MIRROR_BASE_URL:-https://mirrors.tuna.tsinghua.edu.cn}"
GITHUB_ACCELERATOR_URL="${GITHUB_ACCELERATOR_URL:-}"

# 直接固定干净 IP 访问 GitHub（绕过被污染的 DNS），以及仓库内的校验和 pin。
# 两者都在 include/ 下，前者解 DNS，后者是信任锚点。
#
# Guarded, and loudly: a caller that sources this file from elsewhere must
# not be taken down by a missing include — but a missing trust anchor must
# never pass unnoticed, because the checksums pinned in the repository are
# what keeps the verification from being circular.
if [ -f "${SCRIPT_DIR}/include/gh_direct.sh" ]; then
  . "${SCRIPT_DIR}/include/gh_direct.sh"
else
  echo "Warning: ${SCRIPT_DIR}/include/gh_direct.sh not found; GitHub downloads will not use a pinned address" >&2
fi
if [ -f "${SCRIPT_DIR}/include/pin_checksums.sh" ]; then
  . "${SCRIPT_DIR}/include/pin_checksums.sh"
else
  echo "Warning: ${SCRIPT_DIR}/include/pin_checksums.sh not found; the checksums pinned in the repository will NOT be used" >&2
fi

# 日志函数
log() {
  local level=$1
  shift
  local msg="$*"
  local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
  echo "[${timestamp}] [${level}] ${msg}" >> "${LOG_FILE}"
  case $level in
    INFO)  printf "%b" "${GREEN}[INFO]${NC} ${msg}\\n" >&2 ;;
    WARN)  printf "%b" "${YELLOW}[WARN]${NC} ${msg}\\n" >&2 ;;
    ERROR) printf "%b" "${RED}[ERROR]${NC} ${msg}\\n" >&2 ;;
    *)     printf "%b" "${msg}\\n" >&2 ;;
  esac
}

# ============================================
# 检测 IP 地理位置
# ============================================
detect_location() {
  local ip_info=""
  
  # 尝试使用 ipinfo.io
  if command -v curl >/dev/null 2>&1; then
    ip_info=$(curl -s --connect-timeout 5 https://ipinfo.io/json 2>/dev/null || true)
  fi
  
  if [ -z "$ip_info" ] && command -v wget >/dev/null 2>&1; then
    ip_info=$(wget -qO- --timeout=5 https://ipinfo.io/json 2>/dev/null || true)
  fi
  
  if [ -n "$ip_info" ]; then
    local country=$(echo "$ip_info" | grep -o '"country": *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    if [ -n "$country" ]; then
      echo "$country"
      return
    fi
  fi

  # ipinfo.io 在境内经常连不上。Cloudflare 的 trace 端点通常可达，且只吐
  # 一行 loc=XX；它决定不了镜像模式也没关系，但能让固定 IP/直连的先后
  # 顺序（见 include/gh_direct.sh）按实际位置来。
  if command -v curl >/dev/null 2>&1; then
    local trace country
    trace=$(curl -s --connect-timeout 3 -m 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
    country=$(printf '%s\n' "$trace" | sed -n 's/^loc=//p' | head -1)
    if [ -n "$country" ]; then
      echo "$country"
      return
    fi
  fi
  
  # 无法检测，默认返回 unknown
  echo "unknown"
}

# ============================================
# 读取版本号
# ============================================
declare -A VERSIONS

load_versions() {
  if [ ! -f "${VERSIONS_FILE}" ]; then
    log ERROR "versions.txt not found: ${VERSIONS_FILE}"
    exit 1
  fi
  
  while IFS='=' read -r key value; do
    # Trim FIRST, then skip: on a CRLF working copy every raw key carries a
    # trailing carriage return (and comment/blank lines carry spaces), which would reach
    # the assignment below as VERSIONS[<garbage>] - 'bad array subscript',
    # a fatal error even without set -e.
    key=$(echo "$key" | tr -d '[:space:]')
    value=$(echo "$value" | tr -d '[:space:]')
    [[ -z "$key" ]] && continue
    [[ "$key" =~ ^# ]] && continue
    VERSIONS[$key]=$value
  done < "${VERSIONS_FILE}"

  # glibc tag baked into the MySQL binary tarball name (see versions.txt).
  # Kept in sync with install.sh / include/db-common.sh / include/upgrade_db.sh
  # so the offline pre-downloader fetches exactly the same file the install
  # expects.
  GLIBC_TAG="${VERSIONS[mysql_binary_glibc_tag]:-glibc2.28}"
  
  log INFO "Loaded ${#VERSIONS[@]} version definitions"
}

# ============================================
# 获取版本号
# ============================================
get_version() {
  local component=$1
  local ver=""
  
  # 组件名到版本变量的映射
  case $component in
    nginx)          ver=${VERSIONS[nginx_ver]} ;;
    tengine)        ver=${VERSIONS[tengine_ver]} ;;
    openresty)      ver=${VERSIONS[openresty_ver]} ;;
    openssl)        ver=${VERSIONS[openssl_ver]} ;;
    pcre)           ver=${VERSIONS[pcre_ver]} ;;
    nghttp2)        ver=${VERSIONS[nghttp2_ver]} ;;
    mysql97)        ver=${VERSIONS[mysql97_ver]} ;;
    mysql84)        ver=${VERSIONS[mysql84_ver]} ;;
    mysql80)        ver=${VERSIONS[mysql80_ver]} ;;
    mysql2610)      ver=${VERSIONS[mysql2610_ver]} ;;
    mysql-src)      ver=${VERSIONS[mysql97_ver]} ;;
    mysql84-src)    ver=${VERSIONS[mysql84_ver]} ;;
    mysql80-src)    ver=${VERSIONS[mysql80_ver]} ;;
    mariadb123)     ver=${VERSIONS[mariadb123_ver]} ;;
    mariadb118)     ver=${VERSIONS[mariadb118_ver]} ;;
    mariadb)        ver=${VERSIONS[mariadb118_ver]} ;;
    mariadb114)     ver=${VERSIONS[mariadb114_ver]} ;;
    mariadb1011)    ver=${VERSIONS[mariadb1011_ver]} ;;
    mariadb-src)    ver=${VERSIONS[mariadb118_ver]} ;;
    mariadb114-src) ver=${VERSIONS[mariadb114_ver]} ;;
    mariadb1011-src) ver=${VERSIONS[mariadb1011_ver]} ;;
    postgresql)     ver=${VERSIONS[pgsql19_ver]} ;;
    postgresql19)   ver=${VERSIONS[pgsql19_ver]} ;;
    postgresql18)   ver=${VERSIONS[pgsql18_ver]} ;;
    postgresql17)   ver=${VERSIONS[pgsql17_ver]} ;;
    postgresql16)   ver=${VERSIONS[pgsql16_ver]} ;;
    php)            ver=${VERSIONS[php84_ver]} ;;
    php83)          ver=${VERSIONS[php83_ver]} ;;
    php84)          ver=${VERSIONS[php84_ver]} ;;
    php85)          ver=${VERSIONS[php85_ver]} ;;
    php86)          ver=${VERSIONS[php86_ver]} ;;
    curl)           ver=${VERSIONS[curl_ver]} ;;
    freetype)       ver=${VERSIONS[freetype_ver]} ;;
    libsodium)      ver=${VERSIONS[libsodium_ver]} ;;
    libzip)         ver=${VERSIONS[libzip_ver]} ;;

    argon2)         ver=${VERSIONS[argon2_ver]} ;;
    imagemagick)    ver=${VERSIONS[imagemagick_ver]} ;;
    redis)          ver=${VERSIONS[redis_ver]} ;;
    memcached)      ver=${VERSIONS[memcached_ver]} ;;
    libmemcached)   ver=${VERSIONS[libmemcached_ver]} ;;
    pureftpd)       ver=${VERSIONS[pureftpd_ver]} ;;
    nodejs)         ver=${VERSIONS[nodejs_ver]} ;;
    phpmyadmin)     ver=${VERSIONS[phpmyadmin_ver]} ;;
    tcmalloc)       ver=${VERSIONS[tcmalloc_ver]} ;;
    jemalloc)       ver=${VERSIONS[jemalloc_ver]} ;;
    boost)          ver=${VERSIONS[boost_ver]} ;;
    lua-nginx-module) ver=${VERSIONS[lua_nginx_module_ver]} ;;
    ngx-devel-kit)  ver=${VERSIONS[ngx_devel_kit_ver]} ;;
    luajit2)        ver=${VERSIONS[luajit2_ver]} ;;
    lua-resty-core) ver=${VERSIONS[lua_resty_core_ver]} ;;
    lua-resty-lrucache) ver=${VERSIONS[lua_resty_lrucache_ver]} ;;
    lua-cjson)      ver=${VERSIONS[lua_cjson_ver]} ;;
    pecl-redis)     ver=${VERSIONS[pecl_redis_ver]} ;;
    pecl-redis-php86) ver=${VERSIONS[pecl_redis_php86_ver]} ;;
    pecl-memcached) ver=${VERSIONS[pecl_memcached_ver]} ;;
    pecl-memcache)  ver=${VERSIONS[pecl_memcache_ver]} ;;
    pecl-mongodb)   ver=${VERSIONS[pecl_mongodb_ver]} ;;
    pecl-imagick)   ver=${VERSIONS[imagick_ver]} ;;
    pecl-apcu)      ver=${VERSIONS[apcu_ver]} ;;
    pecl-phalcon)   ver=${VERSIONS[phalcon_ver]} ;;
    pecl-yaf)       ver=${VERSIONS[yaf_ver]} ;;
    pecl-yar)       ver=${VERSIONS[yar_ver]} ;;
    pecl-swoole)    ver=${VERSIONS[swoole_ver]} ;;
    pecl-xdebug)    ver=${VERSIONS[xdebug_ver]} ;;
    brotli)         ver=${VERSIONS[brotli_ver]} ;;
    ngx-brotli)     ver="current" ;;
    ioncube)        ver="current" ;;
    cacert)         ver="current" ;;
    *)              ver="" ;;
  esac
  
  echo "$ver"
}

# ============================================
# 构建下载URL
# ============================================
build_download_url() {
  local url_template=$1
  local filename_template=$2
  local ver=$3
  
  # 替换版本变量
  local url="${url_template}"
  local filename="${filename_template}"
  
  # 替换 {ver}
  url="${url//\{ver\}/$ver}"
  filename="${filename//\{ver\}/$ver}"
  
  # 替换 {ver_dash} (如 63_1 -> 63-1)
  local ver_dash="${ver//_/-}"
  url="${url//\{ver_dash\}/$ver_dash}"
  filename="${filename//\{ver_dash\}/$ver_dash}"
  
  # 替换 {ver_underscore} (如 1.77.0 -> 1_77_0)
  local ver_underscore=$(echo "$ver" | sed 's/\./_/g')
  url="${url//\{ver_underscore\}/$ver_underscore}"
  filename="${filename//\{ver_underscore\}/$ver_underscore}"
  
  # 替换 {major} (如 8.4.8 -> 8.4)
  local major=$(echo "$ver" | cut -d. -f1,2)
  url="${url//\{major\}/$major}"
  filename="${filename//\{major\}/$major}"
  
  echo "${url}|${filename}"
}

# ============================================
# 计算文件的校验码
# ============================================
compute_checksum() {
  local file=$1
  local type=$2
  
  case $type in
    sha256)
      sha256sum "$file" 2>/dev/null | awk '{print $1}'
      ;;
    sha1)
      sha1sum "$file" 2>/dev/null | awk '{print $1}'
      ;;
    md5)
      md5sum "$file" 2>/dev/null | awk '{print $1}'
      ;;
    *)
      echo ""
      ;;
  esac
}

# ============================================
# 下载校验码文件
# ============================================
download_checksum() {
  local checksum_url=$1
  local checksum_type=$2
  local filename=$3
  local accelerator_url=""

  local checksum_file="${filename}.${checksum_type}"

  # 来源标记：校验和来自 GitHub 还是来自加速器。
  # 这一点是有意义的，不是记账：加速器同时提供 tarball 和它的校验和，
  # 那种情况下 SHA256 校验是拿加速器跟它自己比，什么都证明不了。
  # 调用方据此拒绝"两者同源"的组合。
  GH_CHECKSUM_SOURCE="github"

  log INFO "Downloading checksum: ${checksum_url}"

  # 首选固定干净 IP 直连（校验和文件同样在 github.com 上，域名一样会被污染）。
  # 只在国内先走这条：境外直连更快，没必要为一个几 KB 的文件先绕一圈。
  if command -v gh_direct_preferred >/dev/null 2>&1 && gh_direct_preferred \
     && [[ "${checksum_url}" == "https://github.com/"* || "${checksum_url}" == "https://raw.githubusercontent.com/"* ]]; then
    if gh_direct_download "${checksum_url}" "${checksum_file}" && [ -s "${checksum_file}" ]; then
      GH_CHECKSUM_SOURCE="github"
      echo "${checksum_file}"
      return 0
    fi
    rm -f "${checksum_file}"
  fi

  if wget -q "${checksum_url}" -O "${checksum_file}" 2>/dev/null; then
    # 检查文件是否为空
    if [ -s "${checksum_file}" ]; then
      echo "${checksum_file}"
      return 0
    else
      log WARN "Downloaded checksum file is empty"
      rm -f "${checksum_file}"
    fi
  fi

  if [[ "${checksum_url}" == "https://github.com/"* ]] && [[ -n "${GITHUB_ACCELERATOR_URL:-}" ]]; then
    accelerator_url="${GITHUB_ACCELERATOR_URL%/}/${checksum_url}"
    log WARN "Official checksum unavailable, trying accelerator: ${accelerator_url}"
    if wget -q "${accelerator_url}" -O "${checksum_file}" 2>/dev/null && [ -s "${checksum_file}" ]; then
      GH_CHECKSUM_SOURCE="accelerator"
      echo "${checksum_file}"
      return 0
    fi
    rm -f "${checksum_file}"
  fi

  return 1
}

# ============================================
# 验证校验码
# ============================================
# ============================================
# PGP key import (pre-download path)
# ============================================
# The upstream public keys ship inside this tree (keys/*.asc, fingerprints
# pinned in keys/README.md - install.sh imports the same set for the install
# path). Idempotent: re-importing a known key is a no-op for gpg. An import
# failure means the tree is incomplete or tampered with, and verifying
# against it would be meaningless.
import_pgp_keys() {
  local key_dir="$1"
  if [ ! -d "${key_dir}" ] || ! ls "${key_dir}"/*.asc >/dev/null 2>&1; then
    log ERROR "keys/ with the upstream PGP public keys is missing from this tree - cannot verify signatures"
    return 1
  fi
  gpg --import "${key_dir}"/*.asc >/dev/null 2>&1 || {
    log ERROR "gpg --import failed for ${key_dir}/*.asc"
    return 1
  }
  return 0
}

verify_checksum() {
  local file=$1
  local checksum_file=$2
  local checksum_type=$3
  local filename=$4
  
  if [ ! -f "$file" ]; then
    log ERROR "File not found: $file"
    return 1
  fi
  
  if [ ! -f "$checksum_file" ]; then
    log ERROR "Checksum file not found: $checksum_file"
    return 1
  fi
  
  local expected_checksum=""
  local actual_checksum=""
  
  case $checksum_type in
    sha256)
      # 按文件名精确匹配（GNU 双空格 / BSD 星号）。多文件 digest 必须命中
      # 当前文件名；禁止 head -1 猜第一个条目——那会拿错对象的校验和去比。
      expected_checksum=$(grep -E "  ${filename}$|\*${filename}$" "$checksum_file" | awk '{print $1}')
      actual_checksum=$(sha256sum "$file" | awk '{print $1}')
      ;;
    sha1)
      # 支持 GNU 格式 (双空格) 和 BSD 格式 (星号)；同样禁止 head -1 兜底
      expected_checksum=$(grep -E "  ${filename}$|\*${filename}$" "$checksum_file" | awk '{print $1}')
      actual_checksum=$(sha1sum "$file" | awk '{print $1}')
      ;;
    md5)
      # 支持 GNU 格式 (双空格) 和 BSD 格式 (星号)；同样禁止 head -1 兜底
      expected_checksum=$(grep -E "  ${filename}$|\*${filename}$" "$checksum_file" | awk '{print $1}')
      actual_checksum=$(md5sum "$file" | awk '{print $1}')
      ;;
    asc)
      # PGP signature verification - mirrors verify_pgp_signature in
      # include/check_download.sh (the install path): a BAD signature or an
      # unverifiable one fails the component, never passes. The pre-download
      # path IS the offline supply chain, so it verifies exactly as strictly.
      if ! command -v gpg >/dev/null 2>&1; then
        # The install path gets gnupg from its dependency stage; this script
        # can run on a bare box before any of that, so try to self-provision.
        log WARN "gpg not found, attempting to install gnupg..."
        apt-get install -y gnupg >/dev/null 2>&1 || true
        if ! command -v gpg >/dev/null 2>&1; then
          log ERROR "gpg is not available - cannot verify PGP signatures. Install gnupg, or skip on purpose with --no-verify."
          return 1
        fi
      fi
      import_pgp_keys "${PGP_KEYS_DIR}" || return 1
      log INFO "Verifying PGP signature..."
      local gpg_out gpg_rc
      # Same reason as in check_download.sh: under "set -e" the assignment
      # would abort the script before the diagnostic could be printed.
      gpg_out=$(gpg --verify "$checksum_file" "$file" 2>&1) && gpg_rc=0 || gpg_rc=$?
      if [ "$gpg_rc" -eq 0 ]; then
        log INFO "PGP signature verified successfully"
        return 0
      else
        if [ "$gpg_rc" -eq 1 ]; then
          log ERROR "PGP signature is BAD for ${file} (file may be tampered)"
        else
          # gpg exits 2+ when it could not check at all (e.g. signer key not
          # in the keyring) - the bundled keys make this abnormal: fail loud.
          log ERROR "PGP signature could not be verified for ${file} (gpg exit ${gpg_rc})"
        fi
        printf '%s\n' "$gpg_out" | tail -n 3 | while IFS= read -r gpg_line; do log ERROR "  gpg: ${gpg_line}"; done
        return 1
      fi
      ;;
    *)
      log ERROR "Unknown checksum type: $checksum_type"
      return 1
      ;;
  esac
  
  if [ -z "$expected_checksum" ]; then
    # 有些校验码文件直接就是校验码值（单行纯 hex）。多文件/HTML 内容
    # 会被拼成与 actual 长度不符的字符串，最终走 mismatch 失败。
    expected_checksum=$(cat "$checksum_file" | tr -d '[:space:]')
  fi
  
  if [ -z "$expected_checksum" ]; then
    log ERROR "Could not extract checksum from file (wrong format, or filename not present in a multi-file digest)"
    return 1
  fi
  
  # 转换为小写比较
  expected_checksum=$(echo "$expected_checksum" | tr '[:upper:]' '[:lower:]')
  actual_checksum=$(echo "$actual_checksum" | tr '[:upper:]' '[:lower:]')
  
  if [[ "$expected_checksum" == "$actual_checksum" ]]; then
    log INFO "Checksum verified (${checksum_type}): ${actual_checksum}"
    return 0
  else
    log ERROR "Checksum mismatch!"
    log ERROR "Expected: $expected_checksum"
    log ERROR "Actual:   $actual_checksum"
    return 1
  fi
}

# ============================================
# 下载文件
# ============================================
# Quick HEAD-like probe for mirror lag / missing files. wget exit 8 is an HTTP
# error response (including 404). Without this, mirrors that do not yet have a
# new release can consume many retries before fallback starts.
url_available() {
  local url=$1
  wget -q --spider --timeout=15 --tries=1 "$url" 2>/dev/null
  return $?
}

# Probe a URL's transfer speed with a short ranged curl sample.
# Prints bytes/sec on success; non-zero exit if curl is unavailable or the
# probe does not finish in time. Kept in sync with include/download.sh.
_url_speed_curl() {
  local url="$1"
  local sample_bytes="${2:-${GITHUB_SPEED_SAMPLE_BYTES:-2097152}}"
  local max_time="${3:-${GITHUB_SPEED_TEST_SECONDS:-10}}"
  local range_end=$((sample_bytes - 1))

  command -v curl >/dev/null 2>&1 || return 1

  local raw
  raw=$(curl --connect-timeout 5 -m "${max_time}" -sS -L -o /dev/null -r "0-${range_end}" -w '%{speed_download}' "${url}" 2>/dev/null || true)
  [ -n "${raw}" ] || return 1

  printf '%d\n' "${raw%.*}"
}

# Probe archive integrity after a successful download. A mirror or accelerator
# can return 200 with an HTML error page that is non-empty; the size check
# alone is not enough.
_archive_integrity_ok() {
  local file_name="$1"
  case "${file_name}" in
    *.tar.gz|*.tgz) command -v gzip  >/dev/null 2>&1 && gzip -t "${file_name}" 2>/dev/null ;;
    *.tar.xz)       command -v xz    >/dev/null 2>&1 && xz -t "${file_name}" 2>/dev/null ;;
    *.tar.bz2)      command -v bzip2 >/dev/null 2>&1 && bzip2 -t "${file_name}" 2>/dev/null ;;
    *) return 0 ;;
  esac
}

download_file() {
  local url=$1
  local filename=$2
  local checksum_url=$3
  local checksum_type=$4

  # 这个包是从哪儿来的。加速器来源的包，校验和不能也来自加速器。
  GH_TARBALL_SOURCE="github"

  pushd "${SRC_DIR}" > /dev/null

  # Fail fast only for HTTP error responses (wget exit >= 8, e.g. 404). Keep
  # transient network/DNS/TLS probe failures (exit 4-7) on the normal wget
  # retry path below, matching include/download.sh.
  local probe_rc=0
  if command -v wget >/dev/null 2>&1; then
    url_available "$url" || probe_rc=$?
  fi
  if [ ${probe_rc} -ge 8 ]; then
    log WARN "Source returned HTTP error (wget exit ${probe_rc}): ${url}"
    popd > /dev/null
    return 1
  fi


  # 检查文件是否已存在
  if [ -f "${filename}" ]; then
    local filesize=$(stat -c%s "${filename}" 2>/dev/null || echo "0")
    if [ "$filesize" -gt 0 ]; then
      log INFO "File already exists: ${filename} (${filesize} bytes)"

      # 完整性探测：上次中断留下的截断文件不能当作完整缓存
      local probe_failed=n
      case "${filename}" in
        *.tar.gz|*.tgz)   command -v gzip  >/dev/null 2>&1 && ! gzip  -t "${filename}" 2>/dev/null && probe_failed=y ;;
        *.tar.xz)         command -v xz    >/dev/null 2>&1 && ! xz    -t "${filename}" 2>/dev/null && probe_failed=y ;;
        *.tar.bz2)        command -v bzip2 >/dev/null 2>&1 && ! bzip2 -t "${filename}" 2>/dev/null && probe_failed=y ;;
      esac
      if [[ "${probe_failed}" == y ]]; then
        log WARN "Existing file is corrupted (truncated?), re-downloading: ${filename}"
        rm -f "${filename}" "${filename}.part"
      else
        rm -f "${filename}.part"

      # 如果有校验码，验证已存在的文件
      if [[ -n "$checksum_url" ]] && [ -n "$checksum_type" ] && [[ "$VERIFY_CHECKSUM" == "yes" ]]; then
        local checksum_file="${filename}.${checksum_type}"
        if [ ! -f "$checksum_file" ]; then
          if download_checksum "$checksum_url" "$checksum_type" "$filename"; then
            if verify_checksum "$filename" "$checksum_file" "$checksum_type" "$filename"; then
              log INFO "Existing file verified successfully"
            else
              log WARN "Existing file failed verification, re-downloading..."
              rm -f "$filename" "$checksum_file"
              # Re-download (if-guard: a failure must not trip set -e and
              # abort the whole script — only this component should fail)
              if download_file "$url" "$filename" "$checksum_url" "$checksum_type"; then
                popd > /dev/null
                return 0
              else
                popd > /dev/null
                return 1
              fi
            fi
          fi
        else
          # 校验码文件已在：校验失败则删掉重下（原来只告警就放行，坏文件会一路带进编译）
          if ! verify_checksum "$filename" "$checksum_file" "$checksum_type" "$filename"; then
            log WARN "Existing file failed checksum verification, re-downloading..."
            rm -f "$filename" "$checksum_file"
            # if-guard: a failure must not trip set -e and abort the whole
            # script — only this component should fail
            if download_file "$url" "$filename" "$checksum_url" "$checksum_type"; then
              popd > /dev/null
              return 0
            else
              popd > /dev/null
              return 1
            fi
          fi
        fi
      fi

      popd > /dev/null
      return 0
      fi
    fi
  fi
  
  log INFO "Downloading: ${url}"

  # 下载到 .part 临时文件：最终文件名只会在完整下载后才出现；
  # 失败时保留 .part 以便下次 -c 断点续传。
  # 注意：无 pipefail 时 $? 是 tee 的退出码，必须用 PIPESTATUS[0]
  # 判定 wget 的真实退出码（tee 几乎总是成功，会吞掉下载错误）。
  local part_file="${filename}.part"
  # 还没有任何文件。0 曾在这里表示"不用下载"，而下面唯一的 wget 又用
  # "! part 存在 && wget_rc != 0" 做闸门——非 GitHub 源根本不进固定 IP 分支，
  # wget_rc 保持 0，于是 wget 一次都没被调用，脚本却报 "wget exit code: 0"。
  # 现在改回它本来的含义：wget 的退出码，未执行为 0 但不再参与"要不要下载"。
  local wget_rc=0

  # 境外还是境内，决定谁先走。
  #
  # 境内：GitHub 域名可能被污染、单流被限速，固定 IP/加速器值得先上；
  # 境外：GitHub 直连通常又快又稳，先绕路只会多花解析和探测的时间，
  #       万一主机在代理后面还多一层不确定。所以境外先走普通下载，
  #       固定 IP 只在直连失败后当救援用。
  local _prefer_pinned="n"
  if command -v gh_direct_preferred >/dev/null 2>&1 && gh_direct_preferred; then
    _prefer_pinned="y"
  fi

  # 境内首选：固定未被污染的 IP 直连 GitHub（并行分块）。
  #
  # 先测速，再决定用固定 IP 直连还是加速器。
  #
  # 测的是固定 IP 路径的并行吞吐，不是单流速度：境内的限速是按流算的，
  # 单流 22 KB/s 而八路并行能到 176 KB/s，用单流数字做闸门会把快的那条路
  # 误判成慢的，然后把能直连的机会白白让出去。
  #
  # 这不改变信任模型：校验和优先用仓库里钉死的期望值（component_checksums.txt），
  # 走加速器时校验和仍然从 GitHub 取——固定 IP + TLS 证书验证，两边不同源，
  # 循环校验不会出现。加速器只负责搬运字节。
  if [ "${_prefer_pinned}" = "y" ] \
     && [[ "$url" == "https://github.com/"* || "$url" == "https://raw.githubusercontent.com/"* ]]; then
    local _gh_pinned_speed _gh_accel_url _gh_accel_speed _gh_min_kbps _gh_min_speed
    _gh_min_kbps="${GITHUB_SPEED_MIN_KBPS:-256}"
    _gh_min_speed=$(( _gh_min_kbps * 1024 ))
    _gh_pinned_speed=""
    if command -v gh_direct_speed_probe >/dev/null 2>&1; then
      _gh_pinned_speed=$(gh_direct_speed_probe "${url}" "${GH_DIRECT_SPEED_SAMPLE_BYTES:-524288}" "${GH_DIRECT_SPEED_TEST_SECONDS:-8}" || true)
    fi
    if [ -n "${GITHUB_ACCELERATOR_URL:-}" ] && [ -n "$_gh_pinned_speed" ] && [ "$_gh_pinned_speed" -lt "$_gh_min_speed" ]; then
      # 每个加速器都测一遍，用最快的那个。加速器会下线，只配一个就是单点故障。
      if command -v gh_fastest_accelerator >/dev/null 2>&1; then
        # 速度随 URL 一起返回：调用方是命令替换（子 shell），子 shell 里设的
        # 变量带不出来——父进程读到 0，就会以为加速器比直连还慢而拒绝切换。
        local _gh_accel_info
        _gh_accel_info=$(gh_fastest_accelerator "${url}" "${_gh_min_speed}" || true)
        _gh_accel_url="${_gh_accel_info%% *}"
        _gh_accel_speed="${_gh_accel_info##* }"
        case "$_gh_accel_speed" in
          ''|*[!0-9]*) _gh_accel_speed=0 ;;
        esac
      else
        _gh_accel_url="${GITHUB_ACCELERATOR_URL%/}/${url}"
        _gh_accel_speed=$(gh_url_speed "${_gh_accel_url}" "${GH_DIRECT_SPEED_SAMPLE_BYTES:-524288}" "${GH_DIRECT_SPEED_TEST_SECONDS:-8}" || true)
      fi
      # 只在加速器确实更快时才切换。切到更慢的那个只会更慢。
      if [ -n "$_gh_accel_url" ] && [ "${_gh_accel_speed:-0}" -ge "$_gh_pinned_speed" ]; then
        log WARN "Pinned path looks slow (${_gh_pinned_speed} B/s < ${_gh_min_speed} B/s); switching to accelerator (${_gh_accel_speed:-0} B/s): ${_gh_accel_url}"
        url="${_gh_accel_url}"
        # 记下这个包是加速器给的——后面校验和不能也来自加速器，
        # 否则 SHA256 就是拿它自己跟它自己比，被篡改的包一样能过。
        GH_TARBALL_SOURCE="accelerator"
      elif [ -n "$_gh_accel_url" ]; then
        log INFO "Pinned path is slow (${_gh_pinned_speed} B/s) but the accelerator is slower still (${_gh_accel_speed:-0} B/s); staying on the pinned path"
      fi
    fi

    # 固定 IP 直连（并行分块）。只有上面没有把来源换成加速器时才走这里。
    if [[ "${url}" == "https://github.com/"* || "${url}" == "https://raw.githubusercontent.com/"* ]]; then
      if gh_direct_download "${url}" "${part_file}"; then
        log INFO "Fetched through a pinned address (no poisoned DNS involved)"
        wget_rc=0
      else
        rm -f "${part_file}"
        wget_rc=1
      fi
    fi
  fi

  # 是否还需要走 wget，只看文件在不在：固定 IP 已经拿到时 part 非空，跳过；
  # 其余情况（包括非 GitHub 源，固定 IP 分支根本没进）一律交给 wget。
  # 不能再用 wget_rc 当闸门：它的初始值 0 会让这条唯一的通用下载路径
  # 在非 GitHub 源上被整段跳过。
  if [ ! -s "${part_file}" ]; then
    wget --progress=bar:force -c "${url}" -O "${part_file}" 2>&1 | tee -a "${LOG_FILE}"
    wget_rc=${PIPESTATUS[0]}
  fi

  # 8: wget 的 HTTP 错误；22: curl 的 HTTP 错误。两者都表示这个地址没有
  # 那个文件，重试没有意义。
  if [ ${wget_rc} -eq 8 ] || [ ${wget_rc} -eq 22 ]; then
    log WARN "Download source returned HTTP error; skipping retries: ${url}"
    [ -f "${part_file}" ] && [ ! -s "${part_file}" ] && rm -f "${part_file}"
    popd > /dev/null
    return 1
  fi

  # 境外救援：直连失败（DNS 被污染、代理异常）时，再试一次固定 IP。
  # 境内不会走到这里——那边固定 IP 本来就是首选，上面已经试过。
  if [ ${wget_rc} -ne 0 ] && [ "$_prefer_pinned" != "y" ] \
     && [[ "$url" == "https://github.com/"* || "$url" == "https://raw.githubusercontent.com/"* ]] \
     && command -v gh_direct_download >/dev/null 2>&1; then
    log WARN "Direct download failed; retrying through a pinned address: ${url}"
    if gh_direct_download "${url}" "${part_file}"; then
      log INFO "Fetched through a pinned address (direct path failed)"
      wget_rc=0
    else
      rm -f "${part_file}"
    fi
  fi
  if [ ${wget_rc} -eq 0 ] && [ -s "${part_file}" ]; then
    mv -f "${part_file}" "${filename}"
    if [ -f "${filename}" ]; then
      local filesize=$(stat -c%s "${filename}" 2>/dev/null || echo "0")
      if [ "$filesize" -gt 0 ]; then
        log INFO "Downloaded: ${filename} (${filesize} bytes)"

        # 下载并验证校验码
        # Reject downloads that are not valid archives even when the server
        # returned 200. Without this, HTML error pages from mirrors/accelerators
        # can be accepted as long as the byte size looks plausible.
        if ! _archive_integrity_ok "${filename}"; then
          log WARN "Downloaded file failed integrity probe (server may have returned an error page): ${filename}"
          rm -f "${filename}"
          popd > /dev/null
          return 1
        fi

        if [[ -n "$checksum_url" ]] && [ -n "$checksum_type" ] && [[ "$VERIFY_CHECKSUM" == "yes" ]]; then
          local checksum_ok=0
          local pinned_sum
          pinned_sum=$(gh_pinned_checksum "$filename" 2>/dev/null || true)
          if [ -n "$pinned_sum" ]; then
            # 仓库里钉住了这个文件的期望值——用它，网络只负责取字节。
            # 期望值因此不依赖任何网络源，加速器无法同时提供包和校验和。
            local actual_sum
            actual_sum=$(sha256sum "$filename" | awk '{print $1}')
            if [ "$actual_sum" = "$pinned_sum" ]; then
              log INFO "Verified against the checksum pinned in the repository"
              checksum_ok=1
            else
              log ERROR "Checksum does not match the value pinned in the repository"
              log ERROR "  expected: ${pinned_sum}"
              log ERROR "  actual:   ${actual_sum}"
              log ERROR "  if the version moved, refresh the pin with update_checksums.sh"
              rm -f "$filename" "${filename}.${checksum_type}"
              popd > /dev/null
              return 1
            fi
          fi
          if [ "$checksum_ok" -eq 0 ] && download_checksum "$checksum_url" "$checksum_type" "$filename"; then
            # 包和校验和都来自同一个加速器时，这个 SHA256 是拿它自己跟它自己比，
            # 被篡改的包一样能通过——那就等于没有校验。
            #
            # 这个判断必须在"校验通过"之前做。同源的时候校验**恰恰是**通过的，
            # 所以把它挂在"校验失败"之后的那条路径上永远也不会触发：之前这条
            # 拒绝逻辑写在了 checksum_ok -eq 0 的后面，而循环校验通过时
            # checksum_ok 正好是 1。
            if [ "${GH_TARBALL_SOURCE:-github}" = "accelerator" ] \
               && [ "${GH_CHECKSUM_SOURCE:-github}" = "accelerator" ]; then
              log ERROR "Refusing a checksum that came from the same accelerator as the tarball: it verifies nothing"
              rm -f "$filename" "${filename}.${checksum_type}"
              popd > /dev/null
              return 1
            fi
            if verify_checksum "$filename" "${filename}.${checksum_type}" "$checksum_type" "$filename"; then
              checksum_ok=1
            else
              log ERROR "Checksum verification failed, removing corrupted file"
              rm -f "$filename" "${filename}.${checksum_type}"
              popd > /dev/null
              return 1
            fi
          fi

          # 第二道同样的防线。上面那道在"校验通过"之前判，这一道在之后；
          # 两者同源的情况在上面已经被拒了，这里只是不再依赖那一个判断。
          if [ "$checksum_ok" -eq 0 ] && [ "${GH_TARBALL_SOURCE:-github}" = "accelerator" ] \
             && [ "${GH_CHECKSUM_SOURCE:-github}" = "accelerator" ]; then
            log ERROR "Refusing a checksum that came from the same accelerator as the tarball: it verifies nothing"
            rm -f "$filename" "${filename}.${checksum_type}"
            popd > /dev/null
            return 1
          fi

          if [ "$checksum_ok" -eq 0 ] && [[ "${url}" == "https://github.com/"* ]] && [[ -n "${GITHUB_ACCELERATOR_URL}" ]]; then
            local accelerator_checksum="${GITHUB_ACCELERATOR_URL%/}/${checksum_url}"
            log WARN "Official checksum unavailable, trying accelerator: ${accelerator_checksum}"
            if download_checksum "$accelerator_checksum" "$checksum_type" "$filename"; then
              if [ "${GH_TARBALL_SOURCE:-github}" = "accelerator" ]; then
                log ERROR "Refusing a checksum that came from the same accelerator as the tarball: it verifies nothing"
                rm -f "$filename" "${filename}.${checksum_type}"
                popd > /dev/null
                return 1
              fi
              if ! verify_checksum "$filename" "${filename}.${checksum_type}" "$checksum_type" "$filename"; then
                log ERROR "Checksum verification failed, removing corrupted file"
                rm -f "$filename" "${filename}.${checksum_type}"
                popd > /dev/null
                return 1
              fi
              checksum_ok=1
            fi
          fi

          if [ "$checksum_ok" -eq 0 ]; then
            log ERROR "Could not download checksum file, treating as verification failure"
            rm -f "$filename"
            popd > /dev/null
            return 1
          fi
        fi

        popd > /dev/null
        return 0
      fi
    fi
  fi

  if [ -s "${part_file}" ]; then
    log ERROR "Failed to download: ${url} (partial data kept for resume; wget exit code: ${wget_rc})"
  else
    log ERROR "Failed to download: ${url} (no data received; wget exit code: ${wget_rc})"
  fi
  # 清理空的 .part 文件；非空则保留供断点续传
  [ -f "${part_file}" ] && [ ! -s "${part_file}" ] && rm -f "${part_file}"
  # 清理可能存在的空文件
  [ -f "${filename}" ] && [ ! -s "${filename}" ] && rm -f "${filename}"
  popd > /dev/null
  return 1
}

# ============================================
# 下载组件
# ============================================
download_component() {
  local component=$1
  local mirror_mode=$2
  local found=0
  
  while IFS= read -r line; do
    # 跳过注释和空行
    [[ "$line" =~ ^#.*$ ]] && continue
    [[ -z "$line" ]] && continue
    [[ ! "$line" =~ \| ]] && continue
    
    # 新格式: 组件名|官方源|国内镜像|文件名|校验码URL|校验码类型|备用源|重命名目录
    local name=$(echo "$line" | cut -d'|' -f1)
    local official_url=$(echo "$line" | cut -d'|' -f2 | sed "s|\${MIRROR_BASE_URL}|${MIRROR_BASE_URL}|g" | sed "s|\${GITHUB_ACCELERATOR_URL}|${GITHUB_ACCELERATOR_URL}|g")
    local china_url=$(echo "$line" | cut -d'|' -f3 | sed "s|\${MIRROR_BASE_URL}|${MIRROR_BASE_URL}|g" | sed "s|\${GITHUB_ACCELERATOR_URL}|${GITHUB_ACCELERATOR_URL}|g")
    local filename_template=$(echo "$line" | cut -d'|' -f4)
    local checksum_url_template=$(echo "$line" | cut -d'|' -f5 | sed "s|\${MIRROR_BASE_URL}|${MIRROR_BASE_URL}|g" | sed "s|\${GITHUB_ACCELERATOR_URL}|${GITHUB_ACCELERATOR_URL}|g")
    local checksum_type=$(echo "$line" | cut -d'|' -f6)
    local fallback_url_template=$(echo "$line" | cut -d'|' -f7 | sed "s|\${MIRROR_BASE_URL}|${MIRROR_BASE_URL}|g" | sed "s|\${GITHUB_ACCELERATOR_URL}|${GITHUB_ACCELERATOR_URL}|g")
    local rename_dir_template=$(echo "$line" | cut -d'|' -f8)
    
    # 替换架构变量
    official_url=$(echo "$official_url" | sed "s/{arch_i}/${SYS_ARCH_I}/g" | sed "s/{arch_n}/${SYS_ARCH_N}/g" | sed "s/{arch_m}/${SYS_ARCH_M}/g" | sed "s/{glibc_tag}/${GLIBC_TAG}/g")
    china_url=$(echo "$china_url" | sed "s/{arch_i}/${SYS_ARCH_I}/g" | sed "s/{arch_n}/${SYS_ARCH_N}/g" | sed "s/{arch_m}/${SYS_ARCH_M}/g" | sed "s/{glibc_tag}/${GLIBC_TAG}/g")
    filename_template=$(echo "$filename_template" | sed "s/{arch_i}/${SYS_ARCH_I}/g" | sed "s/{arch_n}/${SYS_ARCH_N}/g" | sed "s/{arch_m}/${SYS_ARCH_M}/g" | sed "s/{glibc_tag}/${GLIBC_TAG}/g")
    
    if [[ "$name" == "$component" ]]; then
      found=1
      local ver=$(get_version "$component")
      
      if [ -z "$ver" ]; then
        log WARN "Version not found for component: $component"
        return 1
      fi
      
      # 选择镜像源（国内镜像缺失时回退官方源，避免空 URL 走一次注定失败的下载）
      local url_template
      if [[ "$mirror_mode" == "china" ]] && [ -n "$china_url" ]; then
        url_template="$china_url"
      else
        url_template="$official_url"
      fi
      
      local download_info=$(build_download_url "$url_template" "$filename_template" "$ver")
      local url=$(echo "$download_info" | cut -d'|' -f1)
      local filename=$(echo "$download_info" | cut -d'|' -f2)

      # GitHub archive URLs: in China mode prefer codeload, which serves the
      # same bytes and avoids github.com when it is blocked or slow. Release
      # assets are not rewritten; codeload cannot serve them and the tag
      # archive is not equivalent.
      if [[ "$mirror_mode" == "china" ]]; then
        local codeload_url
        codeload_url=$(github_codeload_url "$url")
        [ -n "$codeload_url" ] && url="$codeload_url"
      fi
      
      # 构建校验码 URL
      local checksum_url=""
      if [ -n "$checksum_url_template" ]; then
        checksum_url=$(echo "$checksum_url_template" | sed "s/{ver}/$ver/g")
        local ver_dash="${ver//_/-}"
        checksum_url=$(echo "$checksum_url" | sed "s/{ver_dash}/$ver_dash/g")
        local ver_underscore=$(echo "$ver" | sed 's/\./_/g')
        checksum_url=$(echo "$checksum_url" | sed "s/{ver_underscore}/$ver_underscore/g")
      fi
      
      log INFO "Component: $component, Version: $ver, Mirror: $mirror_mode"
      
      # 尝试下载
      if download_file "$url" "$filename" "$checksum_url" "$checksum_type"; then
        return 0
      fi
      
      # 如果国内镜像失败，尝试官方源（国内镜像非空才需要这次回退）
      if [[ "$mirror_mode" == "china" ]] && [ -n "$china_url" ] && [ "$china_url" != "$official_url" ]; then
        log WARN "China mirror failed, trying official source..."
        download_info=$(build_download_url "$official_url" "$filename_template" "$ver")
        url=$(echo "$download_info" | cut -d'|' -f1)
        if download_file "$url" "$filename" "$checksum_url" "$checksum_type"; then
          return 0
        fi
      fi
      
      # 尝试备用源 (如 GitHub)
      if [ -n "$fallback_url_template" ]; then
        log WARN "Primary sources failed, trying fallback (GitHub)..."
        local fallback_url=$(echo "$fallback_url_template" | sed "s/{ver}/$ver/g")
        local ver_dash="${ver//./-}"
        fallback_url=$(echo "$fallback_url" | sed "s/{ver_dash}/$ver_dash/g")
        local ver_underscore=$(echo "$ver" | sed 's/\./_/g')
        fallback_url=$(echo "$fallback_url" | sed "s/{ver_underscore}/$ver_underscore/g")
        
        # 备用源也复用完整下载/校验逻辑，避免 HTML 错误页或残缺文件被误判成功
        if download_file "$fallback_url" "$filename" "$checksum_url" "$checksum_type"; then
          # 如果需要重命名解压目录
          if [ -n "$rename_dir_template" ]; then
            local expected_dir=$(echo "$rename_dir_template" | sed "s/{ver}/$ver/g")
            expected_dir=$(echo "$expected_dir" | sed "s/{ver_dash}/$ver_dash/g")
            expected_dir=$(echo "$expected_dir" | sed "s/{ver_underscore}/$ver_underscore/g")
            local archive_name=$(tar -tzf "$filename" 2>/dev/null | head -1 | cut -d'/' -f1)
            if [ -n "$archive_name" ] && [ "$archive_name" != "$expected_dir" ]; then
              tar -xzf "$filename" 2>/dev/null
              if [ -d "$archive_name" ]; then
                mv "$archive_name" "$expected_dir"
                tar -czf "$filename" "$expected_dir"
                rm -rf "$expected_dir"
                log INFO "Renamed archive directory: $archive_name -> $expected_dir"
              fi
            fi
          fi
          return 0
        fi
      fi
      
      return 1
    fi
  done < "${SOURCES_FILE}"
  
  if [ $found -eq 0 ]; then
    log ERROR "Component not found in sources.conf: $component"
    return 1
  fi
}

# ============================================
# 列出所有可用组件
# ============================================
list_components() {
  printf "%b" "${CYAN}Available components:${NC}\n"
  echo ""
  printf "%-20s %-12s %-15s %s\n" "Component" "Version" "Mirrors" "Checksum"
  printf "%-20s %-12s %-15s %s\n" "---------" "-------" "-------" "--------"
  
  while IFS= read -r line; do
    [[ "$line" =~ ^#.*$ ]] && continue
    [[ -z "$line" ]] && continue
    [[ ! "$line" =~ \| ]] && continue
    
    local name=$(echo "$line" | cut -d'|' -f1)
    local official_url=$(echo "$line" | cut -d'|' -f2 | sed "s|\${MIRROR_BASE_URL}|${MIRROR_BASE_URL}|g" | sed "s|\${GITHUB_ACCELERATOR_URL}|${GITHUB_ACCELERATOR_URL}|g")
    local china_url=$(echo "$line" | cut -d'|' -f3 | sed "s|\${MIRROR_BASE_URL}|${MIRROR_BASE_URL}|g" | sed "s|\${GITHUB_ACCELERATOR_URL}|${GITHUB_ACCELERATOR_URL}|g")
    local checksum_type=$(echo "$line" | cut -d'|' -f6)
    
    # 替换架构变量
    official_url=$(echo "$official_url" | sed "s/{arch_i}/${SYS_ARCH_I}/g" | sed "s/{arch_n}/${SYS_ARCH_N}/g" | sed "s/{arch_m}/${SYS_ARCH_M}/g" | sed "s/{glibc_tag}/${GLIBC_TAG}/g")
    china_url=$(echo "$china_url" | sed "s/{arch_i}/${SYS_ARCH_I}/g" | sed "s/{arch_n}/${SYS_ARCH_N}/g" | sed "s/{arch_m}/${SYS_ARCH_M}/g" | sed "s/{glibc_tag}/${GLIBC_TAG}/g")
    local ver=$(get_version "$name")
    
    local mirror_status=""
    if [[ -z "$china_url" || "$official_url" == "$china_url" ]]; then
      mirror_status="official only"
    else
      mirror_status="official + china"
    fi
    
    local checksum_status="${checksum_type:-none}"
    
    if [ -n "$ver" ]; then
      printf "%-20s %-12s %-15s %s\n" "$name" "v$ver" "$mirror_status" "$checksum_status"
    else
      printf "%-20s %-12s %-15s %s\n" "$name" "N/A" "$mirror_status" "$checksum_status"
    fi
  done < "${SOURCES_FILE}"
}

# ============================================
# 下载所有组件
# ============================================
download_all() {
  local mirror_mode=$1
  local total=0
  local success=0
  local failed=0
  
  log INFO "Starting download all components (mirror: $mirror_mode)..."
  
  while IFS= read -r line; do
    [[ "$line" =~ ^#.*$ ]] && continue
    [[ -z "$line" ]] && continue
    [[ ! "$line" =~ \| ]] && continue
    
    local name=$(echo "$line" | cut -d'|' -f1)
    
    total=$((total+1))
    if download_component "$name" "$mirror_mode"; then
      success=$((success+1))
    else
      failed=$((failed+1))
    fi
    echo ""
  done < "${SOURCES_FILE}"
  
  echo ""
  log INFO "Download completed: Total=$total, Success=$success, Failed=$failed"
  # explicit if (not '&&' list): safe under set -e on the success path
  if [ ${failed} -gt 0 ]; then
    log WARN "${failed} component(s) failed to download"
    return 1
  fi
}

# ============================================
# 下载常用组件
# ============================================
download_common() {
  local mirror_mode=$1
  local failed=0
  log INFO "Downloading common components (mirror: $mirror_mode)..."
  
  # Web 核心组件
  local components=(
    "nginx"
    "openssl"
    "pcre"
    "nghttp2"
    "php"
    "curl"
    "freetype"
    "libsodium"
    "libzip"
    "argon2"
    "redis"
    "memcached"
    "libmemcached"
    "tcmalloc"
    "luajit2"
    "lua-nginx-module"
    "lua-resty-core"
    "lua-resty-lrucache"
    "pecl-redis"
    "pecl-memcached"
    "phpmyadmin"
    "cacert"
    # Database: the installer's default (db_option 1 = MySQL 9.7). Without a
    # database this set cannot install the M in LNMP, and --common is exactly
    # what include/download.sh points a failed downloader at - so following
    # that hint on a failed DB download used to fail a second time on the
    # same file. Other versions remain one named download away:
    #   ./download_sources.sh mariadb118
    "mysql97"
  )
  
  for comp in "${components[@]}"; do
    if ! download_component "$comp" "$mirror_mode"; then
      failed=$((failed+1))
    fi
    echo ""
  done
  if [ ${failed} -gt 0 ]; then
    log WARN "${failed} component(s) failed to download"
    return 1
  fi
}

# ============================================
# 显示帮助
# ============================================
show_help() {
  echo "Usage: $0 [OPTIONS] [COMPONENTS...]"
  echo ""
  echo "Download components from official sources or China mirrors to src/ directory."
  echo ""
  echo "Options:"
  echo "  --all          Download all components"
  echo "  --common       Download commonly used components only"
  echo "  --list         List all available components"
  echo "  --check        Check which files already exist"
  echo "  --china        Force use China mirrors"
  echo "  --official     Force use official sources"
  echo "  --no-verify    Skip checksum verification"
  echo "  -h, --help     Show this help message"
  echo ""
  echo "Environment Variables:"
  echo "  MIRROR_MODE      Set to 'china', 'official', or 'auto' (default: auto)"
  echo "  VERIFY_CHECKSUM  Set to 'yes' or 'no' (default: yes)"
  echo ""
  echo "Checksum Verification:"
  echo "  Supported types: sha256, sha1, md5, asc (PGP signature)"
  echo "  PGP verification requires gnupg and imported keys"
  echo ""
  echo "Examples:"
  echo "  $0 nginx php redis          # Download specific components"
  echo "  $0 --all                    # Download all components"
  echo "  $0 --common                 # Download common components"
  echo "  $0 --china nginx            # Download using China mirror"
  echo "  $0 --no-verify nginx        # Skip checksum verification"
  echo "  VERIFY_CHECKSUM=no $0 --all # Disable verification for all"
}

# ============================================
# 检查已有文件
# ============================================
check_existing() {
  printf "%b" "${CYAN}Existing files in src/ directory:${NC}\n"
  echo ""
  
  if [ ! -d "${SRC_DIR}" ]; then
    echo "src/ directory does not exist."
    return
  fi
  
  local count=0
  local total_size=0
  
  for f in "${SRC_DIR}"/*; do
    if [ -f "$f" ]; then
      local filename=$(basename "$f")
      local size=$(stat -c%s "$f" 2>/dev/null || echo "0")
      local size_mb=$((size / 1024 / 1024))
      printf "%-40s %6d MB\n" "$filename" "$size_mb"
      count=$((count+1))
      total_size=$((total_size+size))
    fi
  done
  
  echo ""
  local total_mb=$((total_size / 1024 / 1024))
  echo "Total: $count files, ${total_mb} MB"
}

# ============================================
# 主程序
# ============================================
main() {
  # 检查必要文件
  if [ ! -f "${SOURCES_FILE}" ]; then
    printf "%b" "${RED}ERROR: sources.conf not found${NC}\n"
    exit 1
  fi
  
  # 创建 src 目录
  mkdir -p "${SRC_DIR}"
  
  # 加载版本信息
  load_versions
  
  # 初始化日志
  echo "=== Download started at $(date) ===" > "${LOG_FILE}"
  
  # 解析参数
  local components=()
  local mode="select"
  local force_mirror=""
  
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        show_help
        exit 0
        ;;
      --list)
        list_components
        exit 0
        ;;
      --all)
        mode="all"
        shift
        ;;
      --common)
        mode="common"
        shift
        ;;
      --check)
        check_existing
        exit 0
        ;;
      --china)
        force_mirror="china"
        shift
        ;;
      --official)
        force_mirror="official"
        shift
        ;;
      --no-verify)
        VERIFY_CHECKSUM="no"
        shift
        ;;
      -*)
        printf "%b" "${RED}Unknown option: ${NC}\n"
        show_help
        exit 1
        ;;
      *)
        components+=("$1")
        shift
        ;;
    esac
  done
  
  # 确定镜像模式，并顺带定下 GitHub 下载走哪条路。
  #
  # 国家只需要检测一次：以前 get_mirror_mode 在命令替换（子 shell）里跑，
  # 检测结果带不出来，下载层于是不知道自己在境内还是境外。这里让检测
  # 留在当前 shell，把结果写进 OUTIP_STATE（见 include/gh_direct.sh）。
  local mirror_mode
  if [ -n "$force_mirror" ]; then
    mirror_mode="$force_mirror"
  elif [ "${MIRROR_MODE}" = "china" ] || [ "${MIRROR_MODE}" = "official" ]; then
    mirror_mode="${MIRROR_MODE}"
  else
    log INFO "Detecting IP location..."
    local location
    location=$(detect_location)
    log INFO "Detected location: $location"
    OUTIP_STATE="$location"
    if [ "$location" = "CN" ]; then
      mirror_mode="china"
    else
      mirror_mode="official"
    fi
  fi
  # 境内先固定 IP/加速器，境外先直连。强制 china 按境内处理；强制
  # official 不猜国家，保持"不确定"的保守默认（仍先试固定 IP）。
  if [ "$mirror_mode" = "china" ]; then
    OUTIP_STATE=CN
  fi
  export OUTIP_STATE
  
  log INFO "Using mirror mode: $mirror_mode"
  log INFO "Checksum verification: $VERIFY_CHECKSUM"
  
  # 执行下载
  case "$mode" in
    all)
      download_all "$mirror_mode" || exit 1
      ;;
    common)
      download_common "$mirror_mode" || exit 1
      ;;
    select)
      if [ ${#components[@]} -eq 0 ]; then
        show_help
        exit 1
      fi
      local select_failed=0
      for comp in "${components[@]}"; do
        if ! download_component "$comp" "$mirror_mode"; then
          select_failed=$((select_failed+1))
        fi
        echo ""
      done
      if [ ${select_failed} -gt 0 ]; then
        log WARN "${select_failed} component(s) failed to download"
        exit 1
      fi
      ;;
  esac
  
  echo ""
  log INFO "Done. Log file: ${LOG_FILE}"
}

# Run only when executed, not when sourced (tools/test_offline.sh sources
# this file to exercise verify_checksum offline).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
