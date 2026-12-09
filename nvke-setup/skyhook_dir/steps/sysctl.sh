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

# NVKE network baseline sysctls (forwarding, bridge netfilter, conntrack).
# Applied live and persisted through a drop-in.
#
# Configmap key sysctl.conf: standard "key = value" lines.

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="sysctl.conf"
DROPIN_PATH="/etc/sysctl.d/90-nvke-setup.conf"

render() {
    local line
    CONTENT="# Written by nvke-setup"
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*-?[A-Za-z0-9_./*-]+[[:space:]]*=.*$ ]] || die "${KEY}: invalid line '${line}'"
        CONTENT+=$'\n'"${line}"
    done < <(config_lines "$(configmap_path "${KEY}")")
}

apply() {
    has_configmap "${KEY}" || { log "sysctl: ${KEY} not set, skipping"; return 0; }
    render
    write_if_changed "${DROPIN_PATH}" 0644 "${CONTENT}" >/dev/null
    if skip_system_operations; then
        log "sysctl: SKIP_SYSTEM_OPERATIONS set, not applying ${DROPIN_PATH}"
        return 0
    fi
    sysctl -p "${DROPIN_PATH}"
}

check() {
    has_configmap "${KEY}" || return 0
    render
    file_matches "${DROPIN_PATH}" "${CONTENT}" || die "sysctl: ${DROPIN_PATH} does not match ${KEY}"
    skip_system_operations && return 0
    local key want have
    while IFS='=' read -r key want; do
        key="$(echo "${key}" | tr -d '[:space:]')"
        key="${key#-}"
        want="$(echo "${want}" | xargs)"
        have="$(sysctl -n "${key}" 2>/dev/null | xargs)" || die "sysctl: cannot read ${key}"
        [[ "${have}" == "${want}" ]] || die "sysctl: ${key} is '${have}', want '${want}'"
    done < <(config_lines "$(configmap_path "${KEY}")")
    log "sysctl: ok"
}

uninstall() {
    rm -f "${DROPIN_PATH}"
}

uninstall_check() {
    [[ ! -e "${DROPIN_PATH}" ]] || die "sysctl: ${DROPIN_PATH} still present"
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    uninstall) uninstall ;;
    uninstall-check) uninstall_check ;;
    *) die "usage: $0 apply|check|uninstall|uninstall-check" ;;
esac
