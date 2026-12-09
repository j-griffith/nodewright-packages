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

# Port of the NVKE agent's ReconfigureSpireAgent / GetSpireAgentStatus RPCs.
#
# Points an already-attested spire-agent at a SPIRE server. It rewrites
# server_address and server_port in agent.conf and in the boot-time env file
# that nvke-spire-configure re-renders agent.conf from, so the change survives
# a reboot. The restart is left to the package's service interrupt on
# spire-agent; "wait" (post-interrupt-check) then waits for the agent to come
# back healthy.
#
# Configmap key spire-agent.env:
#   SPIRE_SERVER_ADDRESS  IP or DNS name (required)
#   SPIRE_SERVER_PORT     1-65535 (required)
#   SPIRE_WAIT_SECONDS    post-interrupt wait, default 180
#   SPIRE_AGENT_SOCKET    workload API socket, default /tmp/spire-agent/public/api.sock
#
# The env file can hold a join token: it is never printed, and initial
# attestation stays with the OS image and the CAPI bootstrap data.

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

KEY="spire-agent.env"
AGENT_CONF="/etc/spire-agent/agent.conf"
SPIRE_ENV="/etc/nke/spire.env"
SPIRE_BIN="/usr/local/bin/spire-agent"
ADDRESS_RE='^[[:space:]]*server_address[[:space:]]*='
PORT_RE='^[[:space:]]*server_port[[:space:]]*='

load_config() {
    local file
    file="$(configmap_path "${KEY}")"
    ADDRESS="$(read_kv "${file}" SPIRE_SERVER_ADDRESS)"
    PORT="$(read_kv "${file}" SPIRE_SERVER_PORT)"
    WAIT_SECONDS="$(read_kv "${file}" SPIRE_WAIT_SECONDS)"
    WAIT_SECONDS="${WAIT_SECONDS:-180}"
    SOCKET="$(read_kv "${file}" SPIRE_AGENT_SOCKET)"
    SOCKET="${SOCKET:-/tmp/spire-agent/public/api.sock}"
    valid_host "${ADDRESS}" || die "${KEY}: SPIRE_SERVER_ADDRESS '${ADDRESS}' must be an IP address or DNS name"
    valid_port "${PORT}" || die "${KEY}: SPIRE_SERVER_PORT '${PORT}' must be 1-65535"
    [[ "${WAIT_SECONDS}" =~ ^[0-9]+$ ]] || die "${KEY}: SPIRE_WAIT_SECONDS must be a whole number"
}

# single_value <regex> <name>: the value of a key that must appear exactly once.
single_value() {
    local count value
    count="$(grep -cE "$1" "${AGENT_CONF}" || true)"
    [[ "${count}" == 1 ]] || die "spire_agent: expected exactly one $2 line in ${AGENT_CONF}, found ${count}"
    value="$(grep -E "$1" "${AGENT_CONF}" | sed -E "s/$1[[:space:]]*//; s/[[:space:]]*$//")"
    value="${value#\"}"
    printf '%s' "${value%\"}"
}

read_current() {
    [[ -f "${AGENT_CONF}" ]] || die "spire_agent: ${AGENT_CONF} does not exist"
    CURRENT_ADDRESS="$(single_value "${ADDRESS_RE}" server_address)"
    CURRENT_PORT="$(single_value "${PORT_RE}" server_port)"
}

# replace_preserving <path> <sed-script>: rewrites path in place with a .bak
# copy, keeping mode and owner so spire.env stays as private as it was.
replace_preserving() {
    local path="$1" script="$2" tmp
    tmp="$(mktemp "${path}.XXXXXX")"
    sed -E "${script}" "${path}" > "${tmp}"
    if cmp -s "${tmp}" "${path}"; then
        rm -f "${tmp}"
        return 0
    fi
    cp -p "${path}" "${path}.bak"
    chmod --reference="${path}" "${tmp}"
    chown --reference="${path}" "${tmp}"
    mv -f "${tmp}" "${path}"
    log "spire_agent: updated ${path}"
}

apply() {
    has_configmap "${KEY}" || { log "spire_agent: ${KEY} not set, skipping"; return 0; }
    load_config
    read_current
    if [[ "${CURRENT_ADDRESS}" == "${ADDRESS}" && "${CURRENT_PORT}" == "${PORT}" ]]; then
        log "spire_agent: already points at ${ADDRESS}:${PORT}"
    else
        log "spire_agent: ${CURRENT_ADDRESS}:${CURRENT_PORT} -> ${ADDRESS}:${PORT}"
        replace_preserving "${AGENT_CONF}" \
            "s/(${ADDRESS_RE}[[:space:]]*).*/\\1\"${ADDRESS}\"/; s/(${PORT_RE}[[:space:]]*).*/\\1\"${PORT}\"/"
    fi
    if [[ -f "${SPIRE_ENV}" ]]; then
        replace_preserving "${SPIRE_ENV}" \
            "s/^SPIRE_SERVER_ADDRESS=.*/SPIRE_SERVER_ADDRESS=${ADDRESS}/; s/^SPIRE_SERVER_PORT=.*/SPIRE_SERVER_PORT=${PORT}/"
    fi
}

check() {
    has_configmap "${KEY}" || return 0
    load_config
    read_current
    [[ "${CURRENT_ADDRESS}" == "${ADDRESS}" && "${CURRENT_PORT}" == "${PORT}" ]] \
        || die "spire_agent: ${AGENT_CONF} points at ${CURRENT_ADDRESS}:${CURRENT_PORT}, want ${ADDRESS}:${PORT}"
    if [[ -f "${SPIRE_ENV}" ]]; then
        if ! grep -qx "SPIRE_SERVER_ADDRESS=${ADDRESS}" "${SPIRE_ENV}" || ! grep -qx "SPIRE_SERVER_PORT=${PORT}" "${SPIRE_ENV}"; then
            die "spire_agent: ${SPIRE_ENV} does not point at ${ADDRESS}:${PORT}"
        fi
    fi
    log "spire_agent: config ok"
}

# agent_status: prints a reason and returns 1 until spire-agent is active,
# started after agent.conf was last written, and passing its healthcheck.
agent_status() {
    local state since conf_mtime
    state="$(systemctl show spire-agent --property=ActiveState --value)"
    [[ "${state}" == "active" ]] || { echo "spire-agent is ${state}"; return 1; }
    since="$(systemctl show spire-agent --property=ActiveEnterTimestamp --timestamp=unix --value)"
    since="${since#@}"
    conf_mtime="$(stat -c %Y "${AGENT_CONF}")"
    (( ${since:-0} >= conf_mtime )) || { echo "spire-agent was started before ${AGENT_CONF} was last written"; return 1; }
    "${SPIRE_BIN}" healthcheck -socketPath "${SOCKET}" >/dev/null 2>&1 || { echo "spire-agent healthcheck failed"; return 1; }
}

wait_healthy() {
    has_configmap "${KEY}" || return 0
    load_config
    if skip_system_operations; then
        log "spire_agent: SKIP_SYSTEM_OPERATIONS set, not waiting for spire-agent"
        return 0
    fi
    local deadline reason
    deadline=$(( $(date +%s) + WAIT_SECONDS ))
    # The agent may exit once while it re-attests to the new server and is
    # restarted by systemd, so a transient failure is not final.
    until reason="$(agent_status)"; do
        (( $(date +%s) < deadline )) || die "spire_agent: not healthy within ${WAIT_SECONDS}s: ${reason}"
        sleep 2
    done
    log "spire_agent: healthy against ${ADDRESS}:${PORT}"
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    wait) wait_healthy ;;
    uninstall|uninstall-check) ;;
    *) die "usage: $0 apply|check|wait|uninstall|uninstall-check" ;;
esac
