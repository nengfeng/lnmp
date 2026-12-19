#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
# Description: Common functions for Nginx/Tengine/OpenResty installation

# Generate proxy.conf
# Usage: generate_proxy_conf install_dir
generate_proxy_conf() {
  local install_dir=$1
  cat > ${install_dir}/conf/proxy.conf << EOF
proxy_connect_timeout 300s;
proxy_send_timeout 900;
proxy_read_timeout 900;
proxy_buffer_size 32k;
proxy_buffers 4 64k;
proxy_busy_buffers_size 128k;
proxy_redirect off;
proxy_hide_header Vary;
proxy_set_header Accept-Encoding '';
proxy_set_header Referer \$http_referer;
proxy_set_header Cookie \$http_cookie;
proxy_set_header Host \$host;
proxy_set_header X-Real-IP \$remote_addr;
proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
proxy_set_header X-Forwarded-Proto \$scheme;
EOF
}

# Configure nginx.conf after copy
# Usage: config_nginx_conf install_dir [scenario]
config_nginx_conf() {
  local install_dir=$1
  local scenario=${2:-"vps"}
  
  sed -i "s@/data/wwwroot/default@${wwwroot_dir}/default@" ${install_dir}/conf/nginx.conf
  sed -i "s@/data/wwwlogs@${wwwlogs_dir}@g" ${install_dir}/conf/nginx.conf
  sed -i "s@^user www www@user ${run_user} ${run_group}@" ${install_dir}/conf/nginx.conf
  
  # Configure based on server scenario
  config_nginx_scenario ${install_dir} ${scenario}
  
  # Add php-fpm status location if PHP is installed
  # Note: Main PHP uses 'php-cgi.sock', additional PHP versions use 'php{ver}-cgi.sock'
  if [ -e "${php_install_dir}/sbin/php-fpm" ] && [ -z "$(grep '/php-fpm_status' ${install_dir}/conf/nginx.conf)" ]; then
    sed -i "s@index index.html index.php;@index index.html index.php;\n    location ~ /php-fpm_status {\n        #fastcgi_pass remote_php_ip:9000;\n        fastcgi_pass unix:/dev/shm/php-cgi.sock;\n        fastcgi_index index.php;\n        include fastcgi.conf;\n        allow 127.0.0.1;\n        deny all;\n        }@" ${install_dir}/conf/nginx.conf
  fi
}

# Configure nginx based on server scenario (VPS vs Dedicated)
# Usage: config_nginx_scenario install_dir scenario
config_nginx_scenario() {
  local install_dir=$1
  local scenario=$2
  
  if [[ "${scenario}" == "dedicated" ]]; then
    # Dedicated server settings - higher performance
    sed -i 's@^worker_rlimit_nofile.*@worker_rlimit_nofile 102400;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  worker_connections.*@  worker_connections 102400;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  keepalive_timeout.*@  keepalive_timeout 300;@' ${install_dir}/conf/nginx.conf

    # Larger buffers for high traffic
    sed -i 's@^  client_header_buffer_size.*@  client_header_buffer_size 64k;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  large_client_header_buffers.*@  large_client_header_buffers 8 64k;@' ${install_dir}/conf/nginx.conf

    # FastCGI buffers
    sed -i 's@^  fastcgi_buffer_size.*@  fastcgi_buffer_size 128k;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  fastcgi_buffers.*@  fastcgi_buffers 8 128k;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  fastcgi_busy_buffers_size.*@  fastcgi_busy_buffers_size 256k;@' ${install_dir}/conf/nginx.conf

    # Enable open file cache for better static file performance
    # Use printf and append approach for multi-line config
    if ! grep -q "^  open_file_cache" ${install_dir}/conf/nginx.conf; then
      sed -i '/^  ##If you have a lot of static files/a\  ##Open file cache for static files\n  open_file_cache max=10000 inactive=30s;\n  open_file_cache_valid 60s;\n  open_file_cache_min_uses 2;\n  open_file_cache_errors on;' ${install_dir}/conf/nginx.conf
    fi

  else
    # VPS settings - resource conservative
    sed -i 's@^worker_rlimit_nofile.*@worker_rlimit_nofile 51200;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  worker_connections.*@  worker_connections 51200;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  keepalive_timeout.*@  keepalive_timeout 60;@' ${install_dir}/conf/nginx.conf

    # Smaller buffers to save memory
    sed -i 's@^  client_header_buffer_size.*@  client_header_buffer_size 32k;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  large_client_header_buffers.*@  large_client_header_buffers 4 32k;@' ${install_dir}/conf/nginx.conf

    # FastCGI buffers
    sed -i 's@^  fastcgi_buffer_size.*@  fastcgi_buffer_size 64k;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  fastcgi_buffers.*@  fastcgi_buffers 4 64k;@' ${install_dir}/conf/nginx.conf
    sed -i 's@^  fastcgi_busy_buffers_size.*@  fastcgi_busy_buffers_size 128k;@' ${install_dir}/conf/nginx.conf

    # Keep open_file_cache disabled for VPS (saves memory)
  fi
}

# Setup nginx service
# Usage: setup_nginx_service install_dir
setup_nginx_service() {
  local install_dir=$1
  
  /bin/cp ${current_dir}/systemd/nginx.service /lib/systemd/system/
  sed -i "s@/usr/local/nginx@${install_dir}@g" /lib/systemd/system/nginx.service
  service_action enable nginx
}

# Extract common build dependencies (PCRE2, OpenSSL)
# Usage: extract_web_deps
extract_web_deps() {
  pushd ${current_dir}/src > /dev/null
  tar xzf pcre2-${pcre_ver}.tar.gz
  tar xzf openssl-${openssl_ver}.tar.gz
  popd > /dev/null
}

# Cleanup build dependencies
# Usage: cleanup_web_deps
cleanup_web_deps() {
  pushd ${current_dir}/src > /dev/null
  rm -rf pcre2-${pcre_ver} openssl-${openssl_ver}
  popd > /dev/null
}

# Close debug in gcc
# Usage: close_gcc_debug source_dir
close_gcc_debug() {
  local src_dir=$1
  if [ -f "${src_dir}/auto/cc/gcc" ]; then
    sed -i 's@CFLAGS="$CFLAGS -g"@#CFLAGS="$CFLAGS -g"@' "${src_dir}/auto/cc/gcc"
  fi
}

# Extract tarball in src/ directory
# Usage: _extract_tar <expected_name>
_extract_tar() {
  local expected_name="$1"
  local src_dir="${current_dir}/src"
  local expected_dir="${expected_name%.tar.*}"
  expected_dir="${expected_dir%.tgz}"

  # If already extracted, skip
  if [ -d "${src_dir}/${expected_dir}" ]; then
    return 0
  fi

  # Change to src directory
  pushd "$src_dir" > /dev/null

  # If expected file exists, extract it
  if [ -f "$expected_name" ]; then
    tar xzf "$expected_name"
    popd > /dev/null
    return 0
  fi

  # Try URL-derived filename: v{ver}.tar.gz
  local ver="${expected_name%.tar.*}"
  ver="${ver##*-}"
  [ -z "$ver" ] && ver="${expected_name%.tar.*}"
  local vf="v${ver}.tar.gz"
  if [ -f "$vf" ]; then
    mv "$vf" "$expected_name"
    tar xzf "$expected_name"
    popd > /dev/null
    return 0
  fi

  popd > /dev/null
  echo "${CERROR}Cannot find tarball for: ${expected_name}${CEND}"
  return 1
}

# Install web server (Nginx/Tengine/OpenResty)
# Usage: install_web_server type version install_dir [extra_ld_opt]
# type: nginx, tengine, openresty
install_web_server() {
  local server_type=$1
  local server_ver=$2
  local install_dir=$3
  local extra_ld_opt=${4:-""}

  local src_name=${server_type}-${server_ver}
  local conf_dir=${install_dir}

  # Build LuaJIT first (required by lua-nginx-module). Rebuild if either
  # library or headers are missing (partial uninstall), or if the installed
  # version differs from versions.txt.
  local luajit_reason=""
  luajit_reason=$(_lib_rebuild_reason "${luajit2_ver}" "/usr/local/lib/libluajit-5.1.so" _luajit2_installed_ver)
  if [ ! -e "/usr/local/lib/libluajit-5.1.so" ] || [ ! -f "/usr/local/include/luajit-2.1/luajit.h" ] || [ -n "${luajit_reason}" ]; then
    if [ -n "${luajit_reason}" ]; then
      echo "${CWARNING}LuaJIT rebuild required (${luajit_reason}); rebuilding...${CEND}"
    fi
    _extract_tar "luajit2-${luajit2_ver}.tar.gz" "luajit2-${luajit2_ver}" || fail_msg "${server_type}"
    pushd "luajit2-${luajit2_ver}" > /dev/null
    make -j"$(nproc)" && make install || fail_msg "LuaJIT"
    echo "${luajit2_ver}" > /usr/local/lib/.lnmp-luajit2.version
    popd > /dev/null
    rm -rf "luajit2-${luajit2_ver}"
    ldconfig
  fi
  # Always export: lua-nginx-module auto-discovery only knows luajit-2.0 paths,
  # without these env vars configure fails on luajit-2.1 when lib already exists
  export LUAJIT_LIB=/usr/local/lib
  export LUAJIT_INC=/usr/local/include/luajit-2.1

  _extract_tar "pcre2-${pcre_ver}.tar.gz" || fail_msg "${server_type}"
  _extract_tar "${src_name}.tar.gz" || fail_msg "${server_type}"
  _extract_tar "openssl-${openssl_ver}.tar.gz" || fail_msg "${server_type}"
  _extract_tar "lua-nginx-module-${lua_nginx_module_ver}.tar.gz" || fail_msg "${server_type}"

  # Install lua-resty-core (pure Lua library)
  local resty_core_reason=""
  resty_core_reason=$(_lib_rebuild_reason "${lua_resty_core_ver}" "/usr/local/lib/lua/5.1/resty/core.lua" _lua_resty_core_installed_ver)
  if [ ! -e "/usr/local/lib/lua/5.1/resty/core.lua" ] || [ -n "${resty_core_reason}" ]; then
    if [ -n "${resty_core_reason}" ]; then
      echo "${CWARNING}lua-resty-core rebuild required (${resty_core_reason}); rebuilding...${CEND}"
    fi
    _extract_tar "lua-resty-core-${lua_resty_core_ver}.tar.gz" || fail_msg "${server_type}"
    pushd "lua-resty-core-${lua_resty_core_ver}" > /dev/null
    make install LUA_LIB_DIR=/usr/local/lib/lua/5.1 || fail_msg "lua-resty-lrucache" || fail_msg "lua-resty-core"
    echo "${lua_resty_core_ver}" > /usr/local/lib/lua/5.1/.lnmp-lua-resty-core.version
    popd > /dev/null
    rm -rf "lua-resty-core-${lua_resty_core_ver}"
  fi
  # Create resty/core/init.lua so require("resty.core") works
  # Lua require("resty.core") searches resty/core.so then resty/core/init.lua
  if [ -f "/usr/local/lib/lua/5.1/resty/core.lua" ] && [ ! -e "/usr/local/lib/lua/5.1/resty/core/init.lua" ]; then
    cp "/usr/local/lib/lua/5.1/resty/core.lua" "/usr/local/lib/lua/5.1/resty/core/init.lua"
  fi
  # Install lua-resty-lrucache (pure Lua library)
  local lrucache_reason=""
  lrucache_reason=$(_lib_rebuild_reason "${lua_resty_lrucache_ver}" "/usr/local/lib/lua/5.1/resty/lrucache.lua" _lua_resty_lrucache_installed_ver)
  if [ ! -e "/usr/local/lib/lua/5.1/resty/lrucache.lua" ] || [ -n "${lrucache_reason}" ]; then
    if [ -n "${lrucache_reason}" ]; then
      echo "${CWARNING}lua-resty-lrucache rebuild required (${lrucache_reason}); rebuilding...${CEND}"
    fi
    _extract_tar "lua-resty-lrucache-${lua_resty_lrucache_ver}.tar.gz" || fail_msg "${server_type}"
    pushd "lua-resty-lrucache-${lua_resty_lrucache_ver}" > /dev/null
    make install LUA_LIB_DIR=/usr/local/lib/lua/5.1
    echo "${lua_resty_lrucache_ver}" > /usr/local/lib/lua/5.1/.lnmp-lua-resty-lrucache.version
    popd > /dev/null
    rm -rf "lua-resty-lrucache-${lua_resty_lrucache_ver}"
  fi
  # Build lua-cjson (Lua C module for JSON support)
  local cjson_reason=""
  cjson_reason=$(_lib_rebuild_reason "${lua_cjson_ver}" "/usr/local/lib/lua/5.1/cjson.so" _lua_cjson_installed_ver)
  if [ ! -e "/usr/local/lib/lua/5.1/cjson.so" ] || [ -n "${cjson_reason}" ]; then
    if [ -n "${cjson_reason}" ]; then
      echo "${CWARNING}lua-cjson rebuild required (${cjson_reason}); rebuilding...${CEND}"
    fi
    _extract_tar "lua-cjson-${lua_cjson_ver}.tar.gz" || fail_msg "${server_type}"
    pushd "lua-cjson-${lua_cjson_ver}" > /dev/null
    sed -i 's@^LUA_INCLUDE_DIR.*@&/luajit-2.1@' Makefile
    make -j"$(nproc)" && make install
    [ ! -e "/usr/local/lib/lua/5.1/cjson.so" ] && fail_msg "lua-cjson"
    echo "${lua_cjson_ver}" > /usr/local/lib/lua/5.1/.lnmp-lua-cjson.version
    popd > /dev/null
    rm -rf "lua-cjson-${lua_cjson_ver}"
  fi
  # ngx_brotli: download, extract, build brotli static library
  if [ ! -d "ngx_brotli" ]; then
    if [ -f "ngx_brotli-master.tar.gz" ]; then
      tar xzf ngx_brotli-master.tar.gz
      rm -rf ngx_brotli
      mv ngx_brotli-master ngx_brotli
    fi
    if [ -f "brotli-${brotli_ver}.tar.gz" ]; then
      tar xzf brotli-${brotli_ver}.tar.gz
      rm -rf ngx_brotli/deps/brotli
      mkdir -p ngx_brotli/deps
      mv brotli-${brotli_ver} ngx_brotli/deps/brotli
    fi
    if [ -d "ngx_brotli/deps/brotli" ]; then
      pushd ngx_brotli/deps/brotli > /dev/null
      mkdir -p out
      pushd out > /dev/null
      # Plain Release build (-O3, portable codegen). The former custom flags
      # (-march=native -mtune=native) baked the build host's CPU features into
      # the nginx binary: a VPS live-migrated onto older hardware then dies
      # with SIGILL. Upstream's Release defaults are portable and within noise
      # of the tuned build.
      cmake -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
        -DCMAKE_INSTALL_PREFIX=./installed ..
      # The brotli static library is required by --add-module=../ngx_brotli in the
      # configure call below; failing here names the culprit instead of letting it
      # surface as an unrelated nginx link error.
      cmake --build . --config Release --target brotlienc || fail_msg "ngx_brotli"
      popd > /dev/null
      popd > /dev/null
    fi
  fi

  pushd ${src_name} > /dev/null
  
  # Close debug for nginx and openresty
  if [[ "${server_type}" == "nginx" ]]; then
    close_gcc_debug "$(pwd)"
  elif [[ "${server_type}" == "openresty" ]]; then
    local nginx_bundle_dir=$(find bundle -maxdepth 1 -type d -name 'nginx-*' 2>/dev/null | head -1)
    [ -n "$nginx_bundle_dir" ] && close_gcc_debug "$nginx_bundle_dir"
  fi
  
  [ ! -d "${install_dir}" ] && mkdir -p ${install_dir}

  # Set Lua package paths for lua-nginx-module
  export LUA_PATH="/usr/local/lib/lua/5.1/?.lua;/usr/local/lib/lua/5.1/?/init.lua;/usr/local/share/lua/5.1/?.lua;/usr/local/share/lua/5.1/?/init.lua;;"
  export LUA_CPATH="/usr/local/lib/lua/5.1/?.so;;"

  ./configure --prefix=${install_dir} --user=${run_user} --group=${run_group} \
    --with-http_stub_status_module --with-http_v2_module \
    --with-http_v3_module --with-http_ssl_module --with-stream \
    --with-stream_ssl_preread_module --with-stream_ssl_module \
    --with-http_gzip_static_module --with-http_realip_module \
    --with-openssl=../openssl-${openssl_ver} \
    --with-pcre=../pcre2-${pcre_ver} --with-pcre-jit \
    --add-module=../lua-nginx-module-${lua_nginx_module_ver} \
    --add-module=../ngx_brotli \
    --with-ld-opt="${allocator_ldflag--ljemalloc} ${extra_ld_opt}" ${nginx_modules_options}
  
  # A failed build has to abort right here: the check below only looks for
  # nginx.conf afterwards, and on a rebuild that file is already there from the
  # previous install, so a broken compile used to be reported as a success.
  #
  # NOTE: do NOT `rm -rf ${install_dir}` on failure. install_dir may already
  # hold a previously-installed (and possibly still running) web server when
  # this is a reinstall/replace; deleting it would take the old copy down too,
  # so a broken rebuild must leave the old installation untouched and let
  # fail_msg (die_hard) abort with the half-built tree still available for
  # inspection. `make install` failures are rare and self-limiting anyway.
  compile_and_install || {
    fail_msg "${server_type}"
  }
  
  if [ -e "${conf_dir}/conf/nginx.conf" ] && [ -e "${install_dir}/sbin/nginx" ]; then
    cleanup_src pcre2-${pcre_ver} openssl-${openssl_ver} ${src_name} ngx_brotli \
      lua-nginx-module-${lua_nginx_module_ver} \
      lua-resty-core-${lua_resty_core_ver} \
      lua-resty-lrucache-${lua_resty_lrucache_ver} \
      lua-cjson-${lua_cjson_ver}
    success_msg "${server_type}"
  else
    fail_msg "${server_type}"
  fi

  # Undo the 'pushd ${src_name}' at the top of the build so this function is
  # CWD-neutral. Without it the caller's single 'popd' only returns to src/,
  # not the repo root, and the next relative '. include/xxx.sh' source in
  # install.sh fails with "No such file or directory".
  popd > /dev/null
}

# Post-install web server setup
# Usage: post_install_web_server install_dir [bin_dir] [scenario]
post_install_web_server() {
  local install_dir=$1
  local bin_dir=${2:-"${install_dir}/sbin"}
  local scenario=${3:-"vps"}
  
  add_to_path ${bin_dir}
  setup_nginx_service ${install_dir}
  
  mv ${install_dir}/conf/nginx.conf{,_bk}
  /bin/cp ${current_dir}/config/nginx.conf ${install_dir}/conf/nginx.conf
  config_nginx_conf ${install_dir} ${scenario}
  generate_proxy_conf ${install_dir}
  setup_nginx_logrotate ${wwwlogs_dir}
  ldconfig
  service_action start nginx
}

