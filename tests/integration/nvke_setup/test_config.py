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

from pathlib import Path

from tests.helpers.assertions import assert_exit_code, assert_output_contains
from tests.helpers.docker_test import DockerTestRunner
from tests.helpers.host_seed import exec_in, run_seeded

PACKAGE = "nvke-setup"
RUN = "/skyhook-package/skyhook_dir/run.sh"
CONFIGMAPS = "/skyhook-package/configmaps"
SKIP = {"SKIP_SYSTEM_OPERATIONS": "true"}
HERE = Path(__file__).parent
SHIMS = [
    (HERE / "fake_host_tools.sh", f"test-bin/{tool}") for tool in ("systemctl", "vgs", "lnetctl", "pgrep")
]
SHIM_PATH = "/skyhook-package/test-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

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
        for step in (
            "apt_repo", "packages", "kernel_modules", "sysctl", "swap", "fstab", "services", "spire_agent", "checks",
        ):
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


def test_apt_repo_flat_layout_has_no_components(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {
        "apt-repo.env": (
            "REPO_NAME=nvke\nKEYRING_NAME=nvke-apt\n"
            "DEB_URI=https://apt.example.com/nvke\nSUITE=./\nCOMPONENTS=main\n"
        ),
        "apt-repo-signing-key.asc": "not-a-real-binary-keyring\n",
    }
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"], configmaps=configmaps, skip_system_operations=True
        )
        assert_exit_code(result, 0)
        lines = runner.get_file_contents("/etc/apt/sources.list.d/nvke-apt.list").splitlines()
        assert lines[-1] == "deb [signed-by=/etc/apt/keyrings/nvke-apt.gpg] https://apt.example.com/nvke ./"
        assert_exit_code(exec_in(runner, f"{RUN} config-check", {"SKIP_SYSTEM_OPERATIONS": "true"}), 0)
    finally:
        runner.cleanup()


def test_apt_repo_asc_keyring_kept_armored(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    key = "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nnot-a-real-key\n-----END PGP PUBLIC KEY BLOCK-----\n"
    configmaps = {
        "apt-repo.env": (
            "REPO_NAME=nke\nKEYRING_NAME=nke.asc\nSOURCES_LIST_BASENAME=nke-apt.list\n"
            "DEB_URI=https://nke-prod-assets.s3.us-west-2.amazonaws.com/nke-apt-noble\n"
            "SUITE=nke-noble\nCOMPONENTS=main\n"
        ),
        "apt-repo-signing-key.asc": key,
    }
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"], configmaps=configmaps, skip_system_operations=True
        )
        assert_exit_code(result, 0)
        lines = runner.get_file_contents("/etc/apt/sources.list.d/nke-apt.list").splitlines()
        assert lines[-1] == (
            "deb [signed-by=/etc/apt/keyrings/nke.asc] "
            "https://nke-prod-assets.s3.us-west-2.amazonaws.com/nke-apt-noble nke-noble main"
        )
        assert runner.get_file_contents("/etc/apt/keyrings/nke.asc") == key
        assert_exit_code(exec_in(runner, f"{RUN} config-check", {"SKIP_SYSTEM_OPERATIONS": "true"}), 0)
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


FSTAB = """# /etc/fstab
/dev/mapper/ubuntu--vg-ubuntu--lv / ext4 defaults 0 1
/swap.img none swap sw 0 0
tmpfs /dev/shm tmpfs defaults 0 0
"""


def test_swap_disabled_restored_and_uninstalled(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = run_seeded(
            runner, {"/etc/fstab": FSTAB}, [RUN, "config"],
            configmaps={"swap.conf": "off\n"}, skip_system_operations=True,
        )
        assert_exit_code(result, 0)
        fstab = runner.get_file_contents("/etc/fstab")
        assert "#nvke-setup-swap# /swap.img none swap sw 0 0" in fstab
        assert "\n/swap.img" not in fstab
        assert_exit_code(exec_in(runner, f"{RUN} config-check", SKIP), 0)

        drift = exec_in(runner, f"echo '/swap2.img none swap sw 0 0' >> /etc/fstab && {RUN} config-check", SKIP)
        assert drift.exit_code != 0
        assert_output_contains(drift.stdout, "still enables swap: /swap2.img")

        # Removing the key restores the original entries.
        assert_exit_code(exec_in(runner, f"sed -i '$d' /etc/fstab && rm {CONFIGMAPS}/swap.conf && {RUN} config", SKIP), 0)
        assert runner.get_file_contents("/etc/fstab").strip() == FSTAB.strip()
        assert_exit_code(exec_in(runner, f"{RUN} uninstall-check", SKIP), 0)
    finally:
        runner.cleanup()


def test_swap_rejects_other_values(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"], configmaps={"swap.conf": "on\n"}, skip_system_operations=True
        )
        assert result.exit_code != 0
        assert_output_contains(result.stdout, "only 'off' is supported")
    finally:
        runner.cleanup()


def test_fstab_entry_replaces_and_restores(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = run_seeded(
            runner, {"/etc/fstab": FSTAB}, [RUN, "config"],
            configmaps={"fstab.conf": "none /dev/shm tmpfs defaults,size=768G\n"}, skip_system_operations=True,
        )
        assert_exit_code(result, 0)
        lines = runner.get_file_contents("/etc/fstab").splitlines()
        assert "#nvke-setup-replaced# tmpfs /dev/shm tmpfs defaults 0 0" in lines
        assert lines[-3:] == ["# BEGIN nvke-setup", "none /dev/shm tmpfs defaults,size=768G 0 0", "# END nvke-setup"]
        assert_exit_code(exec_in(runner, f"{RUN} config-check", SKIP), 0)
        # A second pass changes nothing.
        again = exec_in(runner, f"{RUN} config", SKIP)
        assert_exit_code(again, 0)
        assert_output_contains(again.stdout, "fstab: /etc/fstab unchanged")

        # Changing the size replaces the managed line; check sees the drift first.
        resize = f"echo 'none /dev/shm tmpfs defaults,size=1T' > {CONFIGMAPS}/fstab.conf"
        drift = exec_in(runner, f"{resize} && {RUN} config-check", SKIP)
        assert drift.exit_code != 0
        assert_output_contains(drift.stdout, "does not match fstab.conf")
        assert_exit_code(exec_in(runner, f"{RUN} config && {RUN} config-check", SKIP), 0)
        assert "none /dev/shm tmpfs defaults,size=1T 0 0" in runner.get_file_contents("/etc/fstab")

        assert_exit_code(exec_in(runner, f"{RUN} uninstall && {RUN} uninstall-check", SKIP), 0)
        assert runner.get_file_contents("/etc/fstab").strip() == FSTAB.strip()
    finally:
        runner.cleanup()


def test_fstab_rejects_bad_lines(base_image):
    for line, message in (
        ("none /dev/shm", "expected 4 to 6 fields"),
        ("none dev/shm tmpfs defaults", "mountpoint must be absolute"),
        ("/swap.img none swap sw", "mountpoint must be absolute"),
    ):
        runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
        try:
            result = runner.run_script(
                script="run.sh", script_args=["config"],
                configmaps={"fstab.conf": f"{line}\n"}, skip_system_operations=True,
            )
            assert result.exit_code != 0, line
            assert_output_contains(result.stdout, message)
        finally:
            runner.cleanup()


def test_services_enabled_and_checked(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    env = {"PATH": SHIM_PATH}
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"], configmaps={"services.conf": "chrony\ngpu-protect.service\n"},
            env_vars=env, extra_files=SHIMS,
        )
        assert_exit_code(result, 0)
        log = runner.get_file_contents("/tmp/host-tools.log")
        assert "systemctl enable --now chrony" in log
        assert "systemctl enable --now gpu-protect.service" in log
        assert_exit_code(exec_in(runner, f"{RUN} config-check", env), 0)

        down = exec_in(runner, f"{RUN} config-check", {**env, "FAKE_INACTIVE_UNITS": "chrony"})
        assert down.exit_code != 0
        assert_output_contains(down.stdout, "chrony is not active")
    finally:
        runner.cleanup()


CHECK_HOST = {
    "/tmp/cmdline": "BOOT_IMAGE=/vmlinuz-6.8.0 root=/dev/mapper/ubuntu--vg-ubuntu--lv ro ipv6.disable=1\n",
    "/tmp/iommu/0/type": "DMA\n",
}
CHECKS_CONF = """# from the SWE validate runbooks
iommu
cmdline ipv6.disable=1
dns localhost
service-active chrony
service-enabled gpu-protect
vg-full ubuntu-vg
lnet-up tcp
process honcho
warn service-active nessusagent
"""
CHECK_ENV = {
    "PATH": SHIM_PATH,
    "NVKE_PROC_CMDLINE": "/tmp/cmdline",
    "NVKE_IOMMU_GROUPS_DIR": "/tmp/iommu",
    "FAKE_VG_FREE": "ubuntu-vg=0",
    "FAKE_PROCESSES": "honcho",
    "FAKE_INACTIVE_UNITS": "nessusagent",
}


def test_checks_pass_with_warning(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = run_seeded(
            runner, CHECK_HOST, [RUN, "config"], configmaps={"checks.conf": CHECKS_CONF},
            env_vars=CHECK_ENV, extra_files=SHIMS,
        )
        assert_exit_code(result, 0)
        assert_output_contains(result.stdout, "checks: 9 configured")

        ok = exec_in(runner, f"{RUN} config-check", CHECK_ENV)
        assert_exit_code(ok, 0)
        assert_output_contains(ok.stdout, "checks: ok    cmdline ipv6.disable=1")
        assert_output_contains(ok.stdout, "checks: WARN  warn service-active nessusagent: nessusagent is not active")
        assert_output_contains(ok.stdout, "checks: ok (1 warning(s))")
    finally:
        runner.cleanup()


def test_checks_fail_and_report_every_failure(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = run_seeded(
            runner, CHECK_HOST, [RUN, "config"], configmaps={"checks.conf": CHECKS_CONF},
            env_vars=CHECK_ENV, extra_files=SHIMS,
        )
        assert_exit_code(result, 0)
        broken = {
            **CHECK_ENV,
            "NVKE_IOMMU_GROUPS_DIR": "/tmp/no-iommu",
            "FAKE_VG_FREE": "ubuntu-vg=1073741824",
            "FAKE_LNET_STATUS": "down",
            "FAKE_PROCESSES": "",
            "FAKE_DISABLED_UNITS": "gpu-protect",
        }
        failed = exec_in(runner, f"{RUN} config-check", broken)
        assert failed.exit_code != 0
        for expected in (
            "FAIL  iommu: /tmp/no-iommu does not exist",
            "FAIL  service-enabled gpu-protect: gpu-protect is not enabled",
            "FAIL  vg-full ubuntu-vg: volume group ubuntu-vg has 1073741824 bytes free",
            "FAIL  lnet-up tcp: LNet tcp is not up",
            "FAIL  process honcho: no process matches 'honcho'",
            "checks: 5 of 9 failed",
        ):
            assert_output_contains(failed.stdout, expected)

        missing = exec_in(runner, f"{RUN} config-check", {**CHECK_ENV, "NVKE_PROC_CMDLINE": "/dev/null"})
        assert missing.exit_code != 0
        assert_output_contains(missing.stdout, "FAIL  cmdline ipv6.disable=1")
    finally:
        runner.cleanup()


def test_checks_reject_bad_config(base_image):
    for conf, message in (
        ("swap-off\n", "unknown check 'swap-off'"),
        ("dns\n", "dns takes 1 argument(s)"),
        ("iommu extra\n", "iommu takes 0 argument(s)"),
        ("warn\n", "'warn' needs a check"),
    ):
        runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
        try:
            result = runner.run_script(
                script="run.sh", script_args=["config"], configmaps={"checks.conf": conf}, skip_system_operations=True
            )
            assert result.exit_code != 0, conf
            assert_output_contains(result.stdout, message)
        finally:
            runner.cleanup()


def test_last_line_without_newline_is_kept(base_image):
    # A configmap value written with "|-" has no trailing newline.
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {
        "sysctl.conf": "net.ipv4.ip_forward = 1\nvm.max_map_count = 262144",
        "checks.conf": "dns localhost\nwarn dns does-not-exist.invalid",
    }
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"], configmaps=configmaps, skip_system_operations=True
        )
        assert_exit_code(result, 0)
        assert_output_contains(result.stdout, "checks: 2 configured")
        assert "vm.max_map_count = 262144" in runner.get_file_contents("/etc/sysctl.d/90-nvke-setup.conf")
        check = exec_in(runner, f"{RUN} config-check", SKIP)
        assert_exit_code(check, 0)
        assert_output_contains(check.stdout, "checks: WARN  warn dns does-not-exist.invalid")
    finally:
        runner.cleanup()
