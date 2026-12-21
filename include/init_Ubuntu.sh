#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# Ubuntu entry point; the shared body lives in init_common.sh.
init_os=ubuntu
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/init_common.sh"
