#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Extracted from include/verynginx.sh: render the per-server VeryNginx hook
# block from the bundled in_server_block.conf template. argv[1] = template
# path, argv[2] = VeryNginx prefix (replaces the /opt/verynginx placeholder).

import re
import sys

template, vn_dir = sys.argv[1], sys.argv[2].rstrip('/')
with open(template, encoding='utf-8') as handle:
    text = handle.read()
text = text.replace('/opt/verynginx', vn_dir)


def drop_top_level_location_root(source):
    lines = source.splitlines(keepends=True)
    out = []
    root_re = re.compile(r'^location[ \t]+/[ \t]*\{')
    i = 0
    while i < len(lines):
        if not root_re.match(lines[i]):
            out.append(lines[i])
            i += 1
            continue
        depth = 0
        started = False
        quote = None
        comment = False
        j = i
        closed = False
        while j < len(lines):
            line = lines[j]
            k = 0
            while k < len(line):
                ch = line[k]
                if comment:
                    if ch == '\n':
                        comment = False
                    k += 1
                    continue
                if quote is not None:
                    if ch == '\\':
                        k += 2
                        continue
                    if ch == quote:
                        quote = None
                    k += 1
                    continue
                if ch == '#':
                    comment = True
                    k += 1
                    continue
                if ch in ('"', "'"):
                    quote = ch
                    k += 1
                    continue
                if ch == '{':
                    depth += 1
                    started = True
                elif ch == '}':
                    depth -= 1
                    if started and depth == 0:
                        closed = True
                        break
                k += 1
            j += 1
            if closed:
                break
        if not closed:
            # Unbalanced input: keep it verbatim so the caller can fail
            # validation instead of silently swallowing the rest of the file.
            out.append(lines[i])
            i += 1
            continue
        i = j
    return ''.join(out)


# Drop the top-level location / fallback (including any nested blocks) only;
# the @vn_proxy / dashboard locations that follow stay.
text = drop_top_level_location_root(text)
lines = []
for line in text.splitlines():
    stripped = line.strip()
    if not stripped or stripped.startswith('#'):
        continue
    lines.append('  ' + stripped)
print('\n'.join(lines))
