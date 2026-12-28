# isms-collector

> **Namespace**  security
> **Source**     Plain manifests (CronJob + RBAC)
> **Hostname**   None (internal job only)

## What it does here
Harvests compliance evidence from the cluster into a Git repository on a daily schedule. Reads cluster state (pods, policies, Kyverno reports, Trivy scans, backup schedules, Flux resources), queries Prometheus for log delivery metrics, normalizes the snapshot into structured files, and commits the result to the ISMS compliance-as-code repository in GitLab. The assessment pipeline then runs against that committed snapshot without needing cluster access itself, which keeps the CI runner's network policy locked down and makes assessments reproducible months later.

## Architecture at a glance
- **Depends on:** Kubernetes API (read-only, cluster-wide), Prometheus (monitoring namespace), GitLab (gitlab namespace, HTTP push over ClusterIP Service)
- **Depended on by:** The ISMS compliance-as-code pipeline (indirectly — the pipeline reads the committed evidence, but does not call this job). That repository was last assessed on 2026-11-07 and is retired (ADR-009); v1 still pushes to it, and the live evidence chain is v2 (below).

## Collector v2 (since 2026-12, in parallel to v1)
`isms-collector-v2` (`v2/`) writes one snapshot per day (04:30) into `isms/evidence` (`latest/`), using the collector code from `isms/tooling` at a commit pinned in `v2/cronjob.yaml` (`ISMS_TOOLING_COMMIT`). There is no image of its own; the pod runs in stages, and each holds only what it needs:

| Stage | Container | Holds | Does |
| --- | --- | --- | --- |
| 0 | `fetch` (init) | read-only deploy token for `isms/tooling` | checks out the pinned commit and verifies the SHA |
| 1 | `talos` (init) | talosconfig of the `talos.dev` ServiceAccount `isms-collector-talos` (`os:reader`) | `talosctl get`/`list` into an emptyDir; no tooling code |
| 2 | `collect` (init) | ServiceAccount token, read-only Wazuh and OPNsense accounts | runs `desired_render.py` and `collect.py`; no Talos credential, no write key |
| 3 | `push` | SSH deploy key with write access to `isms/evidence` only | commits `latest/` and pushes; runs no tooling code |

- Binaries come from their upstream images as read-only ImageVolumes (`talosctl`, `talhelper`, `openssl`); every image is pinned by digest.
- Talos access needs `talos/patches/control-plane/20-talos-api-access.yaml` (namespace `security`, role `os:reader`), applied to the control-plane nodes.
- `isms-probe` is a ServiceAccount without any binding. The collector mints a 10-minute token of it for the http-probe checks (Role `isms-collector-probe-token`, `resourceNames: [isms-probe]`).
- Trust is pinned in the ConfigMap `isms-collector-v2`: the public Wazuh CA, Let's Encrypt's roots for the OPNsense GUI (reached as `secsrv.${SECRET_DOMAIN}` through `hostAliases`) and GitLab's SSH host key.
- Roles in `kube-system`, `network` and `default` live in `xns/` with their own Flux Kustomization `isms-collector-xns`, because `targetNamespace` would move them into `security`.
- Its extra egress (`v2/ciliumnetworkpolicy.yaml`): Talos API and kubelet ports on the nodes, Loki, Wazuh API and indexer, GitLab SSH, the OPNsense API and `github.com`.
- The alert `EvidenceCollectorStale` fires when v2 has not succeeded for 36h (`kubernetes/apps/monitoring/kube-prometheus-stack/app/prometheusrule.yaml`).
- To bump the collector code, change `ISMS_TOOLING_COMMIT` (one anchor in `v2/cronjob.yaml`) to a commit on tooling `main`.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/security/isms-collector/ks.yaml` | Three Flux Kustomizations: `isms-collector` (v1, no `postBuild`, so Flux does not mistake the CronJob's shell `${GIT_TOKEN}` for a Flux variable), `isms-collector-v2` (with `postBuild`; its scripts write `$` as `$$`) and `isms-collector-xns` |
| `kubernetes/apps/security/isms-collector/app/cronjob.yaml` | Daily 04:00 Europe/Berlin harvest job; runs `scripts/harvest.py` from the ISMS repo, commits and pushes the snapshot |
| `kubernetes/apps/security/isms-collector/app/rbac.yaml` | ServiceAccount + ClusterRole (enumerated read-only access to ~20 resource types) + ClusterRoleBinding |
| `kubernetes/apps/security/isms-collector/app/secret.sops.yaml` | SOPS-encrypted GitLab project access token for pushing commits |
| `kubernetes/apps/security/isms-collector/app/ciliumnetworkpolicy.yaml` | Egress-only: kube-apiserver, Prometheus (monitoring), GitLab Workhorse (gitlab), api.github.com (for open update PRs), DNS |

## Secrets
| Secret | 1Password item/field | Consumer |
| --- | --- | --- |
| `isms-collector-tooling` (v2) | `isms-collector`: `tooling_user`, `tooling_token` | stage `fetch` |
| `isms-collector-sources` (v2) | `isms-collector`: `wazuh_api_password`, `wazuh_indexer_password`, `opnsense_key`, `opnsense_secret` | stage `collect` |
| `isms-collector-evidence` (v2) | `isms-collector`: `evidence_ssh_key` | stage `push` |
| `isms-collector-talos` (v2) | created by Talos for the `talos.dev` ServiceAccount | stage `talos` |
| `isms-collector-git` | (SOPS-encrypted in-repo, not 1Password) | CronJob container env `GIT_TOKEN`, used in the Git remote URL for HTTP push to GitLab |

## Routing & access
- **No ingress.** This is a CronJob that runs internally and pushes outbound.
- **Egress** (from `kubernetes/apps/security/isms-collector/app/ciliumnetworkpolicy.yaml`):
  - Kube-apiserver (reading cluster state)
  - `kube-prometheus-stack-prometheus.monitoring:9090` (Fluent Bit delivery metrics for DET.3.1)
  - `gitlab.gitlab:8181` (Workhorse container port, post-DNAT; pushes the snapshot commit)
  - `api.github.com:443` (checks for open update PRs in the public platform repo, backing KONF.8.1/8.2)
  - DNS (kube-system/kube-dns)
- **DNS quirk:** `dnsConfig.options.ndots=1` instead of the Kubernetes default of 5, because Cilium's FQDN-based policy learns the name from the first query and `api.github.com` (two dots) would otherwise be tried as `api.github.com.security.svc.cluster.local` first, causing the toFQDNs rule to never match. Confirmed via `cilium-dbg fqdn cache list` during debugging. Harmless here because the collector only uses fully qualified service names internally.

## Storage
None. The job clones the ISMS repo into an emptyDir (`/work`; a second one at `/tmp` serves as `$HOME`), writes the snapshot, commits, pushes, and exits. No persistent state.

## Known quirks
1. **Why a CronJob here rather than a CI pipeline step:** The GitLab runner's job pods are deliberately cut off from the Kubernetes API (`kubernetes/apps/gitlab-runner/gitlab-runner/app/ciliumnetworkpolicy.yaml`). Handing CI a cluster-wide read token would concentrate privilege in the place that executes arbitrary pipeline code. This job holds the read access instead, writes a normalized snapshot, and the pipeline assesses the committed snapshot without touching the cluster. That also makes an assessment reproducible months later. (Source: inline comment in `kubernetes/apps/security/isms-collector/app/cronjob.yaml`)

2. **Flux `postBuild` substitution disabled for v1:** The `isms-collector` Kustomization has no `postBuild` block on purpose. Flux runs `envsubst` in strict mode across the whole manifest set and would mistake the CronJob's shell script variable `${GIT_TOKEN}` for a Flux variable, aborting reconciliation. If substitution is ever needed here, shell variables must be written as `$${VAR}` (the same way `proxmox-ansible` and `gatus` do it). (Source: inline comment in `kubernetes/apps/security/isms-collector/ks.yaml`)

3. **Partial snapshots are committed:** The harvester script tolerates individual sources failing (e.g., Prometheus unreachable) and records them as unavailable. The assessment then reports those dependent checks as `error`. A partial snapshot is still worth committing; silence is not. The CronJob logs `WARNING: at least one source failed` but does not exit non-zero. (Source: inline comment in `kubernetes/apps/security/isms-collector/app/cronjob.yaml`)

4. **RBAC is enumerated, not wildcarded:** The ClusterRole lists ~20 resource types explicitly rather than using `*` in `resources` or `verbs`, because the cluster's own `restrict-rbac-least-privilege` ClusterPolicy rejects wildcards. `secrets` is absent on purpose — nothing here needs them, and reading them would trip the policy's `no-sensitive-resource-access` rule. ConfigMaps are restricted by `resourceNames` to the two the harvester actually parses: `loki` (retention) and `authentik-blueprints` (MFA stage); v2 adds a few more by name in `xns/`. (Source: inline comment in `kubernetes/apps/security/isms-collector/app/rbac.yaml`)

5. **HTTP push to GitLab's ClusterIP, not the public hostname:** The CronJob pushes to `http://isms-collector:${GIT_TOKEN}@gitlab.gitlab.svc.cluster.local/...` rather than `https://gitlab.${SECRET_DOMAIN}/...`, because the public hostname resolves to `envoy-internal`, which the `security` namespace has no route to. Same path the CI runner uses for cloning. (Source: inline comment in `kubernetes/apps/security/isms-collector/app/cronjob.yaml`)

## Common operations
- **Trigger an immediate run:** `kubectl create job --from=cronjob/isms-collector isms-collector-manual -n security` (v2: `--from=cronjob/isms-collector-v2`)
- **v2 logs per stage:** `kubectl logs -n security job/<job> -c fetch|talos|collect|push`
- **Check last run status:** `kubectl get jobs -n security -l app.kubernetes.io/name=isms-collector --sort-by=.metadata.creationTimestamp`
- **View logs from last run:** `kubectl logs -n security -l app.kubernetes.io/name=isms-collector --tail=-1`
- **Rotate the Git token:** Update `kubernetes/apps/security/isms-collector/app/secret.sops.yaml` with `sops`, commit, push. The next CronJob run will pick up the new token once Flux has reconciled (force with `flux reconcile kustomization isms-collector -n security`). (No ExternalSecret here — the token is SOPS-encrypted in-repo.)
- **Pause the schedule:** `kubectl patch cronjob isms-collector -n security -p '{"spec":{"suspend":true}}'`
- **Resume:** `kubectl patch cronjob isms-collector -n security -p '{"spec":{"suspend":false}}'`

## TODOs / unknowns
- The SOPS-encrypted `token` in `secret.sops.yaml` is not sourced from 1Password (unlike most secrets in this cluster). The rotation procedure and where the canonical token is stored (GitLab project settings? 1Password item not yet wired up?) is not documented in the manifests.
- The `scripts/harvest.py` script itself lives in the ISMS repository (`compliance-as-code.git`), not in this repo. What resources it actually queries and how it normalizes them is not visible here — only the RBAC grants and the CiliumNetworkPolicy egress rules hint at the scope.

---
**Secret/IP scan:** Clean. The SOPS-encrypted token value is not resolved. The GitLab Service DNS name (`gitlab.gitlab.svc.cluster.local`) and Prometheus Service DNS name are internal and meaningless outside this cluster. No public IPs, no 1Password vault identifiers.

---
_All file paths are relative to the repository root (e.g., `kubernetes/apps/security/isms-collector/app/cronjob.yaml`)._
