# nvke-manage

Day-2 management and monitoring for NVKE cluster nodes. It replaces the parts
of the NVKE node agent that change a running node or report on it.

> **Status: proof of concept.** Only the RPCs listed below are covered, and the
> package has not yet been run on a real node.

## What it replaces

| NVKE agent RPC | nvke-manage piece |
| --- | --- |
| `ReconfigureKubeletAPIServer` | `kubelet-api-server` configmap key, `config` stage |
| `InspectKubernetesCertificates` | `nvke_node_certificate_*` metrics |
| `GetNodeBootInfo` | `nvke_node_boot_time_seconds`, `nvke_node_info{boot_id}` |
| `GetSpireAgentStatus` (unit state only) | `nvke_node_systemd_unit_active{unit="spire-agent"}` |

## Monitoring model

NodeWright runs lifecycle scripts once per change. It is not a long-running
agent, so status that the controller used to poll over gRPC is published
instead. `apply` installs `nvke-node-status.timer`, which runs every 60 seconds
and writes Prometheus metrics to
`/var/lib/node_exporter/textfile_collector/nvke_node_status.prom` for the
node-exporter textfile collector:

```text
nvke_node_certificate_expiry_timestamp_seconds{credential="kubelet-client"} 1893456000
nvke_node_certificate_state{credential="kubelet-serving",state="available"} 1
nvke_node_systemd_unit_active{unit="kubelet"} 1
nvke_node_boot_time_seconds 1765290000
nvke_node_info{boot_id="...",kernel="6.8.0-48-generic",control_plane="false"} 1
nvke_node_status_last_run_timestamp_seconds 1765293600
```

The credential inventory matches the agent's: kubelet client and serving
certificates on every node, plus the kubeadm PKI and kubeconfig client
certificates on control-plane nodes (detected from the `kube-apiserver` static
pod manifest). Only expiry is read; no certificate or key material is emitted.

## Lifecycle

| Stage | Behavior |
| --- | --- |
| `apply`, `upgrade` | Install the status script and its systemd units, then enable the timer. |
| `config` | Render `node-status.env` and reconfigure the kubelet API server when `kubelet-api-server` is set. |
| `uninstall` | Disable the timer and remove its files and metrics. |

### `kubelet-api-server`

A single line of the form `https://<host-or-ip>:6443`, the same contract as the
RPC. When it differs from `/etc/kubernetes/kubelet.conf`, the step rewrites the
file atomically, restarts kubelet, and checks it is active. If kubelet does not
come back, it restores the original file and restarts kubelet again. The step
logs the RPC's outcome names and exits with:

| Exit | Outcome |
| --- | --- |
| 0 | `OUTCOME_APPLIED` or `OUTCOME_UNCHANGED` |
| 1 | `OUTCOME_FAILED_RESTORED` |
| 2 | `OUTCOME_FAILED_NOT_RESTORED`; needs an operator |

Unlike the RPC, an unchanged endpoint does not restart kubelet.

### `node-status.env`

All keys are optional:

```bash
INTERVAL_SECONDS=60
TEXTFILE_DIR=/var/lib/node_exporter/textfile_collector
CONTROL_PLANE=auto        # auto, true or false
UNITS=kubelet containerd spire-agent
```

## Example

```yaml
apiVersion: skyhook.nvidia.com/v1alpha1
kind: Skyhook
metadata:
  name: nvke-manage
spec:
  nodeSelectors:
    matchLabels:
      nvke.nvidia.com/managed: "true"
  packages:
    nvke-manage:
      version: 0.1.0
      image: ghcr.io/nvidia/nodewright-packages/nvke-manage
      configMap:
        node-status.env: |-
          INTERVAL_SECONDS=60
        kubelet-api-server: |-
          https://api.cluster.example.com:6443
```

## Testing

```bash
make validate-standalone PACKAGE=nvke-manage
make test-package PACKAGE=nvke-manage
```

The container tests replace `systemctl` and `openssl` with shims, so the
restart, restore, and certificate-parsing paths run without systemd or real
certificates.
