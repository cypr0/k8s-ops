# Kyverno

> **Namespace**  `kyverno` (workload namespace; the Flux Kustomization objects live in `security`, see `kubernetes/apps/security/kyverno/ks.yaml`)
> **Source**     Helm chart `kyverno/kyverno` v3.9.2 from `https://kyverno.github.io/kyverno/` (`kubernetes/apps/security/kyverno/app/helmrepository.yaml`, `kubernetes/apps/security/kyverno/app/helmrelease.yaml`)
> **Hostname**   none — no HTTPRoute; Kyverno is only reachable as a `ValidatingWebhookConfiguration`/`MutatingWebhookConfiguration` target called by kube-apiserver, plus a Prometheus scrape target

## What it does here
Kyverno is this cluster's policy engine for the CIS Kubernetes Benchmark v2.0.1 section 5 (RBAC, Pod Security, secrets hygiene, image provenance, network policy) rollout that started 2026-07-04. It runs as an admission webhook plus three background controllers, evaluating every Pod/Role/ClusterRole/ClusterRoleBinding/etc. against a set of CEL policies (`ValidatingPolicy` and `MutatingPolicy` of `policies.kyverno.io`) under `kubernetes/apps/security/kyverno/policies/`. The pod hardening policies block (`*-enforced` and `require-security-context`, since 2026-12-31); the others only report violations via `PolicyReport`/`ClusterPolicyReport`. `add-default-seccomp` mutates pods to inject a `RuntimeDefault` seccomp profile where missing.

## Architecture at a glance
- **Depends on:** kube-apiserver (calls its admission webhooks on port 9443), CoreDNS (`kube-system/kube-dns`) for its own DNS egress. No database, cache, or object storage — fully stateless, all state (PolicyReports) lives in the Kubernetes API.
- **Depended on by:** in principle every pod-creating workload in the cluster, since the admission webhooks match `Pod` cluster-wide — but `features.forceFailurePolicyIgnore.enabled: true` makes every webhook fail open, so nothing actually breaks if Kyverno is down. Referenced by name in `docs/apps/fluent-bit.md` and `docs/apps/flux-operator.md`, each pointing at a specific policy exemption or allow-list entry described below.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/security/kyverno/ks.yaml` | Two Flux Kustomizations: `kyverno` (chart, targets `./app`) and `kyverno-policies` (`dependsOn: kyverno`, targets `./policies`, `wait: false` because "Policy health status not consistently recognized by Flux") |
| `kubernetes/apps/security/kyverno/app/helmrelease.yaml` | Chart version, per-controller resources/replicas, control-plane node-affinity exclusion, `forceFailurePolicyIgnore` |
| `kubernetes/apps/security/kyverno/app/helmrepository.yaml` | Upstream Helm repo |
| `kubernetes/apps/security/kyverno/app/namespace.yaml` | `kyverno` namespace, prune disabled |
| `kubernetes/apps/security/kyverno/app/ciliumnetworkpolicy.yaml` | Two CiliumNetworkPolicies: `kyverno-admission-controller` and `kyverno-controllers` |
| `kubernetes/apps/security/kyverno/policies/kustomization.yaml` | Lists the 12 policy files and 2 `ClusterRole` files, and copies the shared Pod Security variables into every policy that uses them (`replacements`) |
| `kubernetes/apps/security/kyverno/policies/clusterrole-cnp-reader.yaml` | Grants Kyverno's controllers `get`/`list` on `ciliumnetworkpolicies`, aggregated via `rbac.kyverno.io/aggregate-to-*` labels |
| `kubernetes/apps/security/kyverno/policies/clusterrole-rbac-reader.yaml` | Lets the reports controller scan roles and bindings |

## Secrets
None. `kubernetes/apps/security/kyverno/app/` has no `externalsecret*.yaml` — Kyverno needs no credentials of its own; its webhook TLS certs are self-managed by the chart.

## Routing & access
No HTTPRoute — internal-only. Two CiliumNetworkPolicies:
- **`kyverno-admission-controller`**: ingress from the reserved `kube-apiserver` Cilium entity on `9443` (the actual webhook calls) and from `monitoring/prometheus` on `8000` (metrics scrape); egress to `kube-system/kube-dns` and back to the `kube-apiserver` entity. An inline comment notes this uses the `kube-apiserver` entity specifically because it "correctly covers Talos' KubePrism-proxied API access (127.0.0.1:7445) too, not just direct hostNetwork traffic."
- **`kyverno-controllers`**: same DNS/apiserver egress; ingress from Prometheus on `8000`, plus `kube-apiserver` on `9443` because the cleanup-controller also runs its own validating webhook.

No OIDC/SSO — Kyverno has no UI.

## Storage
None. Stateless; findings live as `PolicyReport`/`ClusterPolicyReport` custom resources in the API server, not on disk.

## Policy set (`kubernetes/apps/security/kyverno/policies/`)
17 `ValidatingPolicy` objects and 1 `MutatingPolicy` across 12 files, all mapped to CIS Kubernetes Benchmark v2.0.1 section 5 controls, Audit unless the table says otherwise:

| Policy | File | CIS control(s) | Mode | Checks |
| --- | --- | --- | --- | --- |
| `pod-security-baseline` | `validatingpolicy-pod-security.yaml` | 5.2.2–5.2.5 | Audit | PSS `baseline` profile, written out in CEL |
| `pod-security-restricted` | `validatingpolicy-pod-security.yaml` | 5.2.6–5.2.12 | Audit | PSS `restricted` profile |
| `pod-security-baseline-enforced` | `validatingpolicy-pod-security-enforced.yaml` | 5.2 | **Deny** | Refuses pods below `baseline` |
| `pod-security-restricted-enforced` | `validatingpolicy-pod-security-enforced.yaml` | 5.2 | **Deny** | Refuses pods below `restricted`, except the listed workloads (ISMS POAM-064, 065, 070) |
| `pod-security-host-agents-enforced` | `validatingpolicy-pod-security-enforced.yaml` | 5.2.1 | **Deny** | `baseline` in `falco` and `velero`, except for what their host agents need |
| `add-default-seccomp` (MutatingPolicy) | `mutatingpolicy-seccomp-default.yaml` | 5.6.2 / 4.2.14 | **Mutate** | Sets `seccompProfile: RuntimeDefault` on pods that are created without a profile |
| `restrict-cluster-admin-binding` | `validatingpolicy-rbac-cluster-admin.yaml` | 5.1.1 | Audit | Denies any `ClusterRoleBinding` to `cluster-admin` whose subjects aren't `kustomize-controller`/`helm-controller`/`flux-operator` |
| `restrict-rbac-wildcards` | `validatingpolicy-rbac-least-privilege.yaml` | 5.1.3 | Audit | No wildcard resources, verbs or apiGroups |
| `restrict-rbac-escalation` | `validatingpolicy-rbac-least-privilege.yaml` | 5.1.8 | Audit | No `bind`, `impersonate` or `escalate` |
| `restrict-rbac-sensitive-resources` | `validatingpolicy-rbac-least-privilege.yaml` | 5.1.2, 5.1.4, 5.1.9–5.1.13 | Audit | No sensitive combination of resource and verb |
| `restrict-default-serviceaccount` | `validatingpolicy-default-serviceaccount.yaml` | 5.1.5 / 5.1.6 | Audit | Flags a Pod using the `default` ServiceAccount that has its token mounted (looks for the `kube-api-access-*` volume) |
| `restrict-token-automount` | `validatingpolicy-token-automount.yaml` | 5.1.6 | Audit | Broader superset — flags *any* Pod (any ServiceAccount) that has the token automounted |
| `require-network-policy` | `validatingpolicy-network-policy-required.yaml` | 5.3.2 | Audit | Counts `CiliumNetworkPolicy` objects per namespace on Pod creation; denies if zero |
| `prefer-secrets-as-files` | `validatingpolicy-secrets-as-files.yaml` | 5.4.1 | Audit | Denies Pods consuming Secrets via `env.valueFrom.secretKeyRef`/`envFrom.secretRef` instead of a mounted volume |
| `restrict-image-registries` | `validatingpolicy-image-provenance.yaml` | 5.5.1 | Audit | Heuristic allow-list (Docker Hub, `ghcr.io`, `quay.io`, `registry.k8s.io`, `gcr.io`, `mirror.gcr.io`, `lscr.io`, the vendor registries of Kyverno, Elastic, Dragonfly and Fluent Bit; init containers included) as a substitute for `ImagePolicyWebhook` |
| `restrict-default-namespace` | `validatingpolicy-default-namespace.yaml` | 5.6.3 / 5.6.4 | Audit | Denies workloads in the `default` namespace |
| `restrict-default-namespace-secrets` | `validatingpolicy-default-namespace.yaml` | 5.6.3 | Audit | The same for Secrets, without a scan |
| `require-security-context` | `validatingpolicy-security-context-required.yaml` | 5.6.2 | **Deny** | Literal check for the presence of a `securityContext` block |

**Why some policies come in several objects:** a `ValidatingPolicy` reports only its first failed check, so every check that is counted on its own is a policy of its own. The annotation `k8s-ops/report-as` names the policy and rule under which the ISMS counts the result; do not change it without the ISMS.

**Pod Security in CEL:** `ValidatingPolicy` has no `podSecurity` check, so `validatingpolicy-pod-security.yaml` spells out every control of both profiles and lists the violated ones in the message. The ISMS reads that text. New Kubernetes versions can change the profiles; compare with the [Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/) then. Pod Security Admission of the API server checks the same profiles independently.

**Common namespace exemption set:** `pod-security-baseline`, `pod-security-restricted`, `add-default-seccomp`, `restrict-default-serviceaccount`, and `restrict-token-automount` all exclude the same three namespaces — `kube-system`, `falco`, `monitoring`. Per the comment in `validatingpolicy-pod-security.yaml`, this was "verified via live pod scan to be exactly the namespaces that legitimately run privileged/hostNetwork/hostPID/hostPath workloads."

**`falco` and `velero` (CIS 5.2.1):** `pod-security-host-agents-enforced` applies the baseline to both namespaces, although their namespace label is `privileged`. Only `falco` (host paths, capabilities), `node-agent` and the short-lived pods Velero starts per volume (labels `velero.io/pod-volume-backup` and `velero.io/pod-volume-restore`; host paths) are excused, and only from those controls. The per-volume pods were missing at first, and all volume backups of 2026-12-30 failed: such pods exist only while a backup or restore runs, so clean reports do not cover them. The policy blocks.

## Known quirks
- **A policy is ready only if the reports controller may read everything it matches.** `kubectl get vpol` shows it, a dry run does not. Set `evaluation.background.enabled: false` for Secrets and for `pods/ephemeralcontainers`.
- **A CEL error in a policy with `Deny` refuses the resource.** Read optional fields with `.?field` and `orValue()`.
- **Kyverno fills in no seccomp profile for Deployments**, only for the pods they create: a changed Deployment would fight with Flux. Before 2027-01 the old policy never changed anything, because it looked for a missing `securityContext` and the API server always adds an empty one.
- **Scans run every 2 hours.** Kyverno compiles a policy again for every object, about 15 CPU minutes per scan. The ISMS treats reports older than 3 hours as stale.
- **Fails open cluster-wide by design.** `features.forceFailurePolicyIgnore.enabled: true` means an unreachable webhook never blocks resource creation.
- **Kept off control-plane nodes entirely.** All four controllers use `nodeAffinity` excluding `node-role.kubernetes.io/control-plane`. The inline comment states this is because CP nodes have "basically no headroom (confirmed live: the Talos OOM controller was killing cgroups on a CP node during rollout)" — fixed in commit `99800b4`, same pattern as Falco.
- **`require-network-policy` needed extra RBAC to avoid permission-denied errors.** Its lookup of `ciliumnetworkpolicies` failed until `clusterrole-cnp-reader.yaml` was added, aggregated onto all three controller ClusterRoles — fixed in commit `ed552dc`.
- **`restrict-default-serviceaccount`/`restrict-token-automount` look at the token volume, not at the field.** Both switch off `autogen`, because the `kube-api-access-*` volume only exists on real Pods. Until 2026-12-30 they read `automountServiceAccountToken || true`; JMESPath's `||` treats an explicit `false` as missing, so all 58 Pods that had it switched off were reported too.
- **The webhook CiliumNetworkPolicy relies on the `kube-apiserver` reserved entity**, not `host`/`remote-node`, specifically because it covers Talos' KubePrism-proxied API access too.
- **`kyverno-policies` Kustomization runs with `wait: false`**, unlike almost every other Kustomization in this repo, because "Policy health status not consistently recognized by Flux."
- **`prefer-secrets-as-files` (CIS 5.4.1) fires on nextcloud-mcp on every rollout** — its container consumes a Secret via `envFrom.secretRef` rather than a mounted volume. Non-blocking (Audit).
- **`restrict-cluster-admin-binding`'s allow-list is Flux's three controller ServiceAccounts** — the Talos break-glass admin cert (`system:masters`) is intentionally *not* covered, since it's a client cert, not a `ClusterRoleBinding` object Kyverno can see.
- **PodSecurity is enforced by the API server, not by Kyverno.** The cluster default is `restricted`, set in `talos/patches/control-plane/10-cluster.yaml.tpl`. Namespaces that need more carry `pod-security.kubernetes.io/enforce: baseline` or `privileged` with the reason in their `namespace.yaml`; Talos exempts `kube-system`.
- **A new namespace is `restricted` from its first pod.** A rejected pod never appears; look at the events of its ReplicaSet or Job. Pods that software creates itself (scan jobs, CI jobs, restored pods) are checked the same way.
- **A pod does not start and its ReplicaSet or Job shows `FailedCreate`:** Kyverno refused it, and the alert `KyvernoPodBlocked` names the policy. Harden the pod. If the image really needs more, add the workload to `validatingpolicy-pod-security-enforced.yaml` and to the exception in the ISMS.

## Common operations
- Upgrade chart version: edit `kubernetes/apps/security/kyverno/app/helmrelease.yaml`, commit, push, Flux reconciles within `interval: 1h` (or force with `flux reconcile helmrelease kyverno -n kyverno`).
- Add/change a policy: edit or add a file under `kubernetes/apps/security/kyverno/policies/`, add it to `policies/kustomization.yaml`, start with `validationActions: [Audit]` and read the reports before `[Deny]`, commit, push (or `flux reconcile kustomization kyverno-policies -n security`).
- Check current audit results: `kubectl get clusterpolicyreport,policyreport -A`.
- Pause reconciliation: `flux suspend kustomization kyverno -n security` (chart) / `flux suspend kustomization kyverno-policies -n security` (policies) / `flux suspend helmrelease kyverno -n kyverno`.

## TODOs / unknowns
- No `PolicyException` resources exist: accepted deviations are `matchConditions` in the enforcing policies.
- Full image signing (`verifyImages` + cosign) is explicitly out of scope of `restrict-image-registries`, noted as "a bigger follow-on item requiring a signing/attestation pipeline."
- The policies outside pod hardening (RBAC, network policy, secrets, registries, token automount) still only report.

---
_Cite every non-obvious claim with a repo-root-relative file path (e.g. `kubernetes/apps/security/authentik/app/helmrelease.yaml`), not a bare filename — this doc lives under `docs/apps/`, so relative paths must resolve from there._
