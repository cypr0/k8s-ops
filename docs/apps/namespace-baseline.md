# namespace-baseline

> **Namespace**  security
> **Source**     plain manifests
> **Hostname**   (none — no exposed services)

## What it does here
Enforces security baseline configuration across namespaces that either contain no workloads or lack their own dedicated app directories. Deploys default-deny NetworkPolicies to satisfy CIS 5.3.2 (ensuring any Pod accidentally started in these namespaces has no network access) and hardened default ServiceAccounts with `automountServiceAccountToken: false` to prevent unnecessary credential exposure.

## Architecture at a glance
- **Depends on:** nothing — these are foundational Kubernetes resources
- **Depended on by:** indirectly, every namespace listed in the manifests (the policies prevent accidental network exposure if a workload lands there)

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/security/namespace-baseline/ks.yaml` | Flux Kustomization; no `targetNamespace` because resources span multiple namespaces |
| `kubernetes/apps/security/namespace-baseline/app/kustomization.yaml` | Kustomize entrypoint |
| `kubernetes/apps/security/namespace-baseline/app/networkpolicies.yaml` | Default-deny NetworkPolicy for 5 namespaces |
| `kubernetes/apps/security/namespace-baseline/app/serviceaccounts.yaml` | Hardened default ServiceAccounts for 8 namespaces |

## Secrets
None. This app manages only NetworkPolicies and ServiceAccounts with no credentials.

## Routing & access
No HTTPRoute or ingress. The NetworkPolicies deployed here explicitly deny all ingress and egress for Pods in the target namespaces (`cilium-secrets`, `default`, `isms-psa-probe`, `kube-node-lease`, `kube-public`).

## Storage
None.

## Known quirks
- **Namespaces without app directories:** The ServiceAccounts cover namespaces that have no dedicated directory under `kubernetes/apps/` (e.g., `falco`, `kyverno`, `trivy-system`, `wazuh`). Per the inline comment in `kubernetes/apps/security/namespace-baseline/app/serviceaccounts.yaml`, see `kubernetes/components/default-serviceaccount` for context on why these are managed centrally rather than per-app.
- **Prune disabled:** Every ServiceAccount has `kustomize.toolkit.fluxcd.io/prune: disabled` to prevent Flux from deleting them if this Kustomization is temporarily removed (Kubernetes auto-creates a `default` ServiceAccount in every namespace, and deleting it can cause transient issues for workloads that haven't yet overridden it).
- **Retry interval on new cluster:** The Flux Kustomization (`kubernetes/apps/security/namespace-baseline/ks.yaml`) has `retryInterval: 2m` because it targets namespaces that may not exist yet on a fresh cluster; it will retry until all namespaces are present.
- **CIS 5.3.2 compliance:** The `default` namespace NetworkPolicy comment explicitly references CIS 5.3.2. The `default` namespace only holds the `kubernetes` and `talos` Services (whose endpoints are nodes, which NetworkPolicy does not affect), so the deny-all policy is safe.

## Common operations
- **Add a namespace to baseline coverage:** Edit `kubernetes/apps/security/namespace-baseline/app/networkpolicies.yaml` and/or `serviceaccounts.yaml` to include a new namespace, commit, push. Flux reconciles within 1 hour (or force with `flux reconcile kustomization namespace-baseline -n security`).
- **Verify policy enforcement:** `kubectl get networkpolicy -n <namespace>` should show `default-deny` with `PODSELECTOR` empty (matches all Pods) and both Ingress and Egress policy types.
- **Check ServiceAccount hardening:** `kubectl get serviceaccount default -n <namespace> -o yaml` should show `automountServiceAccountToken: false`.

## TODOs / unknowns
- The relationship to `kubernetes/components/default-serviceaccount` is referenced in a comment but that component directory was not provided in the manifests. Verify whether that component is still in use or if this app has fully replaced it.
- The `isms-psa-probe` namespace appears in both NetworkPolicy and ServiceAccount lists but no corresponding app directory was found in the provided manifests. Confirm whether this namespace is still active or can be removed from baseline coverage.

---

**Secret/IP scan:** clean — no secrets, credentials, or sensitive IPs in this document.
