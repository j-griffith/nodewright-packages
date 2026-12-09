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

# Port of the NVKE agent's InstallPackages RPC.
#
# Configmap key packages.txt: one apt spec per line, <name> or <name>=<version>.
# Uninstall leaves packages installed: other node software may depend on them.

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="packages.txt"

read_specs() {
    local spec
    SPECS=()
    while IFS= read -r spec; do
        [[ "${spec}" =~ ^[a-z0-9][a-z0-9+.-]*(=[A-Za-z0-9.+:~_-]+)?$ ]] || die "${KEY}: invalid package spec '${spec}'"
        SPECS+=("${spec}")
    done < <(config_lines "$(configmap_path "${KEY}")")
}

apply() {
    has_configmap "${KEY}" || { log "packages: ${KEY} not set, skipping"; return 0; }
    read_specs
    (( ${#SPECS[@]} > 0 )) || return 0
    log "packages: installing ${SPECS[*]}"
    if skip_system_operations; then
        log "packages: SKIP_SYSTEM_OPERATIONS set, not running apt-get"
        return 0
    fi
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${SPECS[@]}"
}

check() {
    has_configmap "${KEY}" || return 0
    read_specs
    skip_system_operations && return 0
    local spec name want have
    for spec in "${SPECS[@]}"; do
        name="${spec%%=*}"
        have="$(dpkg-query -W -f '${Status} ${Version}' "${name}" 2>/dev/null || true)"
        [[ "${have}" == "install ok installed "* ]] || die "packages: ${name} is not installed"
        if [[ "${spec}" == *=* ]]; then
            want="${spec#*=}"
            [[ "${have##* }" == "${want}" ]] || die "packages: ${name} is ${have##* }, want ${want}"
        fi
    done
    log "packages: ok"
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    uninstall|uninstall-check) ;;
    *) die "usage: $0 apply|check|uninstall|uninstall-check" ;;
esac
