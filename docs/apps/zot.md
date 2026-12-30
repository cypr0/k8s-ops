# Zot

> **Namespace**  `registry`
> **Source**     plain manifests (`kubernetes/apps/registry/zot/`), image `ghcr.io/project-zot/zot`
> **Hostname**   none. Pods: `zot.registry.svc.cluster.local:5000`, nodes: `127.0.0.1:30500`

## What it does here
Pull-through cache for container images. Nodes and Trivy ask it first; it fetches what it does not have from the public registry and keeps it. An image is therefore downloaded once instead of once per node and scan. The reason was Docker Hub's limit for anonymous pulls, which made Trivy's scan jobs fail on 2026-12-30.

It decides nothing about versions: tags and digests come from Git and Renovate. Nobody can push to it.

## Architecture at a glance
- **Depends on:** CoreDNS, the NFS storage, the internet, ExternalSecret → 1Password item `dockerhub`. No database.
- **Depended on by:** nothing that would stop without it. Every client falls back to the public registry.

```
containerd on a node:  1. Spegel (another node has it)  2. Zot  3. public registry
Trivy scan job:        1. Zot                           2. public registry
```

Registries it covers: docker.io, ghcr.io, quay.io, registry.k8s.io, mirror.gcr.io, reg.kyverno.io, docker.elastic.co, docker.dragonflydb.io, cr.fluentbit.io. Each has its own path (`/v2/docker.io/...`), so images with the same name cannot be mixed up.

Not covered: Flux (Helm charts and OCI artifacts), Trivy's server (its vulnerability database comes from mirror.gcr.io, which has no such limit), jobs inside CI pods, and Talos installer images.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/registry/zot/app/config.json` | Upstream registries, access, retention |
| `kubernetes/apps/registry/zot/app/deployment.yaml` | The one pod |
| `kubernetes/apps/registry/zot/app/externalsecret.yaml` | Docker Hub login |
| `kubernetes/apps/registry/zot/app/service.yaml` | Cluster IP for pods, NodePort 30500 for the nodes |
| `kubernetes/apps/registry/zot/app/ciliumnetworkpolicy.yaml` | In: nodes, Trivy scan jobs, Prometheus. Out: DNS, internet on 443 |
| `kubernetes/apps/registry/zot/app/pvc.yaml` | Cache volume |
| `talos/patches/all/80-registry-mirrors.yaml` | Tells containerd to ask Zot |
| `kubernetes/apps/kube-system/spegel/app/helmrelease.yaml` | `mirroredRegistries`, puts Spegel before Zot |
| `kubernetes/apps/security/trivy/app/helmrelease.yaml` | `configFile`, sends scan jobs to Zot |

**The list of registries is in four places** (the last three and `config.json`). A registry missing in one of them still works, only without the cache.

## Secrets
`zot` (ExternalSecret) reads `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` from the 1Password item `dockerhub` and writes them into the file named by `credentialsFile` in `config.json`. The token may only read public repositories. All other registries are used without a login. If Docker Hub refuses the token (expired, deleted), Zot gets no new images from there and the clients fall back to Docker Hub without a login.

## Why it cannot block the cluster
- **Address of the nodes is 127.0.0.1.** Cilium answers the NodePort there on every node. Before Cilium runs, or while Zot has no ready pod, the connection is refused at once and containerd uses the public registry. With the cluster IP, packets would leave towards the router during a boot and wait for a timeout.
- **`skipFallback` is not set**, so the public registry always stays the last choice.
- **Zot's own image** and those of Cilium, CoreDNS and the NFS driver are pulled the same way, so a cold start works without it.
- **Exception:** if the node running Zot dies without shutting down, pulls on the other nodes can hang for up to 30 seconds per request until Kubernetes marks the pod as not ready (under a minute). A wrong network policy has the same effect, but permanently.

## Routing & access
- Reading needs no login, writing is refused (`accessControl` in `config.json`).
- Plain HTTP inside the cluster, as with Spegel. containerd verifies the content of images pinned by digest.
- The NodePort is not reachable from the LAN: `externalTrafficPolicy: Local` keeps the sender's address, and the network policy admits only nodes.

## Storage
- PVC `zot` on `zfs-nfs`, in no backup. All images of the cluster together are about 26 GB (2026-12-30).
- NFS does not enforce the size of the claim. Images and tags nobody pulled for 30 days are deleted, once a day. If one of them is needed again, it is fetched again.
- Only the architecture that is actually pulled is stored.

## Known quirks
- **`http.compat: docker2s2` is required.** Without it, Zot refuses every image in the older Docker format, which includes many on quay.io, registry.k8s.io and docker.elastic.co.
- **After every change of the Talos config, restart Spegel.** Talos then rewrites containerd's registry directory and removes Spegel's entries. Pulls keep working through Zot, but not from other nodes. A reboot restores the entries by itself.
- **A moved tag arrives up to an hour late** (`manifestCheckInterval`). Digests are not affected.
- **If a public registry is down,** cached images are still served; the first request for a tag then takes up to about 10 seconds.

## Common operations
Is it used? The repositories it holds:
```bash
kubectl get --raw /api/v1/namespaces/registry/services/zot:5000/proxy/v2/_catalog
```

Turn it off quickly (all clients fall back at once):
```bash
flux suspend kustomization zot -n registry && kubectl scale deployment zot -n registry --replicas=0
```

Turn it on again: `flux resume kustomization zot -n registry`.

Add a registry: extend all four lists above, apply the Talos patch, restart Spegel.

Rotate the Docker Hub token: replace it in 1Password. External Secrets picks it up within an hour, and Reloader restarts the pod.

### Rollout to the nodes
The cache and Trivy need only Flux. For the nodes, one at a time, starting with a worker; no reboot:

1. Check that the node reaches Zot (from the Cilium pod on that node, which shares its network):
   `kubectl exec -n kube-system <cilium-pod> -c cilium-agent -- bash -c 'exec 3<>/dev/tcp/127.0.0.1/30500; printf "GET /v2/ HTTP/1.0\r\n\r\n" >&3; head -1 <&3'` must print `200 OK`.
2. `talosctl -n <ip> patch machineconfig --mode no-reboot --patch @talos/patches/all/80-registry-mirrors.yaml`
3. Once all nodes are done, restart Spegel: `kubectl rollout restart daemonset spegel -n kube-system`
4. Check: `talosctl -n <ip> read /etc/cri/conf.d/hosts/docker.io/hosts.toml` names port 30020 (Spegel) first, then 30500 (Zot).

Use `talosctl patch`, not `just talos apply-node`, as long as `talos/topf.yaml` names a newer Kubernetes version than the cluster runs: `apply-node` would start that upgrade.

### Rollback
- At once: turn it off as above. The nodes need no change.
- For good: revert the commits, then on each node remove the nine `RegistryMirrorConfig` documents with `talosctl -n <ip> edit machineconfig --mode no-reboot`, and restart Spegel.

---
_Cite every non-obvious claim with a repo-root-relative file path (e.g. `kubernetes/apps/security/authentik/app/helmrelease.yaml`), not a bare filename — this doc lives under `docs/apps/`, so relative paths must resolve from there._
