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

# Lifecycle entry point: run.sh <stage>.

set -euo pipefail

step() {
    "${STEP_ROOT}/steps/$1.sh" "$2"
}

case "${1:-}" in
    # upgrade does not run apply, so it reinstalls the monitor the same way.
    apply|upgrade) step monitor install ;;
    apply-check|upgrade-check) step monitor install-check ;;
    config)
        step monitor configure
        step kubelet_api_server apply
        ;;
    config-check)
        step monitor configure-check
        step kubelet_api_server check
        ;;
    uninstall) step monitor uninstall ;;
    uninstall-check) step monitor uninstall-check ;;
    *) echo "usage: $0 apply|apply-check|upgrade|upgrade-check|config|config-check|uninstall|uninstall-check" >&2; exit 2 ;;
esac
