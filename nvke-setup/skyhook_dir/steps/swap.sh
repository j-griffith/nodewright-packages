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

# Keeps swap off, now and across reboots, as kubelet expects by default.
#
# Configmap key swap.conf: "off" (the only supported value).
#
# Swap entries in /etc/fstab are commented out with a marker rather than
# deleted, so removing the key (or uninstalling) puts them back. Neither path
# runs swapon; swap returns on the next boot.

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="swap.conf"
FSTAB="/etc/fstab"
MARK="#nvke-setup-swap# "

wanted() {
    has_configmap "${KEY}" || return 1
    local value
    value="$(config_lines "$(configmap_path "${KEY}")" | tr '[:upper:]' '[:lower:]')"
    [[ "${value}" == "off" ]] || die "${KEY}: only 'off' is supported, got '${value}'"
}

is_swap_entry() {
    local -a fields
    read -r -a fields <<< "$1"
    [[ ${#fields[@]} -ge 3 && "${fields[0]}" != \#* && "${fields[2]}" == "swap" ]]
}

# render_fstab <disable|restore>: prints /etc/fstab with swap entries
# commented out, or with this step's markers removed.
render_fstab() {
    local mode="$1" line
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${mode}" == "disable" ]] && is_swap_entry "${line}"; then
            printf '%s%s\n' "${MARK}" "${line}"
        elif [[ "${mode}" == "restore" && "${line}" == "${MARK}"* ]]; then
            printf '%s\n' "${line#"${MARK}"}"
        else
            printf '%s\n' "${line}"
        fi
    done < "${FSTAB}"
}

rewrite_fstab() {
    [[ -f "${FSTAB}" ]] || return 0
    local content
    content="$(render_fstab "$1")"
    write_if_changed "${FSTAB}" 0644 "${content}"
}

active_swap() {
    swapon --show=NAME --noheadings 2>/dev/null
}

apply() {
    if ! wanted; then
        if [[ "$(rewrite_fstab restore)" == "changed" ]]; then
            log "swap: ${KEY} removed, restored swap entries in ${FSTAB}"
        else
            log "swap: ${KEY} not set, skipping"
        fi
        return 0
    fi
    if [[ "$(rewrite_fstab disable)" == "changed" ]]; then
        log "swap: commented out swap entries in ${FSTAB}"
    fi
    if skip_system_operations; then
        log "swap: SKIP_SYSTEM_OPERATIONS set, not running swapoff"
        return 0
    fi
    swapoff -a
    log "swap: off"
}

check() {
    wanted || return 0
    if [[ -f "${FSTAB}" ]]; then
        local line
        while IFS= read -r line || [[ -n "${line}" ]]; do
            if is_swap_entry "${line}"; then
                die "swap: ${FSTAB} still enables swap: ${line}"
            fi
        done < "${FSTAB}"
    fi
    skip_system_operations && return 0
    local active
    active="$(active_swap)"
    [[ -z "${active}" ]] || die "swap: still active on ${active//$'\n'/, }"
    log "swap: ok"
}

uninstall() {
    rewrite_fstab restore >/dev/null
}

uninstall_check() {
    [[ ! -f "${FSTAB}" ]] && return 0
    if grep -q "^${MARK}" "${FSTAB}"; then
        die "swap: ${FSTAB} still has nvke-setup markers"
    fi
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    uninstall) uninstall ;;
    uninstall-check) uninstall_check ;;
    *) die "usage: $0 apply|check|uninstall|uninstall-check" ;;
esac
