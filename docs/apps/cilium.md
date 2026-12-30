# Cilium

> **Namespace**  kube-system
> **Source**     `cilium` OCIRepository, chart `cilium`, `oci://quay.io/cilium/charts/cilium` (`kubernetes/apps/kube-system/cilium/app/ocirepository.yaml`), referenced by the HelmRelease via `chartRef` (`kubernetes/apps/kube-system/cilium/app/helmrelease.yaml`)
> **Hostname**   none — this is the cluster's CNI, not an exposed service

## What it does here
The cluster's only CNI, replacing kube-proxy entirely (`kubeProxyReplacement: true`, and Talos's own `proxy.disabled: true` in `talos/patches/control-plane/10-cluster.yaml.tpl`) and running with the `KubeFlannelCNIConfig` document deleted in the same file so Cilium — not a Talos built-in — owns the dataplane. Runs in native routing mode with per-node pod CIDRs (`routingMode: native`, `autoDirectNodeRoutes: true`, `ipv4NativeRoutingCIDR: "10.42.0.0/16"`), reaches the apiserver at runtime via Talos KubePrism (`k8sServiceHost: 127.0.0.1`, `k8sServicePort: 7445`) rather than a direct control-plane IP, and additionally hands out LoadBalancer IPs for internal Services via its own IPAM/L2-announcement (`kubernetes/apps/kube-system/cilium/app/networks.yaml`) — all from `kubernetes/apps/kube-system/cilium/app/helmrelease.yaml`.

## Architecture at a glance
- **Depends on:** nothing in-cluster — it bootstraps before any other workload. At runtime it depends on Talos KubePrism (`127.0.0.1:7445`) to reach `kube-apiserver`, per `k8sServiceHost`/`k8sServicePort` in `kubernetes/apps/kube-system/cilium/app/helmrelease.yaml`.
- **Depended on by:** every pod and Service in the cluster — it is both the CNI and the kube-proxy replacement, and every `CiliumNetworkPolicy` in the repo is enforced by its eBPF datapath. Concretely also: `envoy-gateway` and `k8s-gateway` request their LoadBalancer IPs from the `CiliumLoadBalancerIPPool` defined here (`kubernetes/apps/kube-system/cilium/app/networks.yaml`), e.g. via `lbipam.cilium.io/ips` annotations in `kubernetes/apps/network/envoy-gateway/app/envoy.yaml`.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/kube-system/cilium/app/helmrelease.yaml` | All chart values: kube-proxy replacement, routing mode, resources, Hubble, security context capabilities |
| `kubernetes/apps/kube-system/cilium/app/ocirepository.yaml` | Chart source/version pin |
| `kubernetes/apps/kube-system/cilium/app/networks.yaml` | `CiliumLoadBalancerIPPool` + `CiliumL2AnnouncementPolicy` for internal LB IPs |
| `kubernetes/apps/kube-system/cilium/app/ciliumnetworkpolicy.yaml` | Self-protection policy for `hubble-relay` only (agent itself is deliberately unrestricted, see below) |
| `kubernetes/apps/kube-system/cilium/app/kustomization.yaml` | Wires the above into the Flux Kustomization |
| `kubernetes/apps/kube-system/cilium/ks.yaml` | Flux `Kustomization`, targets `kube-system`, `prune: true` |

## Secrets
None. No `ExternalSecret` exists under `kubernetes/apps/kube-system/cilium/app/` (confirmed by directory listing).

## Routing & access
- Not exposed via Gateway/HTTPRoute — this app *is* the network layer everything else routes through.
- **Hubble**: enabled with relay (`hubble.relay.enabled: true`) but UI disabled (`hubble.ui.enabled: false`); flow metrics (`dns`, `drop`, `policy`, `tcp`, `flow`, `port-distribution`, `icmp`, `httpV2`) are scraped by Prometheus (`hubble.metrics.serviceMonitor.enabled: true`) — `kubernetes/apps/kube-system/cilium/app/helmrelease.yaml`.
- **`hubble-relay` CiliumNetworkPolicy** (`kubernetes/apps/kube-system/cilium/app/ciliumnetworkpolicy.yaml`): ingress allowed from `cluster` entities on TCP/4245 (CLI/UI queries), from `host` entity on TCP/4245 (kubelet probes, since those originate from the host network and aren't covered by the `cluster` entity), and from `monitoring` namespace's Prometheus on TCP/9966; egress restricted to `kube-dns` (UDP/TCP 53) and `cluster` entities on TCP/4244 (collecting flows from every node's `hubble-peer`). The comment at the top of the file is explicit that **cilium-agent itself is not policy-restricted** — restricting the eBPF dataplane that enforces policies risks deadlocking the cluster's own connectivity.
- **LoadBalancer IPs**: `CiliumLoadBalancerIPPool` (`kubernetes/apps/kube-system/cilium/app/networks.yaml`) allocates from a private RFC1918 range (`allowFirstLastIPs: "No"`), announced via a `CiliumL2AnnouncementPolicy` selecting Linux nodes, **excluding control-plane nodes** (added in commit `c936e21` — see Known quirks). `l2announcements.enabled: true` and `loadBalancer.mode: "snat"` / `algorithm: maglev` in `helmrelease.yaml` back this.

## Storage
None — no PVCs.

## Conventions for network policies

- **Internet means internet.** Use `toCIDRSet` with `0.0.0.0/0` and `except` for the three RFC 1918 ranges. The entity `world` also covers the home and server LAN. App docs that say "`world` on 443" mean this rule. LoadBalancer IPs of the cluster are not affected: Cilium translates them to the pod before it checks the policy.
- **LAN targets are listed one by one** as `toCIDR` with a `/32`. The ISMS keeps the list of policies that may do so (`net_lan_egress_policies`).
- **Every pod has rules for both directions.** To allow nothing, write one empty rule (`ingress: [{}]`). An empty list (`ingress: []`) is ignored by Cilium and leaves that direction open.

## Encryption between nodes

`encryption.type: wireguard` (`kubernetes/apps/kube-system/cilium/app/helmrelease.yaml`) encrypts pod traffic that leaves a node. Each agent creates its own key (again after a reboot) and publishes the public part on its `CiliumNode`; there is no secret to manage.

- **Not encrypted:** traffic within a node, and traffic from or to node addresses and host-network pods. Kubernetes API, kubelet, etcd and Talos API use TLS of their own; metrics of host services and NFS do not.
- **Port:** UDP 51871 between all nodes, see `docs/talos-firewall.md`. If it is blocked, pod traffic between nodes is lost, it does not fall back to plain text.
- **MTU:** the default route in pods drops from 1500 to 1405. Cilium changes this in running pods too, no restart needed.
- **Cost:** about 0.6 Gbit/s per connection between two workers instead of 3 to 8 (2026-12-30, idle host). WireGuard sends every packet on its own, the plain path hands large bundles to the virtual network card. The busiest pod needed 0.1 Gbit/s in the ten days before. Images and NFS do not take this path.
- **While agents restart**, nodes with and without encryption talk in plain text to each other. Short interruptions are possible until both sides know the new key.
- **Check:** `cilium-dbg status | grep Encryption` in an agent must show 6 peers (number of nodes minus one).
- **Turn off:** set `encryption.enabled: false`; the agents restart one after the other.

## Known quirks
- **Control-plane nodes could win a Service's L2-announcement lease despite never being able to host its backend pod.** Fixed in commit `c936e21` (2026-08-30): the `CiliumL2AnnouncementPolicy`'s `nodeSelector` (`kubernetes/apps/kube-system/cilium/app/networks.yaml`) only filtered by `kubernetes.io/os`, not against the `NoSchedule` taint on control-plane nodes. A control-plane node holding the lease answers ARP for the Service's IP but has no local endpoint for an `externalTrafficPolicy: Local` Service, silently blackholing all traffic to it — confirmed live via `mail/mailu`'s `mailu-front-webmail-lan` Service (lease on `k8s-cp-0`, backend pod on `k8s-wrk-1`). Cluster-wide bug affecting any Service using this policy, not Mailu-specific.
- **cilium-agent ran with zero resource accounting until 2026-08-16.** `kubernetes/apps/kube-system/cilium/app/helmrelease.yaml` documents that no `resources` block existed for the agent DaemonSet before commit `7334b47` (`fix(cilium): add missing resource requests for the agent DaemonSet`), despite live usage of ~90m CPU / ~215Mi memory per node — a contributor to the control-plane memory-overcommit investigated the same day (see auto-memory `project_talos_1138_network_flapping`, not independently re-verified in this pass). The agent requests `cpu: 100m` / `memory: 256Mi` and, since 2026-10-26, has a `memory: 768Mi` limit (no CPU limit) to bound a runaway agent on a single physical host; the operator has its own requests and a `256Mi` memory limit.
- **`bpf.hostLegacyRouting: true`** is a workaround for a specific Talos incompatibility, linked in-file to `siderolabs/talos#10002`.
- **`socketLB.hostNamespaceOnly: true`** (since 2026-10-17): pods use the per-packet LB at the veth instead of in-pod socket-LB. In-pod socket-LB pins a connected UDP socket to the backend chosen at `connect()`, so backend rollouts stranded long-lived UDP clients (rspamd DNS, fluent-bit syslog to Wazuh) until they were restarted. It had been `false` since 2026-06-20 because of a pod -> `envoy-internal` -> authentik hairpin failure; that path was re-tested with a canary node before switching back — full history in the comment in `helmrelease.yaml`.
- **`loadBalancer.mode` was changed from Cilium's DSR default to `snat`** for Proxmox compatibility (commit `e014ce7`, `fix(cilium): change LB mode from DSR to SNAT for Proxmox compatibility`) — the commit message is the only record of the underlying Proxmox-specific reason; not re-derived from a live repro in this pass.
- **`cni.exclusive: false`** is commented in-file as "required for pairing with Multus CNI", but no Multus deployment exists anywhere in this repo (grep-confirmed). Likely inherited from an upstream cluster template rather than describing something actually running here — flagged in TODOs below rather than assumed either way.
- **Cilium's own Envoy and Gateway API integration are both off** (`envoy.enabled: false`, `gatewayAPI.enabled: false`) — the cluster's Gateway API implementation lives in the separate `envoy-gateway` app, not in this chart.
- **A previously-suspected single-apiserver-backend fragility does not currently reproduce.** Auto-memory `project_cilium_apiserver_single_backend` (session memory, not a repo file) recorded that in July 2026 Cilium's eBPF service map for `kubernetes.default` only ever showed one of three control-plane nodes as a backend; re-checked live on 2026-08-16 across 5 of 8 agents via `cilium-dbg service list`, all three backends were present. That same memory also established, from the Cilium 1.20.0 chart's own `daemonset.yaml` template, that `k8s.apiServerURLs` (a previously-proposed fix, never applied here) only wires into the agent's bootstrap flag and would not have addressed the original runtime symptom, which depends on `k8sServiceHost`/`k8sServicePort` (i.e. Talos KubePrism) instead. Nothing in this app's own files currently reflects or requires a fix for this — noted here only because it's the app's most notable recent operational history. If a similar symptom (or a downstream one, e.g. crash-looping pods with apiserver connectivity errors) reappears, re-verify with `cilium-dbg service list` across several nodes before assuming a Cilium regression.

## Common operations
- Upgrade chart version: bump `ref.tag` in `kubernetes/apps/kube-system/cilium/app/ocirepository.yaml`, commit, push; Flux reconciles within the OCIRepository's 15m interval or the HelmRelease's 1h interval, or force with `flux reconcile helmrelease cilium -n kube-system`.
- Any values change under `spec.values` in `helmrelease.yaml` triggers a full agent rollout by design: `rollOutCiliumPods: true` (agent) and `operator.rollOutPods: true` (operator).
- Pause reconciliation: `flux suspend kustomization cilium -n flux-system` / `flux suspend helmrelease cilium -n kube-system`.
- Inspect live agent state (debugging only, not part of normal ops): `kubectl exec -n kube-system <cilium-pod> -c cilium-agent -- cilium-dbg service list` to check apiserver backend count; `hubble observe` (via the relay) for live flow data.

## TODOs / unknowns
- Whether `cni.exclusive: false`'s Multus-pairing comment reflects real future intent or is stale boilerplate from an upstream template — no Multus deployment exists in this repo today, so the setting currently has no effect either way.
- Whether the CP memory-overcommit contribution attributed to cilium-agent's previously-missing resource requests (see Known quirks) has measurably improved post-`7334b47` — not re-measured in this pass, and no cross-link exists yet to a control-plane-memory incident doc if one gets written.
- The Proxmox-specific reason behind the DSR→SNAT loadBalancer.mode change (commit `e014ce7`) is not documented beyond the commit message itself.

---
_Cite every non-obvious claim with a repo-root-relative file path (e.g. `kubernetes/apps/security/authentik/app/helmrelease.yaml`), not a bare filename — this doc lives under `docs/apps/`, so relative paths must resolve from there._
