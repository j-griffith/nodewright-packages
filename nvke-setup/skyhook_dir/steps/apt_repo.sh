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

# Port of the NVKE agent's ConfigureAptRepo / RemoveAptRepo RPCs.
#
# Configmap keys:
#   apt-repo.env             REPO_NAME, DEB_URI, SUITE,
#                            KEYRING_NAME (file under /etc/apt/keyrings; a bare
#                            name gets .gpg and a dearmored key, a name ending
#                            in .asc keeps the armored key as-is),
#                            COMPONENTS (default "main"; ignored for a flat repo,
#                            i.e. a SUITE ending in "/" such as "./"),
#                            REPO_PRIORITY (0 = no pin),
#                            SOURCES_LIST_BASENAME (default <KEYRING_NAME
#                            without extension>.list)
#   apt-repo-signing-key.asc ASCII-armored or binary public signing key

set -euo pipefail

# shellcheck source=../lib.sh
source "${STEP_ROOT}/lib.sh"

ENV_KEY="apt-repo.env"
KEY_KEY="apt-repo-signing-key.asc"
FILES_STATE="${STATE_DIR}/apt-repo.files"

load_config() {
    local env_file
    env_file="$(configmap_path "${ENV_KEY}")"
    REPO_NAME="$(read_kv "${env_file}" REPO_NAME)"
    KEYRING_NAME="$(read_kv "${env_file}" KEYRING_NAME)"
    DEB_URI="$(read_kv "${env_file}" DEB_URI)"
    SUITE="$(read_kv "${env_file}" SUITE)"
    COMPONENTS="$(read_kv "${env_file}" COMPONENTS)"
    if [[ "${SUITE}" == */ ]]; then
        COMPONENTS=""
    else
        COMPONENTS="${COMPONENTS:-main}"
    fi
    REPO_PRIORITY="$(read_kv "${env_file}" REPO_PRIORITY)"
    REPO_PRIORITY="${REPO_PRIORITY:-0}"
    SOURCES_LIST_BASENAME="$(read_kv "${env_file}" SOURCES_LIST_BASENAME)"
    [[ "${KEYRING_NAME}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
        || die "${ENV_KEY}: KEYRING_NAME must be a basename"
    case "${KEYRING_NAME}" in
        *.asc | *.gpg) KEYRING_FILE="${KEYRING_NAME}" ;;
        *) KEYRING_FILE="${KEYRING_NAME}.gpg" ;;
    esac
    KEYRING_BASE="${KEYRING_FILE%.*}"
    SOURCES_LIST_BASENAME="${SOURCES_LIST_BASENAME:-${KEYRING_BASE}.list}"

    [[ -n "${REPO_NAME}" ]] || die "${ENV_KEY}: REPO_NAME is required"
    [[ "${DEB_URI}" =~ ^https?://[^[:space:]]+$ ]] || die "${ENV_KEY}: DEB_URI must be an http(s) URL"
    [[ "${SUITE}" =~ ^[A-Za-z0-9._/-]+$ ]] || die "${ENV_KEY}: SUITE is required and must be a single token"
    [[ -z "${COMPONENTS}" || "${COMPONENTS}" =~ ^[A-Za-z0-9._-]+( [A-Za-z0-9._-]+)*$ ]] \
        || die "${ENV_KEY}: COMPONENTS must be space-separated tokens"
    [[ "${REPO_PRIORITY}" =~ ^-?[0-9]+$ ]] || die "${ENV_KEY}: REPO_PRIORITY must be an integer"
    [[ "${SOURCES_LIST_BASENAME}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.list$ ]] \
        || die "${ENV_KEY}: SOURCES_LIST_BASENAME must be a basename ending in .list"
    has_configmap "${KEY_KEY}" || die "${KEY_KEY} is required with ${ENV_KEY}"

    KEY_PATH="/etc/apt/keyrings/${KEYRING_FILE}"
    LIST_PATH="/etc/apt/sources.list.d/${SOURCES_LIST_BASENAME}"
    PREF_PATH="/etc/apt/preferences.d/nvke-${KEYRING_BASE}.pref"
    LIST_CONTENT="# Written by nvke-setup
deb [signed-by=${KEY_PATH}] ${DEB_URI} ${SUITE}${COMPONENTS:+ ${COMPONENTS}}"
    PREF_CONTENT="Package: *
Pin: release o=${REPO_NAME}
Pin-Priority: ${REPO_PRIORITY}"
}

install_key() {
    local src tmp
    src="$(configmap_path "${KEY_KEY}")"
    mkdir -p /etc/apt/keyrings
    tmp="$(mktemp "${KEY_PATH}.XXXXXX")"
    if [[ "${KEY_PATH}" == *.asc ]]; then
        grep -q "BEGIN PGP PUBLIC KEY BLOCK" "${src}" \
            || die "${KEY_KEY} must be ASCII-armored when KEYRING_NAME ends in .asc"
        cp "${src}" "${tmp}"
    elif grep -q "BEGIN PGP" "${src}"; then
        command -v gpg >/dev/null || die "gpg is required to dearmor ${KEY_KEY}"
        gpg --batch --yes --no-tty --dearmor -o "${tmp}" < "${src}"
    else
        cp "${src}" "${tmp}"
    fi
    chmod 0644 "${tmp}"
    mv -f "${tmp}" "${KEY_PATH}"
}

apply() {
    has_configmap "${ENV_KEY}" || { log "apt_repo: ${ENV_KEY} not set, skipping"; return 0; }
    load_config
    log "apt_repo: configuring ${REPO_NAME} at ${DEB_URI} ${SUITE}"

    install_key
    write_if_changed "${LIST_PATH}" 0644 "${LIST_CONTENT}" >/dev/null
    if (( REPO_PRIORITY != 0 )); then
        write_if_changed "${PREF_PATH}" 0644 "${PREF_CONTENT}" >/dev/null
    else
        rm -f "${PREF_PATH}"
    fi

    mkdir -p "${STATE_DIR}"
    printf '%s\n' "${KEY_PATH}" "${LIST_PATH}" "${PREF_PATH}" > "${FILES_STATE}"

    if skip_system_operations; then
        log "apt_repo: SKIP_SYSTEM_OPERATIONS set, not running apt-get update"
    else
        apt-get update
    fi
}

check() {
    has_configmap "${ENV_KEY}" || return 0
    load_config
    [[ -s "${KEY_PATH}" ]] || die "apt_repo: keyring ${KEY_PATH} missing"
    file_matches "${LIST_PATH}" "${LIST_CONTENT}" || die "apt_repo: ${LIST_PATH} does not match ${ENV_KEY}"
    if (( REPO_PRIORITY != 0 )); then
        file_matches "${PREF_PATH}" "${PREF_CONTENT}" || die "apt_repo: ${PREF_PATH} does not match ${ENV_KEY}"
    fi
    log "apt_repo: ok"
}

uninstall() {
    [[ -f "${FILES_STATE}" ]] || return 0
    local f
    while IFS= read -r f; do
        if [[ -n "${f}" ]]; then
            rm -f "${f}"
        fi
    done < "${FILES_STATE}"
    rm -f "${FILES_STATE}"
    log "apt_repo: removed"
}

uninstall_check() {
    [[ ! -f "${FILES_STATE}" ]] || die "apt_repo: ${FILES_STATE} still present"
}

case "${1:-}" in
    apply) apply ;;
    check) check ;;
    uninstall) uninstall ;;
    uninstall-check) uninstall_check ;;
    *) die "usage: $0 apply|check|uninstall|uninstall-check" ;;
esac
