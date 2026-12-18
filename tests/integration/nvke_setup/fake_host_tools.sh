#!/usr/bin/env bash

# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Test stand-in for host tools, installed under each tool's name. Behavior is
# driven by FAKE_* variables:
#   systemctl  FAKE_INACTIVE_UNITS, FAKE_DISABLED_UNITS (space-separated)
#   vgs        FAKE_VG_FREE ("<vg>=<bytes> ..."); an unlisted vg is not found
#   lnetctl    FAKE_LNET_STATUS (default up)
#   pgrep      FAKE_PROCESSES (space-separated names)

set -uo pipefail

tool="$(basename "$0")"
echo "${tool} $*" >> /tmp/host-tools.log
last="${*: -1}"

case "${tool}" in
    systemctl)
        case "${1:-}" in
            is-active) [[ " ${FAKE_INACTIVE_UNITS:-} " != *" ${last} "* ]] || exit 3 ;;
            is-enabled) [[ " ${FAKE_DISABLED_UNITS:-} " != *" ${last} "* ]] || exit 1 ;;
        esac
        ;;
    vgs)
        for pair in ${FAKE_VG_FREE:-}; do
            if [[ "${pair%%=*}" == "${last}" ]]; then
                echo "  ${pair#*=}"
                exit 0
            fi
        done
        echo "  Volume group \"${last}\" not found" >&2
        exit 5
        ;;
    lnetctl)
        printf 'net:\n    - net type: %s\n      local NI(s):\n        - nid: 10.0.0.1@%s\n          status: %s\n' \
            "${last}" "${last}" "${FAKE_LNET_STATUS:-up}"
        ;;
    pgrep)
        [[ " ${FAKE_PROCESSES:-} " == *" ${last} "* ]] || exit 1
        ;;
esac
exit 0
