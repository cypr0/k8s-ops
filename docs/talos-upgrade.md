# Upgrading Talos and Kubernetes

`talos/upgrade.sh` upgrades the cluster node by node to the versions in `talos/topf.yaml` and checks the cluster before the start and after every node. It stops at the first problem. It runs on the admin machine, not in the cluster, because it reboots every node.

## How to

1. Merge Renovate's PRs for `talosVersion` / `kubernetesVersion` and pull `main`. Merging alone upgrades nothing. Do not run `just talos apply-node` between the merge and the upgrade: the config names the new Kubernetes images, so applying it upgrades that node without the checks below.
2. `just talos upgrade-check`: health, backups, and what would be done. Changes nothing.
3. `just talos upgrade-all`: Talos on all nodes, then Kubernetes. Or one of them: `just talos upgrade-talos`, `just talos upgrade-k8s`.

It asks once before it starts (`--yes` skips the question). After an interruption, run the same command again: nodes already on the target version are skipped.

## What it does

| Step | Detail |
| --- | --- |
| Before the start | All nodes ready and not cordoned, etcd complete with one leader and no alarm, all DaemonSets and Postgres instances ready, last Velero and Postgres backup not older than 26 hours, no skipped minor version, no downgrade |
| Snapshot | etcd to `talos/clusterconfig/etcd-<date>.db` (ignored by Git, contains the whole cluster state; delete old ones by hand) |
| Order | Control plane first, the etcd leader last, then the workers |
| Each node | Cordon, move pods whose disruption budget blocks the drain, drain, upgrade with the installer image for the schematic in `topf.yaml`, reboot, check the version, uncordon, wait until the cluster is healthy three times in a row |
| Kubernetes | `talosctl upgrade-k8s` as a dry run, then for real, then the versions of the control plane and all kubelets |

Pods that were already broken before the start are listed and ignored.

Budgets that allow no disruption: the Postgres primary (CloudNativePG moves it as soon as its node is cordoned) and Kyverno's admission controller, a single replica (the script restarts its Deployment, so the new pod starts on another node first).

## If it stops

The message names the node and the reason; all remaining nodes are untouched.

- **Node does not boot the new version:** Talos goes back to the previous one by itself. By hand: `talosctl -e <ip> -n <ip> rollback`.
- **Workloads do not recover:** `kubectl get pods -A -o wide | grep <node>`, fix the cause, run the command again.
- **Node still cordoned:** `kubectl uncordon <node>`.
- **Next minor version of Talos and Kubernetes:** Talos first, `upgrade-all` does it in that order. One minor version at a time.

Limits (seconds) can be raised through the environment: `NODE_TIMEOUT` (900), `DRAIN_TIMEOUT` (600), `MOVE_TIMEOUT` (300).
