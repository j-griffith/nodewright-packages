#!/usr/bin/env python3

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

"""
Run a package script against pre-existing host files.

DockerTestRunner starts the script as soon as the container is up, so a test
that needs, say, /etc/kubernetes/kubelet.conf to exist first cannot create it
beforehand. run_seeded stages the files under /skyhook-package/test-root,
copies that tree onto / and then runs the script, all in one exec.
"""

import os
import tempfile
from pathlib import Path
from typing import Dict, List, Optional, Tuple, Union

from tests.helpers.docker_test import DockerTestRunner, TestResult

SEED_SCRIPT = "test_seed_and_run.sh"

_SEED_BODY = """#!/usr/bin/env bash
set -euo pipefail
cp -a /skyhook-package/test-root/. /
exec "$@"
"""

# A file is either its content, or (content, mode).
SeedFile = Union[str, Tuple[str, int]]


def run_seeded(
    runner: DockerTestRunner,
    host_files: Dict[str, SeedFile],
    command: List[str],
    configmaps: Optional[Dict[str, str]] = None,
    env_vars: Optional[Dict[str, str]] = None,
    skip_system_operations: bool = False,
    extra_files: Optional[List[Tuple[Union[str, Path], str]]] = None,
) -> TestResult:
    """Seed host_files (absolute path -> content) and run command.

    command[0] is a path under /skyhook-package; the rest are its arguments.
    """
    staging = Path(tempfile.mkdtemp(prefix="skyhook-seed-"))
    files = list(extra_files or [])

    seed = staging / SEED_SCRIPT
    seed.write_text(_SEED_BODY)
    seed.chmod(0o755)
    files.append((seed, f"skyhook_dir/{SEED_SCRIPT}"))

    root = staging / "root"
    root.mkdir()
    keep = root / ".keep"
    keep.write_text("")
    files.append((keep, "test-root/.keep"))
    for path, spec in host_files.items():
        content, mode = (spec, 0o644) if isinstance(spec, str) else spec
        src = root / path.lstrip("/")
        src.parent.mkdir(parents=True, exist_ok=True)
        src.write_text(content)
        os.chmod(src, mode)
        files.append((src, f"test-root{path}"))

    return runner.run_script(
        script=SEED_SCRIPT,
        script_args=command,
        configmaps=configmaps,
        env_vars=env_vars,
        skip_system_operations=skip_system_operations,
        extra_files=files,
    )


def exec_in(runner: DockerTestRunner, command: str, env_vars: Optional[Dict[str, str]] = None) -> TestResult:
    """Run a follow-up bash command in the container from a previous run."""
    env = {"SKYHOOK_DIR": "/skyhook-package", "STEP_ROOT": "/skyhook-package/skyhook_dir"}
    env.update(env_vars or {})
    result = runner.container.exec_run(["/bin/bash", "-c", f"{command} 2>&1"], workdir="/skyhook-package", environment=env)
    return TestResult(
        exit_code=result.exit_code,
        stdout=result.output.decode("utf-8", errors="replace"),
        stderr="",
        container_id=runner.container.id,
    )
