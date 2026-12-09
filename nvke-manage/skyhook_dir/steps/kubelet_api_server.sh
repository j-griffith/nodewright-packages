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

# Port of the NVKE agent's ReconfigureKubeletAPIServer RPC.
#
# Configmap key kubelet-api-server: a single line https://<host-or-ip>:6443.
#
# The kubelet restart happens here rather than in a NodeWright interrupt so a
# kubelet that will not come back can be restored to the original
# kubelet.conf within the same step. Outcomes match the RPC: APPLIED and
# UNCHANGED exit 0; FAILED_RESTORED exits 1; FAILED_NOT_RESTORED exits 2.

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="kubelet-api-server"
KUBELET_CONF="/etc/kubernetes/kubelet.conf"
SERVER_RE='^([[:space:]]*server:[[:space:]]*).*$'

load_config() {
    SERVER="$(config_lines "$(configmap_path "${KEY}")" | head -n 1)"
    SERVER="${SERVER//[[:space:]]/}"
    [[ "${SERVER}" =~ ^https://([^/:@?#]+|\[[0-9A-Fa-f:]+\]):6443$ ]] \
        || die "${KEY}: '${SERVER}' must have the form https://<host-or-ip>:6443"
    local host="${BASH_REMATCH[1]}"
    host="${host#[}"
    valid_host "${host%]}" || die "${KEY}: host '${host%]}' must be an IP address or DNS name"
}

# current_server: kubeadm writes kubelet.conf with exactly one cluster, so a
# second server line means a hand-edited file this step should not guess at.
current_server() {
    [[ -f "${KUBELET_CONF}" ]] || die "kubelet_api_server: ${KUBELET_CONF} does not exist"
    local count
    count="$(grep -cE "${SERVER_RE}" "${KUBELET_CONF}" || true)"
    [[ "${count}" == 1 ]] || die "kubelet_api_server: expected one server entry in ${KUBELET_CONF}, found ${count}"
    grep -E "${SERVER_RE}" "${KUBELET_CONF}" | sed -E 's/^[[:space:]]*server:[[:space:]]*//; s/[[:space:]]*$//'
}

restart_kubelet() {
    if skip_system_operations; then
        log "kubelet_api_server: SKIP_SYSTEM_OPERATIONS set, not restarting kubelet"
        return 0
    fi
    systemctl restart kubelet && systemctl is-active --quiet kubelet
}

write_conf() {
    local src="$1" tmp
    tmp="$(mktemp "${KUBELET_CONF}.XXXXXX")"
    cat "${src}" > "${tmp}"
    chmod 0600 "${tmp}"
    mv -f "${tmp}" "${KUBELET_CONF}"
}

apply() {
    has_configmap "${KEY}" || { log "kubelet_api_server: ${KEY} not set, skipping"; return 0; }
    load_config
    local current
    current="$(current_server)"
    if [[ "${current}" == "${SERVER}" ]]; then
        log "kubelet_api_server: OUTCOME_UNCHANGED (${SERVER})"
        return 0
    fi

    local original updated
    original="$(mktemp)"
    updated="$(mktemp)"
    trap 'rm -f "${original}" "${updated}"' RETURN
    cp -p "${KUBELET_CONF}" "${original}"
    sed -E "s#${SERVER_RE}#\\1${SERVER}#" "${KUBELET_CONF}" > "${updated}"

    log "kubelet_api_server: ${current} -> ${SERVER}"
    write_conf "${updated}"
    if restart_kubelet; then
        log "kubelet_api_server: OUTCOME_APPLIED"
        return 0
    fi

    echo "[nvke-manage] kubelet did not come back on ${SERVER}; restoring ${KUBELET_CONF}" >&2
    if write_conf "${original}" && restart_kubelet; then
        echo "[nvke-manage] OUTCOME_FAILED_RESTORED" >&2
        exit 1
    fi
    echo "[nvke-manage] OUTCOME_FAILED_NOT_RESTORED: kubelet needs operator attention" >&2
    exit 2
}

check() {
    has_configmap "${KEY}" || return 0
    load_config
    local current
    current="$(current_server)"
    [[ "${current}" == "${SERVER}" ]] || die "kubelet_api_server: ${KUBELET_CONF} points at ${current}, want ${SERVER}"
    if ! skip_system_operations; then
        systemctl is-active --quiet kubelet || die "kubelet_api_server: kubelet is not active"
    fi
    log "kubelet_api_server: ok"
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    *) die "usage: $0 apply|check" ;;
esac
