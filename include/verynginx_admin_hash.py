#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Extracted from include/verynginx.sh: report (exit 0) whether the VeryNginx
# admin config.json already carries a password_hash.

import json
import sys

try:
    with open(sys.argv[1], encoding='utf-8') as handle:
        config = json.load(handle)
except Exception:
    sys.exit(1)
admin = config.get('admin') or [{}]
sys.exit(0 if admin[0].get('password_hash') else 1)
