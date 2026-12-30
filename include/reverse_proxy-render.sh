#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Reverse proxy config rendering helpers (split out of include/reverse_proxy.sh).
# Sourced by include/reverse_proxy.sh; functions rely on the RP_* globals
# configured there and by rp_init().

# ------------------------------------------------------------ config rendering

rp_proxy_set_lines() {
  local upstream_host="$1" public_host="$2" public_origin="$3"
  cat <<EOF
    set \$rp_upstream_host "${upstream_host}";
    set \$rp_upstream_origin "${4}";
    set \$rp_public_host "${public_host}";
    set \$rp_public_origin "${public_origin}";
    set \$rp_public_scheme "${5}";
    set \$rp_rewrite_module "${RP_LUA_DIR}/rp_rewrite.lua";
    set \$rp_rewrite_watermark "${6}";
    set \$rp_rewrite_max_bytes "${7}";
    set \$rp_rewrite_min_overlap "${8}";
EOF
}

rp_ca_bundle_path() {
  local p
  for p in \
    /etc/ssl/certs/ca-certificates.crt \
    /etc/pki/tls/certs/ca-bundle.crt \
    /etc/ssl/cert.pem; do
    if [ -s "${p}" ]; then
      printf '%s\n' "${p}"
      return 0
    fi
  done
  return 1
}

rp_render_proxy_location() {
  local upstream_url="$1" proxy_host="$2" connect_timeout="$3" read_timeout="$4"
  local verify_upstream="$5" rewrite="$6"
  local extra_ssl="" rewrite_block="" ca_bundle=""

  if [ "${upstream_url#https://}" != "${upstream_url}" ]; then
    if [ "${verify_upstream}" = "on" ]; then
      ca_bundle=$(rp_ca_bundle_path || true)
    fi
    local extra_ca=""
    if [ -n "${ca_bundle}" ]; then
      extra_ca=$(cat <<EOF
        proxy_ssl_trusted_certificate ${ca_bundle};
        proxy_ssl_verify_depth 2;
EOF
)
    fi
    extra_ssl=$(cat <<EOF

        proxy_ssl_server_name on;
        proxy_ssl_name ${7};
        proxy_ssl_verify ${verify_upstream};
${extra_ca}
EOF
)
  fi

  if [ "${rewrite}" = "1" ]; then
    rewrite_block=$(cat <<'EOF'

        proxy_set_header Accept-Encoding "";
        proxy_redirect off;
        header_filter_by_lua_file __RP_HEADER_LUA__;
        body_filter_by_lua_file __RP_BODY_LUA__;
EOF
)
    rewrite_block="${rewrite_block//__RP_HEADER_LUA__/${RP_LUA_DIR}/rp_header.lua}"
    rewrite_block="${rewrite_block//__RP_BODY_LUA__/${RP_LUA_DIR}/rp_body.lua}"
  fi

  cat <<EOF
    location / {
        proxy_pass ${upstream_url};

        proxy_http_version 1.1;
        proxy_set_header Host ${proxy_host};
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Connection "";

        proxy_connect_timeout ${connect_timeout}s;
        proxy_send_timeout ${read_timeout}s;
        proxy_read_timeout ${read_timeout}s;
${extra_ssl}
        proxy_buffering on;
        proxy_cache off;
${rewrite_block}
    }
EOF
}

rp_render_server80() {
  local domain="$1" cert_mode="$2" upstream_url="$3" proxy_host="$4"
  local connect_timeout="$5" read_timeout="$6" verify_upstream="$7"
  local upstream_host="$8" rewrite="$9" public_scheme="${10:-http}"
  local vn_hooks="${11:-}"

  local challenge="" redirect=""
  if [ "${cert_mode}" = "auto" ]; then
    challenge=$(cat <<EOF

    location ^~ /.well-known/acme-challenge/ {
        root ${RP_ACME_WEBROOT_BASE}/${domain};
    }
EOF
)
  fi

  if [ "${cert_mode}" != "none" ]; then
    redirect=$(cat <<EOF

    location / {
        return 301 https://\$host\$request_uri;
    }
EOF
)
  fi

  if [ "${cert_mode}" = "none" ]; then
    cat <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${domain};
${vn_hooks}

    access_log ${RP_PUBLIC_LOG_DIR}/${domain}.proxy.access.log;
    error_log ${RP_PUBLIC_LOG_DIR}/${domain}.proxy.error.log;

$(rp_render_rewrite_sets "${upstream_host}" "${domain}" "${public_scheme}" "${upstream_url}" "${rewrite}")
$(rp_render_proxy_location "${upstream_url}" "${proxy_host}" "${connect_timeout}" "${read_timeout}" "${verify_upstream}" "${rewrite}" "${upstream_host}")
}
EOF
  else
    cat <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${domain};
${vn_hooks}
${challenge}
${redirect}
}
EOF
  fi
}

rp_render_rewrite_sets() {
  local upstream_host="$1" public_host="$2" public_scheme="$3" upstream_url="$4" rewrite="$5"
  [ "${rewrite}" = "1" ] || return 0
  printf '%s\n' "$(rp_proxy_set_lines "${upstream_host}" "${public_host}" "${public_scheme}://${public_host}" "${upstream_url}" "${public_scheme}" "${RP_REWRITE_WATERMARK}" "${RP_REWRITE_MAX_BYTES}" "${RP_REWRITE_MIN_OVERLAP}")"
}

rp_render_server443() {
  local domain="$1" upstream_url="$2" proxy_host="$3" connect_timeout="$4"
  local read_timeout="$5" verify_upstream="$6" upstream_host="$7" rewrite="$8"
  local vn_hooks="${9:-}" vn_tls_include="${10:-}"

  local listen_lines stapling=""
  if rp_nginx_supports_http2_on; then
    listen_lines="    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;"
  else
    listen_lines="    listen 443 ssl http2;
    listen [::]:443 ssl http2;"
  fi

  local cert_file="${PATH_SSL}/${domain}.crt"
  if [ -s "${cert_file}" ] && command -v openssl >/dev/null 2>&1; then
    if openssl x509 -in "${cert_file}" -noout -text 2>/dev/null | grep -q "OCSP - URI:"; then
      stapling=$(cat <<EOF2
    ssl_stapling on;
    ssl_stapling_verify on;
    ssl_trusted_certificate ${cert_file};
    resolver 8.8.8.8 8.8.4.4 1.1.1.1 1.0.0.1 valid=300s;
    resolver_timeout 5s;
EOF2
)
    fi
  fi

  cat <<EOF
server {
${listen_lines}
    server_name ${domain};
${vn_hooks}

    ssl_certificate ${PATH_SSL}/${domain}.crt;
    ssl_certificate_key ${PATH_SSL}/${domain}.key;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ecdh_curve X25519:prime256v1:secp384r1:secp521r1;
    ssl_ciphers ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384:DHE-RSA-AES128-GCM-SHA256;
    ssl_prefer_server_ciphers on;
    ssl_session_timeout 10m;
    ssl_session_cache shared:SSL:10m;
    ssl_buffer_size 2k;
${vn_tls_include}
${stapling}
    access_log ${RP_PUBLIC_LOG_DIR}/${domain}.proxy.access.log;
    error_log ${RP_PUBLIC_LOG_DIR}/${domain}.proxy.error.log;

$(rp_render_rewrite_sets "${upstream_host}" "${domain}" "https" "${upstream_url}" "${rewrite}")
$(rp_render_proxy_location "${upstream_url}" "${proxy_host}" "${connect_timeout}" "${read_timeout}" "${verify_upstream}" "${rewrite}" "${upstream_host}")
}
EOF
}

rp_render_conf() {
  local domain="$1" cert_mode="$2" upstream_url="$3" proxy_host="$4"
  local connect_timeout="$5" read_timeout="$6" verify_upstream="$7"
  local upstream_host="$8" rewrite="${9:-1}"

  local server80="" server443="" conf
  local public_scheme="https"
  if [ "${cert_mode}" = "none" ]; then public_scheme="http"; fi

  local vn_dir="" vn_hooks="" vn_tls_include=""
  if verynginx_is_installed; then
    vn_dir=$(get_verynginx_dir) || {
      rp_die "VeryNginx is installed but its prefix could not be resolved"
      return 1
    }
    [ -n "${vn_dir}" ] && [ -f "${vn_dir}/on_access.lua" ] || {
      rp_die "VeryNginx is installed but ${vn_dir:-<unknown>}/on_access.lua is missing"
      return 1
    }
    vn_hooks=$(verynginx_vhost_hooks "${vn_dir}") || {
      rp_die "Failed to render VeryNginx vhost hooks from ${vn_dir}"
      return 1
    }
    [ -f "${vn_dir}/nginx_conf/tls-fingerprint.conf" ] || {
      rp_die "VeryNginx TLS fingerprint snippet is missing: ${vn_dir}/nginx_conf/tls-fingerprint.conf"
      return 1
    }
    vn_tls_include="    $(verynginx_tls_fingerprint_include "${vn_dir}")"
  fi

  server80=$(rp_render_server80 "${domain}" "${cert_mode}" "${upstream_url}" "${proxy_host}" "${connect_timeout}" "${read_timeout}" "${verify_upstream}" "${upstream_host}" "${rewrite}" "${public_scheme}" "${vn_hooks}") || return 1
  if [ "${cert_mode}" != "none" ]; then
    server443=$(rp_render_server443 "${domain}" "${upstream_url}" "${proxy_host}" "${connect_timeout}" "${read_timeout}" "${verify_upstream}" "${upstream_host}" "${rewrite}" "${vn_hooks}" "${vn_tls_include}") || return 1
  fi

  conf=$(cat "${RP_TEMPLATE}")
  conf="${conf//__MANAGED_MARK__/${RP_MANAGED_MARK}}"
  conf="${conf//__SERVER80__/${server80}}"
  conf="${conf//__SERVER443__/${server443}}"
  printf '%s\n' "${conf}"
}

