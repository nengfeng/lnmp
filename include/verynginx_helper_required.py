#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Extracted from include/verynginx.sh: report (exit 0) when config.json enables
# kernel_ip_blocking in enforce mode, i.e. the Firewall Helper is required.

import json
import sys

try:
    with open(sys.argv[1], encoding='utf-8') as handle:
        cfg = json.load(handle)
except Exception:
    sys.exit(1)
kb = cfg.get('kernel_ip_blocking') or {}
if kb.get('enabled') is True and (kb.get('mode') or 'observe') == 'enforce':
    sys.exit(0)
sys.exit(1)
