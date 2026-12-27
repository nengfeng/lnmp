#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""VeryNginx helper for LNMP.

Subcommands:
  cleanup-nginx-conf <nginx.conf> [--prefix DIR]
      Remove VeryNginx injections from one nginx config file.
  cleanup-nginx-tree <nginx.conf> [--prefix DIR]
      Remove VeryNginx injections from nginx.conf and the files it includes
      directly (LNMP vhosts live in conf/vhost/*.conf).
  seed-admin
      Pre-set the Dashboard admin password hash. Reads VN_ADMIN_PASSWORD and
      VN_CONFIG from the environment; never takes the password on argv.

The hash format matches upstream install-lnmp.sh: p1$<iterations>$<b64 salt>$
<b64 derived>, PBKDF2-HMAC-SHA256. The Lua verifier reads the iteration count
from the stored string, so old and new hashes verify side by side.
"""

import base64
import datetime
import glob
import json
import os
import re
import secrets
import sys
import tempfile
from hashlib import pbkdf2_hmac

VN_SHARED_DICTS = (
    'vn_config', 'vn_locks', 'vn_rate_limit', 'vn_session',
    'statistics', 'metrics', 'metrics_labeled', 'healthcheck',
    'dns_cache', 'frequency_limit', 'ip_reputation',
)

# A block with up to two levels of nesting. Upstream's injected blocks have
# none; this also tolerates a hand-edited nested error_page.
_BLOCK = r'(?:[^{}]|\{(?:[^{}]|\{[^{}]*\})*\})*'


def _drop(pattern, text):
    return re.sub(pattern, '', text, flags=re.MULTILINE)


def _drop_block(text, header_pattern):
    return re.sub(
        r'^[ \t]*' + header_pattern + r'[ \t]*\{' + _BLOCK + r'\}[ \t]*\n?',
        '', text, flags=re.MULTILINE)


def _drop_marked_block(text, header_pattern, marker_pattern, body_pattern=None):
    """Drop a block only when VeryNginx's marker owns it.

    A preceding user comment is never consumed unless it matches the upstream
    marker. If the block itself is unambiguously VeryNginx's (body_pattern),
    an unmarked block is still removed while any unrelated leading comment is
    preserved.
    """
    pattern = re.compile(
        r'^(?P<marker>[ \t]*#[^\n]*\n)?'
        r'[ \t]*' + header_pattern +
        r'[ \t]*\{(?P<body>' + _BLOCK + r')\}[ \t]*\n?',
        re.MULTILINE)

    def repl(match):
        marker = match.group('marker') or ''
        if marker and re.search(marker_pattern, marker):
            return ''
        if body_pattern and re.search(body_pattern, match.group('body')):
            return marker
        return match.group(0)

    return pattern.sub(repl, text)


def _drop_marked_lines(text, marker_pattern, directive_patterns):
    """Drop a marker comment and the directive lines immediately after it."""
    marker_re = re.compile(
        r'^[ \t]*' + marker_pattern + r'[^\n]*\n?', re.MULTILINE)
    directive_res = [re.compile(pattern) for pattern in directive_patterns]
    lines = text.splitlines(keepends=True)
    out = []
    index = 0
    while index < len(lines):
        line = lines[index]
        if marker_re.match(line):
            index += 1
            while index < len(lines):
                if any(r.match(lines[index]) for r in directive_res):
                    index += 1
                    continue
                break
            continue
        out.append(line)
        index += 1
    return ''.join(out)


def _normalize_prefix(prefix):
    """Return a normalized absolute prefix, or raise ValueError.

    Cleanup decisions are made against this exact prefix. Refusing unsafe or
    relative values keeps a typo from matching unrelated user configuration.
    """
    prefix = prefix or '/opt/verynginx'
    while len(prefix) > 1 and prefix.endswith('/'):
        prefix = prefix[:-1]
    if not re.fullmatch(r'/[A-Za-z0-9._/-]+', prefix):
        raise ValueError('prefix must be an absolute [A-Za-z0-9._/-] path')
    parts = prefix.split('/')[1:]
    if any(part in ('', '.', '..') for part in parts):
        raise ValueError('prefix must not contain //, . or .. segments')
    return prefix


def _clean_package_paths(text, prefix):
    """Drop VeryNginx segments from lua_package_path/cpath, keep user paths.

    Only a segment whose directory is the exact VeryNginx install prefix is
    dropped. A substring match would eat unrelated user paths such as
    /data/myverynginx/?.lua. If no user segments remain, the whole directive
    line is removed (leaving a bare semicolon would break nginx -t).
    """
    prefix = _normalize_prefix(prefix)

    def repl(match):
        indent, directive = match.group(1), match.group(2)
        value, tail, newline = match.group(3), match.group(4), match.group(5)
        kept = []
        for segment in value.split(';'):
            segment = segment.strip()
            if not segment:
                continue
            base = segment
            if base.endswith('/init.lua'):
                base = base[:-len('/init.lua')]
            elif '/?.' in base:
                base = base.split('/?.', 1)[0]
            base = base.rstrip('/')
            is_vn_dir = bool(prefix) and (
                base == prefix or base.startswith(prefix + '/'))
            if is_vn_dir:
                continue
            kept.append(segment)
        # Upstream tags its rebuilt line with "# vn2-managed". Drop that
        # tag here; any unrelated user comment is preserved.
        if re.fullmatch(r'[ \t]*#[ \t]*vn2-managed[ \t]*', tail):
            tail = ''
        if not kept:
            return ''
        result = ';'.join(kept)
        # Preserve the common trailing ";;" (Nginx's default search path).
        if value.rstrip().endswith(';;'):
            result += ';;'
        return '{}{} "{}";{}{}'.format(
            indent, directive, result, tail, newline)

    return re.sub(
        r'^([ \t]*)(lua_package_(?:path|cpath))[ \t]+"([^"]*)"[ \t]*;([^\n]*)(\n?)',
        repl, text, flags=re.MULTILINE)


def cleanup_text(text, prefix=''):
    prefix = _normalize_prefix(prefix)
    vn_prefix = re.escape(prefix)

    # Manual-include install shape (upstream's "skip patching" branch).
    # Only include paths that belong to the exact normalized prefix are ours;
    # a user's own same-named in_*.conf / tls-fingerprint.conf is preserved.
    # Quoted and unquoted include paths are both handled.
    text = _drop(
        r'^[ \t]*include[ \t]+["\']?' + vn_prefix
        + r'/nginx_conf/in_[a-z_]+\.conf["\']?[ \t]*;[^\n]*\n?',
        text)
    text = _drop(
        r'^[ \t]*include[ \t]+["\']?' + vn_prefix
        + r'/nginx_conf/(?:cf-real-ip|tls-fingerprint)\.conf["\']?[ \t]*;[^\n]*\n?',
        text)

    # Server-level Lua hooks: the file path must be under the exact prefix.
    text = re.sub(
        r'[ \t]*(?:rewrite|access|log)_by_lua_file[ \t]+["\']?'
        + vn_prefix + r'/on_(?:rewrite|access|log)\.lua["\']?[ \t]*;[ \t]*\n?',
        '', text, flags=re.MULTILINE)

    # Proxy variables used by the injected @vn_proxy location.
    text = _drop(
        r'^[ \t]*set[ \t]+\$vn_(?:proxy_scheme|proxy_host|proxy_port|proxy_sni|'
        r'proxy_peer|proxy_upstream|proxy_node|in_exec|static_root|'
        r'static_expires)[ \t]+[^;]+;[ \t]*\n?', text)

    # Location / upstream blocks whose names are unambiguously VeryNginx's.
    text = _drop_block(text, r'location[ \t]+/verynginx/static/')
    text = _drop_block(text, r'location[ \t]+/verynginx/')
    text = _drop_block(text, r'location[ \t]+@vn_proxy_ws')
    text = _drop_block(text, r'location[ \t]+@vn_proxy')
    text = _drop_block(text, r'upstream[ \t]+vn_dynamic_upstream')

    # Generic http-level blocks are only removed when the upstream marker
    # owns them. init/worker blocks also match their VeryNginx-specific body
    # for installs from older upstream revisions that lacked the marker.
    text = _drop_marked_block(
        text, r'init_by_lua_block',
        r'#[ \t]*VeryNginx v2 - main process initialization',
        r'require\([ \t]*["\']core\.init["\']')
    text = _drop_marked_block(
        text, r'init_worker_by_lua_block',
        r'#[ \t]*VeryNginx v2 - worker-level timers',
        r'require\([ \t]*["\']core\.init["\']')
    text = _drop_marked_block(
        text, r'map[ \t]+\$http_upgrade[ \t]+\$connection_upgrade',
        r'#[ \t]*VeryNginx v2 - WebSocket connection upgrade')

    # PHP-FPM status forwarding block (marker + following location).
    text = re.sub(
        r'^[ \t]*# VeryNginx: expose PHP-FPM status[^\n]*\n'
        r'[ \t]*location\s*=\s*/php-fpm_status\s*\{' + _BLOCK + r'\}\n?',
        '', text, flags=re.MULTILINE)

    # Shared dicts.
    text = _drop(
        r'^[ \t]*lua_shared_dict[ \t]+(?:' + '|'.join(VN_SHARED_DICTS)
        + r')[ \t]+\S+;[ \t]*\n?', text)

    # Generic http-level directives are only removed together with their
    # VeryNginx marker comment. Users may legitimately configure the same
    # directives themselves, and upstream skips injection when they exist.
    text = _drop_marked_lines(
        text, r'#[ \t]*VeryNginx v2 - CA bundle',
        [r'^[ \t]*env[ \t]+SSL_CERT_FILE(?:[ \t]+|=)[^;\n]*;[ \t]*\n?$'])
    text = _drop_marked_lines(
        text, r'#[ \t]*VeryNginx v2 - trust chain',
        [r'^[ \t]*lua_ssl_trusted_certificate[ \t]+[^;\n]+;[ \t]*\n?$',
         r'^[ \t]*lua_ssl_verify_depth[ \t]+[^;\n]+;[ \t]*\n?$'])
    # Only the resolver carrying the VeryNginx marker is ours. A bare
    # resolver 8.8.8.8 / 1.1.1.1 may be a user-configured DNS server.
    text = _drop_marked_lines(
        text, r'#[ \t]*VeryNginx v2 - resolver',
        [r'^[ \t]*resolver[^;\n]*;[ \t]*\n?$'])
    # lua_code_cache on is nginx's default; leaving it is harmless, while
    # deleting it could remove a user's explicit directive (upstream skips
    # injection when lua_code_cache is already present).

    # lua_package_path/cpath: keep the user's own segments.
    text = _clean_package_paths(text, prefix)
    # Upstream marks rebuilt package-path lines with a trailing comment.
    text = re.sub(r'[ \t]*#[ \t]*vn2-managed[ \t]*$', '', text,
                  flags=re.MULTILINE)

    # VeryNginx marker comments left by the upstream installer. Match only
    # upstream's own marker shapes, not arbitrary user comments such as
    # "# VeryNginx is enabled here".
    text = _drop(
        r'^[ \t]*#[ \t]*VeryNginx(?:[ \t]+v2[ \t]*-|'
        r'[ \t]+dashboard[ \t]+static[ \t]+files|'
        r':[ \t]*expose[ \t]+PHP-FPM[ \t]+status)[^\n]*\n?', text)

    # Collapse blank runs left behind by the removals.
    text = re.sub(r'\n{3,}', '\n\n', text)
    return text


def _mask_comments(text):
    """Mask comments while preserving quoted strings (for include parsing)."""
    out = []
    i = 0
    n = len(text)
    quote = None
    comment = False
    while i < n:
        char = text[i]
        if comment:
            out.append('\n' if char == '\n' else ' ')
            if char == '\n':
                comment = False
            i += 1
            continue
        if quote:
            if char == '\\' and i + 1 < n:
                out.append(char)
                out.append(text[i + 1])
                i += 2
                continue
            out.append(char)
            if char == quote:
                quote = None
            i += 1
            continue
        if char == '#':
            comment = True
            out.append(' ')
            i += 1
            continue
        if char in ('"', "'"):
            quote = char
            out.append(char)
            i += 1
            continue
        out.append(char)
        i += 1
    return ''.join(out)


def _mask_comments_strings(text):
    """Length-preserving mask so brace matching ignores comments/strings."""
    out = []
    i = 0
    n = len(text)
    quote = None
    comment = False
    while i < n:
        char = text[i]
        if comment:
            out.append('\n' if char == '\n' else ' ')
            if char == '\n':
                comment = False
            i += 1
            continue
        if quote:
            if char == '\\':
                out.append('  ')
                i += 2
                continue
            out.append(' ')
            if char == quote:
                quote = None
            i += 1
            continue
        if char == '#':
            comment = True
            out.append(' ')
            i += 1
            continue
        if char in ('"', "'"):
            quote = char
            out.append(' ')
            i += 1
            continue
        out.append(char)
        i += 1
    return ''.join(out)


def _collect_files(nginx_conf, prefix=''):
    """nginx.conf plus every file reachable through include, recursively.

    The upstream installer only patches one include level; walking the full
    include graph also covers user configs that nest includes (for example
    conf/extra/*.conf included from a vhost). Symlinks are resolved once so a
    cycle cannot loop forever.
    """
    files = [nginx_conf]
    seen = {os.path.realpath(nginx_conf)}
    prefix_real = os.path.realpath(prefix).rstrip('/') if prefix else ''
    queue = [nginx_conf]
    while queue:
        current = queue.pop(0)
        try:
            with open(current, encoding='utf-8') as handle:
                body = handle.read()
        except OSError:
            continue
        base = os.path.dirname(current) or '.'
        masked = _mask_comments(body)
        for match in re.finditer(r'^[ \t]*include[ \t]+([^;]+);', masked, re.MULTILINE):
            include = match.group(1).strip()
            if len(include) >= 2 and include[0] == include[-1] and include[0] in ('"', "'"):
                include = include[1:-1].strip()
            if not include:
                continue
            if not os.path.isabs(include):
                include = os.path.join(base, include)
            for expanded in glob.glob(include):
                if not os.path.isfile(expanded):
                    continue
                real = os.path.realpath(expanded)
                if real in seen:
                    continue
                if prefix_real and (real == prefix_real or real.startswith(prefix_real + '/')):
                    continue
                seen.add(real)
                files.append(expanded)
                queue.append(expanded)
    return files


def _backup(path):
    ts = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    backup = '{}.lnmp-vn-cleanup.{}'.format(path, ts)
    # A second cleanup in the same second must not overwrite the first
    # backup; suffix with microseconds until the name is free.
    suffix = 0
    while os.path.exists(backup):
        suffix += 1
        backup = '{}.lnmp-vn-cleanup.{}.{}'.format(path, ts, suffix)
    try:
        with open(path, 'rb') as src, open(backup, 'xb') as dst:
            dst.write(src.read())
    except OSError:
        pass


def cleanup_file(path, prefix=''):
    try:
        with open(path, encoding='utf-8') as handle:
            original = handle.read()
    except OSError:
        return False
    cleaned = cleanup_text(original, prefix)
    state = path + '.vn_lpp'
    if os.path.exists(state):
        try:
            os.remove(state)
        except OSError:
            pass
    if cleaned == original:
        return False
    _backup(path)
    with open(path, 'w', encoding='utf-8') as handle:
        handle.write(cleaned)
    return True


def cleanup_tree(nginx_conf, prefix=''):
    changed = 0
    for path in _collect_files(nginx_conf, prefix):
        if cleanup_file(path, prefix):
            changed += 1
    print('OK files={}'.format(changed))
    return 0


def seed_admin():
    password = os.environ.get('VN_ADMIN_PASSWORD', '')
    config_path = os.environ.get('VN_CONFIG', '')
    if not password or not config_path:
        print('VN_ADMIN_PASSWORD and VN_CONFIG must both be set', file=sys.stderr)
        return 1
    iterations = int(os.environ.get('VN_PBKDF2_ITER', '600000'))
    user = os.environ.get('VN_USER', 'verynginx')

    salt = os.urandom(16)
    derived = pbkdf2_hmac('sha256', password.encode('utf-8'), salt, iterations)
    encode = lambda data: base64.b64encode(data).decode('ascii')
    password_hash = 'p1${}${}${}'.format(iterations, encode(salt), encode(derived))

    with open(config_path, encoding='utf-8') as handle:
        config = json.load(handle)
    if not config.get('admin'):
        config['admin'] = [{'user': user, 'enable': True}]
    config['admin'][0]['user'] = user
    config['admin'][0]['enable'] = True
    config['admin'][0]['password_hash'] = password_hash
    config['admin'][0]['password'] = None

    if not isinstance(config.get('security'), dict):
        config['security'] = {}
    if not config['security'].get('session_secret'):
        config['security']['session_secret'] = secrets.token_hex(32)

    fd, tmp = tempfile.mkstemp(
        dir=os.path.dirname(config_path) or '.', prefix='.config.', suffix='.tmp')
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as handle:
            json.dump(config, handle, indent=4)
        os.replace(tmp, config_path)
    except Exception:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise
    print('OK')
    return 0


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    command = argv[1]
    if command in ('cleanup-nginx-conf', 'cleanup-nginx-tree'):
        if len(argv) < 3:
            print('Usage: {} {} <nginx.conf> [--prefix DIR]'.format(
                argv[0], command), file=sys.stderr)
            return 2
        nginx_conf = argv[2]
        prefix = ''
        if len(argv) >= 5 and argv[3] == '--prefix':
            prefix = argv[4]
        try:
            prefix = _normalize_prefix(prefix)
        except ValueError as exc:
            print('Invalid --prefix: {}'.format(exc), file=sys.stderr)
            return 2
        if command == 'cleanup-nginx-conf':
            cleanup_file(nginx_conf, prefix)
            print('OK')
            return 0
        return cleanup_tree(nginx_conf, prefix)
    if command == 'seed-admin':
        return seed_admin()
    print('Unknown subcommand: {}'.format(command), file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))
