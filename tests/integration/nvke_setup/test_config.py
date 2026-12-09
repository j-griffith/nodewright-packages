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
Tests for nvke-setup config, config-check and uninstall.

System operations (apt-get, modprobe, sysctl -p, systemctl) are skipped; these
tests cover what the package writes to the host and how it validates input.
"""

from tests.helpers.assertions import assert_exit_code, assert_output_contains
from tests.helpers.docker_test import DockerTestRunner
from tests.helpers.host_seed import exec_in, run_seeded

PACKAGE = "nvke-setup"
RUN = "/skyhook-package/skyhook_dir/run.sh"

AGENT_CONF = """agent {
    data_dir = "/var/lib/spire-agent"
    server_address = "spire-old.example.com"
    server_port = "8081"
    trust_domain = "nvke.example"
}
"""

SPIRE_ENV = """SPIRE_SERVER_ADDRESS=spire-old.example.com
SPIRE_SERVER_PORT=8081
SPIRE_TRUST_DOMAIN=nvke.example
SPIRE_JOIN_TOKEN=REPLACE_ME
"""

SPIRE_HOST = {
    "/etc/spire-agent/agent.conf": AGENT_CONF,
    "/etc/nke/spire.env": (SPIRE_ENV, 0o600),
}


def test_config_without_configmaps_is_noop(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = runner.run_script(script="run.sh", script_args=["config"], skip_system_operations=True)
        assert_exit_code(result, 0)
        for step in ("apt_repo", "packages", "kernel_modules", "sysctl", "spire_agent"):
            assert_output_contains(result.stdout, f"{step}: ")
        assert not runner.file_exists("/etc/sysctl.d/90-nvke-setup.conf")
    finally:
        runner.cleanup()


def test_kernel_modules_and_sysctl(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {
        "kernel-modules.conf": "# needed by kubeadm preflight\noverlay\nbr_netfilter\nnf_conntrack hashsize=262144\n",
        "sysctl.conf": "net.ipv4.ip_forward = 1\nnet.bridge.bridge-nf-call-iptables = 1\n",
    }
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"], configmaps=configmaps, skip_system_operations=True
        )
        assert_exit_code(result, 0)

        assert runner.get_file_contents("/etc/modules-load.d/nvke-setup.conf").splitlines()[1:] == [
            "overlay", "br_netfilter", "nf_conntrack",
        ]
        assert "options nf_conntrack hashsize=262144" in runner.get_file_contents("/etc/modprobe.d/nvke-setup.conf")
        assert "net.ipv4.ip_forward = 1" in runner.get_file_contents("/etc/sysctl.d/90-nvke-setup.conf")

        env = {"SKIP_SYSTEM_OPERATIONS": "true"}
        assert_exit_code(exec_in(runner, f"{RUN} config-check", env), 0)
        # Re-running converges without changing anything.
        assert_exit_code(exec_in(runner, f"{RUN} config && {RUN} config-check", env), 0)

        assert_exit_code(exec_in(runner, f"{RUN} uninstall && {RUN} uninstall-check", env), 0)
        assert not runner.file_exists("/etc/modules-load.d/nvke-setup.conf")
        assert not runner.file_exists("/etc/sysctl.d/90-nvke-setup.conf")
    finally:
        runner.cleanup()


def test_config_check_detects_drift(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"],
            configmaps={"sysctl.conf": "net.ipv4.ip_forward = 1\n"}, skip_system_operations=True,
        )
        assert_exit_code(result, 0)
        drift = exec_in(
            runner,
            f"echo 'net.ipv4.ip_forward = 0' >> /etc/sysctl.d/90-nvke-setup.conf && {RUN} config-check",
            {"SKIP_SYSTEM_OPERATIONS": "true"},
        )
        assert drift.exit_code != 0
        assert_output_contains(drift.stdout, "does not match sysctl.conf")
    finally:
        runner.cleanup()


def test_invalid_module_name_rejected(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"],
            configmaps={"kernel-modules.conf": "br_netfilter; reboot\n"}, skip_system_operations=True,
        )
        assert result.exit_code != 0
        assert_output_contains(result.stdout, "invalid module name")
    finally:
        runner.cleanup()


def test_spire_agent_repointed(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {"spire-agent.env": "SPIRE_SERVER_ADDRESS=spire-new.example.com\nSPIRE_SERVER_PORT=443\n"}
    try:
        result = run_seeded(
            runner, SPIRE_HOST, [RUN, "config"], configmaps=configmaps, skip_system_operations=True
        )
        assert_exit_code(result, 0)
        assert_output_contains(result.stdout, "spire-old.example.com:8081 -> spire-new.example.com:443")

        conf = runner.get_file_contents("/etc/spire-agent/agent.conf")
        assert '    server_address = "spire-new.example.com"' in conf
        assert '    server_port = "443"' in conf
        assert 'trust_domain = "nvke.example"' in conf
        assert "spire-old.example.com" in runner.get_file_contents("/etc/spire-agent/agent.conf.bak")

        env = runner.get_file_contents("/etc/nke/spire.env")
        assert "SPIRE_SERVER_ADDRESS=spire-new.example.com" in env
        assert "SPIRE_SERVER_PORT=443" in env
        assert "SPIRE_JOIN_TOKEN=REPLACE_ME" in env
        # spire.env can hold a join token: it must stay private and never be logged.
        assert exec_in(runner, "stat -c %a /etc/nke/spire.env /etc/nke/spire.env.bak").stdout.split() == ["600", "600"]
        assert "REPLACE_ME" not in result.stdout

        skip = {"SKIP_SYSTEM_OPERATIONS": "true"}
        assert_exit_code(exec_in(runner, f"{RUN} config-check", skip), 0)
        again = exec_in(runner, f"{RUN} config", skip)
        assert_exit_code(again, 0)
        assert_output_contains(again.stdout, "already points at spire-new.example.com:443")
        assert_exit_code(exec_in(runner, f"{RUN} post-interrupt-check", skip), 0)
    finally:
        runner.cleanup()


def test_spire_agent_rejects_invalid_address(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {"spire-agent.env": "SPIRE_SERVER_ADDRESS=bad/host\nSPIRE_SERVER_PORT=8081\n"}
    try:
        result = run_seeded(
            runner, SPIRE_HOST, [RUN, "config"], configmaps=configmaps, skip_system_operations=True
        )
        assert result.exit_code != 0
        assert_output_contains(result.stdout, "must be an IP address or DNS name")
        assert runner.get_file_contents("/etc/spire-agent/agent.conf") == AGENT_CONF
    finally:
        runner.cleanup()


def test_spire_agent_requires_single_server_address(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    host = {"/etc/spire-agent/agent.conf": AGENT_CONF + 'server_address = "other"\n'}
    configmaps = {"spire-agent.env": "SPIRE_SERVER_ADDRESS=10.0.0.5\nSPIRE_SERVER_PORT=8081\n"}
    try:
        result = run_seeded(runner, host, [RUN, "config"], configmaps=configmaps, skip_system_operations=True)
        assert result.exit_code != 0
        assert_output_contains(result.stdout, "expected exactly one server_address line")
    finally:
        runner.cleanup()


def test_apt_repo_configured_and_removed(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {
        "apt-repo.env": (
            "REPO_NAME=nvke\nKEYRING_NAME=nvke-apt\n"
            "DEB_URI=https://apt.example.com/nvke\nSUITE=noble\nREPO_PRIORITY=900\n"
        ),
        # Binary keyrings are copied as-is; armored ones go through gpg --dearmor.
        "apt-repo-signing-key.asc": "not-a-real-binary-keyring\n",
    }
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"], configmaps=configmaps, skip_system_operations=True
        )
        assert_exit_code(result, 0)
        assert (
            "deb [signed-by=/etc/apt/keyrings/nvke-apt.gpg] https://apt.example.com/nvke noble main"
            in runner.get_file_contents("/etc/apt/sources.list.d/nvke-apt.list")
        )
        pref = runner.get_file_contents("/etc/apt/preferences.d/nvke-nvke-apt.pref")
        assert "Pin: release o=nvke" in pref
        assert "Pin-Priority: 900" in pref

        skip = {"SKIP_SYSTEM_OPERATIONS": "true"}
        assert_exit_code(exec_in(runner, f"{RUN} config-check", skip), 0)
        assert_exit_code(exec_in(runner, f"{RUN} uninstall && {RUN} uninstall-check", skip), 0)
        for path in (
            "/etc/apt/keyrings/nvke-apt.gpg",
            "/etc/apt/sources.list.d/nvke-apt.list",
            "/etc/apt/preferences.d/nvke-nvke-apt.pref",
        ):
            assert not runner.file_exists(path), path
    finally:
        runner.cleanup()


def test_apt_repo_requires_signing_key(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {
        "apt-repo.env": "REPO_NAME=nvke\nKEYRING_NAME=nvke-apt\nDEB_URI=https://apt.example.com/nvke\nSUITE=noble\n",
    }
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"], configmaps=configmaps, skip_system_operations=True
        )
        assert result.exit_code != 0
        assert_output_contains(result.stdout, "apt-repo-signing-key.asc is required")
    finally:
        runner.cleanup()


def test_packages_rejects_invalid_spec(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"],
            configmaps={"packages.txt": "kubelet=1.34.2-1.1\n--allow-downgrades\n"}, skip_system_operations=True,
        )
        assert result.exit_code != 0
        assert_output_contains(result.stdout, "invalid package spec '--allow-downgrades'")
    finally:
        runner.cleanup()
