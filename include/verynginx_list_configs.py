#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Extracted from include/verynginx.sh: list the main nginx.conf plus every
# literal/glob include it directly names (one include level), mirroring
# upstream install-lnmp.sh collect_files() scope.

import glob
import os
import re
import sys

nginx_conf = sys.argv[1]
seen = set()
files = []


def add(path):
    if not os.path.isfile(path):
        return
    real = os.path.realpath(path)
    if real in seen:
        return
    seen.add(real)
    files.append(path)


add(nginx_conf)
try:
    with open(nginx_conf, encoding='utf-8') as handle:
        text = handle.read()
except OSError:
    print(nginx_conf)
    sys.exit(0)
text = re.sub(r'(?m)#.*$', '', text)
base = os.path.dirname(nginx_conf) or '.'
for match in re.finditer(r'^[ \t]*include[ \t]+([^;]+);', text, re.M):
    inc = match.group(1).strip().strip('"\'')
    if not inc:
        continue
    if not os.path.isabs(inc):
        inc = os.path.join(base, inc)
    for expanded in sorted(glob.glob(inc)):
        add(expanded)
for path in files:
    print(path)
