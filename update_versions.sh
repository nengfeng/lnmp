#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Description: Auto-update component versions in versions.txt
#
# Strategy:
#   - Minor/patch updates (e.g., 8.5.3 → 8.5.4): auto-apply
#   - Major/LTS updates (e.g., 8.4 → 8.6): notify only
#   - Dry-run by default, use --apply to write changes
#
# Usage:
#   ./update_versions.sh                          # Check only (dry-run)
#   ./update_versions.sh --apply                  # Apply minor updates
#   ./update_versions.sh --apply --checksums      # ...and re-pin checksums
#       (runs update_checksums.sh after; version pins and component checksum
#        pins must move together or verification silently drops to
#        upstream-only for the bumped component)

export PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
current_dir=$(dirname "$(readlink -f "$0")")
cd "${current_dir}"

apply_changes="n"
with_checksums="n"
for arg in "$@"; do
  case "$arg" in
    --apply) apply_changes="y";;
    --checksums) with_checksums="y";;
  esac
done

. ./include/color.sh 2>/dev/null || true
. ./versions.txt

# Helper: fetch GitHub tags atom feed and extract version tags
# Usage: gh_tags <owner/repo> [filter_regex]
# Outputs: newest stable version tag (without v prefix, rc/alpha/beta excluded)
gh_tags() {
  local repo="$1" filter="${2:-^[0-9]}"
  curl -sL --connect-timeout 10 --max-time 20 \
    "https://github.com/${repo}/tags.atom" 2>/dev/null | \
    grep "<title>" | grep -vE "(alpha|beta|rc|RC|dev)" | \
    grep -oP "<title>v?\K[0-9][0-9.]*" | \
    grep -E "$filter" | \
    sort -V | tail -1
}

# Helper: fetch GitHub tags atom feed and return EVERY numeric tag it lists,
# stable and pre-release alike, one per line.
#
# The lua group needs both views of one repo: LNMP ships rc builds of
# lua-nginx-module and lua-resty-core as production, so "latest" has to mean
# "newest tag, rc included". Deriving the two views from two separate requests
# for the same URL meant a single rate-limited or flaky response could drop
# the rc half — the atom feeds are unauthenticated (60 req/h per IP) and this
# script makes a dozen of them, so that was not hypothetical. The stable and rc
# views then disagreed, the check silently degraded to stable-only, and the
# report read "0.10.32rc5 (最新: 0.10.31)" while still counting as up to date.
# One fetch, two views, always consistent.
# Usage: gh_tags_all <owner/repo>
gh_tags_all() {
  curl -sL --connect-timeout 10 --max-time 20 \
    "https://github.com/${1}/tags.atom" 2>/dev/null | \
    grep "<title>" | grep -vE "(alpha|beta|dev)" | \
    grep -oP "<title>v?\K[0-9][0-9.]*[a-z0-9]*"
}

# Helper: fetch GitHub releases atom feed and extract latest version
# Usage: gh_release_latest <owner/repo>
# Outputs: newest stable release tag (without v prefix, rc/alpha/beta excluded)
gh_release_latest() {
  local repo="$1"
  curl -sL --connect-timeout 10 --max-time 20 \
    "https://github.com/${repo}/releases.atom" 2>/dev/null | \
    grep "<title>" | grep -vE "(alpha|beta|rc|RC|dev)" | \
    grep -oP "<title>v?\K[0-9][0-9.]*" | \
    sort -V | tail -1
}

# Counters
total=0
up_to_date=0
minor_updated=0
major_available=0
check_failed=0

# Results storage
results=""

# Helper: compare version strings (returns 1 if $1 < $2)
version_lt() {
  [ "$(printf '%s\n' "$1" "$2" | sort -V | head -n1)" == "$1" ] && [ "$1" != "$2" ]
}

# Helper: get major.minor from version
major_minor() {
  echo "$1" | awk -F. '{print $1"."$2}'
}

# Helper: classify update type
# For major version tracking: only first number is "major"
# Returns: "same" "minor" "major" "older"
classify_update() {
  local current="$1" latest="$2"
  [[ "$current" == "$latest" ]] && echo "same" && return

  # Direction first: if current is not older than latest, it is a downgrade
  # (or already covered by "same" above), never an upgrade. Without this the
  # "major" branch below fired on cur_major > lat_major too, misreporting a
  # rollback (e.g. 9.7.2 vs 8.4.11) as "major update available".
  if ! version_lt "$current" "$latest"; then
    echo "older"
    return
  fi

  local cur_major=$(echo "$current" | cut -d. -f1)
  local lat_major=$(echo "$latest" | cut -d. -f1)

  if [ "$cur_major" != "$lat_major" ]; then
    echo "major"  # Different major version (e.g., PHP 8.4 → 8.5)
  else
    echo "minor"  # Same major, newer (e.g., PHP 8.5.3 → 8.5.4)
  fi
}

# Helper: rc-aware version less-than
# sort -V ranks 0.10.32rc4 AFTER 0.10.32, but semantically an rc precedes
# the stable release of the same base version
ver_lt_rc() {
  local a="$1" b="$2"
  [[ "$a" == "$b" ]] && return 1
  local a_base="${a%%rc*}" b_base="${b%%rc*}"
  if [ "$a_base" == "$b_base" ]; then
    # Same base version: rc < stable, and rcN < rcM by their N/M numbers.
    # (The previous form only caught "rc vs non-rc", so rc4 < rc5 silently
    # returned false and an rc bump was misreported as "up to date".)
    local a_rc="${a#*rc}" b_rc="${b#*rc}"
    if [[ "$a" == *rc* ]] && [[ "$b" == *rc* ]]; then
      [ "$a_rc" -lt "$b_rc" ] 2>/dev/null
    else
      [[ "$a" == *rc* ]] && [[ "$b" != *rc* ]]
    fi
  else
    version_lt "$a_base" "$b_base"
  fi
}

# Helper: check latest version from URL pattern
# Usage: check_latest <name> <current> <url> <regex> [sort_cmd] <versions_var>
check_latest() {
  local name="$1" current="$2" url="$3" regex="$4" sort_cmd="${5:-sort -V | tail -1}" varname="$6"
  total=$((total + 1))

  local latest
  # No `eval "$sort_cmd"` here. All 11 call sites pass the identical literal
  # pipeline, so the eval bought no flexibility - only a code path where a
  # future caller-supplied string would be executed as shell. Map the one
  # accepted value explicitly and REFUSE anything else loudly, so adding a
  # new sorter is a deliberate edit rather than something that silently works
  # through eval (or silently executes something).
  case "${sort_cmd}" in
    "sort -V | tail -1"|"") ;;
    *)
      results="${results}⚠️  ${name}: unsupported sort_cmd '${sort_cmd}'\n"
      check_failed=$((check_failed + 1))
      return
      ;;
  esac
  latest=$(curl -sL --connect-timeout 10 --max-time 20 "$url" 2>/dev/null | grep -oP "$regex" | sort -V | tail -1)

  if [ -z "$latest" ]; then
    results="${results}⚠️  ${name}: 无法获取最新版本 (当前: ${current})\n"
    check_failed=$((check_failed + 1))
    return
  fi

  # Remove 'v' prefix if present
  latest="${latest#v}"
  current="${current#v}"

  if [[ "$current" == "$latest" ]]; then
    results="${results}✅ ${name}: ${current} (最新)\n"
    up_to_date=$((up_to_date + 1))
    return
  fi

  local update_type=$(classify_update "$current" "$latest")

  case "$update_type" in
    minor)
      # Minor/patch update
      results="${results}🔄 ${name}: ${current} → ${latest} (小版本更新)\n"
      minor_updated=$((minor_updated + 1))
      if [[ "$apply_changes" == "y" ]]; then
        if [ -n "$varname" ]; then
          sed -i "s/^${varname}=.*/${varname}=${latest}/" versions.txt
          results="${results}   ✏️  已更新 ${varname}=${latest}\n"
        fi
      fi
      ;;
    major)
      results="${results}🆕 ${name}: ${current} → ${latest} (大版本更新，请手动确认)\n"
      major_available=$((major_available + 1))
      ;;
    *)
      results="${results}ℹ️  ${name}: ${current} (最新: ${latest})\n"
      up_to_date=$((up_to_date + 1))
      ;;
  esac
}

# ============================================
# Check each component
# ============================================

echo "${CCYAN}检查组件版本更新...${CEND}"
echo ""

# --- Nginx: stable only (even middle number) ---
nginx_stable=$(curl -sL --connect-timeout 10 --max-time 20 \
  "https://nginx.org/en/download.html" 2>/dev/null | \
  grep -oP 'Stable version.*?nginx-\K[0-9]+\.[0-9]+\.[0-9]+' | head -1)
if [ -n "$nginx_stable" ]; then
  total=$((total + 1))
  if [[ "$nginx_ver" == "$nginx_stable" ]]; then
    results="${results}✅ Nginx (stable): ${nginx_ver} (最新)\n"
    up_to_date=$((up_to_date + 1))
  elif version_lt "$nginx_ver" "$nginx_stable"; then
    results="${results}🔄 Nginx (stable): ${nginx_ver} → ${nginx_stable} (小版本更新)\n"
    minor_updated=$((minor_updated + 1))
    if [[ "$apply_changes" == "y" ]]; then
      sed -i "s/^nginx_ver=.*/nginx_ver=${nginx_stable}/" versions.txt
      results="${results}   ✏️  已更新 nginx_ver=${nginx_stable}\n"
    fi
  else
    results="${results}✅ Nginx (stable): ${nginx_ver} (最新: ${nginx_stable})\n"
    up_to_date=$((up_to_date + 1))
  fi
else
  results="${results}⚠️  Nginx (stable): 无法检测\n"
  check_failed=$((check_failed + 1))
fi

check_latest "OpenResty" "$openresty_ver" \
  "https://openresty.org/en/download.html" '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "sort -V | tail -1" openresty_ver

# --- Databases ---
# MySQL
check_latest "MySQL 9.7" "$mysql97_ver" \
  "https://dev.mysql.com/downloads/mysql/9.7.html" \
  'mysql-\K9\.7\.\d+(\.\d+)?' "sort -V | tail -1" mysql97_ver

# MySQL Innovation release (year.month). Experimental, not LTS. This tracks
# only the 26.10 series; a 26.11+ release needs a new experimental option and
# source entry instead of silently relabeling 26.10.
check_latest "MySQL 26.10 (Innovation)" "$mysql2610_ver" \
  "https://dev.mysql.com/downloads/mysql/26.10.html" \
  'mysql-\K26\.10\.\d+(\.\d+)?' "sort -V | tail -1" mysql2610_ver

check_latest "MySQL 8.4" "$mysql84_ver" \
  "https://dev.mysql.com/downloads/mysql/8.4.html" \
  'mysql-\K8\.4\.\d+(\.\d+)?' "sort -V | tail -1" mysql84_ver

check_latest "MySQL 8.0" "$mysql80_ver" \
  "https://dev.mysql.com/downloads/mysql/8.0.html" \
  'mysql-\K8\.0\.\d+' "sort -V | tail -1" mysql80_ver

# MariaDB - use REST API and filter status=="stable" (Preview/RC excluded,
# otherwise a tracked series could jump to a non-GA release with no tarball)
mariadb_json=$(curl -sL --connect-timeout 10 --max-time 20 \
  "https://downloads.mariadb.org/rest-api/mariadb/all-releases/?olderReleases=false" 2>/dev/null)
if [ -n "$mariadb_json" ]; then
  for mdb_series in "12.3" "11.8" "11.4" "10.11"; do
    total=$((total + 1))
    mdb_latest=$(echo "$mariadb_json" | python3 -c "
import json,sys
series='${mdb_series}'
try:
    rels=json.load(sys.stdin).get('releases',[])
except Exception:
    sys.exit()
stable=[r['release_number'] for r in rels
        if r.get('status')=='stable' and str(r.get('release_number','')).startswith(series+'.')]
if stable:
    print(max(stable, key=lambda v:[int(x) for x in v.split('.')]))" 2>/dev/null)
    # ${!name} indirect read, not `eval "x=\$..."` - same result, no eval
    _mdb_var="mariadb${mdb_series/./}_ver"
    mdb_current="${!_mdb_var}"
    if [ -n "$mdb_latest" ]; then
      if [[ "$mdb_current" == "$mdb_latest" ]]; then
        results="${results}✅ MariaDB ${mdb_series}: ${mdb_current} (最新)\n"
        up_to_date=$((up_to_date + 1))
      elif version_lt "$mdb_current" "$mdb_latest"; then
        results="${results}🔄 MariaDB ${mdb_series}: ${mdb_current} → ${mdb_latest} (小版本更新)\n"
        minor_updated=$((minor_updated + 1))
        [[ "$apply_changes" == "y" ]] && sed -i "s/^mariadb${mdb_series/./}_ver=.*/mariadb${mdb_series/./}_ver=${mdb_latest}/" versions.txt
      else
        results="${results}✅ MariaDB ${mdb_series}: ${mdb_current} (最新: ${mdb_latest})\n"
        up_to_date=$((up_to_date + 1))
      fi
    else
      results="${results}⚠️  MariaDB ${mdb_series}: 无法解析版本\n"
      check_failed=$((check_failed + 1))
    fi
  done
else
  results="${results}⚠️  MariaDB: 无法获取版本信息\n"
  check_failed=$((check_failed + 4))
fi

# PostgreSQL - use official versions.json API
pgsql_json=$(curl -sL --connect-timeout 10 --max-time 20 \
  "https://www.postgresql.org/versions.json" 2>/dev/null)
if [ -n "$pgsql_json" ]; then
  for pg_major in 16 17 18 19; do
    total=$((total + 1))
    pg_latest=$(echo "$pgsql_json" | python3 -c "
import json,sys
for v in json.load(sys.stdin):
    if v['major']=='${pg_major}': print(v['major']+'.'+v.get('latestMinor','0'))" 2>/dev/null)
    # ${!name} indirect read, not `eval "x=\$..."` - same result, no eval
    _pg_var="pgsql${pg_major}_ver"
    pg_current="${!_pg_var}"
    if [ -n "$pg_latest" ]; then
      if [[ "$pg_current" == "$pg_latest" ]]; then
        results="${results}✅ PostgreSQL ${pg_major}: ${pg_current} (最新)\n"
        up_to_date=$((up_to_date + 1))
      elif version_lt "$pg_current" "$pg_latest"; then
        results="${results}🔄 PostgreSQL ${pg_major}: ${pg_current} → ${pg_latest} (小版本更新)\n"
        minor_updated=$((minor_updated + 1))
        [[ "$apply_changes" == "y" ]] && sed -i "s/^pgsql${pg_major}_ver=.*/pgsql${pg_major}_ver=${pg_latest}/" versions.txt
      else
        results="${results}✅ PostgreSQL ${pg_major}: ${pg_current} (最新: ${pg_latest})\n"
        up_to_date=$((up_to_date + 1))
      fi
    else
      results="${results}⚠️  PostgreSQL ${pg_major}: 无法解析版本\n"
      check_failed=$((check_failed + 1))
    fi
  done
else
  results="${results}⚠️  PostgreSQL: 无法获取版本信息\n"
  check_failed=$((check_failed + 3))
fi

# --- PHP (web scraping tags atom for all active branches) ---
php_atom=$(curl -sL --connect-timeout 10 --max-time 20 \
  "https://github.com/php/php-src/tags.atom" 2>/dev/null)
for php_major in "8.3" "8.4" "8.5" "8.6"; do
  total=$((total + 1))
  php_latest=$(echo "$php_atom" | grep "<title>" | grep -vE "(alpha|beta|RC|rc|dev)" | \
    grep -oP "<title>(php-|PHP )\K${php_major}\.[0-9]+" | \
    sort -V | tail -1)
  # ${!name} indirect read, not `eval "x=\$..."` - same result, no eval
  _php_var="php${php_major/./}_ver"
  php_current="${!_php_var}"
  if [ -n "$php_latest" ]; then
    if [[ "$php_current" == "$php_latest" ]]; then
      results="${results}✅ PHP ${php_major}: ${php_current} (最新)\n"
      up_to_date=$((up_to_date + 1))
    elif version_lt "$php_current" "$php_latest"; then
      results="${results}🔄 PHP ${php_major}: ${php_current} → ${php_latest} (小版本更新)\n"
      minor_updated=$((minor_updated + 1))
      [[ "$apply_changes" == "y" ]] && sed -i "s/^php${php_major/./}_ver=.*/php${php_major/./}_ver=${php_latest}/" versions.txt
    else
      results="${results}✅ PHP ${php_major}: ${php_current} (最新: ${php_latest})\n"
      up_to_date=$((up_to_date + 1))
    fi
  else
    # Distinguish "the feed fetch itself failed" from "the feed is fine but has
    # no stable tag for this branch". tags.atom only lists a few most-recent
    # stable tags, so an EOL/maintenance branch (e.g. PHP 8.3) drops off it and
    # yields no match even though the fetch succeeded.
    if [ -z "$php_atom" ]; then
      results="${results}⚠️  PHP ${php_major}: 无法获取 (tags.atom 抓取失败/为空，请检查网络)\n"
    else
      results="${results}⚠️  PHP ${php_major}: 无法获取 (官方 tags.atom 无该版本稳定 tag：feed 仅列最近少量 tag，此分支多已 EOL/维护期、近期无新发布)\n"
    fi
    check_failed=$((check_failed + 1))
  fi
done

# --- curl ---
check_latest "curl" "$curl_ver" \
  "https://curl.se/download.html" \
  '[0-9]+\.[0-9]+\.[0-9]+' "sort -V | tail -1" curl_ver

# --- freetype (PHP GD dependency; official source on savannah) ---
check_latest "freetype" "$freetype_ver" \
  "https://download.savannah.gnu.org/releases/freetype/" \
  'freetype-\K[0-9]+\.[0-9]+\.[0-9]+(?=\.tar\.gz)' "sort -V | tail -1" freetype_ver

# --- libsodium (web scraping) ---
libsodium_latest=$(curl -sL --connect-timeout 10 --max-time 20 \
  "https://github.com/jedisct1/libsodium/releases" 2>/dev/null | \
  grep -oP "/jedisct1/libsodium/releases/tag/\K[0-9][0-9.]*" | \
  sort -V | tail -1)
if [ -n "$libsodium_latest" ]; then
  total=$((total + 1))
  if [[ "$libsodium_ver" == "$libsodium_latest" ]]; then
    results="${results}✅ libsodium: ${libsodium_ver} (最新)\n"
    up_to_date=$((up_to_date + 1))
  elif version_lt "$libsodium_ver" "$libsodium_latest"; then
    results="${results}🔄 libsodium: ${libsodium_ver} → ${libsodium_latest} (小版本更新)\n"
    minor_updated=$((minor_updated + 1))
    [[ "$apply_changes" == "y" ]] && sed -i "s/^libsodium_ver=.*/libsodium_ver=${libsodium_latest}/" versions.txt
  else
    results="${results}✅ libsodium: ${libsodium_ver} (最新: ${libsodium_latest})\n"
    up_to_date=$((up_to_date + 1))
  fi
else
  results="${results}⚠️  libsodium: 无法获取最新版本 (当前: ${libsodium_ver})\n"
  check_failed=$((check_failed + 1))
fi

# libiconv: skipped — PHP uses glibc iconv (no GNU libiconv download needed)

# --- memcached (web scraping tags page) ---
memcached_latest=$(gh_tags "memcached/memcached" "^[0-9]+\.[0-9]+\.[0-9]+$")
if [ -n "$memcached_latest" ]; then
  total=$((total + 1))
  if [[ "$memcached_ver" == "$memcached_latest" ]]; then
    results="${results}✅ memcached: ${memcached_ver} (最新)\n"
    up_to_date=$((up_to_date + 1))
  elif version_lt "$memcached_ver" "$memcached_latest"; then
    results="${results}🔄 memcached: ${memcached_ver} → ${memcached_latest} (小版本更新)\n"
    minor_updated=$((minor_updated + 1))
    if [[ "$apply_changes" == "y" ]]; then
      sed -i "s/^memcached_ver=.*/memcached_ver=${memcached_latest}/" versions.txt
      results="${results}   ✏️  已更新 memcached_ver=${memcached_latest}\n"
    fi
  else
    results="${results}✅ memcached: ${memcached_ver} (最新: ${memcached_latest})\n"
    up_to_date=$((up_to_date + 1))
  fi
else
  results="${results}⚠️  memcached: 无法获取最新版本 (当前: ${memcached_ver})\n"
  check_failed=$((check_failed + 1))
fi

# --- libmemcached ---
check_latest "libmemcached" "$libmemcached_ver" \
  "https://launchpad.net/libmemcached/+download" \
  'libmemcached-\K[0-9]+\.[0-9]+\.[0-9]+' "sort -V | tail -1" libmemcached_ver

# --- OpenSSL LTS (match same major.minor, e.g. 3.5.x when current is 3.5.5) ---
openssl_minor=$(echo "$openssl_ver" | cut -d. -f1,2)
check_latest "OpenSSL" "$openssl_ver" \
  "https://www.openssl.org/source/" \
  "openssl-\K${openssl_minor}\.[0-9]+" "sort -V | tail -1" openssl_ver

# --- PCRE2 (web scraping releases atom) ---
# Filter titles BEFORE extracting: the digit regex truncates at "-" so
# "PCRE2-10.46-RC1" would yield "10.46", and filtering after extraction
# can never match RC on a pure number string
pcre2_latest=$(curl -sL --connect-timeout 10 --max-time 20 \
  "https://github.com/PCRE2Project/pcre2/releases.atom" 2>/dev/null | \
  grep "<title>" | grep -viE "(alpha|beta|rc)" | \
  grep -oP "<title>PCRE2[ -]\K[0-9][0-9.]*" | \
  sort -V | tail -1)
if [ -n "$pcre2_latest" ]; then
  total=$((total + 1))
  if [[ "$pcre_ver" == "$pcre2_latest" ]]; then
    results="${results}✅ PCRE2: ${pcre_ver} (最新)\n"
    up_to_date=$((up_to_date + 1))
  elif version_lt "$pcre_ver" "$pcre2_latest"; then
    results="${results}🔄 PCRE2: ${pcre_ver} → ${pcre2_latest} (小版本更新)\n"
    minor_updated=$((minor_updated + 1))
    [[ "$apply_changes" == "y" ]] && sed -i "s/^pcre_ver=.*/pcre_ver=${pcre2_latest}/" versions.txt
  else
    results="${results}✅ PCRE2: ${pcre_ver} (最新: ${pcre2_latest})\n"
    up_to_date=$((up_to_date + 1))
  fi
else
  results="${results}⚠️  PCRE2: 无法获取版本信息\n"
  check_failed=$((check_failed + 1))
fi

# --- nghttp2 (curl HTTP/2 dependency) ---
check_latest "nghttp2" "$nghttp2_ver" \
  "https://github.com/nghttp2/nghttp2/releases.atom" \
  "<title>[^<]*v?\K[0-9]+\.[0-9]+\.[0-9]+" "sort -V | tail -1" nghttp2_ver

# --- libzip (PHP zip extension dependency) ---
check_latest "libzip" "$libzip_ver" \
  "https://libzip.org/download/" \
  'libzip-\K[0-9]+\.[0-9]+\.[0-9]+(?=\.tar\.gz)' "sort -V | tail -1" libzip_ver

# --- LuaJIT (web scraping tags atom) ---
luajit_latest=$(curl -sL --connect-timeout 10 --max-time 20 \
  "https://github.com/openresty/luajit2/tags.atom" 2>/dev/null | \
  grep -oP "<title>v\K2\.1-[0-9]+" | \
  sort -V | tail -1)
if [ -n "$luajit_latest" ]; then
  total=$((total + 1))
  if [[ "$luajit2_ver" == "$luajit_latest" ]]; then
    results="${results}✅ LuaJIT: ${luajit2_ver} (最新)\n"
    up_to_date=$((up_to_date + 1))
  elif version_lt "$luajit2_ver" "$luajit_latest"; then
    results="${results}🔄 LuaJIT: ${luajit2_ver} → ${luajit_latest} (小版本更新)\n"
    minor_updated=$((minor_updated + 1))
    [[ "$apply_changes" == "y" ]] && sed -i "s/^luajit2_ver=.*/luajit2_ver=${luajit_latest}/" versions.txt
  else
    results="${results}✅ LuaJIT: ${luajit2_ver} (最新: ${luajit_latest})\n"
    up_to_date=$((up_to_date + 1))
  fi
else
  results="${results}⚠️  LuaJIT: 无法获取版本信息\n"
  check_failed=$((check_failed + 1))
fi

# --- ngx_devel_kit (web scraping tags page) ---
ngx_devel_kit_latest=$(gh_tags "simpl/ngx_devel_kit" "^[0-9]+\.[0-9]+\.[0-9]+$")
if [ -n "$ngx_devel_kit_latest" ]; then
  total=$((total + 1))
  if [[ "$ngx_devel_kit_ver" == "$ngx_devel_kit_latest" ]]; then
    results="${results}✅ ngx_devel_kit: ${ngx_devel_kit_ver} (最新)\n"
    up_to_date=$((up_to_date + 1))
  elif version_lt "$ngx_devel_kit_ver" "$ngx_devel_kit_latest"; then
    results="${results}🔄 ngx_devel_kit: ${ngx_devel_kit_ver} → ${ngx_devel_kit_latest} (小版本更新)\n"
    minor_updated=$((minor_updated + 1))
    [[ "$apply_changes" == "y" ]] && sed -i "s/^ngx_devel_kit_ver=.*/ngx_devel_kit_ver=${ngx_devel_kit_latest}/" versions.txt
  else
    results="${results}✅ ngx_devel_kit: ${ngx_devel_kit_ver} (最新: ${ngx_devel_kit_latest})\n"
    up_to_date=$((up_to_date + 1))
  fi
else
  results="${results}⚠️  ngx_devel_kit: 无法获取版本信息 (当前: ${ngx_devel_kit_ver})\n"
  check_failed=$((check_failed + 1))
fi

# --- lua-nginx-module / lua-resty-core / lua-resty-lrucache (组合检查) ---
# 这三个组件有版本依赖关系，不能独立更新。
# lua-nginx-module 和 lua-resty-core 的版本必须配对使用。
#
# 已知兼容版本映射 (lua-nginx-module → lua-resty-core):
declare -A LUA_NGINX_RESTY_CORE_MAP
LUA_NGINX_RESTY_CORE_MAP=(
    ["0.10.16"]="0.1.17"
    ["0.10.17"]="0.1.17"
    ["0.10.18"]="0.1.18"
    ["0.10.19"]="0.1.19"
    ["0.10.20"]="0.1.20"
    ["0.10.21"]="0.1.21"
    ["0.10.22"]="0.1.22"
    ["0.10.23"]="0.1.23"
    ["0.10.24"]="0.1.24"
    ["0.10.25"]="0.1.25"
    ["0.10.26"]="0.1.27"
    ["0.10.27"]="0.1.28"
    ["0.10.28"]="0.1.29"
    ["0.10.29"]="0.1.32"
    ["0.10.30"]="0.1.33"
    ["0.10.31"]="0.1.34rc3"
    ["0.10.32rc1"]="0.1.35rc1"
    ["0.10.32rc2"]="0.1.35rc1"
    ["0.10.32rc3"]="0.1.35rc1"
    ["0.10.32rc4"]="0.1.35rc1"
    ["0.10.32rc5"]="0.1.35rc1"
    ["0.10.32rc6"]="0.1.35rc1"
    # rc7 adds the C-level "compress certificates set from ssl_certificate_by_lua*"
    # API; core rc2 exposes it as ngx.ssl.compress_certs(), so it needs rc7.
    ["0.10.32rc7"]="0.1.35rc2"
    # rc8 is the receiveuntil/timeout test-and-fix follow-up to rc7; core
    # rc3 is the matching core release for that module line.
    ["0.10.32rc8"]="0.1.35rc3"
)

_check_nginx_lua_group() {
    local cur_ngx="$lua_nginx_module_ver"
    local cur_core="$lua_resty_core_ver"
    local cur_lru="$lua_resty_lrucache_ver"
    local cur_cjson="$lua_cjson_ver"
    local tgt_ngx="$cur_ngx"   # target after updates
    local tgt_core="$cur_core"
    local tgt_lru="$cur_lru"
    local tgt_cjson="$cur_cjson"
    total=$((total + 4))

    # Fetch latest versions
    # One request per repo, two views off the same response (see gh_tags_all).
    local ngx_tags core_tags
    ngx_tags=$(gh_tags_all "openresty/lua-nginx-module")
    core_tags=$(gh_tags_all "openresty/lua-resty-core")

    local latest_lua_ngx latest_lua_ngx_rc
    latest_lua_ngx=$(printf '%s\n' "${ngx_tags}" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
    latest_lua_ngx_rc=$(printf '%s\n' "${ngx_tags}" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+rc[0-9]+$' | sort -V | tail -1)
    if [ -n "$latest_lua_ngx_rc" ] && ver_lt_rc "$latest_lua_ngx" "$latest_lua_ngx_rc"; then
        latest_lua_ngx="$latest_lua_ngx_rc"
    fi
    local latest_core latest_core_rc
    latest_core=$(printf '%s\n' "${core_tags}" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
    latest_core_rc=$(printf '%s\n' "${core_tags}" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+rc[0-9]+$' | sort -V | tail -1)
    if [ -n "$latest_core_rc" ] && ver_lt_rc "$latest_core" "$latest_core_rc"; then
        latest_core="$latest_core_rc"
    fi
    local latest_lru
    latest_lru=$(gh_tags "openresty/lua-resty-lrucache" "^[0-9]+\.[0-9]+(\.[0-9]+)?$")
    local latest_cjson
    latest_cjson=$(gh_tags "openresty/lua-cjson" "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$")

    # --- lua-nginx-module ---
    local ngx_updated="n"
    if [ -z "$latest_lua_ngx" ]; then
        results="${results}⚠️  lua-nginx-module: 无法获取版本信息\n"
        check_failed=$((check_failed + 1))
    elif [[ "$cur_ngx" == "$latest_lua_ngx" ]]; then
        results="${results}✅ lua-nginx-module: ${cur_ngx} (最新)\n"
        up_to_date=$((up_to_date + 1))
    elif ver_lt_rc "$cur_ngx" "$latest_lua_ngx"; then
        local matched_core="${LUA_NGINX_RESTY_CORE_MAP[$latest_lua_ngx]}"
        if [ -n "$matched_core" ]; then
            results="${results}🔄 lua-nginx-module: ${cur_ngx} → ${latest_lua_ngx} (有已知兼容 lua-resty-core ${matched_core})\n"
            minor_updated=$((minor_updated + 1))
            ngx_updated="y"
            tgt_ngx="$latest_lua_ngx"
            if version_lt "$tgt_core" "$matched_core"; then
                tgt_core="$matched_core"
            fi
        else
            results="${results}🆕 lua-nginx-module: ${cur_ngx} → ${latest_lua_ngx} (缺少兼容的 lua-resty-core 版本映射，请手动确认)\n"
            major_available=$((major_available + 1))
        fi
    elif [[ "$cur_ngx" == *rc* ]] && [[ "$latest_lua_ngx" != *rc* ]]; then
        # We run an rc build as production, and the feed handed us no rc tag at
        # all. "Not behind the stable line" is not evidence of being current, so
        # do not report it as up to date and do not name the stable line "最新".
        results="${results}⚠️  lua-nginx-module: 已装 ${cur_ngx}（rc 版本），但上游 rc 标签未能获取，无法确认是否为最新（稳定版最新为 ${latest_lua_ngx}）\n"
        check_failed=$((check_failed + 1))
    else
        results="${results}✅ lua-nginx-module: ${cur_ngx} (最新: ${latest_lua_ngx})\n"
        up_to_date=$((up_to_date + 1))
    fi

    # --- lua-resty-core ---
    # use cur_core (original) for display, tgt_core for final target
    if [ -z "$latest_core" ]; then
        results="${results}⚠️  lua-resty-core: 无法获取版本信息\n"
        check_failed=$((check_failed + 1))
    elif [[ "$tgt_core" == "$latest_core" && ( "$ngx_updated" == "y" || "$cur_core" == "$latest_core" ) ]]; then
        # already up to date (either originally, or via group update)
        local display="$tgt_core"
        if [[ "$ngx_updated" == "y" ]] && version_lt "$cur_core" "$tgt_core"; then
            results="${results}🔄 lua-resty-core: ${cur_core} → ${tgt_core} (随 lua-nginx-module 同步更新)\n"
            minor_updated=$((minor_updated + 1))
        else
            results="${results}✅ lua-resty-core: ${tgt_core} (最新)\n"
            up_to_date=$((up_to_date + 1))
        fi
    elif ver_lt_rc "$tgt_core" "$latest_core"; then
        # core has a newer version available
        if [[ "$ngx_updated" == "n" ]]; then
            local expected="${LUA_NGINX_RESTY_CORE_MAP[$cur_ngx]}"
            if [ -n "$expected" ] && version_lt "$cur_core" "$latest_core"; then
                if version_lt "$latest_core" "$expected"; then
                    results="${results}🔄 lua-resty-core: ${cur_core} → ${latest_core} (在兼容范围内)\n"
                    minor_updated=$((minor_updated + 1))
                    tgt_core="$latest_core"
                elif [[ "$latest_core" == "$expected" ]]; then
                    results="${results}✅ lua-resty-core: ${cur_core} (最新)\n"
                    up_to_date=$((up_to_date + 1))
                else
                    results="${results}🆕 lua-resty-core: ${cur_core} → ${latest_core} (可能不兼容 lua-nginx-module ${cur_ngx}，请手动确认)\n"
                    major_available=$((major_available + 1))
                fi
            else
                results="${results}🔄 lua-resty-core: ${cur_core} → ${latest_core}\n"
                minor_updated=$((minor_updated + 1))
                tgt_core="$latest_core"
            fi
        else
            # ngx was updated but core target still lags behind latest
            if version_lt "$tgt_core" "$latest_core"; then
                results="${results}🔄 lua-resty-core: ${cur_core} → ${tgt_core} (随 lua-nginx-module 同步更新，最新可用: ${latest_core})\n"
                minor_updated=$((minor_updated + 1))
            fi
        fi
    elif [[ "$cur_core" == *rc* ]] && [[ "$latest_core" != *rc* ]]; then
        # Same rc-channel caveat as lua-nginx-module above.
        results="${results}⚠️  lua-resty-core: 已装 ${cur_core}（rc 版本），但上游 rc 标签未能获取，无法确认是否为最新（稳定版最新为 ${latest_core}）\n"
        check_failed=$((check_failed + 1))
    else
        results="${results}✅ lua-resty-core: ${cur_core} (最新: ${latest_core})\n"
        up_to_date=$((up_to_date + 1))
    fi

    # --- lua-resty-lrucache ---
    if [ -z "$latest_lru" ]; then
        results="${results}⚠️  lua-resty-lrucache: 无法获取版本信息\n"
        check_failed=$((check_failed + 1))
    elif [[ "$cur_lru" == "$latest_lru" ]]; then
        results="${results}✅ lua-resty-lrucache: ${cur_lru} (最新)\n"
        up_to_date=$((up_to_date + 1))
    elif version_lt "$cur_lru" "$latest_lru"; then
        results="${results}🔄 lua-resty-lrucache: ${cur_lru} → ${latest_lru}\n"
        minor_updated=$((minor_updated + 1))
        tgt_lru="$latest_lru"
    else
        results="${results}✅ lua-resty-lrucache: ${cur_lru} (最新: ${latest_lru})\n"
        up_to_date=$((up_to_date + 1))
    fi

    # --- lua-cjson ---
    if [ -z "$latest_cjson" ]; then
        results="${results}⚠️  lua-cjson: 无法获取版本信息\n"
        check_failed=$((check_failed + 1))
    elif [[ "$cur_cjson" == "$latest_cjson" ]]; then
        results="${results}✅ lua-cjson: ${cur_cjson} (最新)\n"
        up_to_date=$((up_to_date + 1))
    elif version_lt "$cur_cjson" "$latest_cjson"; then
        results="${results}🔄 lua-cjson: ${cur_cjson} → ${latest_cjson}\n"
        minor_updated=$((minor_updated + 1))
        tgt_cjson="$latest_cjson"
    else
        results="${results}✅ lua-cjson: ${cur_cjson} (最新: ${latest_cjson})\n"
        up_to_date=$((up_to_date + 1))
    fi

    # --- 应用更改 ---
    if [[ "$apply_changes" == "y" ]]; then
        if [[ "$tgt_ngx" != "$cur_ngx" ]]; then
            sed -i "s/^lua_nginx_module_ver=.*/lua_nginx_module_ver=${tgt_ngx}/" versions.txt
            results="${results}   ✏️  已更新 lua_nginx_module_ver=${tgt_ngx}\n"
        fi
        if [[ "$tgt_core" != "$cur_core" ]]; then
            sed -i "s/^lua_resty_core_ver=.*/lua_resty_core_ver=${tgt_core}/" versions.txt
            results="${results}   ✏️  已更新 lua_resty_core_ver=${tgt_core}\n"
        fi
        if [[ "$tgt_lru" != "$cur_lru" ]]; then
            sed -i "s/^lua_resty_lrucache_ver=.*/lua_resty_lrucache_ver=${tgt_lru}/" versions.txt
            results="${results}   ✏️  已更新 lua_resty_lrucache_ver=${tgt_lru}\n"
        fi
        if [[ "$tgt_cjson" != "$cur_cjson" ]]; then
            sed -i "s/^lua_cjson_ver=.*/lua_cjson_ver=${tgt_cjson}/" versions.txt
            results="${results}   ✏️  已更新 lua_cjson_ver=${tgt_cjson}\n"
        fi
    fi
}

_check_nginx_lua_group

# --- Redis (use GitHub tags for reliable latest stable) ---
redis_latest=$(gh_tags "redis/redis" "^[0-9]+\.[0-9]+\.[0-9]+$")
if [ -n "$redis_latest" ]; then
  total=$((total + 1))
  if [[ "$redis_ver" == "$redis_latest" ]]; then
    results="${results}✅ Redis: ${redis_ver} (最新)\n"
    up_to_date=$((up_to_date + 1))
  elif version_lt "$redis_ver" "$redis_latest"; then
    update_type=$(classify_update "$redis_ver" "$redis_latest")
    if [[ "$update_type" == "minor" ]]; then
      results="${results}🔄 Redis: ${redis_ver} → ${redis_latest} (小版本更新)\n"
      minor_updated=$((minor_updated + 1))
      if [[ "$apply_changes" == "y" ]]; then
        sed -i "s/^redis_ver=.*/redis_ver=${redis_latest}/" versions.txt
        results="${results}   ✏️  已更新 redis_ver=${redis_latest}\n"
      fi
    else
      results="${results}🆕 Redis: ${redis_ver} → ${redis_latest} (大版本更新，请手动确认)\n"
      major_available=$((major_available + 1))
    fi
  else
    results="${results}✅ Redis: ${redis_ver} (最新: ${redis_latest})\n"
    up_to_date=$((up_to_date + 1))
  fi
else
  results="${results}⚠️  Redis: 无法获取最新版本 (当前: ${redis_ver})\n"
  check_failed=$((check_failed + 1))
fi

# --- Node.js ---
node_major=$(echo "$nodejs_ver" | cut -d. -f1)
check_latest "Node.js" "$nodejs_ver" \
  "https://nodejs.org/dist/latest-v${node_major}.x/SHASUMS256.txt" \
  "node-v\\K[0-9]+\.[0-9]+\.[0-9]+" "sort -V | tail -1" nodejs_ver

# --- ImageMagick (GitHub tags are 7.1.2-N; gh_tags' dotted regex stops at '-') ---
imagemagick_latest=$(curl -sL --connect-timeout 10 --max-time 20 \
  "https://github.com/ImageMagick/ImageMagick/tags.atom" 2>/dev/null | \
  grep "<title>" | grep -vE "(alpha|beta|rc|RC|dev)" | \
  grep -oP "<title>\K[0-9]+\.[0-9]+\.[0-9]+-[0-9]+" | \
  sort -V | tail -1)
if [ -n "$imagemagick_latest" ]; then
  total=$((total + 1))
  if [[ "$imagemagick_ver" == "$imagemagick_latest" ]]; then
    results="${results}✅ ImageMagick: ${imagemagick_ver} (最新)\n"
    up_to_date=$((up_to_date + 1))
  elif version_lt "$imagemagick_ver" "$imagemagick_latest"; then
    update_type=$(classify_update "$imagemagick_ver" "$imagemagick_latest")
    if [[ "$update_type" == "minor" ]]; then
      results="${results}🔄 ImageMagick: ${imagemagick_ver} → ${imagemagick_latest} (小版本更新)\n"
      minor_updated=$((minor_updated + 1))
      if [[ "$apply_changes" == "y" ]]; then
        sed -i "s/^imagemagick_ver=.*/imagemagick_ver=${imagemagick_latest}/" versions.txt
        results="${results}   ✏️  已更新 imagemagick_ver=${imagemagick_latest}\n"
      fi
    else
      results="${results}🆕 ImageMagick: ${imagemagick_ver} → ${imagemagick_latest} (大版本更新，请手动确认)\n"
      major_available=$((major_available + 1))
    fi
  else
    results="${results}✅ ImageMagick: ${imagemagick_ver} (最新: ${imagemagick_latest})\n"
    up_to_date=$((up_to_date + 1))
  fi
else
  results="${results}⚠️  ImageMagick: 无法获取最新版本 (当前: ${imagemagick_ver})\n"
  check_failed=$((check_failed + 1))
fi

# --- PECL extensions (web scraping releases atom feeds) ---
pecl_repos=(
  "pecl-redis|phpredis/phpredis|pecl_redis_ver|${pecl_redis_ver}"
  "pecl-mongodb|mongodb/mongo-php-driver|pecl_mongodb_ver|${pecl_mongodb_ver}"
  "pecl-swoole|swoole/swoole-src|swoole_ver|${swoole_ver}"
  "pecl-xdebug|xdebug/xdebug|xdebug_ver|${xdebug_ver}"
  "pecl-imagick|Imagick/imagick|imagick_ver|${imagick_ver}"
  "pecl-apcu|krakjoe/apcu|apcu_ver|${apcu_ver}"
  "pecl-phalcon|phalcon/cphalcon|phalcon_ver|${phalcon_ver}"
)

for item in "${pecl_repos[@]}"; do
  IFS='|' read -r name repo varname current <<< "$item"
  total=$((total + 1))

  # apcu uses "Version X.Y.Z" format in release titles
  if [ "$name" = "pecl-apcu" ]; then
    latest=$(curl -sL --connect-timeout 10 --max-time 20 \
      "https://github.com/${repo}/releases.atom" 2>/dev/null | \
      grep -oP "<title>Version \K[0-9][0-9.]*" | \
      sort -V | tail -1)
  else
    latest=$(gh_release_latest "$repo")
  fi

  if [ -z "$latest" ]; then
    results="${results}⚠️  ${name}: 无法获取 (当前: ${current})\n"
    check_failed=$((check_failed + 1))
  elif [[ "$current" == "$latest" ]]; then
    results="${results}✅ ${name}: ${current} (最新)\n"
    up_to_date=$((up_to_date + 1))
  elif [ "$(classify_update "$current" "$latest")" == "major" ]; then
    results="${results}🆕 ${name}: ${current} → ${latest} (大版本更新，请手动确认)\n"
    major_available=$((major_available + 1))
  elif version_lt "$current" "$latest"; then
    results="${results}🔄 ${name}: ${current} → ${latest} (小版本更新)\n"
    minor_updated=$((minor_updated + 1))
    if [[ "$apply_changes" == "y" ]]; then
      sed -i "s/^${varname}=.*/${varname}=${latest}/" versions.txt
      results="${results}   ✏️  已更新 ${varname}=${latest}\n"
    fi
  else
    results="${results}✅ ${name}: ${current} (最新: ${latest})\n"
    up_to_date=$((up_to_date + 1))
  fi
done

# --- Others ---
# phpMyAdmin: use context-aware regex to avoid matching unrelated numbers
check_latest "phpMyAdmin" "$phpmyadmin_ver" \
  "https://www.phpmyadmin.net/" 'Download\s+\K[0-9]+\.[0-9]+\.[0-9]+' "sort -V | tail -1" phpmyadmin_ver

check_latest "Pure-FTPd" "$pureftpd_ver" \
  "https://download.pureftpd.org/pub/pure-ftpd/releases/" \
  'pure-ftpd-\K[0-9]+\.[0-9]+\.[0-9]+' "sort -V | tail -1" pureftpd_ver

# --- fail2ban (web scraping releases atom) ---
if [ "$fail2ban_ver" != "master" ]; then
  fail2ban_latest=$(curl -sL --connect-timeout 10 --max-time 20 \
    "https://github.com/fail2ban/fail2ban/releases.atom" 2>/dev/null | \
    grep -oP "<title>\K[0-9]+\.[0-9]+\.[0-9]+" | \
    grep -vE '(alpha|beta|rc)' | \
    sort -V | tail -1)
  if [ -n "$fail2ban_latest" ]; then
    total=$((total + 1))
    if [[ "$fail2ban_ver" == "$fail2ban_latest" ]]; then
      results="${results}✅ fail2ban: ${fail2ban_ver} (最新)\n"
      up_to_date=$((up_to_date + 1))
    elif version_lt "$fail2ban_ver" "$fail2ban_latest"; then
      results="${results}🔄 fail2ban: ${fail2ban_ver} → ${fail2ban_latest} (小版本更新)\n"
      minor_updated=$((minor_updated + 1))
      [[ "$apply_changes" == "y" ]] && sed -i "s/^fail2ban_ver=.*/fail2ban_ver=${fail2ban_latest}/" versions.txt
    else
      results="${results}✅ fail2ban: ${fail2ban_ver} (最新: ${fail2ban_latest})\n"
      up_to_date=$((up_to_date + 1))
    fi
  else
    results="${results}⚠️  fail2ban: 无法获取最新版本 (当前: ${fail2ban_ver})\n"
    check_failed=$((check_failed + 1))
  fi
fi

# ============================================
# Output Results
# ============================================

echo ""
echo "${CCYAN}========================================${CEND}"
echo "${CCYAN} 检查结果${CEND}"
echo "${CCYAN}========================================${CEND}"
echo ""
printf "%b\n" "$results"

echo "${CCYAN}========================================${CEND}"
echo "总计: ${total} 个组件"
echo "  ✅ 最新: ${up_to_date}"
echo "  🔄 小版本更新: ${minor_updated}"
echo "  🆕 大版本可用: ${major_available}"
echo "  ⚠️  检查失败: ${check_failed}"
echo ""

if [[ "$apply_changes" == "n" ]] && [ "$minor_updated" -gt 0 ]; then
  echo "${CYELLOW}提示: 使用 --apply 参数应用小版本更新${CEND}"
  echo "  ./update_versions.sh --apply"
fi

if [[ "$apply_changes" == "y" ]] && [ "$minor_updated" -gt 0 ]; then
  if [[ "$with_checksums" == "y" ]]; then
    echo "${CCYAN}同步组件校验和 pin（update_checksums.sh）...${CEND}"
    if "${current_dir}/update_checksums.sh"; then
      echo "${CGREEN}校验和 pin 已刷新：component_checksums.txt${CEND}"
    else
      echo "${CWARNING}update_checksums.sh 失败；请手动重跑 ./update_checksums.sh（或 ./update_checksums.sh --check 核对）${CEND}" >&2
    fi
  else
    echo "${CYELLOW}提示: ${minor_updated} 项版本已更新；组件校验和 pin 未同步，建议运行${CEND}"
    echo "  ./update_checksums.sh           # 或重跑 ./update_versions.sh --apply --checksums"
  fi
fi
exit 0
