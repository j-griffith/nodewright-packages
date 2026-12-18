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

# Lifecycle entry point: run.sh <stage>. Every step is driven by its own
# configmap key and is a no-op when that key is absent, so the whole set runs
# on every config pass and the result converges on the current configmap.

set -euo pipefail

# Order matters: the repo must exist before packages install from it,
# modules must be loaded before sysctls under them (net.bridge.*) exist,
# services may come from those packages, and checks assert on the result.
STEPS=(apt_repo packages kernel_modules sysctl swap fstab services spire_agent checks)

run_steps() {
    local action="$1" step
    shift
    for step in "$@"; do
        "${STEP_ROOT}/steps/${step}.sh" "${action}"
    done
}

reversed_steps() {
    local i
    for (( i=${#STEPS[@]}-1; i>=0; i-- )); do
        echo "${STEPS[i]}"
    done
}

case "${1:-}" in
    config) run_steps apply "${STEPS[@]}" ;;
    config-check) run_steps check "${STEPS[@]}" ;;
    post-interrupt-check) run_steps wait spire_agent ;;
    uninstall) mapfile -t rev < <(reversed_steps); run_steps uninstall "${rev[@]}" ;;
    uninstall-check) run_steps uninstall-check "${STEPS[@]}" ;;
    *) echo "usage: $0 config|config-check|post-interrupt-check|uninstall|uninstall-check" >&2; exit 2 ;;
esac
