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

# Shared helpers for nvke-setup steps. Sourced, never executed.

CONFIGMAP_DIR="${SKYHOOK_DIR}/configmaps"
# shellcheck disable=SC2034 # used by the steps that source this file
STATE_DIR="/var/lib/nvke-setup"

log() {
    echo "[nvke-setup] $*"
}

die() {
    echo "[nvke-setup] ERROR: $*" >&2
    exit 1
}

# has_configmap <key>: the key is present and non-empty.
has_configmap() {
    [[ -s "${CONFIGMAP_DIR}/$1" ]]
}

configmap_path() {
    echo "${CONFIGMAP_DIR}/$1"
}

skip_system_operations() {
    [[ -n "${SKIP_SYSTEM_OPERATIONS:-}" ]]
}

# read_kv <file> <KEY>: prints the last KEY=value in an env-style file, with
# one layer of surrounding quotes removed. The file is parsed, never sourced,
# so a configmap cannot run code in the lifecycle script.
read_kv() {
    local file="$1" key="$2" value
    value="$(sed -n "s/^[[:space:]]*${key}=//p" "${file}" | tail -n 1)"
    value="${value%"${value##*[![:space:]]}"}"
    if [[ "${value}" =~ ^\"(.*)\"$ || "${value}" =~ ^\'(.*)\'$ ]]; then
        value="${BASH_REMATCH[1]}"
    fi
    printf '%s' "${value}"
}

# config_lines <file>: prints the file without comments or blank lines.
# The appended newline keeps a final line that has none (a configmap value
# written with "|-") from being dropped by "while read".
config_lines() {
    { cat "$1"; echo; } | sed -e 's/#.*$//' -e 's/[[:space:]]*$//' -e '/^[[:space:]]*$/d'
}

valid_host() {
    local host="$1"
    [[ -n "${host}" && ${#host} -le 253 ]] || return 1
    [[ "${host}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && return 0
    [[ "${host}" =~ ^[0-9A-Fa-f:]+$ && "${host}" == *:* ]] && return 0
    [[ "${host}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ ]]
}

valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

# write_if_changed <dst> <mode> <content>: atomically replaces dst when its
# content differs. Prints "changed" or "unchanged".
write_if_changed() {
    local dst="$1" mode="$2" content="$3" tmp
    if [[ -f "${dst}" ]] && [[ "$(cat "${dst}")" == "${content}" ]]; then
        echo "unchanged"
        return 0
    fi
    mkdir -p "$(dirname "${dst}")"
    tmp="$(mktemp "${dst}.XXXXXX")"
    printf '%s\n' "${content}" > "${tmp}"
    chmod "${mode}" "${tmp}"
    mv -f "${tmp}" "${dst}"
    echo "changed"
}

# file_matches <path> <content>: the file exists with exactly this content.
file_matches() {
    [[ -f "$1" ]] && [[ "$(cat "$1")" == "$2" ]]
}
