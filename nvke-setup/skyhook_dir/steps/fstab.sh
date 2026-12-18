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

# Owns specific /etc/fstab entries (for example the /dev/shm size Kata needs).
#
# Configmap key fstab.conf: fstab lines, "device mountpoint type options
# [dump [pass]]"; dump and pass default to 0.
#
# The entries live in a marked block at the end of /etc/fstab. Any other
# entry for the same mountpoint is commented out with a marker, so removing a
# line from the key (or uninstalling) restores the original entry.

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="fstab.conf"
FSTAB="/etc/fstab"
BEGIN="# BEGIN nvke-setup"
END="# END nvke-setup"
MARK="#nvke-setup-replaced# "

ENTRIES=()
MOUNTPOINTS=()

load_entries() {
    ENTRIES=()
    MOUNTPOINTS=()
    has_configmap "${KEY}" || return 0
    local line
    local -a f
    while IFS= read -r line; do
        read -r -a f <<< "${line}"
        (( ${#f[@]} >= 4 && ${#f[@]} <= 6 )) || die "${KEY}: expected 4 to 6 fields: '${line}'"
        [[ "${f[1]}" == /* ]] || die "${KEY}: mountpoint must be absolute: '${line}'"
        [[ "${f[2]}" != "swap" ]] || die "${KEY}: manage swap with swap.conf, not ${KEY}"
        [[ " ${MOUNTPOINTS[*]} " != *" ${f[1]} "* ]] || die "${KEY}: ${f[1]} listed twice"
        ENTRIES+=("${f[0]} ${f[1]} ${f[2]} ${f[3]} ${f[4]:-0} ${f[5]:-0}")
        MOUNTPOINTS+=("${f[1]}")
    done < <(config_lines "$(configmap_path "${KEY}")")
}

managed() {
    [[ " ${MOUNTPOINTS[*]} " == *" $1 "* ]]
}

mountpoint_of() {
    local -a f
    read -r -a f <<< "$1"
    [[ ${#f[@]} -ge 2 && "${f[0]}" != \#* ]] && printf '%s' "${f[1]}"
}

# render: /etc/fstab without the old block, with entries for managed
# mountpoints commented out, entries no longer managed restored, and the
# current block appended.
render() {
    local line mp in_block=false out=()
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" == "${BEGIN}" ]]; then in_block=true; continue; fi
        if [[ "${line}" == "${END}" ]]; then in_block=false; continue; fi
        ${in_block} && continue
        if [[ "${line}" == "${MARK}"* ]]; then
            mp="$(mountpoint_of "${line#"${MARK}"}")" || mp=""
            if [[ -n "${mp}" ]] && managed "${mp}"; then
                out+=("${line}")
            else
                out+=("${line#"${MARK}"}")
            fi
            continue
        fi
        mp="$(mountpoint_of "${line}")" || mp=""
        if [[ -n "${mp}" ]] && managed "${mp}"; then
            out+=("${MARK}${line}")
        else
            out+=("${line}")
        fi
    done < "${FSTAB}"
    if (( ${#ENTRIES[@]} > 0 )); then
        out+=("${BEGIN}" "${ENTRIES[@]}" "${END}")
    fi
    printf '%s\n' "${out[@]}"
}

remount() {
    local entry mp opts
    local -a f
    for entry in "${ENTRIES[@]}"; do
        read -r -a f <<< "${entry}"
        mp="${f[1]}"
        opts="${f[3]}"
        if mountpoint -q "${mp}"; then
            mount -o "remount,${opts}" "${mp}"
        else
            mkdir -p "${mp}"
            mount "${mp}"
        fi
    done
}

apply() {
    [[ -f "${FSTAB}" ]] || die "fstab: ${FSTAB} not found"
    load_entries
    if ! has_configmap "${KEY}" && ! grep -qx "${BEGIN}" "${FSTAB}" && ! grep -q "^${MARK}" "${FSTAB}"; then
        log "fstab: ${KEY} not set, skipping"
        return 0
    fi
    local changed
    changed="$(write_if_changed "${FSTAB}" 0644 "$(render)")"
    log "fstab: ${FSTAB} ${changed}"
    if skip_system_operations; then
        log "fstab: SKIP_SYSTEM_OPERATIONS set, not remounting"
        return 0
    fi
    remount
}

check() {
    has_configmap "${KEY}" || return 0
    load_entries
    file_matches "${FSTAB}" "$(render)" || die "fstab: ${FSTAB} does not match ${KEY}"
    skip_system_operations && return 0
    local entry
    local -a f
    for entry in "${ENTRIES[@]}"; do
        read -r -a f <<< "${entry}"
        mountpoint -q "${f[1]}" || die "fstab: ${f[1]} is not mounted"
    done
    log "fstab: ok"
}

uninstall() {
    [[ -f "${FSTAB}" ]] || return 0
    ENTRIES=()
    MOUNTPOINTS=()
    write_if_changed "${FSTAB}" 0644 "$(render)" >/dev/null
}

uninstall_check() {
    [[ -f "${FSTAB}" ]] || return 0
    if grep -qx "${BEGIN}" "${FSTAB}" || grep -q "^${MARK}" "${FSTAB}"; then
        die "fstab: ${FSTAB} still has nvke-setup entries"
    fi
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    uninstall) uninstall ;;
    uninstall-check) uninstall_check ;;
    *) die "usage: $0 apply|check|uninstall|uninstall-check" ;;
esac
