# Envoy Gateway

> **Namespace**  `network`
> **Source**     OCI Helm chart `oci://mirror.gcr.io/envoyproxy/gateway-helm` (`kubernetes/apps/network/envoy-gateway/app/ocirepository.yaml`)
> **Hostname**   None of its own — it's the cluster's Gateway API controller. It defines the two Gateways every other app's `HTTPRoute` attaches to: `envoy-external` (public) and `envoy-internal` (LAN/VPN and in-cluster) (`kubernetes/apps/network/envoy-gateway/app/envoy.yaml`).

## What it does here
This is the cluster's sole Gateway API implementation: one `GatewayClass`/`EnvoyProxy` pair plus the two `Gateway` resources (`envoy-external`, `envoy-internal`) that every `HTTPRoute` in the repo attaches to. The `envoy-gateway` HelmRelease deploys only the *controller*; the controller in turn creates the Envoy proxy data-plane Deployments/Services itself (`provider.kubernetes.deploy.type: GatewayNamespace`) — there's no `deployment.yaml` for the proxy pods in this repo because they're generated, not authored.

## Architecture at a glance
- **Depends on:** cert-manager's wildcard `Certificate` for the TLS secret both Gateways' HTTPS listeners reference (`kubernetes/apps/network/envoy-gateway/app/certificate.yaml` — see `docs/apps/cert-manager.md`); Cloudflare Tunnel as the public ingress path into `envoy-external`; kube-apiserver, which the controller watches for Gateway API resources. No ExternalSecret of its own.
- **Depended on by:** every app with an `HTTPRoute`/embedded chart route pointing at `envoy-external` or `envoy-internal`: `flux-instance`, `wazuh`, `gatus`, `grafana`, `collabora`, `nextcloud`, `whiteboard`, `open-webui`, `paperless-ngx`, `immich`, `authentik`, `n8n`, `gitlab`, `calendar-public`, `wkd`, `blog` (all via standalone `httproute.yaml` files), plus `echo`, whose `app-template` chart embeds its route directly in `helmrelease.yaml`. If the controller or its `EnvoyProxy` data-plane pods go down, every one of these loses ingress simultaneously. New backends must be added to the shared `envoy-proxy` `CiliumNetworkPolicy` (`ciliumnetworkpolicy.yaml`) on *both* sides — egress (envoy → backend) and ingress (backend → envoy, for the backend's own OIDC discovery/token calls) — commit `e82f544` documents Immich being missed on first rollout as the concrete example.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/network/envoy-gateway/app/envoy.yaml` | `EnvoyProxy` (data-plane sizing/HPA), `GatewayClass`, both `Gateway`s, one `BackendTrafficPolicy` and `ClientTrafficPolicy` per Gateway, and the cluster-wide HTTP→HTTPS `https-redirect` `HTTPRoute` |
| `kubernetes/apps/network/envoy-gateway/app/helmrelease.yaml` | Controller chart values: resources, `GatewayNamespace` deploy mode |
| `kubernetes/apps/network/envoy-gateway/app/ocirepository.yaml` | Chart version pin, 15m poll |
| `kubernetes/apps/network/envoy-gateway/app/certificate.yaml` | The one wildcard `Certificate` both Gateways' HTTPS listeners reference |
| `kubernetes/apps/network/envoy-gateway/app/ciliumnetworkpolicy.yaml` | Two `CiliumNetworkPolicy` objects: `envoy-gateway` (controller, xDS server) and `envoy-proxy` (data plane, per-backend allow-list) |
| `kubernetes/apps/network/envoy-gateway/app/podmonitor.yaml` | Scrapes proxy pods' `/stats/prometheus` |

## Secrets
None. No `externalsecret*.yaml` exists under this app's directory. The only secret-shaped object involved is the `${SECRET_DOMAIN/./-}-production-tls` `Secret`, produced by cert-manager's `Certificate` and referenced by name only — never its content — in both Gateways' `listeners[].tls.certificateRefs`.

## Routing & access
- **`envoy-external`**: public Gateway, `LoadBalancer` IP pinned via `lbipam.cilium.io/ips`, `allowedRoutes.namespaces.from: All`. Reached from outside via Cloudflare Tunnel forwarding to `envoy-external.network.svc:443`, or directly against the LB IP as a fallback path.
- **`envoy-internal`**: internal Gateway with its own `LoadBalancer` IP for LAN/VPN clients, not reachable through the tunnel. Also used by in-cluster OIDC clients (the Wazuh dashboard and its indexer, Grafana, Gatus, Paperless, Open WebUI, Nextcloud, Collabora, kube-apiserver) that need to reach Authentik or another backend without bouncing off the public Cloudflare hairpin — CoreDNS split-horizon resolves the relevant hostnames straight to this Gateway's ClusterIP in-cluster.
- **`https-redirect` `HTTPRoute`**: attached to the `http` listener of *both* Gateways, 301-redirects everything to HTTPS.
- **CiliumNetworkPolicy `envoy-gateway`** (controller): ingress only from `envoy` data-plane pods on `:18000` (xDS gRPC — proxy pods pull their listener/cluster config from the controller; without this rule every proxy pod is `1/2 Ready` and both Gateways have zero healthy backends) and from Prometheus on `:19001`.
- **CiliumNetworkPolicy `envoy-proxy`** (data plane) is enforced **post-DNAT**: the `Service`s map `80→10080` and `443→10443` on the container, so every ingress rule allows container ports `10080`/`10443`, not `80`/`443` — using the service ports "silently dropped everything." Both LB `Service`s are `externalTrafficPolicy: Local` (`kubernetes/apps/network/envoy-gateway/app/envoy.yaml`), so LAN/VPN traffic reaches the Envoy pod on the L2-lease node without SNAT and arrives as `world` with the real client IP. The `world` rule (TCP `10080`/`10443`, plus UDP `10443` for HTTP/3) is therefore the LAN path. `remote-node` stays allowed for host-namespace callers. It used to carry all LAN traffic, back when the Services were `Cluster` and Cilium SNATed to the node IP (`loadBalancer.mode: snat`).
- **`ClientTrafficPolicy`** (one per Gateway, because Envoy Gateway rejects a second policy of the same type on a Gateway as Conflicted): TLS floor `1.2`, ALPN `h2`/`http/1.1`, HTTP/3 enabled (explains the UDP `10443` CNP rule above), trusts `X-Forwarded-For` only from the pod CIDR. Only `envoy-external` adds `connectionLimit: 1024` (per proxy pod) and `requestHeadersReceivedTimeout: 10s` (slowloris).
- **`BackendTrafficPolicy`** (one per Gateway): response compression (Zstd/Brotli/Gzip), 2 retries on connection reset, and **`requestTimeout: 0s` — no request timeout at all**, on every route through either Gateway. Only `envoy-external` adds a local rate limit of 6000 requests/minute, counted per route and per proxy pod — check it first if a public client sees 429.

### Client IP (X-Forwarded-For)
Envoy itself resolves the client IP correctly (the `ClientTrafficPolicy` trusts XFF only from `10.42.0.0/16`, so it takes the rightmost entry no pod added). But it forwards XFF as received and only appends the peer. It also passes `X-Real-IP`, `Forwarded`, `True-Client-IP` and `X-Client-IP` through untouched. Here is what a backend receives (measured 2026-10-17 against the `echo` app):
- **Cloudflare path** (`*.${SECRET_DOMAIN}` → cloudflared → `envoy-external`): XFF is `<client-supplied…>,<real IP>,<cloudflared pod IP>`, because Cloudflare keeps a client-supplied XFF and appends. Cloudflare rejects a client-sent `CF-Connecting-IP` with a 403. On this path a client-sent `X-Real-IP` gets stripped, and `Forwarded` passes through.
- **LAN/VPN path** (split DNS → LB `192.168.10.101`/`.103`): XFF is `<client-supplied…>,<client IP>`, and every other header passes through verbatim. The Services are `externalTrafficPolicy: Local`, so the appended address is the client's own. (The measurement of 2026-10-17 predates that setting and saw the node IP instead.)

GitLab's route applies the same overwrite (`gitlab/gitlab/app/httproute.yaml`).

An app that takes the **leftmost** XFF entry, or `X-Real-IP`, or that trusts `192.168.0.0/16` as proxies, therefore logs or rate-limits by an IP the client chose. Routes for those apps carry a rule-level `RequestHeaderModifier` that sets `X-Forwarded-For` (and `X-Real-IP`) to `%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%`. That is the address Envoy resolved, and Envoy Gateway passes the `%…%` command operator through verbatim. Per app (audited 2026-10-17 against the running versions):

| App | How it picks the IP | Spoofable before | Route overwrite |
| --- | --- | --- | --- |
| authentik 2026.8.4 | leftmost XFF from a trusted peer; reads no `X-Real-IP` | yes, Internet + LAN | yes, XFF (`security/authentik/app/httproute.yaml`, cypr0/k8s-ops#203) |
| Grafana 13.2.4 | `X-Real-IP`, else leftmost XFF, no trust check | yes, LAN (internal only); verified live | yes, XFF + X-Real-IP |
| Open WebUI 0.12.3 | uvicorn `--forwarded-allow-ips '*'` → leftmost XFF | yes, LAN (internal only) | yes |
| Paperless-ngx 3.3.2 | django-auditlog: leftmost XFF; allauth rate limits: `XFF[-PAPERLESS_ALLAUTH_TRUSTED_PROXY_COUNT]` | yes, LAN (internal only); checked in-pod | yes, plus `PAPERLESS_ALLAUTH_TRUSTED_PROXY_COUNT: 1` |
| Immich 3.3.3 | Express `trust proxy` loopback+linklocal+uniquelocal → skips the 192.168 node IP | yes, LAN only | yes |
| Nextcloud 35.0.2 | rightmost entry not in `trusted_proxies` (`10.0.0.0/8`), XFF only | no; checked in-pod with the live config | no, the full chain is fine |
| Collabora 26.04 | only IP rule in use is `post_allow` for `convert-to` (admin console disabled). Older coolwsd required *every* XFF hop to be allowed; not re-checked at 26.04 (source lives on Gerrit) | probably no; forging only adds hops | no |
| Mailu front (cloudflared → front directly, not via Envoy) | nginx `real_ip_header X-Forwarded-For` without `set_real_ip_from` → TCP peer, passed on as `X-Real-IP` | no. But every Internet user shares the cloudflared pod's /24 rate-limit bucket | n/a |
| whiteboard, Gatus, flux webhook, Wazuh dashboard | no client-IP logic | no | no |

A residual risk remains: any pod in `10.42.0.0/16` can still forge XFF through Envoy, because those addresses are trusted.

## Storage
No PVCs — the controller and proxy pods are stateless; all Gateway API config is reconciled live from the `Gateway`/`HTTPRoute`/`EnvoyProxy` CRs via xDS. `HTTPRoute` and `CiliumNetworkPolicy` objects are listed in `excludedResources` of every Velero schedule; they are restored from Git by Flux.

## Known quirks
- **`externalTrafficPolicy: Local` depends on Cilium >= 1.20.2.** From that version, a node only runs for a Local `Service`'s L2-announcement lease while it hosts a live (Active or Terminating) Envoy pod, so the VIP follows the pods. Older Cilium lets a node without a backend win the lease and blackhole the VIP (the Mailu incident on 1.20.1). The cost is that the lease moves whenever the lease node's Envoy pod goes away (rollouts, HPA scale-in, drains). That means roughly 2 s of LAN/VPN reconnects per move. Cloudflare traffic uses the ClusterIP and is unaffected. LAN traffic for a gateway lands on that one pod, not spread by Maglev.
- **`requestTimeout: 0s` applies to both Gateways, not per route.** Every request has no server-side timeout unless a per-route `BackendTrafficPolicy` overrides it — a hung backend won't be cut off by Envoy itself.
- **Envoy proxy pods have no Deployment manifest in this repo.** `provider.kubernetes.deploy.type: GatewayNamespace` means the controller creates them dynamically per-`GatewayClass`; anything you'd normally check in a `deployment.yaml` (replicas, resource overrides) instead lives in the `EnvoyProxy` CR — HPA 2–4 replicas at 70% CPU, memory capped at 1Gi.
- **`shutdown.drainTimeout: 180s`** — proxy pods wait up to 3 minutes to drain in-flight connections before terminating; relevant when reasoning about how long a node drain or rolling restart of the proxy Deployment takes.
- **The TLS cert both Gateways use is deliberately short-lived** (`duration: 160h`, ~6.7 days) as a fail-fast canary for the ACME pipeline, not a normal 90-day cert — full rationale in `certificate.yaml` and `docs/apps/cert-manager.md`. Any expiry monitoring on this cert must use that short window.
- **No explicit Flux `dependsOn` from this Kustomization onto `cert-manager`**, despite both HTTPS listeners requiring cert-manager's `Certificate` to exist first — same gap noted from the other side in `docs/apps/cert-manager.md`. Ordering currently relies on cert-manager reconciling first in practice.

## Common operations
- Upgrade chart version: bump `tag` in `ocirepository.yaml`, commit, push (`OCIRepository` polls every 15m, or force with `flux reconcile ocirepository envoy-gateway -n network` then `flux reconcile helmrelease envoy-gateway -n network`).
- Change data-plane sizing/HPA bounds: edit `EnvoyProxy.spec.provider.kubernetes.envoyHpa`/`envoyDeployment` in `envoy.yaml`, commit, push.
- Pause reconciliation: `flux suspend kustomization envoy-gateway -n flux-system` / `flux suspend helmrelease envoy-gateway -n network`.
- Diagnose a proxy pod stuck `1/2 Ready`: check it can reach the controller on `:18000` (xDS) — this is the #1 cause per the in-file CNP comment.

## TODOs / unknowns
- The controller (`envoyGateway`) Deployment's replica count/HPA isn't set in `helmrelease.yaml` (only `resources` is overridden) — presumably the chart default, not verified against the chart's `values.yaml` for this doc.
- Whether the missing `dependsOn` between `envoy-gateway` and `cert-manager` has ever caused a real bootstrap-ordering failure is unverified — no incident doc references it as of this writing.

---
_Cite every non-obvious claim with a repo-root-relative file path (e.g. `kubernetes/apps/security/authentik/app/helmrelease.yaml`), not a bare filename — this doc lives under `docs/apps/`, so relative paths must resolve from there._
