# k8s-ops

A single Kubernetes cluster, homelab-run, deployed with [Talos Linux](https://github.com/siderolabs/talos) and managed entirely through GitOps with [Flux](https://github.com/fluxcd/flux2). Everything the cluster runs — infrastructure, security tooling, and applications — is declared in this repo and reconciled automatically; nothing is applied by hand.

Originally scaffolded from [onedr0p/cluster-template](https://github.com/onedr0p/cluster-template) (credit where due — see [Acknowledgements](#-acknowledgements)), it has since grown into its own thing: 7 nodes, about 60 applications, and an in-repo documentation system (see [Documentation](#-documentation) below) covering every app plus every notable incident.

## 🧱 Stack

| Layer | Component |
| --- | --- |
| OS | [Talos Linux](https://github.com/siderolabs/talos) — immutable, API-managed, no SSH |
| GitOps | [Flux](https://github.com/fluxcd/flux2) |
| CNI | [Cilium](https://github.com/cilium/cilium) (kube-proxy replacement, native routing) |
| DNS | [CoreDNS](https://github.com/coredns/coredns) (cluster), [k8s_gateway](https://github.com/k8s-gateway/k8s_gateway) (home split-DNS) |
| Ingress | [Envoy Gateway](https://github.com/envoyproxy/gateway) (Gateway API) + [Cloudflare Tunnel](https://github.com/cloudflare/cloudflared) |
| Secrets | [SOPS](https://github.com/getsops/sops) (infra bootstrap secrets) + [External Secrets](https://external-secrets.io/) backed by 1Password Connect (app credentials) |
| Storage | [csi-driver-nfs](https://github.com/kubernetes-csi/csi-driver-nfs) (ZFS-backed NFS) |
| Databases | [CloudNativePG](https://cloudnative-pg.io/) (Postgres), [Dragonfly](https://github.com/dragonflydb/dragonfly) (Redis-compatible cache) |
| Backups | [Velero](https://velero.io/) + Kopia, off-site to S3 |
| Security | [Kyverno](https://kyverno.io/), [Falco](https://falco.org/), [Trivy Operator](https://github.com/aquasecurity/trivy-operator) |
| Observability | [kube-prometheus-stack](https://github.com/prometheus-operator/kube-prometheus-stack), [Grafana](https://grafana.com/), [Loki](https://grafana.com/oss/loki/) + [Alloy](https://grafana.com/oss/alloy/), [Gatus](https://gatus.io/) |
| Identity | [Authentik](https://goauthentik.io/) — OIDC SSO in front of every user-facing app |
| Mail | [Mailu](https://mailu.io/) — SMTP/IMAP + Roundcube webmail, own public LoadBalancer IP (raw TCP mail protocols bypass Envoy/Cloudflare Tunnel) |
| Dependency automation | [Renovate](https://www.mend.io/renovate) |

## 🖥️ Topology

3 control-plane + 4 worker nodes, all Talos, all capable of running workloads (control-plane nodes are tainted against non-critical scheduling — see `talos/patches/control-plane/10-cluster.yaml.tpl`).

## 📁 Repository layout

```
talos/        Talos machine config (topf): topf.yaml and patches/
kubernetes/   Flux-managed cluster state — apps/, components/, bootstrap Kustomizations
docs/         Per-app documentation + incident postmortems (see below)
bootstrap/    One-time cluster-bootstrap secrets/manifests
```

## 📚 Documentation

This repo maintains its own operational documentation under [`docs/`](docs/), written and updated as an ongoing, human-reviewed campaign (contract at [`docs/prompts/app-docs-campaign.md`](docs/prompts/app-docs-campaign.md)):

- [`docs/apps/`](docs/apps/) — one file per application: what it does *in this cluster*, its dependencies, secrets (structure only, never values), routing, storage, and known operational quirks.
- [`docs/incidents/`](docs/incidents/) — postmortems for notable incidents: root cause, timeline, what was tried, the fix, and a runbook for next time.

Every doc is required to ground its claims in an actual file path in this repo, and every doc (create or update) passes a mandatory secret/sensitive-info gate before being committed — see `docs/prompts/app-docs-campaign.md` §3.

## 🚀 Rebuilding / bootstrapping

Tooling is pinned via [mise](https://mise.jdx.dev/) (`.mise.toml`) — `mise install` gets every CLI (`talosctl`, `topf`, `flux2`, `helm`, `sops`, etc.) at the exact versions this repo expects.

```sh
just init             # generate cluster.toml, age key, deploy key from samples
just configure        # render kubernetes/ + talos/ config from cluster.toml
just bootstrap talos  # install Talos across all nodes, fetch kubeconfig
just bootstrap apps   # install cilium/coredns/flux, sync to repo state
```

Talos node config changes go through [topf](https://postfinance.github.io/topf/) (`talos/topf.yaml` and [`talos/patches/`](talos/patches/README.md)):

```sh
just talos diff                   # what would change on the nodes (changes nothing)
just talos apply-node <name|ip>   # shows the diff, asks, applies without reboot where possible
just talos upgrade-check          # cluster health + what an upgrade would do (changes nothing)
just talos upgrade-all            # rolling Talos + Kubernetes upgrade, see docs/talos-upgrade.md
```

## 🛟 Disaster recovery

[k8s-dr](https://github.com/cypr0/k8s-dr) restores the most important services (Nextcloud, Paperless-ngx, n8n, Authentik and their Postgres databases) from the off-site backups on a single rented VM, for the day the Proxmox host is gone. It reads its manifests from this repo's `main` branch, so a change to one of these apps also changes the restore. The first unattended drill took 19 minutes ([drill reports](https://github.com/cypr0/k8s-dr/blob/main/docs/drills.md)).

## 🐛 Debugging

```sh
flux get sources git -A && flux get ks -A && flux get hr -A   # reconciliation state
kubectl -n <ns> get pods -o wide                              # is it scheduled/running
kubectl -n <ns> logs <pod> -f                                 # what's it saying
kubectl -n <ns> describe <resource> <name>                    # events + conditions
```

If the app has a doc under `docs/apps/`, check its "Known quirks" section first — several past incidents have exact reproduction/runbook steps already written down.

## 🙏 Acknowledgements

Scaffolded from [onedr0p/cluster-template](https://github.com/onedr0p/cluster-template) — the Talos/Flux/SOPS bootstrap tooling (`justfile`, `topf` integration, `mise`-pinned CLIs) is still substantially theirs. If you're starting a similar cluster from scratch, that template is the right place to begin, not this repo.
