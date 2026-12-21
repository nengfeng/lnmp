#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# Debian entry point; the shared body lives in init_common.sh.
init_os=debian
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/init_common.sh"
