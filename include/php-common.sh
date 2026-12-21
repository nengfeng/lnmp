#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
# Description: Common functions for PHP installation

# php_ver_ge_84 / openssl_ver_ge_32 / can_use_openssl_argon2 live in
# include/common.sh: check_download.sh needs them before this file is ever
# sourced (checkDownload runs before any Install_PHP).

# Install PHP dependency libraries
# Usage: install_php_deps [php_ver]
#   php_ver: PHP version string (e.g., "8.3.20", "8.4.10")
#   PHP 8.4+ uses OpenSSL built-in Argon2, no libargon2 needed

# Extract a source tarball and enter the resulting directory, failing with a
# clear, actionable message instead of a confusing later error. Needed
# because upgrades on older installs (or pre-downloads) may be missing
# some dependency tarballs in src/.
# Usage: enter_src_dir <component> <tarball> <dir>
enter_src_dir() {
  local component=$1 tarball=$2 dir=$3
  if [ ! -s "${tarball}" ]; then
    echo "${CERROR}[${component}] ${tarball} is missing or empty in src/. Run './download_sources.sh ${component}' (or './check_download.sh') and retry.${CEND}"
    return 1
  fi
  if ! tar xzf "${tarball}"; then
    echo "${CERROR}[${component}] failed to extract ${tarball} (corrupt or truncated) — delete it and re-download${CEND}"
    return 1
  fi
  if ! pushd "${dir}" > /dev/null; then
    # Show what the archive actually produced so the failure is self-explanatory.
    # Typical cause: a GitHub auto-tag archive that was never re-packed (its
    # top-level dir is <repo>-<tag>, not the release dir).
    local actual="" first
    first=$(tar tzf "${tarball}" 2>/dev/null | head -1)
    case "${first}" in
      */) actual="${first%/}" ;;
    esac
    if [ -n "${actual}" ]; then
      echo "${CERROR}[${component}] ${tarball} extracts to '${actual}/', not '${dir}/' (a GitHub auto-tag archive left un-repacked).${CEND}"
      echo "Fix in this src/ dir: mv '${actual}' '${dir}' and re-run — or delete '${actual}' and '${tarball}' and re-run the install (newer lnmp re-packs it automatically).${CEND}"
    else
      echo "${CERROR}[${component}] extraction of ${tarball} did not produce ${dir}/${CEND}"
    fi
    return 1
  fi
  return 0
}

# Ensure a PHP dependency source archive is present in src/. Download_src
# reuses a valid cached archive (integrity-probed) and downloads only when it
# is missing or corrupt; callers verify signatures/checksums separately.
# Usage: _php_dep_fetch <component> <filename> <url> [fallback_url] [expected_dir]
_php_dep_fetch() {
  local component=$1 file_name=$2 url=$3 fallback=${4:-} expected=${5:-}
  if ! command -v Download_src >/dev/null 2>&1; then
    echo "${CFAILURE}${component} source ${file_name} is missing and Download_src is unavailable${CEND}"
    return 1
  fi
  local src_url="${url}"
  local src_url_fallback="${fallback}"
  local src_expected_dir="${expected}"
  echo "Fetching ${component} source ${file_name}..."
  Download_src "${file_name}" || return 1
  if [ ! -s "${file_name}" ]; then
    echo "${CFAILURE}${component} source ${file_name} is missing after download${CEND}"
    return 1
  fi
  return 0
}

# Verify an upstream PGP signature when checksum verification is enabled.
# Every installer imports keys/ before checkDownload; upgrade paths did not,
# so import them here before verifying an auto-fetched dependency.
# Usage: _php_dep_verify_pgp <component> <filename> <sig_url>
_php_dep_verify_pgp() {
  local component=$1 file_name=$2 sig_url=$3
  [ "${VERIFY_CHECKSUM:-yes}" = "yes" ] || return 0
  if ! command -v verify_pgp_signature >/dev/null 2>&1; then
    echo "${CFAILURE}Cannot verify ${component} PGP signature (verify_pgp_signature unavailable)${CEND}"
    return 1
  fi
  if [ -z "${_php_dep_keys_imported:-}" ] && command -v gpg >/dev/null 2>&1; then
    local _key
    for _key in "${current_dir}/keys/"*.asc; do
      [ -e "${_key}" ] && gpg --import "${_key}" >/dev/null 2>&1 || true
    done
    _php_dep_keys_imported=1
  fi
  verify_pgp_signature "${file_name}" "${sig_url}" "${component}" || {
    echo "${CFAILURE}${component} PGP signature verification failed for ${file_name}${CEND}"
    return 1
  }
  return 0
}

# Installed versions of the PHP build dependencies. Each probe takes an
# optional install prefix (defaulting to the configured one) so the
# version-aware rebuild checks can be tested against a temporary tree.
_curl_installed_ver() {
  local prefix="${1:-${curl_install_dir}}" ver=""
  if [ -r "${prefix}/include/curl/curlver.h" ]; then
    ver=$(sed -n 's/^#define LIBCURL_VERSION "\([^"]*\)".*/\1/p' "${prefix}/include/curl/curlver.h" | head -1)
  fi
  if [ -z "${ver}" ] && [ -x "${prefix}/bin/curl-config" ]; then
    ver=$("${prefix}/bin/curl-config" --version 2>/dev/null | sed -n 's/^libcurl //p' | head -1)
  fi
  [ -n "${ver}" ] && printf '%s\n' "${ver}"
  return 0
}

_freetype_installed_ver() {
  local prefix="${1:-${freetype_install_dir}}" hdr major="" minor="" patch=""
  hdr="${prefix}/include/freetype2/freetype/freetype.h"
  if [ -r "${hdr}" ]; then
    major=$(awk '/^#define FREETYPE_MAJOR[[:space:]]/{print $3; exit}' "${hdr}")
    minor=$(awk '/^#define FREETYPE_MINOR[[:space:]]/{print $3; exit}' "${hdr}")
    patch=$(awk '/^#define FREETYPE_PATCH[[:space:]]/{print $3; exit}' "${hdr}")
  fi
  if [ -n "${major}" ] && [ -n "${minor}" ] && [ -n "${patch}" ]; then
    printf '%s.%s.%s\n' "${major}" "${minor}" "${patch}"
  elif [ -x "${prefix}/bin/freetype-config" ]; then
    "${prefix}/bin/freetype-config" --ftversion 2>/dev/null | head -1
  fi
  return 0
}

_argon2_installed_ver() {
  local prefix="${1:-/usr/local}"
  local pc="${prefix}/lib/pkgconfig/libargon2.pc"
  [ -r "${pc}" ] || return 0
  sed -n 's/^Version:[[:space:]]*//p' "${pc}" | head -1
}

_libsodium_installed_ver() {
  local prefix="${1:-/usr/local}"
  local hdr="${prefix}/include/sodium/version.h"
  [ -r "${hdr}" ] || return 0
  sed -n 's/^#define SODIUM_VERSION_STRING "\([^"]*\)".*/\1/p' "${hdr}" | head -1
}

_libzip_installed_ver() {
  local prefix="${1:-/usr/local}" ver=""
  local hdr="${prefix}/include/zipconf.h"
  local pc="${prefix}/lib/pkgconfig/libzip.pc"
  if [ -r "${hdr}" ]; then
    ver=$(sed -n 's/^#define LIBZIP_VERSION "\([^"]*\)".*/\1/p' "${hdr}" | head -1)
  fi
  if [ -z "${ver}" ] && [ -r "${pc}" ]; then
    ver=$(sed -n 's/^Version:[[:space:]]*//p' "${pc}" | head -1)
  fi
  [ -n "${ver}" ] && printf '%s\n' "${ver}"
  return 0
}

install_php_deps() {
  local php_ver=${1:-}
  pushd ${current_dir}/src > /dev/null

  # curl
  local curl_reason=""
  curl_reason=$(_lib_rebuild_reason "${curl_ver}" "${curl_install_dir}/lib/libcurl.la" _curl_installed_ver)
  if [ ! -e "${curl_install_dir}/lib/libcurl.la" ] || [ -n "${curl_reason}" ]; then
    if [ -n "${curl_reason}" ]; then
      echo "${CWARNING}curl rebuild required (${curl_reason}); rebuilding...${CEND}"
    fi
    local curl_file="curl-${curl_ver}.tar.gz"
    _php_dep_fetch curl "${curl_file}" "https://curl.se/download/${curl_file}" || return 1
    _php_dep_verify_pgp Curl "${curl_file}" "https://curl.se/download/${curl_file}.asc" || return 1
    enter_src_dir curl "${curl_file}" "curl-${curl_ver}" || return 1
    [ -e "/usr/local/lib/libnghttp2.so" ] && with_nghttp2='--with-nghttp2=/usr/local'
    ./configure --prefix=${curl_install_dir} ${php_with_ssl} ${with_nghttp2} || { popd > /dev/null; return 1; }
    compile_and_install || { popd > /dev/null; return 1; }
    popd > /dev/null
    cleanup_src curl-${curl_ver}
  fi

  # freetype
  local freetype_reason=""
  freetype_reason=$(_lib_rebuild_reason "${freetype_ver}" "${freetype_install_dir}/lib/libfreetype.la" _freetype_installed_ver)
  if [ ! -e "${freetype_install_dir}/lib/libfreetype.la" ] || [ -n "${freetype_reason}" ]; then
    if [ -n "${freetype_reason}" ]; then
      echo "${CWARNING}freetype rebuild required (${freetype_reason}); rebuilding...${CEND}"
    fi
    local freetype_file="freetype-${freetype_ver}.tar.gz"
    _php_dep_fetch freetype "${freetype_file}" \
      "https://download.savannah.gnu.org/releases/freetype/${freetype_file}" \
      "https://github.com/freetype/freetype/archive/refs/tags/VER-${freetype_ver//./-}.tar.gz" \
      "freetype-${freetype_ver}" || return 1
    if [[ "${freetype_ver}" =~ ^2\.(1[4-9]|[2-9][0-9])\. ]]; then
      _php_dep_fetch freetype-dlg "freetype-dlg-${freetype_dlg_sha}.tar.gz" \
        "https://github.com/nyorain/dlg/archive/${freetype_dlg_sha}.tar.gz" || return 1
    fi
    enter_src_dir freetype "${freetype_file}" "freetype-${freetype_ver}" || return 1
    # freetype 2.14+ builds a 'subprojects/dlg' git submodule that a plain source
    # tarball leaves empty, so make's copy_submodule target fails ("cp: cannot
    # stat subprojects/dlg/include/dlg/output.h"). Populate it from the
    # pre-downloaded pinned dlg archive, or fetch it inline if absent.
    if [[ "${freetype_ver}" =~ ^2\.(1[4-9]|[2-9][0-9])\. ]] && [ ! -f subprojects/dlg/include/dlg/output.h ]; then
      local dlg_pkg="${current_dir}/src/freetype-dlg-${freetype_dlg_sha}.tar.gz"
      if [ ! -s "${dlg_pkg}" ]; then
        echo "${CWARNING}freetype-dlg archive not in src/, fetching pinned dlg ${freetype_dlg_sha:0:8}...${CEND}"
        wget -q --timeout=30 --tries=3 -O "${dlg_pkg}" \
          "https://github.com/nyorain/dlg/archive/${freetype_dlg_sha}.tar.gz" || {
          echo "${CERROR}Could not fetch freetype 'dlg' submodule${CEND}"; popd > /dev/null; return 1; }
      fi
      mkdir -p subprojects/dlg
      tar -xzf "${dlg_pkg}" -C subprojects/dlg --strip-components=1 || { popd > /dev/null; return 1; }
      echo "[freetype] populated subprojects/dlg from dlg ${freetype_dlg_sha:0:8}"
    fi
    # A GitHub git-archive of freetype ships only the build templates
    # (builds/unix/configure.raw), not the generated autotools scripts, so the
    # mkbuild's 'cd builds/unix; ./configure' fails with "not found". Regenerate
    # them with autogen.sh when the tree lacks the generated configure.
    # Needs autoconf/automake/libtool (see check_sw.sh).
    if [ ! -f builds/unix/configure ] && [ -f autogen.sh ]; then
      echo "${CMSG}freetype tree lacks generated builds/unix/configure (git source); running autogen.sh...${CEND}"
      ./autogen.sh || { popd > /dev/null; return 1; }
    fi
    ./configure --prefix=${freetype_install_dir} --enable-freetype-config || { popd > /dev/null; return 1; }
    compile_and_install || { popd > /dev/null; return 1; }
    ln -sf ${freetype_install_dir}/include/freetype2/* /usr/include/
    [ -d /usr/lib/pkgconfig ] && /bin/cp ${freetype_install_dir}/lib/pkgconfig/freetype2.pc /usr/lib/pkgconfig/
    popd > /dev/null
    cleanup_src freetype-${freetype_ver}
  fi

  # argon2 - only needed when can't use OpenSSL built-in Argon2
  # Requires PHP 8.4+ AND OpenSSL 3.2+ to skip libargon2
  if ! can_use_openssl_argon2 "${php_ver}"; then
    local argon2_reason=""
    argon2_reason=$(_lib_rebuild_reason "${argon2_ver}" "/usr/local/lib/pkgconfig/libargon2.pc" _argon2_installed_ver)
    if [ ! -e "/usr/local/lib/pkgconfig/libargon2.pc" ] || [ -n "${argon2_reason}" ]; then
      if [ -n "${argon2_reason}" ]; then
        echo "${CWARNING}libargon2 rebuild required (${argon2_reason}); rebuilding...${CEND}"
      fi
      local argon2_file="phc-winner-argon2-${argon2_ver}.tar.gz"
      _php_dep_fetch argon2 "${argon2_file}" \
        "https://github.com/P-H-C/phc-winner-argon2/archive/refs/tags/${argon2_ver}.tar.gz" || return 1
      enter_src_dir argon2 "${argon2_file}" "phc-winner-argon2-${argon2_ver}" || return 1
      compile_and_install || { popd > /dev/null; return 1; }
      popd > /dev/null
      cleanup_src phc-winner-argon2-${argon2_ver}
      # Create pkg-config file (argon2 source doesn't include one)
      [ ! -d /usr/local/lib/pkgconfig ] && mkdir -p /usr/local/lib/pkgconfig
      cat > /usr/local/lib/pkgconfig/libargon2.pc << 'EOF'
prefix=/usr/local
exec_prefix=${prefix}
libdir=${exec_prefix}/lib
includedir=${prefix}/include

Name: libargon2
Description: Argon2 password hashing library
Version: 20190702
Libs: -L${libdir} -largon2
Cflags: -I${includedir}
EOF
      sed -i "s/^Version:.*/Version: ${argon2_ver}/" /usr/local/lib/pkgconfig/libargon2.pc
    fi
  fi

  # libsodium
  local libsodium_reason=""
  libsodium_reason=$(_lib_rebuild_reason "${libsodium_ver}" "/usr/local/lib/libsodium.la" _libsodium_installed_ver)
  if [ ! -e "/usr/local/lib/libsodium.la" ] || [ -n "${libsodium_reason}" ]; then
    if [ -n "${libsodium_reason}" ]; then
      echo "${CWARNING}libsodium rebuild required (${libsodium_reason}); rebuilding...${CEND}"
    fi
    local libsodium_file="libsodium-${libsodium_ver}.tar.gz"
    _php_dep_fetch libsodium "${libsodium_file}" \
      "https://download.libsodium.org/libsodium/releases/${libsodium_file}" || return 1
    _php_dep_verify_pgp libsodium "${libsodium_file}" \
      "https://download.libsodium.org/libsodium/releases/${libsodium_file}.sig" || return 1
    enter_src_dir libsodium "${libsodium_file}" "libsodium-${libsodium_ver}" || return 1
    ./configure --disable-dependency-tracking --enable-minimal || { popd > /dev/null; return 1; }
    compile_and_install || { popd > /dev/null; return 1; }
    popd > /dev/null
    cleanup_src libsodium-${libsodium_ver}
  fi

  # libzip
  # libzip >= 1.11 ships only a CMake build system (no autotools ./configure),
  # so build with CMake. Keep it minimal (zlib only) so libzip.so has no
  # runtime dependency on system OpenSSL/zstd/bzip2/lzma.
  local libzip_marker="" libzip_reason=""
  if [ -e "/usr/local/lib/libzip.so" ]; then
    libzip_marker="/usr/local/lib/libzip.so"
  elif [ -e "/usr/local/lib/libzip.la" ]; then
    libzip_marker="/usr/local/lib/libzip.la"
  fi
  libzip_reason=$(_lib_rebuild_reason "${libzip_ver}" "${libzip_marker:-/usr/local/lib/libzip.so}" _libzip_installed_ver)
  if [ -z "${libzip_marker}" ] || [ -n "${libzip_reason}" ]; then
    if [ -n "${libzip_reason}" ]; then
      echo "${CWARNING}libzip rebuild required (${libzip_reason}); rebuilding...${CEND}"
    fi
    local libzip_file="libzip-${libzip_ver}.tar.gz"
    _php_dep_fetch libzip "${libzip_file}" "https://libzip.org/download/${libzip_file}" || return 1
    enter_src_dir libzip "${libzip_file}" "libzip-${libzip_ver}" || return 1
    cmake -S . -B build \
      -DCMAKE_INSTALL_PREFIX=/usr/local \
      -DBUILD_SHARED_LIBS=ON \
      -DCMAKE_BUILD_TYPE=Release \
      -DENABLE_OPENSSL=OFF -DENABLE_MBEDTLS=OFF -DENABLE_GNUTLS=OFF \
      -DENABLE_COMMONCRYPTO=OFF -DENABLE_WINDOWS_CRYPTO=OFF \
      -DENABLE_BZIP2=OFF -DENABLE_LZMA=OFF -DENABLE_ZSTD=OFF \
      -DBUILD_TOOLS=OFF -DBUILD_REGRESS=OFF -DBUILD_OSSFUZZ=OFF \
      -DBUILD_EXAMPLES=OFF -DBUILD_DOC=OFF || { popd > /dev/null; return 1; }
    make -C build -j ${THREAD} || { popd > /dev/null; return 1; }
    cmake --install build || { popd > /dev/null; return 1; }
    popd > /dev/null
    cleanup_src libzip-${libzip_ver}
  fi

  # binutils-dev (needed for some PHP extensions like xdebug profiling)
  # Not strictly required for basic PHP installation
  if [ ! -e "/usr/include/bfd.h" ] && [ ! -e "/usr/local/include/bfd.h" ]; then
    ${install_tool} -y install binutils-dev 2>/dev/null || true
  fi

  add_lib_path /usr/local/lib
  
  popd > /dev/null
}

# Generate php.ini configuration
# Usage: generate_php_ini php_install_dir
generate_php_ini() {
  local php_dir=$1
  
  sed -i "s@^memory_limit.*@memory_limit = ${Memory_limit}M@" ${php_dir}/etc/php.ini
  sed -i 's@^output_buffering = 4096@output_buffering = On@' ${php_dir}/etc/php.ini
  sed -i 's@^short_open_tag = Off@short_open_tag = On@' ${php_dir}/etc/php.ini
  sed -i 's@^expose_php = On@expose_php = Off@' ${php_dir}/etc/php.ini
  sed -i 's@^request_order.*@request_order = "CGP"@' ${php_dir}/etc/php.ini
  sed -i "s@^;date.timezone.*@date.timezone = ${timezone}@" ${php_dir}/etc/php.ini
  sed -i 's@^post_max_size.*@post_max_size = 100M@' ${php_dir}/etc/php.ini
  sed -i 's@^upload_max_filesize.*@upload_max_filesize = 50M@' ${php_dir}/etc/php.ini
  sed -i 's@^max_execution_time.*@max_execution_time = 600@' ${php_dir}/etc/php.ini
  sed -i 's@^;realpath_cache_size.*@realpath_cache_size = 2M@' ${php_dir}/etc/php.ini
  # Kept disabled (genuine hardening): passthru,exec,system,chroot,chgrp,chown,
  #   shell_exec,ini_alter,ini_restore,dl,popen,stream_socket_server,pcntl_*
  # Removed from the old list:
  #   proc_open,proc_get_status,proc_close,proc_nice,proc_terminate - Composer
  #     cannot run at all without proc_open/proc_get_status (Symfony Process)
  #   symlink,readlink - Laravel storage:link, framework file helpers
  #   fsocket,popepassthru - never existed; the real names are fsockopen
  #     (never listed) and popen (already listed)
  sed -i 's@^disable_functions.*@disable_functions = passthru,exec,system,chroot,chgrp,chown,shell_exec,ini_alter,ini_restore,dl,popen,stream_socket_server,pcntl_exec,pcntl_fork,pcntl_signal,pcntl_wait,assert,show_source,syslog@' ${php_dir}/etc/php.ini
  [ -e /usr/sbin/sendmail ] && sed -i 's@^;sendmail_path.*@sendmail_path = /usr/sbin/sendmail -t -i@' ${php_dir}/etc/php.ini
  
  if [ "${with_old_openssl_flag}" = 'y' ]; then
    sed -i "s@^;curl.cainfo.*@curl.cainfo = \"${openssl_install_dir}/cert.pem\"@" ${php_dir}/etc/php.ini
    sed -i "s@^;openssl.cafile.*@openssl.cafile = \"${openssl_install_dir}/cert.pem\"@" ${php_dir}/etc/php.ini
    sed -i "s@^;openssl.capath.*@openssl.capath = \"${openssl_install_dir}/cert.pem\"@" ${php_dir}/etc/php.ini
  fi
}

# Write the opcache INI. Shared by the install-time generators and by
# zendopcache.sh so all paths emit the same settings.
# Usage: _php_write_opcache_ini <php_dir> <enable 0|1> [zend_extension] [jit y|n]
_php_write_opcache_ini() {
  local php_dir=$1 enable=$2 zend_ext=${3:-} jit=${4:-n}
  {
    echo "[opcache]"
    [ -n "${zend_ext}" ] && echo "zend_extension=${zend_ext}"
    cat << EOF
opcache.enable=${enable}
opcache.enable_cli=${enable}
opcache.memory_consumption=${Memory_limit}
opcache.interned_strings_buffer=8
opcache.max_accelerated_files=100000
opcache.max_wasted_percentage=5
opcache.use_cwd=1
opcache.validate_timestamps=1
opcache.revalidate_freq=60
;opcache.save_comments=0
opcache.consistency_checks=0
;opcache.optimization_level=0
EOF
    if [ "${jit}" = y ]; then
      cat << 'EOF'
; JIT is also controlled via INI; uncomment to enable:
;opcache.jit=tracing
;opcache.jit_buffer_size=128M
EOF
    fi
  } > "${php_dir}/etc/php.d/02-opcache.ini"
}

# Generate opcache configuration
# Usage: generate_opcache_ini php_install_dir [zend_extension]
generate_opcache_ini() {
  local php_dir=$1
  local zend_ext=${2:-"opcache.so"}

  [[ "${phpcache_option}" == 1 ]] && _php_write_opcache_ini "${php_dir}" 1 "${zend_ext}" n
}

# Generate php-fpm.conf configuration
# Usage: generate_php_fpm_conf php_install_dir
generate_php_fpm_conf() {
  local php_dir=$1
  
  cat > ${php_dir}/etc/php-fpm.conf <<EOF
;;;;;;;;;;;;;;;;;;;;;
; FPM Configuration ;
;;;;;;;;;;;;;;;;;;;;;

;;;;;;;;;;;;;;;;;;
; Global Options ;
;;;;;;;;;;;;;;;;;;

[global]
pid = run/php-fpm.pid
error_log = log/php-fpm.log
log_level = warning

emergency_restart_threshold = 30
emergency_restart_interval = 60s
process_control_timeout = 5s
daemonize = yes

;;;;;;;;;;;;;;;;;;;;
; Pool Definitions ;
;;;;;;;;;;;;;;;;;;;;

[${run_user}]
listen = /dev/shm/php-cgi.sock
listen.backlog = -1
listen.allowed_clients = 127.0.0.1
listen.owner = ${run_user}
listen.group = ${run_group}
listen.mode = 0660
user = ${run_user}
group = ${run_group}

pm = dynamic
pm.max_children = 12
pm.start_servers = 8
pm.min_spare_servers = 6
pm.max_spare_servers = 12
pm.max_requests = 2048
pm.process_idle_timeout = 10s
request_terminate_timeout = 120
request_slowlog_timeout = 0

pm.status_path = /php-fpm_status
slowlog = var/log/slow.log
rlimit_files = 51200
rlimit_core = 0

catch_workers_output = yes
;env[HOSTNAME] = $HOSTNAME
env[PATH] = /usr/local/bin:/usr/bin:/bin
env[TMP] = /tmp
env[TMPDIR] = /tmp
env[TEMP] = /tmp
EOF
}

# Configure php-fpm pool based on memory and server scenario
# Usage: config_php_fpm_pool php_install_dir memory_mb [scenario]
# scenario: "vps" (default) or "dedicated"
config_php_fpm_pool() {
  local php_dir=$1
  local mem=$2
  local scenario=${3:-vps}
  
  if [[ "${scenario}" == "dedicated" ]]; then
    # Dedicated server: more aggressive settings
    # Each PHP-FPM worker uses ~20-40MB, allow more workers
    if [ ${mem} -le 4000 ]; then
      # 4GB or less
      sed -i "s@^pm.max_children.*@pm.max_children = 80@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 20@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 10@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 40@" ${php_dir}/etc/php-fpm.conf
    elif [[ ${mem} -gt 4000 && ${mem} -le 8000 ]]; then
      # 4-8GB
      sed -i "s@^pm.max_children.*@pm.max_children = 120@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 40@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 20@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 60@" ${php_dir}/etc/php-fpm.conf
    elif [[ ${mem} -gt 8000 && ${mem} -le 16000 ]]; then
      # 8-16GB
      sed -i "s@^pm.max_children.*@pm.max_children = 200@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 60@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 30@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 100@" ${php_dir}/etc/php-fpm.conf
    elif [ ${mem} -gt 16000 ]; then
      # 16GB+
      sed -i "s@^pm.max_children.*@pm.max_children = 300@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 100@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 50@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 150@" ${php_dir}/etc/php-fpm.conf
    fi
    # Dedicated server: increase file limits
    sed -i "s@^rlimit_files.*@rlimit_files = 65535@" ${php_dir}/etc/php-fpm.conf
  else
    # VPS: conservative settings (resource-limited)
    if [ ${mem} -le 1024 ]; then
      # 1GB or less - very limited
      sed -i "s@^pm.max_children.*@pm.max_children = 5@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 2@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 1@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 3@" ${php_dir}/etc/php-fpm.conf
    elif [ ${mem} -le 2048 ]; then
      # 1-2GB
      sed -i "s@^pm.max_children.*@pm.max_children = 10@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 4@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 2@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 6@" ${php_dir}/etc/php-fpm.conf
    elif [ ${mem} -le 3000 ]; then
      sed -i "s@^pm.max_children.*@pm.max_children = $((${mem}/3/20))@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = $((${mem}/3/30))@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = $((${mem}/3/40))@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = $((${mem}/3/20))@" ${php_dir}/etc/php-fpm.conf
    elif [[ ${mem} -gt 3000 && ${mem} -le 4500 ]]; then
      sed -i "s@^pm.max_children.*@pm.max_children = 50@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 30@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 20@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 50@" ${php_dir}/etc/php-fpm.conf
    elif [[ ${mem} -gt 4500 && ${mem} -le 6500 ]]; then
      sed -i "s@^pm.max_children.*@pm.max_children = 60@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 40@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 30@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 60@" ${php_dir}/etc/php-fpm.conf
    elif [[ ${mem} -gt 6500 && ${mem} -le 8500 ]]; then
      sed -i "s@^pm.max_children.*@pm.max_children = 70@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 50@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 40@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 70@" ${php_dir}/etc/php-fpm.conf
    elif [ ${mem} -gt 8500 ]; then
      sed -i "s@^pm.max_children.*@pm.max_children = 80@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.start_servers.*@pm.start_servers = 60@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.min_spare_servers.*@pm.min_spare_servers = 50@" ${php_dir}/etc/php-fpm.conf
      sed -i "s@^pm.max_spare_servers.*@pm.max_spare_servers = 80@" ${php_dir}/etc/php-fpm.conf
    fi
  fi
}

# Setup php-fpm service
# Usage: setup_php_fpm_service php_install_dir
setup_php_fpm_service() {
  local php_dir=$1

  /bin/cp ${current_dir}/systemd/php-fpm.service /lib/systemd/system/
  sed -i "s@/usr/local/php@${php_dir}@g" /lib/systemd/system/php-fpm.service
  svc_daemon_reload
  svc_enable php-fpm
  svc_start php-fpm
  local rc=$?
  [ ${rc} -ne 0 ] && echo "${CFAILURE}php-fpm failed to start (exit ${rc})${CEND}"
  return ${rc}
}

# ============================================
# Common PHP Installation Function
# ============================================

# Install PHP from source (common function)
# Usage: install_php_source php_ver php_install_dir thread_count
# Required variables: php_with_ssl, php_with_curl, php_with_openssl, phpcache_option, php_modules_options
install_php_source() {
  local php_ver=$1
  local install_dir=$2
  local threads=$3
  
  tar xzf php-${php_ver}.tar.gz || { echo "${CFAILURE}Failed to extract php-${php_ver}.tar.gz${CEND}"; return 1; }
  pushd php-${php_ver} > /dev/null || return 1
  make clean
  export PKG_CONFIG_PATH=/usr/local/lib/pkgconfig/:$PKG_CONFIG_PATH
  [ ! -d "${install_dir}" ] && mkdir -p ${install_dir}
  
  local rc=0

  # Build opcache argument
  # PHP 8.5+: opcache is always built into the binary and always loaded; the
  #   --enable-opcache/--disable-opcache configure flags were REMOVED, and
  #   enablement is controlled solely by the opcache.enable INI directive
  # PHP 8.4 and earlier: opcache is an optional shared module (zend_extension=opcache.so)
  local phpcache_arg=''
  if [[ "${php_ver}" =~ ^8\.[0-4]\. ]]; then
    [[ "${phpcache_option}" == 1 ]] && phpcache_arg='--enable-opcache' || phpcache_arg='--disable-opcache'
  fi
  
  # Build argon2 argument (PHP 8.4+ with OpenSSL 3.2+ uses built-in Argon2)
  if can_use_openssl_argon2 "${php_ver}"; then
    local argon2_arg='--with-openssl-argon2'
  else
    local argon2_arg='--with-password-argon2'
  fi
  
  php_cv_iconv_errno=yes ac_cv_lib_iconv_libiconv_open=no ./configure --build="$(dpkg-architecture -qDEB_BUILD_GNU_TYPE)" --prefix=${install_dir} --with-config-file-path=${install_dir}/etc \
    --with-config-file-scan-dir=${install_dir}/etc/php.d \
    --with-fpm-user=${run_user} --with-fpm-group=${run_group} --enable-fpm ${phpcache_arg} --disable-fileinfo \
    --enable-mysqlnd --with-mysqli=mysqlnd --with-pdo-mysql=mysqlnd \
    --with-iconv --with-freetype --with-jpeg --with-zlib \
    --enable-xml --disable-rpath --enable-bcmath --enable-shmop --enable-exif \
    --enable-sysvsem ${php_with_curl} --enable-mbregex \
    --enable-mbstring ${argon2_arg} --with-sodium=/usr/local --enable-gd ${php_with_openssl} \
    --enable-pcntl --enable-sockets --enable-ftp --enable-intl --with-xsl \
    --with-gettext --with-zip=/usr/local --enable-soap --disable-debug ${php_modules_options} || rc=$?
  if [ ${rc} -eq 0 ]; then
    make -j ${threads} || rc=$?
  fi
  if [ ${rc} -eq 0 ]; then
    make install || rc=$?
  fi
  [ ${rc} -ne 0 ] && echo "${CFAILURE}PHP ${php_ver} build failed (exit ${rc})${CEND}"
  popd > /dev/null
  return ${rc}
}

# Post-install PHP setup
# Usage: post_install_php php_ver php_install_dir memory_limit [scenario]
# scenario: "vps" (default) or "dedicated"
post_install_php() {
  local php_ver=$1
  local install_dir=$2
  local mem=$3
  local scenario=${4:-vps}
  
  if [ -e "${install_dir}/bin/phpize" ]; then
    [ ! -e "${install_dir}/etc/php.d" ] && mkdir -p ${install_dir}/etc/php.d
  else
    rm -rf ${install_dir}
    die_hard "PHP install failed, Please Contact the author!"
  fi

  add_to_path ${install_dir}/bin
  /bin/cp ${current_dir}/src/php-${php_ver}/php.ini-production ${install_dir}/etc/php.ini
  generate_php_ini ${install_dir}
  
  # PHP 8.5+ has opcache built-in (always loaded, no .so, no zend_extension);
  # enablement and JIT are controlled solely via INI
  if [[ "${php_ver}" =~ ^8\.[0-4]\. ]]; then
    generate_opcache_ini ${install_dir}
  else
    local opcache_enable=0
    [[ "${phpcache_option}" == 1 ]] && opcache_enable=1
    _php_write_opcache_ini "${install_dir}" "${opcache_enable}" "" y
  fi
  
  generate_php_fpm_conf ${install_dir}
  config_php_fpm_pool ${install_dir} ${mem} ${scenario}
  setup_php_fpm_service ${install_dir}

  # Setup logrotate
  setup_php_fpm_logrotate ${install_dir}

  # Only claim success once php.ini, the INI snippets, the pool configuration,
  # the service and logrotate are all in place. This used to be printed before
  # any of them, so a failure further down still read as "installed successfully".
  echo "${CSUCCESS}PHP installed successfully! ${CEND}"

  rm -rf ${current_dir}/src/php-${php_ver}
}
