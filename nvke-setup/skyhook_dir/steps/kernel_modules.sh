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

# Loads kernel modules now and on every boot.
#
# Configmap key kernel-modules.conf: one module per line, optionally followed
# by modprobe options, e.g. "br_netfilter" or "nf_conntrack hashsize=262144".

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="kernel-modules.conf"
LOAD_PATH="/etc/modules-load.d/nvke-setup.conf"
OPTIONS_PATH="/etc/modprobe.d/nvke-setup.conf"

render() {
    local name opts
    MODULES=()
    LOAD_CONTENT="# Written by nvke-setup"
    OPTIONS_CONTENT="# Written by nvke-setup"
    while read -r name opts; do
        [[ "${name}" =~ ^[A-Za-z0-9_-]+$ ]] || die "${KEY}: invalid module name '${name}'"
        MODULES+=("${name}")
        LOAD_CONTENT+=$'\n'"${name}"
        if [[ -n "${opts}" ]]; then
            OPTIONS_CONTENT+=$'\n'"options ${name} ${opts}"
        fi
    done < <(config_lines "$(configmap_path "${KEY}")")
}

apply() {
    has_configmap "${KEY}" || { log "kernel_modules: ${KEY} not set, skipping"; return 0; }
    render
    write_if_changed "${LOAD_PATH}" 0644 "${LOAD_CONTENT}" >/dev/null
    write_if_changed "${OPTIONS_PATH}" 0644 "${OPTIONS_CONTENT}" >/dev/null
    if skip_system_operations; then
        log "kernel_modules: SKIP_SYSTEM_OPERATIONS set, not loading ${MODULES[*]}"
        return 0
    fi
    local m
    for m in "${MODULES[@]}"; do
        log "kernel_modules: modprobe ${m}"
        modprobe "${m}"
    done
}

check() {
    has_configmap "${KEY}" || return 0
    render
    file_matches "${LOAD_PATH}" "${LOAD_CONTENT}" || die "kernel_modules: ${LOAD_PATH} does not match ${KEY}"
    file_matches "${OPTIONS_PATH}" "${OPTIONS_CONTENT}" || die "kernel_modules: ${OPTIONS_PATH} does not match ${KEY}"
    skip_system_operations && return 0
    local m
    for m in "${MODULES[@]}"; do
        [[ -d "/sys/module/${m//-/_}" ]] || die "kernel_modules: ${m} is not loaded"
    done
    log "kernel_modules: ok"
}

uninstall() {
    rm -f "${LOAD_PATH}" "${OPTIONS_PATH}"
}

uninstall_check() {
    [[ ! -e "${LOAD_PATH}" && ! -e "${OPTIONS_PATH}" ]] || die "kernel_modules: drop-in files still present"
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    uninstall) uninstall ;;
    uninstall-check) uninstall_check ;;
    *) die "usage: $0 apply|check|uninstall|uninstall-check" ;;
esac
