# Loki

> **Namespace**  monitoring
> **Source**     Grafana Helm chart repo `https://grafana.github.io/helm-charts` (`kubernetes/apps/monitoring/loki/app/helmrepository.yaml`), chart `loki` (`kubernetes/apps/monitoring/loki/app/helmrelease.yaml`)
> **Hostname**   none — internal only, no HTTPRoute; reached at `loki.monitoring.svc.cluster.local:3100`

## What it does here
Cluster-wide log aggregator behind Grafana's Explore view and several custom dashboards — not a namespace-scoped or secondary store. It ingests from three independent shippers: Alloy (all pod logs cluster-wide, unfiltered by namespace, plus Kubernetes events), Fluent Bit (Talos kernel and service logs), and Falco Sidekick (Falco events). It runs `deploymentMode: SingleBinary` (`kubernetes/apps/monitoring/loki/app/helmrelease.yaml`) — no distributed read/write/ingester tier — with local filesystem storage on one NFS-backed PVC, sized for a homelab rather than a distributed production deployment.

Loki is now the cluster's **only** log store. It used to run alongside OpenSearch, with Fluent Bit dual-writing syslog, Suricata and Talos streams to both; OpenSearch was removed on 2026-09-20 (see `docs/apps/fluent-bit.md` for what moved where). Three writers remain: Alloy for all pod logs and Kubernetes events, Fluent Bit for Talos node logs, and Falco Sidekick for Falco events. OPNsense, Suricata, Proxmox and the Kubernetes API audit report to Wazuh instead (`docs/apps/wazuh.md`).

## Architecture at a glance
- **Depends on:** Flux Kustomization `kube-prometheus-stack` (namespace `monitoring`) via `dependsOn` (`kubernetes/apps/monitoring/loki/ks.yaml`); `zfs-nfs` StorageClass for its PVC.
- **Depended on by:** Grafana — Loki datasource plus the Talos log dashboard (`kubernetes/apps/monitoring/grafana/dashboards/cluster/talos.json`); Alloy, as its only log-write target; Fluent Bit, for the Talos node-log stream; Falco Sidekick, for security alerts — the `falco` Flux Kustomization itself `dependsOn` `loki` for this reason; Gatus, for a `/ready` health check; the ISMS collector, which runs one LogQL count per node and day.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/monitoring/loki/ks.yaml` | Flux Kustomization — `dependsOn kube-prometheus-stack`, targets `monitoring` namespace |
| `kubernetes/apps/monitoring/loki/app/helmrepository.yaml` | Grafana chart repo source |
| `kubernetes/apps/monitoring/loki/app/helmrelease.yaml` | Chart version, SingleBinary-mode values, 60m install/upgrade timeout |
| `kubernetes/apps/monitoring/loki/app/pv.yaml`, `pvc.yaml` | Static PV/PVC `storage-loki-0` for the data volume (see Storage) |
| `kubernetes/apps/monitoring/loki/app/ciliumnetworkpolicy.yaml` | Per-pod ingress/egress rules |
| `kubernetes/apps/monitoring/loki/app/kustomization.yaml` | Resource list |

## Secrets
None. There is no `externalsecret*.yaml` in `kubernetes/apps/monitoring/loki/app/` — `loki.auth_enabled: false` (`kubernetes/apps/monitoring/loki/app/helmrelease.yaml`) means no multi-tenant auth and nothing to credential.

## Routing & access
- No HTTPRoute — internal only, reached at `loki.monitoring.svc.cluster.local:3100`. `gateway.enabled: false`, i.e. no chart-provided reverse proxy in front of the single-binary pod either.
- No SSO — no user-facing surface of its own; queried through Grafana, which has its own Authentik OIDC integration.
- CiliumNetworkPolicy allows ingress to port 3100 only from: Gatus (health check), Alloy, Fluent Bit (namespace `monitoring`), Falco Sidekick (namespace `falco`), the ISMS collector (namespace `security`), Grafana, Prometheus (scraping, including the canary on 3500), the loki-canary component, and the kubelet (`fromEntities: host`, for readiness/liveness probes). Memberlist gossip (7946 TCP/UDP) is allowed between Loki pods, which is vestigial at `replication_factor: 1` but harmless.
- Egress is scoped to DNS, memberlist, the canary component, `kube-apiserver` (needed by the `loki-sc-rules` sidecar — see Known quirks), and `toEntities: world` on 443.

## Storage
- One 20Gi PVC, `storage-loki-0`, bound to the static PV `loki-storage` (`pv.yaml`, `pvc.yaml`; `Retain`, `mountPermissions: 2775`); `singleBinary.replicas: 1`. The PV exists because the `zfs-nfs` default mode `0755` made the kubelet walk the whole volume for `fsGroup` on every start (measured 37 minutes). Delete the PVC only together with `pv.yaml`: the StatefulSet would otherwise create an empty dynamic one. `enableStatefulSetAutoDeletePVC: false` keeps the claim on scale-down.
- `loki.storage.type: filesystem` — chunks and the TSDB index live on that one PVC. `replication_factor: 1` plus a single replica means no redundancy at the Loki layer itself.
- Retention: `limits_config.retention_period: 30d`, compactor `delete_request_store: filesystem` — old chunks age out on-disk rather than being pruned via any external store.
- Not covered by Velero: all three backup schedules use `includedNamespaces`, and `monitoring` is absent. A lost PVC means lost log history, bounded only by the 30d retention window already in place.

## Known quirks
- **`world:443` egress may be stale.** Commit `8ab3792` added `toEntities: world` egress specifically so "Loki can write/read chunks from S3 object store," and the CNP still labels it that way, but the current HelmRelease has `loki.storage.type: filesystem` with no S3 backend configured. Not verified whether the chart needs outbound HTTPS for something else (e.g. a version check) or whether this rule is simply left over from an earlier config — flagged, not resolved, here.
- **`kube-apiserver` egress must not be port-scoped.** Cilium's kube-proxy replacement DNATs ClusterIP:443 to the real apiserver port (6443) before policy enforcement, so a `toPorts`-scoped rule on 443 never matches. Fixed by dropping `toPorts` entirely on the `kube-apiserver` egress entity (commit `3cb5645`). Without this, the `loki-sc-rules` k8s-sidecar (watches ConfigMaps/Secrets for rule reloads) crash-loops — 1800+ restarts observed before the fix (commit `d4b2793`).
- **Memcached caches deliberately disabled.** `chunksCache`/`resultsCache` default to 8Gi memory requests upstream, which no node here can satisfy; both set `enabled: false` (commit `fa5b329`). Query performance is traded off against homelab memory limits.
- **All microservice-mode components are explicitly zeroed** (`backend`, `read`, `write`, `ingester`, `querier`, `queryFrontend`, `queryScheduler`, `distributor`, `compactor`, `indexGateway`, `bloomCompactor`, `bloomGateway`) because `deploymentMode: SingleBinary` requires it, not because they were disabled by choice — don't be surprised these show `replicas: 0`.
- **The canary runs although `monitoring.lokiCanary.enabled: false` is set.** Chart 7.0.0 moved the switch to the top-level `lokiCanary.enabled`, which defaults to true, so the canary is a DaemonSet on all nodes. The dead setting is left in `helmrelease.yaml` until it is decided whether the canary stays.

## Common operations
- Upgrade chart version: edit `spec.chart.spec.version` in `kubernetes/apps/monitoring/loki/app/helmrelease.yaml`, commit, push; Flux reconciles within the 1h `interval`, or force with `flux reconcile helmrelease loki -n monitoring`.
- Pause reconciliation: `flux suspend kustomization loki -n monitoring` / `flux suspend helmrelease loki -n monitoring`.
- Check ingestion health: Gatus polls `GET /ready` every 1m, and the Loki canary (see Known quirks) exposes metrics to Prometheus; no custom alert rule uses them.

## TODOs / unknowns
- Whether the `world:443` egress rule (added for "S3 object store") is still required now that storage is `filesystem`-backed — not verified either way.
- Decide whether the Loki canary stays (see Known quirks).
- No dedicated incident postmortem references Loki directly; the fluent-bit OOM incident (commit `d4b2793`) mentions a "loki CNP gap" fixed in the same commit, but has no standalone `docs/incidents/*.md` entry.
