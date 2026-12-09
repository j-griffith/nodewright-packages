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

# Test stand-in for `openssl x509 -noout -enddate -in FILE`; the base images
# ship no openssl. A "certificate" is a file whose first line is
# "FAKE-CERT notAfter=<date>"; anything else is rejected as invalid.

set -euo pipefail

in=""
while [[ $# -gt 0 ]]; do
    [[ "$1" == "-in" ]] && { shift; in="$1"; }
    shift
done

first="$(head -n 1 "${in}")"
[[ "${first}" == "FAKE-CERT notAfter="* ]] || { echo "unable to load certificate" >&2; exit 1; }
echo "${first#FAKE-CERT }"
