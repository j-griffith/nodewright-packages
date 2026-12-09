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

# Installed by the nvke-manage NodeWright package and run by
# nvke-node-status.timer. Writes node health as Prometheus metrics for the
# node-exporter textfile collector, replacing the NVKE agent's read-only RPCs:
#   InspectKubernetesCertificates -> nvke_node_certificate_*
#   GetNodeBootInfo               -> nvke_node_boot_time_seconds, nvke_node_info
#   GetSpireAgentStatus (partial) -> nvke_node_systemd_unit_active{unit="spire-agent"}
# Only certificate expiry and metadata are read; no key material is emitted.
#
# Environment (from /etc/nvke/node-status.env):
#   TEXTFILE_DIR   default /var/lib/node_exporter/textfile_collector
#   CONTROL_PLANE  auto|true|false, default auto (kube-apiserver manifest present)
#   UNITS          space-separated systemd units, default "kubelet containerd spire-agent"

set -euo pipefail

TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}"
CONTROL_PLANE="${CONTROL_PLANE:-auto}"
UNITS="${UNITS:-kubelet containerd spire-agent}"
OUT="${TEXTFILE_DIR}/nvke_node_status.prom"

if [[ "${CONTROL_PLANE}" == "auto" ]]; then
    if [[ -f /etc/kubernetes/manifests/kube-apiserver.yaml ]]; then
        CONTROL_PLANE=true
    else
        CONTROL_PLANE=false
    fi
fi

declare -A CERT_PATHS=(
    [kubelet-client]=/var/lib/kubelet/pki/kubelet-client-current.pem
    [kubelet-serving]=/var/lib/kubelet/pki/kubelet-server-current.pem
    [apiserver]=/etc/kubernetes/pki/apiserver.crt
    [apiserver-kubelet-client]=/etc/kubernetes/pki/apiserver-kubelet-client.crt
    [front-proxy-client]=/etc/kubernetes/pki/front-proxy-client.crt
    [apiserver-etcd-client]=/etc/kubernetes/pki/apiserver-etcd-client.crt
    [etcd-server]=/etc/kubernetes/pki/etcd/server.crt
    [etcd-peer]=/etc/kubernetes/pki/etcd/peer.crt
    [etcd-healthcheck-client]=/etc/kubernetes/pki/etcd/healthcheck-client.crt
    [kubernetes-ca]=/etc/kubernetes/pki/ca.crt
    [front-proxy-ca]=/etc/kubernetes/pki/front-proxy-ca.crt
    [etcd-ca]=/etc/kubernetes/pki/etcd/ca.crt
)

# Same inventory as the agent's certificates.Names().
credentials() {
    echo kubelet-client kubelet-serving
    if [[ "${CONTROL_PLANE}" == "true" ]]; then
        echo apiserver apiserver-kubelet-client front-proxy-client apiserver-etcd-client \
            etcd-server etcd-peer etcd-healthcheck-client kubernetes-ca front-proxy-ca etcd-ca \
            admin super-admin controller-manager scheduler
    fi
}

# not_after <pem-file>: expiry of the first certificate, as Unix seconds.
not_after() {
    local end
    end="$(openssl x509 -noout -enddate -in "$1" 2>/dev/null)" || return 1
    date -d "${end#notAfter=}" +%s
}

# kubeconfig_cert <name> <tmpfile>: extracts the client certificate of
# /etc/kubernetes/<name>.conf into tmpfile.
kubeconfig_cert() {
    local conf="/etc/kubernetes/$1.conf" data ref
    [[ -f "${conf}" ]] || return 2
    data="$(sed -n 's/^[[:space:]]*client-certificate-data:[[:space:]]*//p' "${conf}" | head -n 1)"
    if [[ -n "${data}" ]]; then
        base64 -d <<< "${data}" > "$2" 2>/dev/null
        return
    fi
    ref="$(sed -n 's/^[[:space:]]*client-certificate:[[:space:]]*//p' "${conf}" | head -n 1)"
    # Like the agent, follow only the standard kubelet symlink.
    [[ "${ref}" == /var/lib/kubelet/pki/kubelet-client-current.pem && -f "${ref}" ]] || return 1
    cat "${ref}" > "$2"
}

# observe <name>: prints "<state> <not_after>".
observe() {
    local name="$1" path tmp rc=0 expiry
    if [[ -n "${CERT_PATHS[${name}]:-}" ]]; then
        path="${CERT_PATHS[${name}]}"
        [[ -e "${path}" ]] || { echo "missing 0"; return; }
        expiry="$(not_after "${path}")" || { echo "invalid 0"; return; }
    else
        tmp="$(mktemp)"
        kubeconfig_cert "${name}" "${tmp}" || rc=$?
        if (( rc == 2 )); then
            rm -f "${tmp}"
            echo "missing 0"
            return
        fi
        if (( rc != 0 )) || ! expiry="$(not_after "${tmp}")"; then
            rm -f "${tmp}"
            echo "invalid 0"
            return
        fi
        rm -f "${tmp}"
    fi
    echo "available ${expiry}"
}

render() {
    local name state expiry unit active s
    echo "# HELP nvke_node_certificate_expiry_timestamp_seconds NotAfter of a kubeadm-managed credential."
    echo "# TYPE nvke_node_certificate_expiry_timestamp_seconds gauge"
    echo "# HELP nvke_node_certificate_state State of a kubeadm-managed credential (1 for the current state)."
    echo "# TYPE nvke_node_certificate_state gauge"
    for name in $(credentials); do
        read -r state expiry < <(observe "${name}")
        if [[ "${state}" == "available" ]]; then
            echo "nvke_node_certificate_expiry_timestamp_seconds{credential=\"${name}\"} ${expiry}"
        fi
        for s in available missing invalid; do
            echo "nvke_node_certificate_state{credential=\"${name}\",state=\"${s}\"} $([[ "${s}" == "${state}" ]] && echo 1 || echo 0)"
        done
    done

    echo "# HELP nvke_node_systemd_unit_active Whether a node service is active."
    echo "# TYPE nvke_node_systemd_unit_active gauge"
    for unit in ${UNITS}; do
        active=0
        if systemctl is-active --quiet "${unit}" 2>/dev/null; then
            active=1
        fi
        echo "nvke_node_systemd_unit_active{unit=\"${unit}\"} ${active}"
    done

    echo "# HELP nvke_node_boot_time_seconds Unix time the current boot began."
    echo "# TYPE nvke_node_boot_time_seconds gauge"
    echo "nvke_node_boot_time_seconds $(awk '/^btime /{print $2}' /proc/stat)"
    echo "# HELP nvke_node_info Node identity; always 1."
    echo "# TYPE nvke_node_info gauge"
    echo "nvke_node_info{boot_id=\"$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)\",kernel=\"$(uname -r)\",control_plane=\"${CONTROL_PLANE}\"} 1"
    echo "# HELP nvke_node_status_last_run_timestamp_seconds Unix time this report was written."
    echo "# TYPE nvke_node_status_last_run_timestamp_seconds gauge"
    echo "nvke_node_status_last_run_timestamp_seconds $(date +%s)"
}

mkdir -p "${TEXTFILE_DIR}"
tmp="$(mktemp "${OUT}.XXXXXX")"
trap 'rm -f "${tmp}"' EXIT
render > "${tmp}"
chmod 0644 "${tmp}"
mv -f "${tmp}" "${OUT}"
