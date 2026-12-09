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
Tests for nvke-manage: the node-status monitor and kubelet API server
reconfiguration. systemctl and openssl are replaced by shims on PATH.
"""

from pathlib import Path

from tests.helpers.assertions import assert_exit_code, assert_output_contains
from tests.helpers.docker_test import DockerTestRunner
from tests.helpers.host_seed import exec_in, run_seeded

PACKAGE = "nvke-manage"
RUN = "/skyhook-package/skyhook_dir/run.sh"
STATUS = "/skyhook-package/skyhook_dir/files/nvke-node-status.sh"
HERE = Path(__file__).parent
SHIMS = [
    (HERE / "fake_systemctl.sh", "test-bin/systemctl"),
    (HERE / "fake_openssl.sh", "test-bin/openssl"),
]
SHIM_ENV = {"PATH": "/skyhook-package/test-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}

KUBELET_CONF = """apiVersion: v1
clusters:
- cluster:
    certificate-authority-data: REPLACE_ME
    server: https://10.0.0.10:6443
  name: default-cluster
contexts:
- context:
    cluster: default-cluster
    namespace: default
    user: default-auth
  name: default-context
current-context: default-context
kind: Config
users:
- name: default-auth
  user:
    client-certificate: /var/lib/kubelet/pki/kubelet-client-current.pem
    client-key: /var/lib/kubelet/pki/kubelet-client-current.pem
"""
KUBELET_HOST = {"/etc/kubernetes/kubelet.conf": (KUBELET_CONF, 0o600)}


def test_apply_installs_monitor(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = runner.run_script(script="run.sh", script_args=["apply"], env_vars=SHIM_ENV, extra_files=SHIMS)
        assert_exit_code(result, 0)
        assert runner.file_exists("/usr/local/libexec/nvke/nvke-node-status.sh")
        assert runner.file_exists("/etc/systemd/system/nvke-node-status.timer")
        log = runner.get_file_contents("/tmp/systemctl.log")
        assert "daemon-reload" in log
        assert "enable --now nvke-node-status.timer" in log

        assert_exit_code(exec_in(runner, f"{RUN} apply-check", SHIM_ENV), 0)
        assert_exit_code(exec_in(runner, f"{RUN} uninstall && {RUN} uninstall-check", SHIM_ENV), 0)
        assert "disable --now nvke-node-status.timer" in runner.get_file_contents("/tmp/systemctl.log")
        assert not runner.file_exists("/etc/systemd/system/nvke-node-status.timer")
    finally:
        runner.cleanup()


def test_config_renders_monitor_settings(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {"node-status.env": "INTERVAL_SECONDS=30\nCONTROL_PLANE=true\nUNITS=kubelet containerd\n"}
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"], configmaps=configmaps, skip_system_operations=True
        )
        assert_exit_code(result, 0)
        env = runner.get_file_contents("/etc/nvke/node-status.env")
        assert "CONTROL_PLANE=true" in env
        assert 'UNITS="kubelet containerd"' in env
        dropin = runner.get_file_contents("/etc/systemd/system/nvke-node-status.timer.d/10-nvke-manage.conf")
        assert "OnUnitActiveSec=30s" in dropin
        assert_exit_code(exec_in(runner, f"{RUN} config-check", {"SKIP_SYSTEM_OPERATIONS": "true"}), 0)
    finally:
        runner.cleanup()


def test_config_rejects_short_interval(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        result = runner.run_script(
            script="run.sh", script_args=["config"],
            configmaps={"node-status.env": "INTERVAL_SECONDS=1\n"}, skip_system_operations=True,
        )
        assert result.exit_code != 0
        assert_output_contains(result.stdout, "INTERVAL_SECONDS must be an integer >= 10")
    finally:
        runner.cleanup()


def test_kubelet_api_server_applied(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {"kubelet-api-server": "https://api.cluster.example.com:6443\n"}
    try:
        result = run_seeded(
            runner, KUBELET_HOST, [RUN, "config"], configmaps=configmaps, env_vars=SHIM_ENV, extra_files=SHIMS
        )
        assert_exit_code(result, 0)
        assert_output_contains(result.stdout, "OUTCOME_APPLIED")
        conf = runner.get_file_contents("/etc/kubernetes/kubelet.conf")
        assert "    server: https://api.cluster.example.com:6443" in conf
        assert "10.0.0.10" not in conf
        assert "certificate-authority-data: REPLACE_ME" in conf
        assert exec_in(runner, "stat -c %a /etc/kubernetes/kubelet.conf").stdout.strip() == "600"
        assert "restart kubelet" in runner.get_file_contents("/tmp/systemctl.log")

        assert_exit_code(exec_in(runner, f"{RUN} config-check", SHIM_ENV), 0)
        again = exec_in(runner, f"rm /tmp/systemctl.log; {RUN} config", SHIM_ENV)
        assert_exit_code(again, 0)
        assert_output_contains(again.stdout, "OUTCOME_UNCHANGED")
        assert "restart kubelet" not in exec_in(runner, "cat /tmp/systemctl.log").stdout
    finally:
        runner.cleanup()


def test_kubelet_api_server_restored_on_failure(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {"kubelet-api-server": "https://bad.example.com:6443\n"}
    env = dict(SHIM_ENV, FAKE_KUBELET_BAD_SERVER="bad.example.com")
    try:
        result = run_seeded(
            runner, KUBELET_HOST, [RUN, "config"], configmaps=configmaps, env_vars=env, extra_files=SHIMS
        )
        assert_exit_code(result, 1)
        assert_output_contains(result.stdout, "OUTCOME_FAILED_RESTORED")
        assert runner.get_file_contents("/etc/kubernetes/kubelet.conf") == KUBELET_CONF
    finally:
        runner.cleanup()


def test_kubelet_api_server_not_restored(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    configmaps = {"kubelet-api-server": "https://api.cluster.example.com:6443\n"}
    env = dict(SHIM_ENV, FAKE_KUBELET_BROKEN="1")
    try:
        result = run_seeded(
            runner, KUBELET_HOST, [RUN, "config"], configmaps=configmaps, env_vars=env, extra_files=SHIMS
        )
        assert_exit_code(result, 2)
        assert_output_contains(result.stdout, "OUTCOME_FAILED_NOT_RESTORED")
    finally:
        runner.cleanup()


def test_kubelet_api_server_rejects_bad_endpoint(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    try:
        for server in ("http://10.0.0.1:6443", "https://10.0.0.1:443", "https://10.0.0.1:6443/path"):
            result = run_seeded(
                runner, KUBELET_HOST, [RUN, "config"],
                configmaps={"kubelet-api-server": server}, env_vars=SHIM_ENV, extra_files=SHIMS,
            )
            assert result.exit_code != 0, server
            assert_output_contains(result.stdout, "must have the form https://<host-or-ip>:6443")
            runner.cleanup()
    finally:
        runner.cleanup()


def test_node_status_metrics(base_image):
    runner = DockerTestRunner(package=PACKAGE, base_image=base_image)
    host = {
        "/var/lib/kubelet/pki/kubelet-client-current.pem": "FAKE-CERT notAfter=Jan  1 00:00:00 2030 GMT\n",
        "/var/lib/kubelet/pki/kubelet-server-current.pem": "garbage\n",
    }
    env = dict(SHIM_ENV, TEXTFILE_DIR="/tmp/textfile", FAKE_INACTIVE_UNITS="spire-agent")
    try:
        result = run_seeded(runner, host, [STATUS], env_vars=env, extra_files=SHIMS)
        assert_exit_code(result, 0)
        prom = runner.get_file_contents("/tmp/textfile/nvke_node_status.prom")

        assert 'nvke_node_certificate_expiry_timestamp_seconds{credential="kubelet-client"} 1893456000' in prom
        assert 'nvke_node_certificate_state{credential="kubelet-client",state="available"} 1' in prom
        assert 'nvke_node_certificate_state{credential="kubelet-serving",state="invalid"} 1' in prom
        assert 'credential="apiserver"' not in prom
        assert 'nvke_node_systemd_unit_active{unit="kubelet"} 1' in prom
        assert 'nvke_node_systemd_unit_active{unit="spire-agent"} 0' in prom
        assert 'control_plane="false"' in prom
        assert "nvke_node_boot_time_seconds " in prom

        cp = exec_in(
            runner,
            "mkdir -p /etc/kubernetes/manifests && touch /etc/kubernetes/manifests/kube-apiserver.yaml && "
            f"{STATUS} && cat /tmp/textfile/nvke_node_status.prom",
            env,
        )
        assert_exit_code(cp, 0)
        assert 'nvke_node_certificate_state{credential="apiserver",state="missing"} 1' in cp.stdout
        assert 'nvke_node_certificate_state{credential="super-admin",state="missing"} 1' in cp.stdout
    finally:
        runner.cleanup()
