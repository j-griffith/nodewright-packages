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

# Read-only assertions about the node that nothing in this package can set:
# hardware, firmware, the network, services owned by someone else. A failing
# check fails config-check, which with runtimeRequired keeps the node tainted.
# Anything this package can set belongs in the step that sets it, whose own
# check verifies it.
#
# Configmap key checks.conf: one check per line, "[warn] <name> [arg]".
# A "warn" check logs its failure without failing the step.
#
#   iommu                     IOMMU groups exist
#   cmdline <token>           the running kernel was booted with <token>
#   dns <name>                <name> resolves
#   service-active <unit>     the unit is active
#   service-enabled <unit>    the unit is enabled
#   process <pattern>         a process matches <pattern> (pgrep -f)
#   vg-full <vg>              the LVM volume group has no free space left
#   lnet-up <net>             the Lustre LNet network is up
#
# The checks run on every config-check, including under SKIP_SYSTEM_OPERATIONS,
# because they change nothing.

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="checks.conf"
PROC_CMDLINE="${NVKE_PROC_CMDLINE:-/proc/cmdline}"
IOMMU_GROUPS_DIR="${NVKE_IOMMU_GROUPS_DIR:-/sys/kernel/iommu_groups}"

CHECKS=()

# Each check_<name> returns non-zero with a reason on stdout when it fails.

check_iommu() {
    [[ -d "${IOMMU_GROUPS_DIR}" ]] || { echo "${IOMMU_GROUPS_DIR} does not exist"; return 1; }
    [[ -n "$(ls -A "${IOMMU_GROUPS_DIR}")" ]] || { echo "no IOMMU groups in ${IOMMU_GROUPS_DIR}"; return 1; }
}

check_cmdline() {
    local token
    local -a words
    read -r -a words < "${PROC_CMDLINE}" || true
    for token in "${words[@]}"; do
        [[ "${token}" == "$1" ]] && return 0
    done
    echo "$1 not in ${PROC_CMDLINE}"
    return 1
}

check_dns() {
    getent ahosts "$1" >/dev/null || { echo "$1 does not resolve"; return 1; }
}

check_service_active() {
    systemctl is-active --quiet "$1" || { echo "$1 is not active"; return 1; }
}

check_service_enabled() {
    systemctl is-enabled --quiet "$1" || { echo "$1 is not enabled"; return 1; }
}

check_process() {
    pgrep -f -- "$1" >/dev/null || { echo "no process matches '$1'"; return 1; }
}

check_vg_full() {
    local free
    free="$(vgs --noheadings --nosuffix --units b -o vg_free "$1" 2>/dev/null | tr -d '[:space:]')" \
        || { echo "volume group $1 not found"; return 1; }
    [[ -n "${free}" ]] || { echo "volume group $1 not found"; return 1; }
    [[ "${free}" == "0" ]] || { echo "volume group $1 has ${free} bytes free"; return 1; }
}

check_lnet_up() {
    local out
    out="$(lnetctl net show --net "$1" 2>&1)" || { echo "lnetctl net show --net $1 failed: ${out}"; return 1; }
    if grep -q "status: down" <<< "${out}" || ! grep -q "status: up" <<< "${out}"; then
        echo "LNet $1 is not up"
        return 1
    fi
}

arity() {
    case "$1" in
        iommu) echo 0 ;;
        cmdline | dns | service-active | service-enabled | process | vg-full | lnet-up) echo 1 ;;
        *) return 1 ;;
    esac
}

load_checks() {
    local line want
    local -a words
    CHECKS=()
    while IFS= read -r line; do
        read -r -a words <<< "${line}"
        [[ "${words[0]}" == "warn" ]] && words=("${words[@]:1}")
        (( ${#words[@]} > 0 )) || die "${KEY}: 'warn' needs a check: '${line}'"
        want="$(arity "${words[0]}")" || die "${KEY}: unknown check '${words[0]}'"
        (( ${#words[@]} - 1 == want )) || die "${KEY}: ${words[0]} takes ${want} argument(s): '${line}'"
        CHECKS+=("${line}")
    done < <(config_lines "$(configmap_path "${KEY}")")
}

apply() {
    has_configmap "${KEY}" || { log "checks: ${KEY} not set, skipping"; return 0; }
    load_checks
    log "checks: ${#CHECKS[@]} configured, run at config-check"
}

check() {
    has_configmap "${KEY}" || return 0
    load_checks
    local line reason severity failed=0 warned=0
    local -a words
    for line in "${CHECKS[@]}"; do
        read -r -a words <<< "${line}"
        severity="fail"
        if [[ "${words[0]}" == "warn" ]]; then
            severity="warn"
            words=("${words[@]:1}")
        fi
        if reason="$("check_${words[0]//-/_}" "${words[@]:1}")"; then
            log "checks: ok    ${line}"
        elif [[ "${severity}" == "warn" ]]; then
            log "checks: WARN  ${line}: ${reason}"
            warned=$(( warned + 1 ))
        else
            log "checks: FAIL  ${line}: ${reason}"
            failed=$(( failed + 1 ))
        fi
    done
    (( failed == 0 )) || die "checks: ${failed} of ${#CHECKS[@]} failed"
    log "checks: ok (${warned} warning(s))"
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    uninstall | uninstall-check) ;;
    *) die "usage: $0 apply|check|uninstall|uninstall-check" ;;
esac
