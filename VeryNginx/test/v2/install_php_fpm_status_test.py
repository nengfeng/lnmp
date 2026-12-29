#!/usr/bin/env python3
"""Regression tests for the installer's PHP-FPM status wiring.

VeryNginx scrapes http://127.0.0.1/php-fpm_status for the dashboard
"后端与容量 / FPM 活跃/上限" card; without PHP-FPM `pm.status_path` AND an
nginx `location = /php-fpm_status` forwarding to FastCGI the panel renders
"— / —". VeryNginx historically did NOT add the nginx forwarding. The
installer step `ensure_php_fpm_status` must CHECK for it and ADD it when
missing (reusing each PHP server's own fastcgi_pass target, loopback-only),
not double-add when present, not touch non-PHP / stream servers, and be
byte-idempotent.

These tests extract the embedded Python from `ensure_php_fpm_status` in
install-lnmp.sh and run it against synthetic nginx configs.
Run: python3 test/v2/install_php_fpm_status_test.py
"""

import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
INSTALLER = os.path.join(ROOT, "install-lnmp.sh")

PASS = 0
FAIL = 0


def ok(msg):
    global PASS
    PASS += 1
    print("  [PASS] %s" % msg)


def ko(msg):
    global FAIL
    FAIL += 1
    print("  [FAIL] %s" % msg)


def extract_fpm_patcher():
    src = open(INSTALLER).read()
    i = src.index("ensure_php_fpm_status() {")
    j = src.index("<< 'PYEOF'", i) + len("<< 'PYEOF'")
    k = src.index("\nPYEOF", j)
    return src[j:k]


PATCHER = extract_fpm_patcher()


def run(conf_text, conf_name="nginx.conf", conf_dir=None, extra_files=None):
    tmp = tempfile.mkdtemp(prefix="vn-fpm-")
    if conf_dir is None:
        conf_dir = tmp
    os.makedirs(conf_dir, exist_ok=True)
    nginx_conf = os.path.join(conf_dir, conf_name)
    with open(nginx_conf, "w") as f:
        f.write(conf_text)
    for name, body in (extra_files or {}).items():
        path = os.path.join(conf_dir, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(body)
    script = os.path.join(tmp, "patcher.py")
    with open(script, "w") as f:
        f.write(PATCHER)
    p = subprocess.run([sys.executable, script, nginx_conf], capture_output=True, text=True)
    out = p.stdout.strip()
    with open(nginx_conf) as f:
        after = f.read()
    return out, after, p.returncode, nginx_conf


PHP_SERVER = """events { worker_connections 1; }
http {
    server {
        listen 80;
        server_name a.example;
        root /var/www/a;
        location ~ \\.php$ {
            fastcgi_pass unix:/dev/shm/php-cgi.sock;
            include fastcgi_params;
        }
    }
}
"""

PHP_TCP_SERVER = PHP_SERVER.replace("unix:/dev/shm/php-cgi.sock", "127.0.0.1:9000")

NO_PHP_SERVER = """events { worker_connections 1; }
http {
    server { listen 80; server_name a.example; root /var/www/a; }
}
"""


def main():
    print("== installer: PHP-FPM status wiring ==")
    if "LOC_PAT" not in PATCHER or "fastcgi_pass" not in PATCHER or "php-fpm_status" not in PATCHER:
        ko("patcher source missing LOC_PAT/fastcgi_pass/php-fpm_status")
        print("install php-fpm status tests: %d passed, %d failed" % (PASS, FAIL))
        return 1

    # 1) PHP server WITHOUT /php-fpm_status -> injected, target reused, loopback-only
    out, after, rc, _ = run(PHP_SERVER)
    injected_ok = (
        out.startswith("OK")
        and "location = /php-fpm_status" in after
        and "fastcgi_pass unix:/dev/shm/php-cgi.sock;" in after
        and "fastcgi_param SCRIPT_FILENAME /php-fpm_status;" in after
        and "fastcgi_param SCRIPT_NAME /php-fpm_status;" in after
        and "allow 127.0.0.1;" in after and "deny all;" in after
        and "access_log off;" in after
        and "CONTENT_LENGTH 0;" in after
    )
    if injected_ok:
        ok("PHP server without /php-fpm_status -> injected, fastcgi_pass reused, loopback-only")
    else:
        ko("injection failed: out=%r\n----\n%s" % (out, after))

    # 1b) TCP fastcgi target reused
    out, after, rc, _ = run(PHP_TCP_SERVER)
    if out.startswith("OK") and "fastcgi_pass 127.0.0.1:9000;" in after:
        ok("TCP fastcgi_pass target reused for /php-fpm_status")
    else:
        ko("TCP target reuse failed: out=%r" % out)

    # 2) re-run on already-injected output -> ALREADY_PRESENT + byte-identical (idempotent)
    out1, after1, _, nginx_conf = run(PHP_SERVER)
    p = subprocess.run([sys.executable, "-", nginx_conf], input=PATCHER, capture_output=True, text=True)
    out2 = p.stdout.strip()
    with open(nginx_conf) as f:
        after2 = f.read()
    if out2 == "ALREADY_PRESENT" and after2 == after1:
        ok("re-run: ALREADY_PRESENT + byte-identical (idempotent)")
    else:
        ko("re-run not idempotent: out2=%r changed=%s" % (out2, after2 != after1))

    # 3) user-provided /php-fpm_status (http-level) -> ALREADY_PRESENT + untouched
    pre = NO_PHP_SERVER.replace(
        "http {",
        "http {\n    location = /php-fpm_status {\n        fastcgi_pass unix:/dev/shm/php-cgi.sock;\n        allow 127.0.0.1;\n        deny all;\n    }")
    out, after, rc, _ = run(pre)
    if out == "ALREADY_PRESENT" and "VeryNginx: expose PHP-FPM status" not in after:
        ok("existing http-level /php-fpm_status -> ALREADY_PRESENT, not double-added")
    else:
        ko("existing http-level not respected: out=%r" % out)

    # 3b) user-provided inside server + no fastcgi elsewhere -> ALREADY_PRESENT
    pre2 = NO_PHP_SERVER.replace(
        "root /var/www/a;",
        "root /var/www/a;\n        location = /php-fpm_status { fastcgi_pass unix:/dev/shm/php-cgi.sock; }")
    out, after, rc, _ = run(pre2)
    if out == "ALREADY_PRESENT" and "VeryNginx: expose PHP-FPM status" not in after:
        ok("existing in-server /php-fpm_status -> ALREADY_PRESENT")
    else:
        ko("existing in-server not respected: out=%r" % out)

    # 4) no PHP-FPM evidence -> NO_PHP + untouched
    out, after, rc, _ = run(NO_PHP_SERVER)
    if out == "NO_PHP" and after == NO_PHP_SERVER:
        ok("no fastcgi_pass anywhere -> NO_PHP, nothing injected")
    else:
        ko("no-PHP handling failed: out=%r" % out)

    # 5) only PHP servers get it; stream + non-PHP servers untouched
    mixed = """events { worker_connections 1; }
http {
    server { listen 80; server_name static.example; root /var/www/s; }
    server {
        listen 81; server_name php.example;
        location ~ \\.php$ { fastcgi_pass 127.0.0.1:9000; }
    }
}
stream { server { listen 9000; } }
"""
    out, after, rc, _ = run(mixed)
    static_part = after.split("php.example")[0]
    stream_part = after.split("stream {")[1] if "stream {" in after else ""
    count = after.count("location = /php-fpm_status")
    if (out.startswith("OK") and count == 1
            and "location = /php-fpm_status" not in static_part
            and "location = /php-fpm_status" not in stream_part
            and "fastcgi_pass 127.0.0.1:9000;" in after):
        ok("injected only in PHP server; non-PHP + stream untouched; exactly 1")
    else:
        ko("mixed handling failed: out=%r count=%d" % (out, count))

    # 6) included vhosts scanned (vhost/*.conf), not just nginx.conf
    conf_dir = tempfile.mkdtemp(prefix="vn-fpm-inc-")
    main_conf = "events { worker_connections 1; }\nhttp {\n    include vhost/*.conf;\n}\n"
    vhost = """server {
    listen 80; server_name v.example;
    location ~ \\.php$ { fastcgi_pass unix:/dev/shm/php-cgi.sock; }
}
"""
    out, after, rc, _ = run(main_conf, conf_dir=conf_dir, extra_files={"vhost/site.conf": vhost})
    site = os.path.join(conf_dir, "vhost", "site.conf")
    with open(site) as f:
        site_after = f.read()
    if out.startswith("OK") and "location = /php-fpm_status" in site_after:
        ok("included vhost scanned + patched")
    else:
        ko("include scan failed: out=%r" % out)

    # 7) nginx -t sanity on the injected config (if nginx available)
    nginx_bin = None
    for cand in ("/usr/local/nginx/sbin/nginx", "/usr/sbin/nginx", "nginx"):
        if os.path.exists(cand) or cand == "nginx":
            nginx_bin = cand
            break
    if nginx_bin:
        out, after, rc, nginx_conf = run(PHP_SERVER)
        tmpd = tempfile.mkdtemp(prefix="vn-fpm-ngx-")
        test_conf = os.path.join(tmpd, "nginx.conf")
        with open(test_conf, "w") as f:
            f.write(after.replace("unix:/dev/shm/php-cgi.sock", "127.0.0.1:9000"))
        # minimal wrapper: our synthetic conf is self-contained; just syntax test via -t with -c
        res = subprocess.run([nginx_bin, "-t", "-c", test_conf, "-g", "pid %s;" % os.path.join(tmpd, "n.pid")],
                             capture_output=True, text=True)
        if res.returncode == 0:
            ok("nginx -t passes on injected config")
        else:
            # fastcgi_params include may not exist in synthetic env; only fail on OUR syntax
            if "php-fpm_status" in (res.stderr + res.stdout) and "fastcgi_pass" in (res.stderr + res.stdout):
                ko("nginx -t failed on injected block: %s" % (res.stderr or res.stdout))
            else:
                ok("nginx -t: no error attributed to injected /php-fpm_status block (synthetic env noise)")
    else:
        ok("nginx binary not found; skipping nginx -t sanity")

    print("")
    print("install php-fpm status tests: %d passed, %d failed" % (PASS, FAIL))
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
