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

# Installs the nvke-node-status timer (install/upgrade) and renders its
# settings from the node-status.env configmap key (configure).
#
# Configmap key node-status.env (all optional):
#   INTERVAL_SECONDS  report interval, default 60
#   TEXTFILE_DIR      node-exporter textfile collector directory
#   CONTROL_PLANE     auto|true|false
#   UNITS             space-separated systemd units to report on

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="node-status.env"
FILES="${STEP_ROOT}/files"
BIN="/usr/local/libexec/nvke/nvke-node-status.sh"
SERVICE="/etc/systemd/system/nvke-node-status.service"
TIMER="/etc/systemd/system/nvke-node-status.timer"
DROPIN="/etc/systemd/system/nvke-node-status.timer.d/10-nvke-manage.conf"
ENV_FILE="/etc/nvke/node-status.env"

systemctl_do() {
    if skip_system_operations; then
        log "monitor: SKIP_SYSTEM_OPERATIONS set, not running systemctl $*"
        return 0
    fi
    systemctl "$@" || die "monitor: systemctl $* failed"
}

install() {
    mkdir -p "$(dirname "${BIN}")"
    write_if_changed "${BIN}" 0755 "$(cat "${FILES}/nvke-node-status.sh")" >/dev/null
    write_if_changed "${SERVICE}" 0644 "$(cat "${FILES}/nvke-node-status.service")" >/dev/null
    write_if_changed "${TIMER}" 0644 "$(cat "${FILES}/nvke-node-status.timer")" >/dev/null
    systemctl_do daemon-reload
    systemctl_do enable --now nvke-node-status.timer
    log "monitor: installed nvke-node-status.timer"
}

install_check() {
    file_matches "${BIN}" "$(cat "${FILES}/nvke-node-status.sh")" || die "monitor: ${BIN} is missing or stale"
    file_matches "${SERVICE}" "$(cat "${FILES}/nvke-node-status.service")" || die "monitor: ${SERVICE} is missing or stale"
    file_matches "${TIMER}" "$(cat "${FILES}/nvke-node-status.timer")" || die "monitor: ${TIMER} is missing or stale"
    if ! skip_system_operations; then
        systemctl is-enabled --quiet nvke-node-status.timer || die "monitor: timer is not enabled"
        systemctl is-active --quiet nvke-node-status.timer || die "monitor: timer is not active"
    fi
    log "monitor: install ok"
}

# render: allowlisted, validated settings only, since the result is a systemd
# EnvironmentFile and a configmap must not inject anything else into it.
render() {
    local file interval textfile_dir control_plane units
    ENV_CONTENT="# Written by nvke-manage"
    DROPIN_CONTENT=""
    has_configmap "${KEY}" || return 0
    file="$(configmap_path "${KEY}")"

    interval="$(read_kv "${file}" INTERVAL_SECONDS)"
    textfile_dir="$(read_kv "${file}" TEXTFILE_DIR)"
    control_plane="$(read_kv "${file}" CONTROL_PLANE)"
    units="$(read_kv "${file}" UNITS)"

    if [[ -n "${interval}" ]]; then
        if ! [[ "${interval}" =~ ^[0-9]+$ ]] || (( interval < 10 )); then
            die "${KEY}: INTERVAL_SECONDS must be an integer >= 10"
        fi
        DROPIN_CONTENT="[Timer]
OnUnitActiveSec=
OnUnitActiveSec=${interval}s"
    fi
    if [[ -n "${textfile_dir}" ]]; then
        [[ "${textfile_dir}" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "${KEY}: TEXTFILE_DIR must be an absolute path"
        ENV_CONTENT+=$'\n'"TEXTFILE_DIR=${textfile_dir}"
    fi
    if [[ -n "${control_plane}" ]]; then
        [[ "${control_plane}" =~ ^(auto|true|false)$ ]] || die "${KEY}: CONTROL_PLANE must be auto, true or false"
        ENV_CONTENT+=$'\n'"CONTROL_PLANE=${control_plane}"
    fi
    if [[ -n "${units}" ]]; then
        [[ "${units}" =~ ^[A-Za-z0-9@._-]+( [A-Za-z0-9@._-]+)*$ ]] || die "${KEY}: UNITS must be space-separated unit names"
        ENV_CONTENT+=$'\n'"UNITS=\"${units}\""
    fi
}

configure() {
    render
    local changed=false
    [[ "$(write_if_changed "${ENV_FILE}" 0644 "${ENV_CONTENT}")" == "changed" ]] && changed=true
    if [[ -n "${DROPIN_CONTENT}" ]]; then
        [[ "$(write_if_changed "${DROPIN}" 0644 "${DROPIN_CONTENT}")" == "changed" ]] && changed=true
    elif [[ -e "${DROPIN}" ]]; then
        rm -f "${DROPIN}"
        changed=true
    fi
    if [[ "${changed}" == "true" ]]; then
        systemctl_do daemon-reload
        systemctl_do restart nvke-node-status.timer
        log "monitor: settings updated"
    fi
}

configure_check() {
    render
    file_matches "${ENV_FILE}" "${ENV_CONTENT}" || die "monitor: ${ENV_FILE} does not match ${KEY}"
    if [[ -n "${DROPIN_CONTENT}" ]]; then
        file_matches "${DROPIN}" "${DROPIN_CONTENT}" || die "monitor: ${DROPIN} does not match ${KEY}"
    else
        [[ ! -e "${DROPIN}" ]] || die "monitor: stale ${DROPIN}"
    fi
    log "monitor: settings ok"
}

uninstall() {
    if [[ -e "${TIMER}" ]]; then
        systemctl_do disable --now nvke-node-status.timer
    fi
    local textfile_dir="/var/lib/node_exporter/textfile_collector"
    if [[ -f "${ENV_FILE}" ]]; then
        textfile_dir="$(read_kv "${ENV_FILE}" TEXTFILE_DIR)"
        textfile_dir="${textfile_dir:-/var/lib/node_exporter/textfile_collector}"
    fi
    rm -f "${BIN}" "${SERVICE}" "${TIMER}" "${DROPIN}" "${ENV_FILE}" "${textfile_dir}/nvke_node_status.prom"
    rmdir "$(dirname "${DROPIN}")" 2>/dev/null || true
    systemctl_do daemon-reload
    log "monitor: removed"
}

uninstall_check() {
    local f
    for f in "${BIN}" "${SERVICE}" "${TIMER}" "${DROPIN}" "${ENV_FILE}"; do
        [[ ! -e "${f}" ]] || die "monitor: ${f} still present"
    done
}

case "${1:-}" in
    install) install ;;
    install-check) install_check ;;
    configure) configure ;;
    configure-check) configure_check ;;
    uninstall) uninstall ;;
    uninstall-check) uninstall_check ;;
    *) die "usage: $0 install|install-check|configure|configure-check|uninstall|uninstall-check" ;;
esac
