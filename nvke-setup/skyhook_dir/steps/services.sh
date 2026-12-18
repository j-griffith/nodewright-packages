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

# Keeps systemd units enabled and running (for example chrony, once the
# packages step has installed it).
#
# Configmap key services.conf: one unit per line. A name without a suffix
# means <name>.service.
#
# Uninstall leaves the units alone, like the packages step leaves packages.

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="services.conf"

UNITS=()

load_units() {
    local unit
    UNITS=()
    while IFS= read -r unit; do
        [[ "${unit}" =~ ^[A-Za-z0-9:_.@-]+$ ]] || die "${KEY}: invalid unit name '${unit}'"
        UNITS+=("${unit}")
    done < <(config_lines "$(configmap_path "${KEY}")")
}

apply() {
    has_configmap "${KEY}" || { log "services: ${KEY} not set, skipping"; return 0; }
    load_units
    if skip_system_operations; then
        log "services: SKIP_SYSTEM_OPERATIONS set, not enabling ${UNITS[*]}"
        return 0
    fi
    local unit
    for unit in "${UNITS[@]}"; do
        systemctl enable --now "${unit}" || die "services: could not enable and start ${unit}"
    done
    log "services: enabled ${UNITS[*]}"
}

check() {
    has_configmap "${KEY}" || return 0
    load_units
    skip_system_operations && return 0
    local unit
    for unit in "${UNITS[@]}"; do
        systemctl is-enabled --quiet "${unit}" || die "services: ${unit} is not enabled"
        systemctl is-active --quiet "${unit}" || die "services: ${unit} is not active"
    done
    log "services: ok"
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    uninstall | uninstall-check) ;;
    *) die "usage: $0 apply|check|uninstall|uninstall-check" ;;
esac
