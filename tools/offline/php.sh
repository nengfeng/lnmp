#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# PHP option window, php-common/upgrade_php/ImageMagick/OpenSSL/extension logic
# Extracted from the former monolithic tools/test_offline.sh; runs standalone
# and is executed by tools/test_offline.sh for CI.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_lib.sh"

# shellcheck disable=SC1090  # _unit_lib is set by _lib.sh, sourced above
. "${_unit_lib}"

# ---- PHP option window helpers (include/common.sh) ----
# Fixed window values: this tests the DERIVATION logic, not the current window.
PHP_OPTION_MAX=4; PHP_MINOR_MIN=3; PHP_MINOR_MAX=6
php83_ver=8.3.99; php84_ver=8.4.99; php85_ver=8.5.99; php86_ver=8.6.99

[ "$(php_supported_tags)" = "83 84 85 86" ] && ok "supported tags derive from MIN/MAX" || ko "php_supported_tags -> '$(php_supported_tags)'"
[ "$(php_tag_for_option 1)" = "83" ] && ok "option 1 -> tag 83" || ko "option 1 -> '$(php_tag_for_option 1)'"
[ "$(php_tag_for_option 3)" = "85" ] && ok "option 3 -> tag 85" || ko "option 3 -> '$(php_tag_for_option 3)'"
[ "$(php_tag_for_option 4)" = "86" ] && ok "option 4 -> tag 86" || ko "option 4 -> '$(php_tag_for_option 4)'"
php_tag_for_option 5 >/dev/null 2>&1; [ $? -ne 0 ] && ok "option past MAX is refused" || ko "option past MAX accepted"
php_tag_for_option "" >/dev/null 2>&1; [ $? -ne 0 ] && ok "empty option is refused" || ko "empty option accepted"
[ "$(php_ver_for_tag 84)" = "8.4.99" ] && ok "php_ver_for_tag resolves the version variable" || ko "php_ver_for_tag 84 -> '$(php_ver_for_tag 84)'"
[ "$(php_ver_for_tag 86)" = "8.6.99" ] && ok "php_ver_for_tag resolves 86" || ko "php_ver_for_tag 86 -> '$(php_ver_for_tag 86)'"
php_ver_for_tag 87 >/dev/null 2>&1; [ $? -ne 0 ] && ok "tag outside the window is refused" || ko "tag 87 accepted"
php_tag_is_supported 85 >/dev/null 2>&1; [ $? -eq 0 ] && ok "tag 85 supported" || ko "tag 85 refused"
php_tag_is_supported 86 >/dev/null 2>&1; [ $? -eq 0 ] && ok "tag 86 supported" || ko "tag 86 refused"
php_tag_is_supported 87 >/dev/null 2>&1; [ $? -ne 0 ] && ok "tag 87 outside window refused" || ko "tag 87 accepted"
php_tag_is_supported 90 >/dev/null 2>&1; [ $? -ne 0 ] && ok "minor overflow (90) refused" || ko "tag 90 accepted"
[ "$(php_dotted_for_tag 85)" = "8.5" ] && ok "dotted form" || ko "php_dotted_for_tag 85 -> '$(php_dotted_for_tag 85)'"
[ "$(php_dotted_for_tag 86)" = "8.6" ] && ok "dotted form 86" || ko "php_dotted_for_tag 86 -> '$(php_dotted_for_tag 86)'"
_tag_a=85; _tag_b=84
[ "$(( 10#${_tag_a#8} ))" -ge "$PHP_OPCACHE_BUILTIN_MINOR" ] && [ "$(( 10#${_tag_b#8} ))" -lt "$PHP_OPCACHE_BUILTIN_MINOR" ] && ok "opcache-built-in boundary sits between 8.4 and 8.5" || ko "opcache built-in boundary wrong"
[ "$(php_ver_ge_84 8.3.9 && echo y || echo n)" = "n" ] && [ "$(php_ver_ge_84 8.4.0 && echo y || echo n)" = "y" ] && ok "php_ver_ge_84 boundary" || ko "php_ver_ge_84 boundary wrong"
[ "$(php_ver_ge_86 8.5.13 && echo y || echo n)" = "n" ] && [ "$(php_ver_ge_86 8.6.1 && echo y || echo n)" = "y" ] \
  && [ "$(php_ver_ge_86 9.0.0 && echo y || echo n)" = "y" ] \
  && ok "php_ver_ge_86 boundary" || ko "php_ver_ge_86 boundary wrong"


echo "== config_php_fpm_pool (include/php-common.sh) =="
_mkfpm(){ mkdir -p "$1/etc"; { echo "pm.max_children = 1"; echo "pm.start_servers = 1"; echo "pm.min_spare_servers = 1"; echo "pm.max_spare_servers = 1"; echo "rlimit_files = 1024"; } > "$1/etc/php-fpm.conf"; }
_fpmval(){ grep -E "^$2" "$1/etc/php-fpm.conf" | head -1; }
# VPS tier: the <=1024 / <=2048 / <=3000 thresholds and the arithmetic branch
_mkfpm "$work/f1"; config_php_fpm_pool "$work/f1" 1024 vps >/dev/null 2>&1
[ "$(_fpmval "$work/f1" pm.max_children)" = "pm.max_children = 5" ] && ok "vps 1G -> max_children 5" || ko "got [$(_fpmval "$work/f1" pm.max_children)]"
[ "$(_fpmval "$work/f1" rlimit_files)" = "rlimit_files = 1024" ] && ok "vps tier does not touch rlimit_files" || ko "vps tier rewrote rlimit_files"
_mkfpm "$work/f2"; config_php_fpm_pool "$work/f2" 2048 vps >/dev/null 2>&1
[ "$(_fpmval "$work/f2" pm.max_children)" = "pm.max_children = 10" ] && ok "vps 2G -> max_children 10" || ko "got [$(_fpmval "$work/f2" pm.max_children)]"
_mkfpm "$work/f3"; config_php_fpm_pool "$work/f3" 3000 vps >/dev/null 2>&1
# 3000/3/20 = 50
[ "$(_fpmval "$work/f3" pm.max_children)" = "pm.max_children = 50" ] && ok "vps 3000M -> arithmetic branch yields 50" || ko "got [$(_fpmval "$work/f3" pm.max_children)]"
# Dedicated tier: separate thresholds, and it DOES raise rlimit_files
_mkfpm "$work/f4"; config_php_fpm_pool "$work/f4" 4000 dedicated >/dev/null 2>&1
[ "$(_fpmval "$work/f4" pm.max_children)" = "pm.max_children = 80" ] && ok "dedicated 4G -> max_children 80" || ko "got [$(_fpmval "$work/f4" pm.max_children)]"
[ "$(_fpmval "$work/f4" rlimit_files)" = "rlimit_files = 65535" ] && ok "dedicated tier raises rlimit_files to 65535" || ko "got [$(_fpmval "$work/f4" rlimit_files)]"
_mkfpm "$work/f5"; config_php_fpm_pool "$work/f5" 8000 dedicated >/dev/null 2>&1
[ "$(_fpmval "$work/f5" pm.max_children)" = "pm.max_children = 120" ] && ok "dedicated boundary 8000 -> 120 (-le)" || ko "got [$(_fpmval "$work/f5" pm.max_children)]"
_mkfpm "$work/f6"; config_php_fpm_pool "$work/f6" 17000 dedicated >/dev/null 2>&1
[ "$(_fpmval "$work/f6" pm.max_children)" = "pm.max_children = 300" ] && ok "dedicated 17G -> max_children 300" || ko "got [$(_fpmval "$work/f6" pm.max_children)]"
_mkfpm "$work/f7"; config_php_fpm_pool "$work/f7" 2048 >/dev/null 2>&1
[ "$(_fpmval "$work/f7" pm.max_children)" = "pm.max_children = 10" ] && ok "scenario defaults to vps when omitted" || ko "got [$(_fpmval "$work/f7" pm.max_children)]"

echo "== generate_php_ini / generate_opcache_ini (include/php-common.sh) =="
_pdir="$work/php"; mkdir -p "$_pdir/etc/php.d"
{ echo "memory_limit = 128M"; echo "output_buffering = 4096"; echo "short_open_tag = Off"; echo "expose_php = On"; echo "request_order = GP"; echo ";date.timezone ="; echo "post_max_size = 8M"; echo "upload_max_filesize = 2M"; echo "max_execution_time = 30"; echo ";realpath_cache_size = 4K"; echo "disable_functions ="; } > "$_pdir/etc/php.ini"
Memory_limit=256; timezone=Asia/Shanghai; with_old_openssl_flag=n
generate_php_ini "$_pdir" >/dev/null 2>&1
grep -q '^memory_limit = 256M' "$_pdir/etc/php.ini" && ok "memory_limit follows Memory_limit" || ko "got [$(grep '^memory_limit' "$_pdir/etc/php.ini")]"
grep -q '^date.timezone = Asia/Shanghai' "$_pdir/etc/php.ini" && ok "date.timezone follows timezone" || ko "got [$(grep 'date.timezone' "$_pdir/etc/php.ini")]"
grep -q '^expose_php = Off' "$_pdir/etc/php.ini" && ok "expose_php hardened to Off" || ko "expose_php not hardened"
# openssl.capath must be a directory; curl.cainfo/openssl.cafile stay files.
printf ';curl.cainfo =\n;openssl.cafile =\n;openssl.capath =\n' >> "$_pdir/etc/php.ini"
openssl_install_dir="/usr/local/openssl"; with_old_openssl_flag=y
generate_php_ini "$_pdir" >/dev/null 2>&1
grep -q '^curl.cainfo = "/usr/local/openssl/cert.pem"$' "$_pdir/etc/php.ini" \
  && grep -q '^openssl.cafile = "/usr/local/openssl/cert.pem"$' "$_pdir/etc/php.ini" \
  && ok "curl.cainfo/openssl.cafile point at the CA bundle file" \
  || ko "got [$(grep -E '^(curl.cainfo|openssl.cafile)' "$_pdir/etc/php.ini" | tr '\n' ' ')]"
grep -q '^openssl.capath = "/usr/local/openssl/certs"$' "$_pdir/etc/php.ini" \
  && ! grep -q '^openssl.capath = .*cert\.pem' "$_pdir/etc/php.ini" \
  && ok "openssl.capath points at the CA certificate directory" \
  || ko "got [$(grep '^openssl.capath' "$_pdir/etc/php.ini")]"
with_old_openssl_flag=n; unset openssl_install_dir
# proc_open / symlink must NOT be in disable_functions: Symfony Process and
# Laravel storage:link both die without them (that was a real breakage).
grep -q '^disable_functions = .*proc_open' "$_pdir/etc/php.ini" && ko "proc_open must stay ENABLED (Composer/Symfony Process dies without it)" || ok "proc_open absent from disable_functions (Composer works)"
grep -q '^disable_functions = .*pcntl_fork' "$_pdir/etc/php.ini" && ok "pcntl_* still disabled" || ko "pcntl_* no longer disabled"
grep -q '^disable_functions = .*symlink' "$_pdir/etc/php.ini" && ko "symlink must stay ENABLED (Laravel storage:link)" || ok "symlink absent from disable_functions"
# opcache: option 1 writes, anything else writes nothing
rm -f "$_pdir/etc/php.d/02-opcache.ini"
phpcache_option=1; Memory_limit=256
generate_opcache_ini "$_pdir" >/dev/null 2>&1
[ -f "$_pdir/etc/php.d/02-opcache.ini" ] && ok "phpcache_option=1 writes 02-opcache.ini" || ko "opcache ini not written"
grep -q '^opcache.memory_consumption=256' "$_pdir/etc/php.d/02-opcache.ini" && ok "opcache memory_consumption follows Memory_limit" || ko "got [$(grep memory_consumption "$_pdir/etc/php.d/02-opcache.ini" 2>/dev/null)]"
grep -q '^zend_extension=opcache.so' "$_pdir/etc/php.d/02-opcache.ini" && ok "default zend_extension is opcache.so" || ko "wrong zend_extension"
rm -f "$_pdir/etc/php.d/02-opcache.ini"
phpcache_option=2
generate_opcache_ini "$_pdir" >/dev/null 2>&1
[ ! -f "$_pdir/etc/php.d/02-opcache.ini" ] && ok "phpcache_option=2 writes nothing" || ko "option 2 wrote an opcache ini"
# an explicitly supplied zend_extension must win over the default opcache.so
phpcache_option=1; rm -f "$_pdir/etc/php.d/02-opcache.ini"; generate_opcache_ini "$_pdir" "opcache.ext.so" >/dev/null 2>&1
grep -q '^zend_extension=opcache.ext.so' "$_pdir/etc/php.d/02-opcache.ini" && ok "explicit zend_extension argument wins" || ko "explicit zend_extension ignored"
# shared writer used by post_install_php and zendopcache for the built-in path
Memory_limit=128
_php_write_opcache_ini "$_pdir" 0 "" y
grep -q '^opcache.enable=0' "$_pdir/etc/php.d/02-opcache.ini" && grep -q '^opcache.enable_cli=0' "$_pdir/etc/php.d/02-opcache.ini" \
  && ok "built-in opcache ini follows the disabled flag" || ko "built-in opcache enable flag wrong"
grep -q '^;opcache.jit_buffer_size=128M' "$_pdir/etc/php.d/02-opcache.ini" \
  && ok "built-in opcache ini includes the JIT hint" || ko "built-in opcache JIT hint missing"
grep -q '^zend_extension' "$_pdir/etc/php.d/02-opcache.ini" \
  && ko "built-in opcache ini must not load a zend_extension" || ok "built-in opcache ini has no zend_extension"
unset phpcache_option

echo "== _php_rollback (include/upgrade_php.sh) =="
# The property this rollback was rewritten for: it must be REVERSIBLE. The old
# `rm -rf $php_install_dir && cp -a backup ...` destroyed the install before
# the restore was known to work, so a failed restore (disk full) left nothing.
# pidof/wait_for_db_ready ARE stubbed; svc_start/svc_stop deliberately are not.
# The two functions under test never read svc_*'s exit status (_php_rollback
# returns 0 unconditionally after the call, rollback_db_upgrade branches solely
# on wait_for_db_ready), so stubbing them would buy nothing - and a svc_start
# defined HERE is exactly what SC2218 rejects: svc_start is already called
# directly at line ~221 by the Type=simple liveness tests, which need the REAL
# common.sh implementation. Any later redefinition flags those earlier calls.
pidof(){ return 1; }
_php_install="$work/php_install"; _php_backup="$work/php_backup"
mkdir -p "$_php_install" "$_php_backup"; echo broken > "$_php_install/state"; echo good > "$_php_backup/state"
php_install_dir="$_php_install"; backup_php_dir="$_php_backup"; BACKUP_DIR="$work/bk"; CYELLOW=""; CFAILURE=""; CEND=""
_php_rollback >/dev/null 2>&1; _rc=$?
[ $_rc -eq 0 ] && ok "rollback succeeds when the backup restores" || ko "rollback rc=$_rc"
[ "$(cat "$_php_install/state" 2>/dev/null)" = "good" ] && ok "install dir now holds the backup content" || ko "install dir holds [$(cat "$_php_install/state" 2>/dev/null)]"
ls -d "$_php_install".broken_* >/dev/null 2>&1 && ok "broken install preserved for inspection (not deleted)" || ko "broken install was deleted, nothing to inspect"
# Failure path: restore fails -> the ORIGINAL must be moved back, not lost.
# Clear .broken_* first: the suffix is date +%m%d%H%M%S (one-second resolution),
# so a second rollback landing in the same second as the first would have
# /bin/mv -f move this install INTO the still-existing first broken dir, and the
# revert would then restore the wrong content. Real rollbacks are minutes apart;
# the test is not, so it must scrub the namespace itself.
rm -rf "$_php_install".broken_*
rm -rf "$_php_install"; mkdir -p "$_php_install"; echo broken2 > "$_php_install/state"
backup_php_dir="$work/does-not-exist"
_php_rollback >/dev/null 2>&1; _rc=$?
[ $_rc -ne 0 ] && ok "rollback reports failure when the backup is missing" || ko "rollback claimed success with no backup"
[ "$(cat "$_php_install/state" 2>/dev/null)" = "broken2" ] && ok "failed restore is undone: original moved back (reversible)" || ko "original content lost on failed restore: [$(cat "$_php_install/state" 2>/dev/null)]"
unset php_install_dir backup_php_dir BACKUP_DIR

echo "== _php_version_is_supported (include/upgrade_php.sh) =="
if _php_version_is_supported 8.5.13; then ok "minor bump 8.5.13 is accepted"; else ko "8.5.13 was rejected"; fi
if _php_version_is_supported 8.4.28; then ok "same minor 8.4.28 is accepted"; else ko "8.4.28 was rejected"; fi
if _php_version_is_supported 8.2.0; then ko "unsupported 8.2.0 was accepted"; else ok "unsupported 8.2.0 is rejected"; fi
if _php_version_is_supported 8.6.0; then ok "minor bump 8.6.0 is accepted"; else ko "8.6.0 was rejected"; fi
if _php_version_is_supported 8.7.0; then ko "unsupported 8.7.0 was accepted"; else ok "unsupported 8.7.0 is rejected"; fi
if _php_version_is_supported 8.5; then ko "malformed 8.5 was accepted"; else ok "malformed 8.5 is rejected"; fi

echo "== _detect_enabled_php_exts (include/upgrade_php.sh) =="
# options.conf does not persist --php_extensions, and the old php binary can be
# broken by a library soname bump, so the upgrade reads the php.d ini files.
_det_php="$work/php_detect"; mkdir -p "$_det_php/etc/php.d"
touch "$_det_php/etc/php.d/05-redis.ini" \
      "$_det_php/etc/php.d/05-memcached.ini" \
      "$_det_php/etc/php.d/00-ioncube.ini" \
      "$_det_php/etc/php.d/08-xdebug.ini"
unset pecl_redis pecl_memcached pecl_ioncube pecl_xdebug pecl_imagick
php_install_dir="$_det_php"
_detect_enabled_php_exts
[ "${pecl_redis}" = 1 ] && ok "redis is detected and enabled" || ko "redis was not detected"
[ "${pecl_memcached}" = 1 ] && ok "memcached is detected and enabled" || ko "memcached was not detected"
[ "${pecl_ioncube}" = 1 ] && ok "ioncube loader is detected and enabled" || ko "ioncube loader was not detected"
[ "${pecl_xdebug}" = 1 ] && ok "xdebug is detected and enabled" || ko "xdebug was not detected"
[ -z "${pecl_imagick}" ] && ok "absent imagick stays disabled" || ko "imagick was falsely enabled"
unset php_install_dir pecl_redis pecl_memcached pecl_ioncube pecl_xdebug
rm -rf "$_det_php"

echo "== _php_configure_command (include/upgrade_php.sh) =="
# A broken old php binary (libzip soname bump) must not dead-end the upgrade;
# php-config is a shell script and still exposes the original options.
_cc_php="$work/php_cc"; mkdir -p "$_cc_php/bin"
printf '#!/bin/sh\nexit 1\n' > "$_cc_php/bin/php"
printf '#!/bin/sh\necho \"--prefix=/usr/local/php --enable-fpm --with-zip=/usr/local\"\n' > "$_cc_php/bin/php-config"
chmod +x "$_cc_php/bin/php" "$_cc_php/bin/php-config"
php_install_dir="$_cc_php"
_cc=$(_php_configure_command)
[ "${_cc}" = "./configure --prefix=/usr/local/php --enable-fpm --with-zip=/usr/local" ] \
  && ok "falls back to php-config when php -i is unusable" || ko "fallback command was [${_cc}]"
cat > "$_cc_php/bin/php" <<'CC_PHP_EOF'
#!/bin/sh
echo "Configure Command => './configure' '--prefix=/from/php-i' --enable-fpm"
CC_PHP_EOF
chmod +x "$_cc_php/bin/php"
_cc=$(_php_configure_command)
[ "${_cc}" = "'./configure' '--prefix=/from/php-i' --enable-fpm" ] \
  && ok "prefers php -i when the binary works" || ko "php -i command was [${_cc}]"
unset php_install_dir
rm -rf "$_cc_php"

echo "== _php_restore_iconv_header (include/upgrade_php.sh) =="
_ri_dir="$work/iconv"; mkdir -p "$_ri_dir"
printf 'stale GNU libiconv header\n' > "$_ri_dir/iconv.h"
_php_iconv_hdr="$_ri_dir/iconv.h"
_php_iconv_bak="$_ri_dir/iconv.h.lnmp-bak"
/bin/mv -f "${_php_iconv_hdr}" "${_php_iconv_bak}"
_php_restore_iconv_header
[ -f "${_php_iconv_hdr}" ] && [ ! -e "${_php_iconv_bak}" ] \
  && ok "stale iconv header is restored" || ko "iconv header was not restored"
[ -z "${_php_iconv_bak}" ] && ok "backup marker is cleared" || ko "backup marker was left set"
rm -rf "$_ri_dir"
unset _php_iconv_hdr _php_iconv_bak

echo "== _php_sync_opcache_ini (include/upgrade_php.sh) =="
# PHP 8.5 builds opcache into the binary and ships no opcache.so. make install
# does not rewrite php.d, so an 8.4 -> 8.5 upgrade used to keep
# zend_extension=opcache.so and warn on every start.
_oi="$work/php_opcache"; mkdir -p "$_oi/etc/php.d"
php_install_dir="$_oi"
printf '[opcache]\nzend_extension=opcache.so\nopcache.enable=1\n' > "$_oi/etc/php.d/02-opcache.ini"
_php_sync_opcache_ini 8.5.14
grep -q 'zend_extension' "$_oi/etc/php.d/02-opcache.ini" \
  && ko "8.5 kept a stale zend_extension=opcache.so" || ok "8.5 drops the stale zend_extension line"
grep -q '^opcache.enable=1' "$_oi/etc/php.d/02-opcache.ini" \
  && ok "8.5 keeps the other opcache settings" || ko "opcache settings were lost"
_php_sync_opcache_ini 8.5.14
[ "$(grep -c 'zend_extension' "$_oi/etc/php.d/02-opcache.ini")" -eq 0 ] \
  && ok "8.5 sync is idempotent" || ko "8.5 sync is not idempotent"
_php_sync_opcache_ini 8.4.29
grep -q '^zend_extension=opcache.so' "$_oi/etc/php.d/02-opcache.ini" \
  && ok "8.4 restores zend_extension=opcache.so" || ko "8.4 did not restore zend_extension"
_php_sync_opcache_ini 8.4.29
[ "$(grep -c '^zend_extension=opcache.so' "$_oi/etc/php.d/02-opcache.ini")" -eq 1 ] \
  && ok "8.4 sync is idempotent" || ko "8.4 sync duplicated the line"
# Only the opcache entry may be touched: ioncube and friends must survive.
printf '[opcache]\nzend_extension=opcache.so\nzend_extension=ioncube_loader_lin_8.4.so\n' > "$_oi/etc/php.d/02-opcache.ini"
_php_sync_opcache_ini 8.5.14
grep -q 'ioncube_loader' "$_oi/etc/php.d/02-opcache.ini" \
  && ok "custom zend_extension lines are preserved" || ko "custom zend_extension was dropped"
grep -q 'opcache.so' "$_oi/etc/php.d/02-opcache.ini" \
  && ko "opcache.so survived the 8.5 sync" || ok "only the opcache line is removed"
unset php_install_dir
rm -rf "$_oi"

echo "== _imagemagick_libs_broken (include/ImageMagick.sh) =="
# libMagickCore links the system libzip; when the soname moves (4 -> 5) the
# existing install is unusable and must be rebuilt, not skipped as "installed".
. "$ROOT/include/ext-common.sh"
. "$ROOT/include/ImageMagick.sh"
_im="$work/imagemagick"; mkdir -p "$_im/lib"
imagick_install_dir="$_im"
: > "$_im/lib/libMagickCore-7.Q16HDRI.so.10"
ldd(){ echo "	libzip.so.4 => not found"; }
_imagemagick_libs_broken && ok "missing base library is detected" || ko "missing base library was not detected"
ldd(){ echo "	libzip.so.5 => /lib/x86_64-linux-gnu/libzip.so.5"; }
_imagemagick_libs_broken && ko "healthy install was flagged as broken" || ok "healthy install is not rebuilt"
rm -rf "$_im"
unset imagick_install_dir
unset -f ldd

# Version awareness: ldd alone misses a versions.txt bump, so a healthy
# 7.1.2-13 install must be flagged when imagemagick_ver is 7.1.2-38.
_imv="$work/imagemagick_ver"; mkdir -p "$_imv/bin"
imagick_install_dir="$_imv"; imagemagick_ver="7.1.2-38"
printf '#!/bin/sh\necho "7.1.2-13 Q16 HDRI"\n' > "$_imv/bin/MagickWand-config"
chmod +x "$_imv/bin/MagickWand-config"
_r=$(_imagemagick_rebuild_reason)
[[ "$_r" == *"7.1.2-13"* && "$_r" == *"7.1.2-38"* ]] \
  && ok "mismatched ImageMagick version triggers rebuild" || ko "version mismatch not detected: [$_r]"
printf '#!/bin/sh\necho "7.1.2-38 Q16 HDRI"\n' > "$_imv/bin/MagickWand-config"
_r=$(_imagemagick_rebuild_reason)
[ -z "$_r" ] && ok "matching ImageMagick version is kept" || ko "matching version flagged: [$_r]"
rm -rf "$_imv"
unset imagick_install_dir imagemagick_ver _imv _r

# The GitHub tag URL's basename is just the tag (7.1.2-13.tar.gz), so the
# download must be saved under the build filename (ImageMagick-7.1.2-13.tar.gz)
# or the very next existence check fails with "not found".
_imt="$work/im_test"; mkdir -p "$_imt/src/ImageMagick-7.1.2-13" "$_imt/inst/bin"
printf '#!/bin/sh\nexit 0\n' > "$_imt/src/ImageMagick-7.1.2-13/configure"
chmod +x "$_imt/src/ImageMagick-7.1.2-13/configure"
printf '#!/bin/sh\necho "7.1.2-12 Q16 HDRI"\n' > "$_imt/inst/bin/MagickWand-config"
chmod +x "$_imt/inst/bin/MagickWand-config"
tar czf "$_imt/fixture.tgz" -C "$_imt/src" ImageMagick-7.1.2-13
rm -rf "$_imt/src/ImageMagick-7.1.2-13"
_old_current_dir="$current_dir"; _old_pwd="$PWD"
current_dir="$_imt"; cd "$_imt/src"
imagick_install_dir="$_imt/inst"; imagemagick_ver="7.1.2-13"
_dl_arg="(unset)"
# Write the stubs to a scratch script instead of defining Download_src inline:
# an inline definition this late in the file makes shellcheck (SC2218) flag
# the real Download_src calls near the top as "called before definition".
declare -f Download_src compile_and_install cleanup_src > "$_imt/orig_funcs.sh"
export IM_FIXTURE="$_imt/fixture.tgz"
cat > "$_imt/stubs.sh" <<'IM_STUB_EOF'
Download_src() { _dl_arg="$1"; [ -n "$1" ] && cp "${IM_FIXTURE}" "$1"; }
compile_and_install() { :; }
cleanup_src() { rm -rf "$1"; }
IM_STUB_EOF
. "$_imt/stubs.sh"
Install_ImageMagick >/dev/null 2>&1; _rc=$?
[ ! -e "$_imt/inst/bin/MagickWand-config" ] \
  && ok "stale ImageMagick version is removed for rebuild" || ko "stale version install was kept"
[ "$_dl_arg" = "ImageMagick-7.1.2-13.tar.gz" ] \
  && ok "ImageMagick download uses the build filename" || ko "Download_src got [$_dl_arg]"
[ $_rc -eq 0 ] && ok "ImageMagick installs from a freshly downloaded tarball" || ko "ImageMagick install rc=$_rc"
. "$_imt/orig_funcs.sh"
cd "$_old_pwd"; current_dir="$_old_current_dir"
unset imagick_install_dir imagemagick_ver _imt _old_current_dir _old_pwd _dl_arg IM_FIXTURE

echo "== _lib_rebuild_reason + dependency version probes =="
# Shared version-aware rebuild check: an absent marker is left to the normal
# install branch; a matching version stays installed; a mismatch or an
# unreadable version must rebuild.
_lv="$work/libver"; mkdir -p "$_lv"; : > "$_lv/marker"
_test_probe_ver(){ printf '%s\n' "${TEST_PROBE_VER}"; }
TEST_PROBE_VER="1.2.3"
_r=$(_lib_rebuild_reason "1.2.3" "$_lv/marker" _test_probe_ver)
[ -z "$_r" ] && ok "matching version needs no rebuild" || ko "matching version flagged: [$_r]"
TEST_PROBE_VER="1.2.2"
_r=$(_lib_rebuild_reason "1.2.3" "$_lv/marker" _test_probe_ver)
[[ "$_r" == *"installed 1.2.2, expected 1.2.3"* ]] \
  && ok "version mismatch reports installed vs expected" || ko "bad mismatch reason: [$_r]"
TEST_PROBE_VER=""
_r=$(_lib_rebuild_reason "1.2.3" "$_lv/marker" _test_probe_ver)
[[ "$_r" == *"unknown"* ]] && ok "unreadable version triggers rebuild" || ko "unknown version not flagged: [$_r]"
_r=$(_lib_rebuild_reason "1.2.3" "$_lv/missing" _test_probe_ver)
[ -z "$_r" ] && ok "absent install marker is left to the install branch" || ko "absent marker produced reason: [$_r]"
unset -f _test_probe_ver

_p="$work/pfx_curl"; mkdir -p "$_p/include/curl" "$_p/bin"
printf '#define LIBCURL_VERSION "8.24.0"\n' > "$_p/include/curl/curlver.h"
[ "$(_curl_installed_ver "$_p")" = "8.24.0" ] && ok "curl version read from curlver.h" || ko "curl header probe: [$(_curl_installed_ver "$_p")]"
rm -f "$_p/include/curl/curlver.h"
printf '#!/bin/sh\necho "libcurl 8.23.0"\n' > "$_p/bin/curl-config"; chmod +x "$_p/bin/curl-config"
[ "$(_curl_installed_ver "$_p")" = "8.23.0" ] && ok "curl version falls back to curl-config" || ko "curl-config fallback: [$(_curl_installed_ver "$_p")]"

_p="$work/pfx_ft"; mkdir -p "$_p/include/freetype2/freetype"
printf '#define FREETYPE_MAJOR  2\n#define FREETYPE_MINOR  15\n#define FREETYPE_PATCH  0\n' > "$_p/include/freetype2/freetype/freetype.h"
[ "$(_freetype_installed_ver "$_p")" = "2.15.0" ] && ok "freetype version read from freetype.h" || ko "freetype probe: [$(_freetype_installed_ver "$_p")]"

_p="$work/pfx_argon2"; mkdir -p "$_p/lib/pkgconfig"
printf 'Name: libargon2\nVersion: 20190702\n' > "$_p/lib/pkgconfig/libargon2.pc"
[ "$(_argon2_installed_ver "$_p")" = "20190702" ] && ok "libargon2 version read from libargon2.pc" || ko "argon2 probe: [$(_argon2_installed_ver "$_p")]"

_p="$work/pfx_sodium"; mkdir -p "$_p/include/sodium"
printf '#define SODIUM_VERSION_STRING "1.0.22"\n' > "$_p/include/sodium/version.h"
[ "$(_libsodium_installed_ver "$_p")" = "1.0.22" ] && ok "libsodium version read from version.h" || ko "sodium probe: [$(_libsodium_installed_ver "$_p")]"

_p="$work/pfx_zip"; mkdir -p "$_p/include" "$_p/lib/pkgconfig"
printf '#define LIBZIP_VERSION "1.12.1"\n' > "$_p/include/zipconf.h"
[ "$(_libzip_installed_ver "$_p")" = "1.12.1" ] && ok "libzip version read from zipconf.h" || ko "libzip header probe: [$(_libzip_installed_ver "$_p")]"
rm -f "$_p/include/zipconf.h"
printf 'Version: 1.11.3\n' > "$_p/lib/pkgconfig/libzip.pc"
[ "$(_libzip_installed_ver "$_p")" = "1.11.3" ] && ok "libzip version falls back to libzip.pc" || ko "libzip pc probe: [$(_libzip_installed_ver "$_p")]"

. "$ROOT/include/openssl.sh"
_p="$work/pfx_ssl"; mkdir -p "$_p/include/openssl" "$_p/bin"
printf '# define OPENSSL_VERSION_STR "3.5.10"\n' > "$_p/include/openssl/opensslv.h"
[ "$(_openssl_installed_ver "$_p")" = "3.5.10" ] && ok "OpenSSL version read from opensslv.h" || ko "OpenSSL header probe: [$(_openssl_installed_ver "$_p")]"
rm -f "$_p/include/openssl/opensslv.h"
printf '#!/bin/sh\necho "OpenSSL 3.5.7 9 Jun 2026 (Library: OpenSSL 3.5.10 1 Dec 2026)"\n' > "$_p/bin/openssl"; chmod +x "$_p/bin/openssl"
[ "$(_openssl_installed_ver "$_p")" = "3.5.7" ] && ok "OpenSSL version falls back to binary banner" || ko "OpenSSL binary probe: [$(_openssl_installed_ver "$_p")]"

. "$ROOT/include/jemalloc.sh"
. "$ROOT/include/tcmalloc.sh"
_p="$work/pfx_jem"; mkdir -p "$_p/bin"
printf '#!/bin/sh\necho "5.3.1-0-g81034ce1f137"\n' > "$_p/bin/jemalloc-config"; chmod +x "$_p/bin/jemalloc-config"
[ "$(_jemalloc_installed_ver "$_p")" = "5.3.1" ] && ok "jemalloc version read from jemalloc-config" || ko "jemalloc probe: [$(_jemalloc_installed_ver "$_p")]"

_p="$work/pfx_tc"; mkdir -p "$_p/include/gperftools" "$_p/lib/pkgconfig"
printf '#define TC_VERSION_MAJOR  2\n#define TC_VERSION_MINOR  18\n#define TC_VERSION_PATCH  ""\n' > "$_p/include/gperftools/tcmalloc.h"
[ "$(_tcmalloc_installed_ver "$_p")" = "2.18" ] && ok "tcmalloc version read from tcmalloc.h" || ko "tcmalloc header probe: [$(_tcmalloc_installed_ver "$_p")]"
rm -f "$_p/include/gperftools/tcmalloc.h"
printf 'Version: 2.18\n' > "$_p/lib/pkgconfig/libtcmalloc.pc"
[ "$(_tcmalloc_installed_ver "$_p")" = "2.18" ] && ok "tcmalloc version falls back to libtcmalloc.pc" || ko "tcmalloc pc probe: [$(_tcmalloc_installed_ver "$_p")]"

# End-to-end with one real probe: a stale curl install must produce a
# rebuild reason while a current one stays installed.
_p="$work/pfx_integ"; mkdir -p "$_p/include/curl" "$_p/lib"; : > "$_p/lib/libcurl.la"
printf '#define LIBCURL_VERSION "8.24.0"\n' > "$_p/include/curl/curlver.h"
curl_install_dir="$_p"; curl_ver="8.24.0"
_r=$(_lib_rebuild_reason "$curl_ver" "$_p/lib/libcurl.la" _curl_installed_ver)
[ -z "$_r" ] && ok "current curl install needs no rebuild" || ko "current curl flagged: [$_r]"
curl_ver="8.24.1"
_r=$(_lib_rebuild_reason "$curl_ver" "$_p/lib/libcurl.la" _curl_installed_ver)
[[ "$_r" == *"8.24.0"* && "$_r" == *"8.24.1"* ]] \
  && ok "stale curl version triggers rebuild" || ko "stale curl not flagged: [$_r]"
unset curl_install_dir curl_ver _r

# Lua stack stamps: LuaJIT's runtime version is a build number, not the
# versions.txt tag, so installers record the tag in stamp files.
_p="$work/pfx_lua"; mkdir -p "$_p/lib/lua/5.1"
printf '2.1-20261117\n' > "$_p/lib/.lnmp-luajit2.version"
printf '0.1.35rc3\n' > "$_p/lib/lua/5.1/.lnmp-lua-resty-core.version"
printf '0.15\n' > "$_p/lib/lua/5.1/.lnmp-lua-resty-lrucache.version"
printf '2.1.0.20\n' > "$_p/lib/lua/5.1/.lnmp-lua-cjson.version"
[ "$(_luajit2_installed_ver "$_p")" = "2.1-20261117" ] && ok "LuaJIT stamp is read" || ko "LuaJIT stamp probe: [$(_luajit2_installed_ver "$_p")]"
[ "$(_lua_resty_core_installed_ver "$_p")" = "0.1.35rc3" ] && ok "lua-resty-core stamp is read" || ko "resty-core stamp probe: [$(_lua_resty_core_installed_ver "$_p")]"
[ "$(_lua_resty_lrucache_installed_ver "$_p")" = "0.15" ] && ok "lua-resty-lrucache stamp is read" || ko "lrucache stamp probe: [$(_lua_resty_lrucache_installed_ver "$_p")]"
[ "$(_lua_cjson_installed_ver "$_p")" = "2.1.0.20" ] && ok "lua-cjson stamp is read" || ko "cjson stamp probe: [$(_lua_cjson_installed_ver "$_p")]"
rm -f "$_p/lib/.lnmp-luajit2.version"
[ -z "$(_luajit2_installed_ver "$_p")" ] && ok "missing LuaJIT stamp marks old install unknown" || ko "missing LuaJIT stamp returned a version"
rm -rf "$_lv" "$_p" "$work/pfx_curl" "$work/pfx_ft" "$work/pfx_argon2" "$work/pfx_sodium" "$work/pfx_zip" "$work/pfx_ssl" "$work/pfx_jem" "$work/pfx_tc" "$work/pfx_integ"

echo "== PHP dependency auto-update helpers (openssl.sh / php-common.sh / upgrade_php.sh) =="
# OpenSSL configure/build mode selection: an OpenSSL 3 host only wants the local
# OpenSSL tree when PHP is the build target; the upgrade path passes 'y'.
_ossl_bin="$work/fake-ossl-bin"; mkdir -p "$_ossl_bin"
printf '#!/bin/sh\necho "OpenSSL 3.5.10 1 Dec 2026"\n' > "$_ossl_bin/openssl"
chmod +x "$_ossl_bin/openssl"
_old_path="$PATH"; PATH="$_ossl_bin:$PATH"
_openssl_init_php_ssl y
[ "$php_with_ssl" = "--with-ssl" ] && [ "$with_old_openssl_flag" = y ] \
  && ok "OpenSSL 3 + PHP build selects local OpenSSL with --with-ssl" \
  || ko "OpenSSL 3 + y produced ssl=[$php_with_ssl] flag=[$with_old_openssl_flag]"
_openssl_init_php_ssl ""
[ "$php_with_ssl" = "--with-ssl" ] && [ -z "$with_old_openssl_flag" ] \
  && ok "OpenSSL 3 without PHP selection does not request a local OpenSSL build" \
  || ko "OpenSSL 3 without selection produced flag=[$with_old_openssl_flag]"
_openssl_init_php_ssl 2
[ "$with_old_openssl_flag" = y ] \
  && ok "OpenSSL 3 + php_option selects local OpenSSL" \
  || ko "OpenSSL 3 + php_option 2 did not select local OpenSSL"
printf '#!/bin/sh\necho "OpenSSL 1.1.1w 11 Sep 2023"\n' > "$_ossl_bin/openssl"
_openssl_init_php_ssl ""
[ "$php_with_ssl" = "--with-ssl=${openssl_install_dir}" ] && [ "$with_old_openssl_flag" = y ] \
  && ok "pre-3 OpenSSL always requests its prefix and local build" \
  || ko "pre-3 OpenSSL produced ssl=[$php_with_ssl] flag=[$with_old_openssl_flag]"
PATH="$_old_path"
unset _ossl_bin _old_path

# Marker/version detection and rebuild decision for the upgrade path.
_ossl_upd="$work/ossl_upd"; mkdir -p "$_ossl_upd/lib64" "$_ossl_upd/include/openssl"
: > "$_ossl_upd/lib64/libssl.a"
printf '# define OPENSSL_VERSION_STR "3.5.10"\n' > "$_ossl_upd/include/openssl/opensslv.h"
openssl_install_dir="$_ossl_upd"; openssl_ver="3.5.10"
[ "$(_openssl_install_marker)" = "$_ossl_upd/lib64/libssl.a" ] \
  && ok "OpenSSL marker accepts the lib64 layout" \
  || ko "lib64 marker was [$(_openssl_install_marker)]"
with_old_openssl_flag=y
[ -z "$(_openssl_rebuild_reason)" ] && ! _openssl_rebuild_needed \
  && ok "current OpenSSL requires no rebuild" \
  || ko "current OpenSSL flagged: [$(_openssl_rebuild_reason)]"
openssl_ver="3.5.11"
_r=$(_openssl_rebuild_reason)
[[ "$_r" == *"3.5.10"* && "$_r" == *"3.5.11"* ]] && _openssl_rebuild_needed \
  && ok "version-mismatched OpenSSL triggers rebuild" \
  || ko "OpenSSL mismatch reason/decision wrong: [$_r]"
rm -f "$_ossl_upd/lib64/libssl.a"
_r=$(_openssl_rebuild_reason)
[[ "$_r" == *"not installed"* ]] && _openssl_rebuild_needed \
  && ok "missing OpenSSL install triggers install/rebuild" \
  || ko "missing OpenSSL reason/decision wrong: [$_r]"
: > "$_ossl_upd/lib64/libssl.a"
openssl_ver="3.5.10"
with_old_openssl_flag=""
if _openssl_rebuild_needed; then ko "OpenSSL rebuild requested when flag is not set"; else ok "OpenSSL rebuild is gated by with_old_openssl_flag"; fi
rm -rf "$_ossl_upd"
unset openssl_install_dir openssl_ver with_old_openssl_flag php_with_ssl _r

echo "== Install_openSSL: fresh source tree has no Makefile =="
# OpenSSL source tarballs do not ship a Makefile until ./config runs. The
# build path must tolerate "make clean" failing on a fresh tree.
_osl_ok=$(bash -c '
  ROOT=$1; work=$2
  . "$ROOT/include/common.sh"
  . "$ROOT/include/openssl.sh"
  current_dir="$work/ossl"; mkdir -p "$current_dir/src"
  openssl_install_dir="$work/ossl-install"; openssl_ver="3.5.10"; with_old_openssl_flag=y
  mkdir -p "$current_dir/src/openssl-3.5.10"
  cat > "$current_dir/src/openssl-3.5.10/config" <<"EOF"
#!/bin/sh
exit 0
EOF
  chmod +x "$current_dir/src/openssl-3.5.10/config"
  tar czf "$current_dir/src/openssl-3.5.10.tar.gz" -C "$current_dir/src" openssl-3.5.10
  : > "$current_dir/src/cacert.pem"
  make(){ [ "$1" = clean ] && return 1; return 0; }
  compile_and_install(){ mkdir -p "$openssl_install_dir/lib"; : > "$openssl_install_dir/lib/libcrypto.a"; return 0; }
  success_msg(){ :; }
  fail_msg(){ echo "fail_msg: $*" >&2; return 1; }
  cleanup_src(){ rm -rf "$@"; }
  Install_openSSL
' _ "$ROOT" "$work"; echo $?)
[ "${_osl_ok}" = 0 ] \
  && ok "OpenSSL build tolerates a fresh tree with no Makefile" \
  || ko "OpenSSL build aborted on a fresh source tree (exit ${_osl_ok})"
unset _osl_ok

# Missing dependency archives are auto-fetched through Download_src; a valid
# cached archive is reused without hitting wget.
_dep_root="$work/depfetch"; mkdir -p "$_dep_root/src"
_old_current_dir="$current_dir"; _old_pwd="$PWD"
current_dir="$_dep_root"; cd "$_dep_root/src"
rm -f "$WGET_LOG" libzip-test.tar.gz
_php_dep_fetch libzip libzip-test.tar.gz "https://libzip.org/download/libzip-test.tar.gz" >/dev/null 2>&1; _rc=$?
[ $_rc -eq 0 ] && [ -s libzip-test.tar.gz ] && [ "$(wget_calls)" -ge 1 ] \
  && grep -q 'https://libzip.org/download/libzip-test.tar.gz' "$WGET_LOG" \
  && ok "missing PHP dependency source is downloaded via Download_src" \
  || ko "dependency auto-fetch failed (rc=$_rc, wget=$(wget_calls)x)"
rm -f "$WGET_LOG"
_php_dep_fetch libzip libzip-test.tar.gz "https://libzip.org/download/libzip-test.tar.gz" >/dev/null 2>&1; _rc=$?
[ $_rc -eq 0 ] && [ "$(wget_calls)" -eq 0 ] \
  && ok "valid cached PHP dependency source is reused without wget" \
  || ko "cached dependency source hit wget ($(wget_calls)x) or failed rc=$_rc"

# _php_dep_fetch hands both fallback and expected-top-dir to Download_src via
# the dynamically scoped variables it reads.
_fetch_ctx=$(
  Download_src() { printf '%s|%s|%s\n' "${src_url}" "${src_url_fallback}" "${src_expected_dir}"; printf x > "$1"; }
  _php_dep_fetch freetype freetype-test.tar.gz "https://primary.invalid/ft.tar.gz" "https://fallback.invalid/ft.tar.gz" "freetype-2.15.0"
) ; _fetch_ctx="${_fetch_ctx##*$'\n'}"
[ "${_fetch_ctx}" = "https://primary.invalid/ft.tar.gz|https://fallback.invalid/ft.tar.gz|freetype-2.15.0" ] \
  && ok "_php_dep_fetch passes URL, fallback and expected dir to Download_src" \
  || ko "_php_dep_fetch context was [${_fetch_ctx}]"

# PGP verification is opt-out with VERIFY_CHECKSUM=no and forwards the right
# file/component/signature URL when enabled.
_pgp_call=$(
  VERIFY_CHECKSUM=yes
  verify_pgp_signature() { printf '%s|%s|%s\n' "$1" "$2" "$3"; }
  _php_dep_verify_pgp Curl curl-test.tar.gz "https://curl.invalid/curl-test.tar.gz.asc"
)
[ "${_pgp_call}" = "curl-test.tar.gz|https://curl.invalid/curl-test.tar.gz.asc|Curl" ] \
  && ok "_php_dep_verify_pgp calls verify_pgp_signature with file, URL and component" \
  || ko "_php_dep_verify_pgp forwarded [${_pgp_call}]"
_pgp_skip=$(
  VERIFY_CHECKSUM=no
  verify_pgp_signature() { echo CALLED; return 1; }
  _php_dep_verify_pgp Curl curl-test.tar.gz "https://curl.invalid/curl-test.tar.gz.asc"
); _rc=$?
[ $_rc -eq 0 ] && [ -z "${_pgp_skip}" ] \
  && ok "VERIFY_CHECKSUM=no skips dependency PGP verification" \
  || ko "VERIFY_CHECKSUM=no still verified (rc=$_rc out=${_pgp_skip})"

# upgrade_php_deps orchestrates OpenSSL then install_php_deps, and propagates
# failures before PHP is touched. Stub the heavy builders in a sourced file.
_upd="$work/upgdeptest"; mkdir -p "$_upd/src" "$_upd/openssl/lib" "$_upd/openssl/include/openssl" "$_upd/bin"
: > "$_upd/openssl/lib/libssl.a"
printf '# define OPENSSL_VERSION_STR "3.5.10"\n' > "$_upd/openssl/include/openssl/opensslv.h"
cat > "$_upd/bin/openssl" <<'UPD_OSSL_BIN'
#!/bin/sh
echo "OpenSSL 3.5.10 1 Dec 2026"
UPD_OSSL_BIN
chmod +x "$_upd/bin/openssl"
cat > "$_upd/stubs.sh" <<'UPD_STUBS'
download_openssl() { echo "download_openssl" >> "$UPD_LOG"; return 0; }
Install_openSSL() { echo "Install_openSSL" >> "$UPD_LOG"; return "${UPD_OSSL_RC:-0}"; }
install_php_deps() { echo "install_php_deps:$1" >> "$UPD_LOG"; return "${UPD_DEPS_RC:-0}"; }
_php_dep_fetch() { echo "_php_dep_fetch:$1" >> "$UPD_LOG"; return 0; }
UPD_STUBS
current_dir="$_upd"; openssl_install_dir="$_upd/openssl"; openssl_ver="3.5.10"
UPD_LOG="$_upd/log"; PATH="$_upd/bin:$PATH"
cd "$_upd/src"
: > "$UPD_LOG"
( . "$_upd/stubs.sh"; upgrade_php_deps 8.5.14 ) > "$_upd/current.log" 2>&1; _rc=$?
[ $_rc -eq 0 ] && [ "$(tr '\n' ',' < "$UPD_LOG")" = "install_php_deps:8.5.14," ] \
  && ok "current dependencies: OpenSSL skipped, install_php_deps called once" \
  || ko "current dependency run rc=$_rc log=[$(tr '\n' ',' < "$UPD_LOG")]"

printf '# define OPENSSL_VERSION_STR "3.5.7"\n' > "$_upd/openssl/include/openssl/opensslv.h"
: > "$UPD_LOG"
( . "$_upd/stubs.sh"; upgrade_php_deps 8.5.14 ) > "$_upd/stale.log" 2>&1; _rc=$?
[ $_rc -eq 0 ] \
  && [ "$(tr '\n' ',' < "$UPD_LOG")" = "download_openssl,_php_dep_fetch:cacert,Install_openSSL,install_php_deps:8.5.14," ] \
  && ok "stale OpenSSL: source+cacert fetched, OpenSSL rebuilt before PHP deps" \
  || ko "stale dependency order rc=$_rc log=[$(tr '\n' ',' < "$UPD_LOG")]"

: > "$UPD_LOG"
( . "$_upd/stubs.sh"; UPD_OSSL_RC=1 upgrade_php_deps 8.5.14 ) > "$_upd/osslfail.log" 2>&1; _rc=$?
[ $_rc -ne 0 ] && ! grep -q '^install_php_deps' "$UPD_LOG" \
  && ok "OpenSSL update failure aborts before PHP dependency/PHP build" \
  || ko "OpenSSL failure rc=$_rc log=[$(tr '\n' ',' < "$UPD_LOG")]"

printf '# define OPENSSL_VERSION_STR "3.5.10"\n' > "$_upd/openssl/include/openssl/opensslv.h"
: > "$UPD_LOG"
( . "$_upd/stubs.sh"; UPD_DEPS_RC=1 upgrade_php_deps 8.5.14 ) > "$_upd/depsfail.log" 2>&1; _rc=$?
[ $_rc -ne 0 ] && grep -q 'PHP dependency update failed' "$_upd/depsfail.log" \
  && ok "dependency failure propagates out of upgrade_php_deps" \
  || ko "dependency failure rc=$_rc output=[$(cat "$_upd/depsfail.log")]"

grep -q 'upgrade_php_deps "${NEW_php_ver}"' "$ROOT/include/upgrade_php.sh" \
  && ok "Upgrade_PHP invokes the dependency check before backup/build" \
  || ko "Upgrade_PHP does not call upgrade_php_deps"
_missing_line=$(grep -n 'PHP source php-${NEW_php_ver}.tar.gz is missing' "$ROOT/include/upgrade_php.sh" | cut -d: -f1)
_deps_line=$(grep -n 'upgrade_php_deps "${NEW_php_ver}"' "$ROOT/include/upgrade_php.sh" | cut -d: -f1)
[ -n "$_missing_line" ] && [ -n "$_deps_line" ] && [ "$_missing_line" -lt "$_deps_line" ] \
  && ok "Upgrade_PHP aborts on missing PHP source before touching dependencies" \
  || ko "missing-source guard absent or after dependency update (guard=${_missing_line} deps=${_deps_line})"
grep -q '\. ./include/openssl.sh' "$ROOT/upgrade.sh" && grep -q '\. ./include/php-common.sh' "$ROOT/upgrade.sh" \
  && ok "upgrade.sh loads openssl.sh and php-common.sh" \
  || ko "upgrade.sh missing dependency helper sources"

PATH="${PATH#$_upd/bin:}"
cd "$_old_pwd" || exit 97; current_dir="$_old_current_dir"
rm -rf "$_dep_root" "$_upd"
unset _old_path _old_current_dir _old_pwd _dep_root _upd _rc _r UPD_LOG pfx ossl 2>/dev/null || true
unset php_with_ssl with_old_openssl_flag openssl_install_dir openssl_ver


echo "== PHP extension registry covers pgsql for install and uninstall =="
# pgsql was installed through a special case in install.sh but was absent from
# EXT_SCRIPTS, so uninstall_enabled_exts never removed it and the uninstall
# menu had no entry. Keep the registry and both menus in sync.
_ext_pgsql_spec=$(bash -c 'current_dir="$1"; . "$2"; printf "%s" "${EXT_SCRIPTS[pgsql]:-}"' _ "$ROOT" "$ROOT/include/ext-common.sh")
[ "${_ext_pgsql_spec}" = "pecl_pgsql.sh|Install_pecl_pgsql|Uninstall_pecl_pgsql" ] \
  && ok "EXT_SCRIPTS has pgsql install+uninstall functions" \
  || ko "EXT_SCRIPTS is missing pgsql"
_ext_pgsql_flag=$(bash -c 'current_dir="$1"; . "$2"; printf "%s" "${EXT_FLAGS[pgsql]:-}"' _ "$ROOT" "$ROOT/include/ext-common.sh")
[ "${_ext_pgsql_flag}" = "pecl_pgsql" ] \
  && ok "EXT_FLAGS maps pgsql to pecl_pgsql" \
  || ko "EXT_FLAGS is missing pgsql"
unset _ext_pgsql_spec _ext_pgsql_flag
grep -q 'ext_set_from_names "${php_extensions}"' "$ROOT/uninstall.sh" \
  && ok "uninstall.sh can select pgsql through the registry" \
  || ko "uninstall.sh cannot select pgsql through the registry"
grep -q 'pecl_pgsql=1' "$ROOT/install.sh" \
  && ok "install.sh can select pgsql" \
  || ko "install.sh cannot select pgsql"
_ext_keys=$(bash -c 'current_dir="$1"; . "$2"; printf "%s\n" "${!EXT_SCRIPTS[@]}" | sort' _ "$ROOT" "$ROOT/include/ext-common.sh")
_flag_keys=$(bash -c 'current_dir="$1"; . "$2"; printf "%s\n" "${!EXT_FLAGS[@]}" | sort' _ "$ROOT" "$ROOT/include/ext-common.sh")
[ "${_ext_keys}" = "${_flag_keys}" ] \
  && ok "EXT_SCRIPTS and EXT_FLAGS cover the same extensions" \
  || ko "extension registry mismatch: scripts=[${_ext_keys}] flags=[${_flag_keys}]"
unset _ext_keys _flag_keys

_ext_helpers_ok=$(bash -c '
  current_dir="$1"
  . "$2"
  ext_set_from_numbers "2 8 9" || exit 1
  [ "${pecl_imagick}" = 1 ] && [ "${pecl_redis}" = 1 ] && [ "${pecl_memcached}" = 1 ] || exit 2
  [ "$(ext_name_at 1)" = "ioncube" ] || exit 3
  [ "$(ext_name_at 14)" = "xdebug" ] || exit 4
  [ "$(ext_count)" -eq 14 ] || exit 5
  [ "${#EXT_SCRIPTS[@]}" -eq "$(ext_count)" ] || exit 8
  declare -A _seen_ext=()
  for ext in "${EXT_ORDER[@]}"; do
    [ -z "${_seen_ext[$ext]:-}" ] || exit 9
    _seen_ext[$ext]=1
  done
  for ((i = 1; i <= $(ext_count); i++)); do
    ext=$(ext_name_at "$i")
    [ -n "${EXT_SCRIPTS[$ext]:-}" ] || exit 10
    [ "${EXT_FLAGS[$ext]:-}" = "pecl_${ext}" ] || exit 15
  done
  ext_set_from_names "pgsql,swoole" || exit 6
  [ "${pecl_pgsql}" = 1 ] && [ "${pecl_swoole}" = 1 ] || exit 7
  ext_set_from_numbers "1,3" || exit 11
  [ "${pecl_ioncube}" = 1 ] && [ "${pecl_fileinfo}" = 1 ] || exit 12
  ext_set_from_names "redis, mongodb" || exit 13
  [ "${pecl_mongodb}" = 1 ] || exit 14
' _ "$ROOT" "$ROOT/include/ext-common.sh"; echo $?)
[ "${_ext_helpers_ok}" = 0 ] \
  && ok "extension menu helpers set flags from numbers and names" \
  || ko "extension menu helper regression (exit ${_ext_helpers_ok})"
_ext_menu=$(bash -c 'current_dir="$1"; . "$2"; ext_print_menu Install' _ "$ROOT" "$ROOT/include/ext-common.sh")
echo "${_ext_menu}" | grep -q '14\. Install xdebug' \
  && echo "${_ext_menu}" | grep -q '12\. Install pgsql' \
  && ok "extension menu is generated from EXT_ORDER" \
  || ko "extension menu output is wrong: ${_ext_menu}"
unset _ext_helpers_ok _ext_menu


echo "== configure_phpmyadmin (include/phpmyadmin-common.sh) =="
_pma="$work/phpmyadmin"
mkdir -p "$_pma"
cat > "$_pma/config.sample.inc.php" <<'PMA_EOF'
<?php
$cfg['UploadDir'] = '';
$cfg['SaveDir'] = '';
$cfg['Servers'][$i]['host'] = 'localhost';
$cfg['blowfish_secret'] = '';
PMA_EOF
printf 'readme\n' > "$_pma/README"
run_user=$(id -un); run_group=$(id -gn)
# shellcheck disable=SC1091  # test sources the system under test by path
. "$ROOT/include/phpmyadmin-common.sh"
configure_phpmyadmin "$_pma"
[ -f "$_pma/config.inc.php" ] && ok "phpMyAdmin config.inc.php is created from the sample" || ko "config.inc.php was not created"
grep -qF "UploadDir'] = 'upload';" "$_pma/config.inc.php" && grep -qF "SaveDir'] = 'save';" "$_pma/config.inc.php" \
  && ok "phpMyAdmin upload/save directories are configured" || ko "phpMyAdmin upload/save settings missing"
grep -qF "host'] = '127.0.0.1';" "$_pma/config.inc.php" \
  && ok "phpMyAdmin connects to the local database host" || ko "phpMyAdmin host setting missing"
grep -qE "blowfish_secret'].*= '[^']{32}';" "$_pma/config.inc.php" \
  && ok "phpMyAdmin blowfish_secret is replaced with 32 random chars" || ko "phpMyAdmin blowfish_secret not set"
[ -d "$_pma/upload" ] && [ -d "$_pma/save" ] && ok "phpMyAdmin upload/save directories exist" || ko "phpMyAdmin upload/save dirs missing"
[ "$(stat -c %a "$_pma/upload")" = 755 ] && [ "$(stat -c %a "$_pma/README")" = 644 ] \
  && ok "phpMyAdmin permissions are normalised (755 dirs / 644 files)" || ko "phpMyAdmin permissions wrong"
rm -rf "$_pma"

echo "== extension source extraction clears stale build state =="
# A failed cross-version extension build (e.g. phpredis for PHP 8.6) leaves
# generated *.dep files in src/. Re-extracting the same source directory for a
# different PHP leaves make depending on headers that no longer exist, like
# /usr/local/php/include/php/main/streams/php_stream_errors.h. Extraction must
# start from a clean directory.
_ex_src="$work/ext_extract_src"
rm -rf "$_ex_src"
mkdir -p "$_ex_src/build/pkg-1.0" "$_ex_src/work/pkg-1.0"
printf 'fresh\n' > "$_ex_src/build/pkg-1.0/config.m4"
tar czf "$_ex_src/pkg-1.0.tgz" -C "$_ex_src/build" pkg-1.0
printf 'stale dep\n' > "$_ex_src/work/pkg-1.0/redis.dep"
(
  cd "$_ex_src/work" || exit 1
  . "$ROOT/include/ext-common.sh"
  ext_extract_src "../pkg-1.0.tgz" "pkg-1.0" || exit 2
  [ ! -e "pkg-1.0/redis.dep" ] || exit 3
  [ -f "pkg-1.0/config.m4" ] || exit 4
); _ex_rc=$?
[ "$_ex_rc" -eq 0 ] \
  && ok "ext_extract_src removes stale build files before extracting" \
  || ko "ext_extract_src kept stale files (exit ${_ex_rc})"
grep -q 'ext_extract_src "${_redis_tgz}" "redis-${_redis_ver}"' "$ROOT/include/redis.sh" \
  && ok "redis extracts phpredis into a clean directory" \
  || ko "redis no longer cleans its source directory before extracting"
grep -q '|| ! compile_and_install; then' "$ROOT/include/redis.sh" \
  && ok "redis stops when phpize/configure/make fails" \
  || ko "redis ignores a failed build step"
unset _ex_src _ex_rc


offline_summary "PHP option window, php-common/upgrade_php/ImageMagick/OpenSSL/extension logic"
