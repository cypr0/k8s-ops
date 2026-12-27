# Fluent Bit

> **Namespace**  monitoring
> **Source**     `fluent` Helm repo (https://fluent.github.io/helm-charts), chart `fluent-bit`
> **Hostname**   none (no HTTPRoute; reachable in-cluster and via a LoadBalancer VIP for Talos node logs)

## What it does here
A DaemonSet on every node (control-plane included) with two jobs: receive Talos's own kernel and service logs and forward them to Loki, and filter the Kubernetes API audit log into Wazuh (see the last section). Talos ships these as raw JSON-lines over plain TCP — not syslog framing — which is the whole reason Fluent Bit is still in this cluster. Alloy already collects every pod log, but its `loki.source.syslog` expects RFC5424 and Talos offers no syslog format at all, so nothing else here can accept that stream. Talos requires the logs to go *somewhere* (CIS Talos 6.1.1/6.2.1); this is the somewhere.

It used to do considerably more — syslog ingestion from Proxmox and OPNsense, a container-log tail for four app namespaces, and a fan-out to both OpenSearch and Loki. All of that is gone (see **History** below). All config lives inline in the HelmRelease's `values.config` block — `kubernetes/apps/monitoring/fluent-bit/app/helmrelease.yaml` — there is no separate ConfigMap to look up.

## Architecture at a glance
- **Depends on:** nothing, deliberately. `kubernetes/apps/monitoring/fluent-bit/ks.yaml` carries no `dependsOn`: the sinks are Loki in this same namespace (Fluent Bit buffers and retries if it is not up yet) and the Wazuh manager's syslog listener over UDP.
- **Depended on by:** the Talos nodes themselves, via `machine.logging.destinations` pointing at `tcp://192.168.10.110:5170` (`talos/patches/global/machine-logging.yaml`, and per-node in `talos/talconfig.yaml`). In-cluster, `kube-prometheus-stack`'s Prometheus scrapes its metrics endpoint (port 2020), and Loki's CiliumNetworkPolicy allow-lists ingress from it. The ISMS collector reads its delivery metrics from Prometheus. Nothing reads *from* Fluent Bit directly — it is a pure forwarder.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/monitoring/fluent-bit/app/helmrelease.yaml` | Chart version; the INPUTs, FILTERs, OUTPUTs and the `kube_audit.lua` filter script, all inline |
| `kubernetes/apps/monitoring/fluent-bit/app/helmrepository.yaml` | Points at the `fluent` Helm repo |
| `kubernetes/apps/monitoring/fluent-bit/app/service-syslog.yaml` | `LoadBalancer` Service on VIP 192.168.10.110, port 5170/TCP only |
| `kubernetes/apps/monitoring/fluent-bit/app/ciliumnetworkpolicy.yaml` | Ingress from `remote-node`/`host` on 5170 and Prometheus on 2020; egress to DNS, Loki and Wazuh syslog |
| `kubernetes/apps/monitoring/fluent-bit/ks.yaml` | Flux Kustomization, no `dependsOn` |

## Secrets
None. The `fluent-bit-opensearch` ExternalSecret that once injected `${OPENSEARCH_PASSWORD}` into the OUTPUT blocks was removed along with those blocks.

## Routing & access
- No HTTPRoute/Gateway — Fluent Bit is not web-exposed. External reachability is via the `syslog-ingress` `LoadBalancer` Service (`kubernetes/apps/monitoring/fluent-bit/app/service-syslog.yaml`) on VIP **192.168.10.110:5170/TCP**.
  - The Service keeps its name and VIP even though only one port is left, because every node's machine config points at that address; changing it means a config patch plus a rolling reboot of the whole cluster.
  - Ports 514/UDP+TCP are gone. Proxmox and OPNsense (including its Suricata IDS) now report to the Wazuh manager on 192.168.10.111 instead, where events are decoded into alerts rather than stored as raw lines — see `docs/apps/wazuh.md`.
- No OIDC/SSO — this is an infrastructure DaemonSet, not a user-facing app.
- `CiliumNetworkPolicy` `fluent-bit`:
  - Ingress: `fromEntities: [remote-node, host]` on 5170/TCP — Talos log traffic originates from the node's own host network stack before CNI is up, so Cilium classifies it as host/remote-node rather than world; Prometheus (namespace `monitoring`) on 2020 for the metrics scrape.
  - Egress: DNS to `kube-system`/`kube-dns`; Loki (3100) to pods in `monitoring` labeled `app.kubernetes.io/name: loki`; 514/UDP to `wazuh-manager` in namespace `wazuh`.

## Storage
No PVC. Runs as a DaemonSet with the chart's default hostPath log mounts; the audit tail reads `/var/log/audit/kube/` through them and keeps its offset in `/var/log/flb-kube-audit.db` on the host. Stateless from a backup standpoint — nothing in `kubernetes/apps/velero/` references it.

## Known quirks
- **Talos is by far the loudest log source in the cluster** — roughly 175 records/second sustained, measured via `fluentbit_input_records_total`. That is more than every pod in the cluster combined. Worth revisiting what Talos is actually emitting before adding retention anywhere downstream.
- **`runAsNonRoot: false` is still set.** The comment in `helmrelease.yaml` justifying it predates the audit tail; whether reading the audit log needs root has not been verified, so tighten it only with a test.
- **A UDP output can go dead silently** when the Wazuh manager pod is replaced (2026-10-11 to 10-17). The `FluentBitOutputStalled` alert (`kubernetes/apps/monitoring/kube-prometheus-stack/app/prometheusrule.yaml`) watches for it; restart the DaemonSet.
- **`extraPorts` needs an explicit `port`:** the chart's Service template fails Helm validation ("port: Invalid value: 0") if `extraPorts` entries omit `port` — fixed in `fa511c2`, documented inline just above the `extraPorts` block.
- **No explicit `chart.spec.sourceRef.namespace`, on purpose.** Spelling it out silently stops Renovate from detecting the chart for updates — the same trap that hid version bumps for authentik, falco and kubescape (see the note in the HelmRelease).
- **Custom `cri` parser was a footgun** (historical, no longer applicable): an earlier commit defined a custom `cri` parser that collided with Fluent Bit's built-in one, silently making it skip the rest of `custom_parsers.conf` so that later parsers like `talos_audit_type` never registered and the pod crashed. Fixed in `5b696a4`. Only `talos_audit_type` remains defined as a custom parser today, so the collision surface is gone — but reintroducing a container-log tail would bring it back.

## History
Fluent Bit was reduced to its current shape in the observability slim-down of 2026-09-20:

| Stream | Was | Now |
| --- | --- | --- |
| syslog :5514 from Proxmox | → OpenSearch + Loki | Wazuh agent on the host |
| syslog :5514 from OPNsense + Suricata | → OpenSearch + Loki | `os-wazuh-agent` plugin on the firewall |
| `kube.app` tail (4 namespaces) | → OpenSearch | Alloy, cluster-wide, no glob to maintain |
| `talos.log` :5170 | → OpenSearch + Loki | → Loki only |

That retired four custom parsers, eight filters, six of seven outputs, the OpenSearch credential, and eventually the `logging` namespace itself.

## TODOs / unknowns
- Exact chart-default volume mounts (hostPath paths for `/var/log`, `/var/lib/docker/containers`) were not verified against the chart's own `values.yaml` for the current version — no vendored copy exists in this repo.
- Whether Alloy could take over the Talos TCP listener is untested — it would remove the last reason to run Fluent Bit at all.

---
_Cite every non-obvious claim with a repo-root-relative file path (e.g. `kubernetes/apps/security/authentik/app/helmrelease.yaml`), not a bare filename — this doc lives under `docs/apps/`, so relative paths must resolve from there._

## Kubernetes API audit → Wazuh (since 2026-09-27)

A second pipeline tails `/var/log/audit/kube/kube-apiserver.log` (control-plane
nodes only; the file does not exist on workers), filters it with
`kube_audit.lua` down to security-relevant events and sends those to the Wazuh
manager as BSD syslog (`wazuh-syslog.wazuh.svc`, 514/UDP). Nothing from this
pipeline goes to Loki. Offsets are kept in `/var/log/flb-kube-audit.db` on the
host. Rules and levels: `docs/apps/wazuh.md`, "Kubernetes API audit".
