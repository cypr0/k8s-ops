# Reloader

> **Namespace**  kube-system
> **Source**     `oci://ghcr.io/stakater/charts/reloader`, chart `reloader` (`kubernetes/apps/kube-system/reloader/app/ocirepository.yaml`, `helmrelease.yaml`)
> **Hostname**   none — cluster-internal controller, no HTTPRoute

## What it does here
Watches ConfigMaps/Secrets cluster-wide and triggers rolling restarts of any Deployment/DaemonSet/StatefulSet that opts in via `secret.reloader.stakater.com/reload` or `reloader.stakater.com/auto` annotations. Its main job in this cluster is closing the loop after an ExternalSecret refresh from 1Password: without it, apps like authentik would keep running on stale OIDC client secrets after a rotation until someone manually restarted the pod.

## Architecture at a glance
- **Depends on:** nothing — stateless, no ExternalSecret of its own, no persistent storage. Talks only to the Kubernetes API server via a cluster-wide `ClusterRole`/`ClusterRoleBinding` (`watchGlobally: true`, no `namespaceSelector`/`ignoreNamespaces` set).
- **Depended on by** every workload carrying one of the annotation families (`grep -rn "reloader.stakater.com" kubernetes/apps/` is the authoritative list):
  - `secret.reloader.stakater.com/reload` (restart on specific named Secrets): e.g. `security/authentik` (its own secret, the OIDC client secrets, Pushover and LDAP), `monitoring/grafana`, `network/cloudflare-dns`, `immich`, `gitlab`, `mail/calendar-public` (also uses `configmap.reloader.stakater.com/reload`), `mail/dmarc-exporter`, `paperless/paperless-ngx`, `open-webui/open-webui`, `open-webui/open-terminal`.
  - `reloader.stakater.com/auto: "true"` (restart on *any* referenced ConfigMap/Secret change): e.g. `paperless/paperless-ngx`, `open-webui/open-webui`, `open-webui/open-terminal`, `immich`, `gitlab`, `n8n`, `nextcloud/whiteboard`, `nextcloud/collabora`, `security/onepassword-connect`, `security/wazuh`, `network/cloudflare-tunnel`, `monitoring/gatus`.
  - If `reloader`'s pod is down, none of these apps fail immediately — they just keep running on stale config/secret values until someone restarts them by hand.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/kube-system/reloader/app/helmrelease.yaml` | Chart values — security context, resources, podMonitor (resources and security contexts must sit under `reloader.deployment`, see Known quirks) |
| `kubernetes/apps/kube-system/reloader/app/ocirepository.yaml` | OCI chart source pin (`ghcr.io/stakater/charts/reloader`, tag) |
| `kubernetes/apps/kube-system/reloader/app/ciliumnetworkpolicy.yaml` | Ingress from Prometheus + kubelet probes; egress to CoreDNS + kube-apiserver |
| `kubernetes/apps/kube-system/reloader/ks.yaml` | Flux Kustomization (`targetNamespace: kube-system`, `interval: 1h`) |

## Secrets
None. `reloader` has no `ExternalSecret` of its own — it only *reads* other apps' Secrets/ConfigMaps cluster-wide via RBAC to detect changes and trigger a restart of the owning workload; it never stores or re-exposes their content.

## Routing & access
- No HTTPRoute — not exposed, cluster-internal only.
- `kubernetes/apps/kube-system/reloader/app/ciliumnetworkpolicy.yaml`: ingress allowed from `monitoring/prometheus` and from `host` entities (kubelet readiness/liveness probes) on port 9090; egress restricted to CoreDNS (port 53) and `kube-apiserver` — nothing else. The chart's own built-in NetworkPolicy is left disabled (`netpol.enabled: false`) in favor of this repo-managed CiliumNetworkPolicy.
- Metrics: `podMonitor.enabled: true` (`helmrelease.yaml`) scrapes the same port (9090) the CNP allows in from Prometheus.

## Storage
No PVCs — fully stateless.

## Known quirks
- **The chart reads `resources`, `securityContext` and `containerSecurityContext` only under `reloader.deployment`.** One level higher they are silently ignored: the pod ran `BestEffort` without a memory limit and without the intended capability drop until this was fixed in October 2026 (commits `b20d7834`, `2be19bf6`). After any change there, check the rendered pod, not just Git.
- Reloader was among the pods repeatedly OOM-killed on the control-plane nodes during the 2026-08 memory-pressure incident (operational memory, not a repo file). Control-plane nodes now carry a `NoSchedule` taint (`talos/patches/control-plane/10-cluster.yaml.tpl`, `allowSchedulingOnControlPlanes: false`), so it can no longer land there.

## Common operations
- Upgrade chart: edit `ocirepository.yaml` `spec.ref.tag` (Renovate does this automatically), commit, push — Flux reconciles the `OCIRepository` within `interval: 15m` and the `HelmRelease` within `interval: 1h`, or force with `flux reconcile helmrelease reloader -n kube-system`.
- Check who's currently wired to reload on this: `grep -rn "reloader.stakater.com" kubernetes/apps/` — any hit is a live dependent, not just the ones listed above if new apps have been added since this doc was written.
- Pause reconciliation: `flux suspend kustomization reloader -n flux-system` / `flux suspend helmrelease reloader -n kube-system`.
- Verify QoS after any resources/securityContext change: `kubectl get pod -n kube-system -l app.kubernetes.io/name=reloader -o jsonpath='{.status.qosClass}'`.

## TODOs / unknowns
- Have not verified whether any of the `reloader.stakater.com/auto: "true"` apps have ever actually triggered an unwanted restart from an unrelated ConfigMap change (auto mode reloads on *any* referenced ConfigMap/Secret, not just ones an operator expects) — no incident found in `docs/incidents/` or repo history referencing `reloader` by name.

---
_Cite every non-obvious claim with a repo-root-relative file path (e.g. `kubernetes/apps/security/authentik/app/helmrelease.yaml`), not a bare filename — this doc lives under `docs/apps/`, so relative paths must resolve from there._
