# kubelet-csr-approver

> **Namespace**  kube-system
> **Source**     OCI chart `ghcr.io/postfinance/charts/kubelet-csr-approver` (tag 1.2.16)
> **Hostname**   (internal only, no HTTPRoute)

## What it does here
Automatically approves kubelet serving-certificate CSRs so that each node's kubelet API on `:10250` presents a certificate signed by the cluster CA instead of a self-signed one. Kubernetes never auto-approves these CSRs by design (a compromised node could otherwise request a certificate for another node's identity); this app enforces safety checks—DNS name must match `^k8s-(cp|wrk)-[0-9]+$`, and every IP SAN must be explicitly allow-listed—before approving. Each new node requires its IP added to `providerIpPrefixes` in `kubernetes/apps/kube-system/kubelet-csr-approver/app/helmrelease.yaml` or its CSR will remain pending.

## Architecture at a glance
- **Depends on:** kube-apiserver (watches CSR resources, approves them via the certificates.k8s.io API)
- **Depended on by:** No apps depend on this directly; it unblocks kubelet certificate rotation for all nodes. Without it, kubelets continue to function but present self-signed certificates, which breaks tooling that validates TLS (e.g., metrics scrapers hitting kubelet endpoints).

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/kube-system/kubelet-csr-approver/app/helmrelease.yaml` | Chart version (1.2.16), approval policy (DNS regex, IP prefixes), replica count (2), resource limits |
| `kubernetes/apps/kube-system/kubelet-csr-approver/app/ocirepository.yaml` | OCI chart source (PostFinance ghcr.io registry) |
| `kubernetes/apps/kube-system/kubelet-csr-approver/app/ciliumnetworkpolicy.yaml` | Allows ingress from Prometheus (port 8080 metrics), egress to kube-apiserver |
| `kubernetes/apps/kube-system/kubelet-csr-approver/ks.yaml` | Flux Kustomization, 1h reconcile interval |

## Secrets
None. This app requires no credentials—it authenticates to the API server via its ServiceAccount token (standard in-cluster auth).

## Routing & access
- **Internal only.** No HTTPRoute; the app exposes only a metrics endpoint on port 8080.
- **Metrics ingress:** `kubernetes/apps/kube-system/kubelet-csr-approver/app/ciliumnetworkpolicy.yaml` allows Prometheus (namespace `monitoring`, label `app.kubernetes.io/name: prometheus`) to scrape port 8080. A ServiceMonitor is enabled in the HelmRelease values.
- **API server egress:** The policy allows egress to `kube-apiserver` (Cilium entity) so the app can watch and approve CSRs.

## Storage
None. This app is stateless.

## Known quirks
- **Node IP allow-list is manual.** Adding a new node to the cluster requires editing `providerIpPrefixes` in `kubernetes/apps/kube-system/kubelet-csr-approver/app/helmrelease.yaml` to include the new node's IP as a `/32`. The comment in the HelmRelease notes that the allow-list is "the node IPs one by one, not the whole server LAN, which also holds the LoadBalancer VIPs"—this prevents a compromised node from requesting a certificate for a VIP it does not own.
- **DNS resolution is bypassed.** `bypassDnsResolution: true` is set because node names (`k8s-cp-0`, `k8s-wrk-1`, etc.) are not in DNS—CoreDNS forwards to public resolvers, which cannot resolve these internal names. The app instead relies on the explicit IP allow-list and DNS name regex to validate CSRs (`kubernetes/apps/kube-system/kubelet-csr-approver/app/helmrelease.yaml`).
- **Talos-specific context.** The comment in `kubernetes/apps/kube-system/kubelet-csr-approver/app/helmrelease.yaml` references `talos/patches/global/machine-kubelet.yaml` (not provided in these manifests), indicating that Talos is configured to request kubelet serving certificates with the `kubernetes.io/kubelet-serving` signer. Without this app, those CSRs would remain pending indefinitely.

## Common operations
- **Add a new node:** Edit `providerIpPrefixes` in `kubernetes/apps/kube-system/kubelet-csr-approver/app/helmrelease.yaml` to include the new node's IP as a `/32`, commit, push. Flux will reconcile within 1 hour (or force with `flux reconcile kustomization kubelet-csr-approver -n flux-system`). The new node's CSR will be approved once the updated policy is live.
- **Check pending CSRs:** `kubectl get csr` — look for `Pending` CSRs with `kubernetes.io/kubelet-serving` signer. If a node's IP is missing from `providerIpPrefixes`, its CSR will stay pending.
- **Upgrade chart version:** Edit `ref.tag` in `kubernetes/apps/kube-system/kubelet-csr-approver/app/ocirepository.yaml`, commit, push. Flux reconciles the OCIRepository every 15 minutes (or force with `flux reconcile source oci kubelet-csr-approver -n kube-system`), then the HelmRelease within its 1h interval.
- **View approval logs:** `kubectl logs -n kube-system -l app.kubernetes.io/name=kubelet-csr-approver` — the app logs each CSR it evaluates and whether it was approved or denied (and why).

## TODOs / unknowns
- The `talos/patches/global/machine-kubelet.yaml` file referenced in the HelmRelease comment was not provided, so the exact Talos kubelet configuration that triggers these CSRs cannot be verified from the manifests alone.
- No incidents referencing this app were provided, so operational failure modes (e.g., what happens if both replicas crash, or if the IP allow-list is misconfigured) are not documented here.

---
**Secret/IP scan:** Clean. No ExternalSecrets, no resolved credentials, no public IPs (all IPs in `providerIpPrefixes` are RFC1918 `192.168.10.x/32`).
