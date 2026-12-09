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

# Test stand-in for systemctl. Every call is appended to /tmp/systemctl.log.
#   FAKE_KUBELET_BAD_SERVER  "is-active kubelet" fails while kubelet.conf
#                            contains this string
#   FAKE_KUBELET_BROKEN      every call on the kubelet unit fails
#   FAKE_INACTIVE_UNITS      space-separated units "is-active" reports down

set -uo pipefail

echo "$*" >> /tmp/systemctl.log

unit="${*: -1}"
if [[ "${unit}" == "kubelet" && -n "${FAKE_KUBELET_BROKEN:-}" ]]; then
    exit 1
fi

if [[ "${1:-}" == "is-active" ]]; then
    if [[ " ${FAKE_INACTIVE_UNITS:-} " == *" ${unit} "* ]]; then
        exit 3
    fi
    if [[ "${unit}" == "kubelet" && -n "${FAKE_KUBELET_BAD_SERVER:-}" ]] \
        && grep -q "${FAKE_KUBELET_BAD_SERVER}" /etc/kubernetes/kubelet.conf; then
        exit 3
    fi
fi
exit 0
