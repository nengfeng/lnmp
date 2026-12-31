#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Extracted from include/verynginx.sh: per-server-block verification of the
# rewrite/access/log VeryNginx hooks. argv[1] = VeryNginx prefix, argv[2:] =
# nginx configuration files. Exit 0 only when at least one complete hooked
# server block exists and no hooked block is missing a hook.

import re
import sys

vn_dir = sys.argv[1].rstrip('/')


def strip_comments(text):
    out = []
    for line in text.splitlines():
        quote = None
        for i, ch in enumerate(line):
            if quote:
                if ch == quote:
                    quote = None
            elif ch in '"\'':
                quote = ch
            elif ch == '#':
                line = line[:i]
                break
        out.append(line)
    return '\n'.join(out)


def server_blocks(text):
    for m in re.finditer(r'(?<![A-Za-z0-9_])server\s*\{', text):
        start = text.index('{', m.start())
        depth = 0
        for i in range(start, len(text)):
            if text[i] == '{':
                depth += 1
            elif text[i] == '}':
                depth -= 1
                if depth == 0:
                    yield text[start + 1:i]
                    break


def hook_re(directive, lua):
    return re.compile(
        r'(?<![A-Za-z0-9_])' + directive + r'\s+"?'
        + re.escape(vn_dir) + r'/' + re.escape(lua) + r'"?\s*;'
    )


r_re = hook_re('rewrite_by_lua_file', 'on_rewrite.lua')
a_re = hook_re('access_by_lua_file', 'on_access.lua')
l_re = hook_re('log_by_lua_file', 'on_log.lua')
complete = 0
incomplete = 0
for path in sys.argv[2:]:
    try:
        with open(path, encoding='utf-8', errors='replace') as fh:
            text = strip_comments(fh.read())
    except OSError:
        continue
    for block in server_blocks(text):
        flags = (bool(r_re.search(block)), bool(a_re.search(block)), bool(l_re.search(block)))
        if any(flags):
            if all(flags):
                complete += 1
            else:
                incomplete += 1
sys.exit(0 if complete > 0 and incomplete == 0 else 1)
