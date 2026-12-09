# nvke-setup

Post-join node baseline for NVKE clusters. It takes over the host
configuration that the NVKE node agent used to do over gRPC, so that cluster
creation (`kubeadm init` and `join`) can move to a Cluster API provider and
day-1 node setup can move to NodeWright.

> **Status: proof of concept.** Only the RPCs listed below are covered, and the
> package has not yet been run on a real node.

## What it replaces

| NVKE agent RPC | nvke-setup step | Configmap key |
| --- | --- | --- |
| `ConfigureAptRepo` / `RemoveAptRepo` | `apt_repo` | `apt-repo.env`, `apt-repo-signing-key.asc` |
| `InstallPackages` | `packages` | `packages.txt` |
| `ReconfigureSpireAgent` | `spire_agent` | `spire-agent.env` |
| `GetSpireAgentStatus` (partial) | `spire_agent` post-interrupt-check | `spire-agent.env` |
| (no RPC; done by the agent or by cloud-init) | `kernel_modules`, `sysctl` | `kernel-modules.conf`, `sysctl.conf` |

Every step is driven by its own configmap key and does nothing when the key is
absent. All steps run on every `config` pass, in the order shown above, so the
node converges on whatever the configmap currently says.

## What it cannot do

NodeWright runs on nodes that have already joined the cluster. Anything kubeadm
needs before `join` (container runtime, kubelet and kubeadm binaries, the
`overlay` and `br_netfilter` modules for preflight, the initial SPIRE join
token) has to come from the OS image or from the CAPI bootstrap data. This
package re-asserts those settings and owns them afterwards. Use NodeWright's
`runtimeRequired` taint if workloads must not schedule until it has finished.

## Lifecycle

| Stage | Behavior |
| --- | --- |
| `config` | Runs every step's apply. |
| `config-check` | Verifies every step's on-disk state and, outside tests, its live state (modules loaded, sysctl values, packages installed). |
| `post-interrupt-check` | When `spire-agent.env` is set, waits for `spire-agent` to be active, started after `agent.conf` was last written, and passing `spire-agent healthcheck`. |
| `uninstall` | Removes the apt source, keyring and pin, and the module and sysctl drop-ins. It leaves installed packages and the SPIRE server address alone. |

The package restarts nothing itself. Give `spire-agent.env` a `service`
config interrupt (below) so `spire-agent` restarts only when its settings
change.

## Configmap keys

### `apt-repo.env` and `apt-repo-signing-key.asc`

```bash
REPO_NAME=nvke                         # apt Origin; used for the pin
KEYRING_NAME=nvke-apt                  # -> /etc/apt/keyrings/nvke-apt.gpg
DEB_URI=https://apt.example.com/nvke
SUITE=noble
COMPONENTS=main                        # optional, default main
REPO_PRIORITY=900                      # optional; 0 (default) writes no pin
SOURCES_LIST_BASENAME=nvke-apt.list    # optional
```

The signing key is a public key: ASCII-armored keys are dearmored with `gpg`,
binary keyrings are copied as-is. The file layout matches the agent's
`ConfigureAptRepo`, so nodes already configured by the agent converge without
duplicate sources.

### `packages.txt`

One apt spec per line (`name` or `name=version`), installed with
`apt-get install -y --no-install-recommends`.

### `kernel-modules.conf`

One module per line, optionally followed by modprobe options. Modules are
loaded immediately and listed in `/etc/modules-load.d/nvke-setup.conf`.
Options go to `/etc/modprobe.d/nvke-setup.conf`.

### `sysctl.conf`

Standard `key = value` lines, written to `/etc/sysctl.d/90-nvke-setup.conf`
and applied with `sysctl -p`. Use this for the NVKE network baseline. General
host tuning still belongs in the `tuning` package.

### `spire-agent.env`

```bash
SPIRE_SERVER_ADDRESS=spire.example.com
SPIRE_SERVER_PORT=8081
SPIRE_WAIT_SECONDS=180                         # optional
SPIRE_AGENT_SOCKET=/tmp/spire-agent/public/api.sock  # optional
```

This rewrites `server_address` and `server_port` in
`/etc/spire-agent/agent.conf` and in `/etc/nke/spire.env`. The boot-time
`nvke-spire-configure` unit re-renders `agent.conf` from `spire.env`, so
updating both is what makes the change survive a reboot. The previous files
are kept as `.bak` with their mode and owner. `spire.env` can hold a join
token, so its contents are never logged.

## Example

```yaml
apiVersion: skyhook.nvidia.com/v1alpha1
kind: Skyhook
metadata:
  name: nvke-setup
spec:
  runtimeRequired: true
  nodeSelectors:
    matchLabels:
      nvke.nvidia.com/managed: "true"
  packages:
    nvke-setup:
      version: 0.1.0
      image: ghcr.io/nvidia/nodewright-packages/nvke-setup
      configInterrupts:
        spire-agent.env:
          type: service
          services: [spire-agent]
      configMap:
        kernel-modules.conf: |-
          overlay
          br_netfilter
        sysctl.conf: |-
          net.ipv4.ip_forward = 1
          net.bridge.bridge-nf-call-iptables = 1
          net.bridge.bridge-nf-call-ip6tables = 1
        spire-agent.env: |-
          SPIRE_SERVER_ADDRESS=spire.example.com
          SPIRE_SERVER_PORT=8081
```

## Testing

```bash
make validate-standalone PACKAGE=nvke-setup
make test-package PACKAGE=nvke-setup
```

The container tests set `SKIP_SYSTEM_OPERATIONS`, so they cover the files
written and the input validation, but not `apt-get`, `modprobe`, `sysctl -p` or
the SPIRE restart.
