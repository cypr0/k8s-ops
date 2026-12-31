# isms-collector

> **Namespace**  security
> **Source**     Plain manifests (CronJob + RBAC)
> **Hostname**   None (internal job only)

## What it does here
Collects compliance evidence once a day (04:30) and commits it to `isms/evidence` in the internal GitLab: cluster state, Talos API, Wazuh (CIS benchmark results, inventory, vulnerabilities, events), OPNsense API, Prometheus and Loki. The assessment runs against the committed snapshot and needs no access to the cluster, so the CI runner stays locked down and every assessment can be repeated later.

## Architecture at a glance
- **Depends on:** Kubernetes and Talos API (read-only), Wazuh, OPNsense, Prometheus, Loki, GitLab
- **Depended on by:** `isms/assessment` (private GitLab), which reads the committed evidence

## How the job works
`isms-collector-v2` (`v2/`) writes one snapshot per day (04:30) into `isms/evidence` (`latest/`), using the collector code from `isms/tooling` at a commit pinned in `v2/cronjob.yaml` (`ISMS_TOOLING_COMMIT`). There is no image of its own; the pod runs in stages, and each holds only what it needs:

| Stage | Container | Holds | Does |
| --- | --- | --- | --- |
| 0 | `fetch` (init) | read-only deploy token for `isms/tooling` | checks out the pinned commit and verifies the SHA |
| 1 | `talos` (init) | talosconfig of the `talos.dev` ServiceAccount `isms-collector-talos` (`os:reader`) | `talosctl get`/`list` into an emptyDir; no tooling code |
| 1b | `robot` (init) | Hetzner Robot webservice account | one `GET` of the firewall in front of the Proxmox host, reduced to rules without addresses; fixed script, no tooling code |
| 2 | `collect` (init) | ServiceAccount token, read-only Wazuh and OPNsense accounts | runs `desired_render.py` and `collect.py`; no Talos or Robot credential, no write key |
| 3 | `push` | SSH deploy key with write access to `isms/evidence` only | commits `latest/` and pushes; runs no tooling code |

- Binaries come from their upstream images as read-only ImageVolumes (`talosctl`, `topf`, `openssl`); every image is pinned by digest.
- Talos access needs `talos/patches/control-plane/20-talos-api-access.yaml` (namespace `security`, role `os:reader`), applied to the control-plane nodes.
- `isms-probe` is a ServiceAccount without any binding. The collector mints a 10-minute token of it for the http-probe checks (Role `isms-collector-probe-token`, `resourceNames: [isms-probe]`).
- Trust is pinned in the ConfigMap `isms-collector-v2`: the public Wazuh CA, Let's Encrypt's roots for the OPNsense GUI (reached as `secsrv.${SECRET_DOMAIN}` through `hostAliases`) and GitLab's SSH host key.
- Namespace `isms-psa-probe` measures the PodSecurity level the API server applies by default (`xns/psa-probe.yaml`): the collector sends dry-run pods and reads the answer. It must not get a PodSecurity label. Its quota allows 0 pods, so the create right there cannot start anything.
- Roles in `kube-system`, `network`, `default`, `blog`, `mail` and `nextcloud` live in `xns/` with their own Flux Kustomization `isms-collector-xns`, because `targetNamespace` would move them into `security`.
- Its egress on top of `app/ciliumnetworkpolicy.yaml` (`v2/ciliumnetworkpolicy.yaml`): Talos API and kubelet ports on the nodes, Loki, Wazuh API and indexer, TLS handshakes with Envoy and the mail front, GitLab SSH, the OPNsense API, the Hetzner Robot API, `github.com` and `www.postgresql.org`.
- The alert `EvidenceCollectorStale` fires when v2 has not succeeded for 36h (`kubernetes/apps/monitoring/kube-prometheus-stack/app/prometheusrule.yaml`).
- To bump the collector code, change `ISMS_TOOLING_COMMIT` (one anchor in `v2/cronjob.yaml`) to a commit on tooling `main`.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/security/isms-collector/ks.yaml` | Three Flux Kustomizations: `isms-collector` (`app/`), `isms-collector-v2` (`v2/`, with `postBuild`; its scripts write `$` as `$$`) and `isms-collector-xns` (`xns/`) |
| `kubernetes/apps/security/isms-collector/app/` | ServiceAccount and base egress policy |
| `kubernetes/apps/security/isms-collector/v2/` | CronJob, scripts, ExternalSecrets, ClusterRole, egress of the stages |
| `kubernetes/apps/security/isms-collector/xns/` | Roles in other namespaces |

## Secrets
| Secret | 1Password item/field | Consumer |
| --- | --- | --- |
| `isms-collector-tooling` | `isms-collector`: `tooling_user`, `tooling_token` | stage `fetch` |
| `isms-collector-sources` | `isms-collector`: `wazuh_api_password`, `wazuh_indexer_password`, `opnsense_key`, `opnsense_secret` | stage `collect` |
| `isms-collector-robot` | `hetzner-robot`: `username`, `password`, `server_number` | stage `robot` |
| `isms-collector-evidence` | `isms-collector`: `evidence_ssh_key` | stage `push` |
| `isms-collector-talos` | created by Talos for the `talos.dev` ServiceAccount | stage `talos` |

## Routing & access
- **No ingress.** This is a CronJob that runs internally and pushes outbound.
- **Egress:** `app/ciliumnetworkpolicy.yaml` (DNS, kube-apiserver, Prometheus, GitLab :8181, `api.github.com`) plus `v2/ciliumnetworkpolicy.yaml`.
- **DNS quirk:** `dnsConfig.options.ndots=1` instead of the Kubernetes default of 5, because Cilium's FQDN-based policy learns the name from the first query and `api.github.com` (two dots) would otherwise be tried as `api.github.com.security.svc.cluster.local` first, causing the toFQDNs rule to never match. Confirmed via `cilium-dbg fqdn cache list` during debugging. Harmless here because the collector only uses fully qualified service names internally.

## Storage
None. Everything lives in emptyDirs of the job.

## Known quirks
1. **A CronJob, not a CI step:** the runner's job pods are cut off from the Kubernetes API (`kubernetes/apps/gitlab-runner/gitlab-runner/app/ciliumnetworkpolicy.yaml`). A cluster-wide read token would otherwise sit where arbitrary pipeline code runs.
2. **Partial snapshots are committed:** a failing source is recorded as unavailable and the checks behind it become `error`. Nothing turns green because evidence is missing.
3. **RBAC is enumerated:** `restrict-rbac-least-privilege` rejects wildcards. `secrets` is absent on purpose. When a source is added, test it with `kubectl auth can-i --as=system:serviceaccount:security:isms-collector`, not with the admin kubeconfig.
4. **The Robot account is not read-only:** Hetzner documents no narrower one, and it can also reset, reinstall and cancel the server. That is why it has its own 1Password item, Secret and stage. In Robot, ordering is switched off for it and logins are only accepted from the public address the cluster uses for outgoing traffic and from the home network; if the cluster's address changes, the stage reports an HTTP error until Robot is updated. Do not mount the Secret anywhere else, and do not let the stage run code from another repository. After a leak, change the webservice password in Robot. A failed login is not retried, because Robot blocks the address after three.

## Common operations
- **Run it now:** `kubectl -n security create job --from=cronjob/isms-collector-v2 isms-collector-manual`
- **Logs:** `kubectl -n security logs job/<name> --all-containers`
- **Pause:** `kubectl -n security patch cronjob isms-collector-v2 -p '{"spec":{"suspend":true}}'`

**Install or update the summary script on the firewall:** some values (firmware, backups, WireGuard) are only readable on the OPNsense itself. A script from `isms/tooling` writes them to a log that the Wazuh agent ships. After a bump of the `&tooling` commit that touches `hosts/opnsense/`, and after a major upgrade of OPNsense, run from the Mac:

```bash
just opnsense isms --check
just opnsense isms
```

It also sets the SSH warning banner and the message after the login (`opnsense/files/`). Because of the banner, OPNsense permanently shows the notice "OpenSSH config override". The script comes from the commit the collector is pinned to, over your own SSH login, and asks for the sudo password: the authentik password and a fresh TOTP code, joined by a semicolon (`password;123456`). authentik accepts each code once, so the playbook calls sudo only once; wait for a new code before the second command. The cluster holds no login for this. Set `OPNSENSE_USER` if the login name differs from the one in `~/.ssh/config`. It needs a clone of `isms/tooling` (`ISMS_TOOLING_DIR`, default `~/Documents/Repositories/isms/tooling`).
