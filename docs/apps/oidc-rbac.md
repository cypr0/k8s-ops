# OIDC RBAC

> **Namespace**  security
> **Source**     plain manifests (no HelmRelease) — `kubernetes/apps/security/oidc-rbac/app/`
> **Hostname**   n/a — this app is RBAC objects, not a workload

## What it does here
Binds Authentik's `k8s-admins` OIDC group to Kubernetes' built-in `cluster-admin` ClusterRole via one `ClusterRoleBinding` (`kubernetes/apps/security/oidc-rbac/app/clusterrolebinding.yaml`). It's the RBAC-side half of human SSO login to the Kubernetes API server — the other half is the apiserver's own OIDC flags and the Authentik OAuth2 provider that issues the tokens. It is the only gate between "member of an Authentik group" and full cluster-admin.

A second, read-only tier (`agent-readonly.yaml`) is for AI agents: the group `agents:readonly` gets the built-in `view` role plus the cluster-wide and custom resources `view` leaves out. No secrets, no `exec`, no port-forward, no writes.

## Architecture at a glance
- **Depends on:**
  - kube-apiserver's OIDC auth flags (`talos/patches/control-plane/10-cluster.yaml.tpl`, a `KubeAuthenticationConfig` document carrying an `AuthenticationConfiguration`: audience `kubernetes`, username claim `preferred_username`, groups claim `groups`, both prefixed `oidc:`; Talos 1.14 rejects the old `--oidc-*` flags. The same document narrows anonymous access to `/livez`, `/readyz` and `/healthz`) — this is what turns a validated ID token's `groups` claim into the literal `oidc:<name>` Group identity Kubernetes RBAC sees.
  - Authentik's `kubernetes-oidc` OAuth2Provider and `k8s-admins` Group, provisioned by the `kubernetes-oidc` blueprint (`kubernetes/apps/security/authentik/app/blueprints/08-kubernetes-oidc.yaml`) — the `kubernetes-scope-mapping` custom scope in that blueprint is what puts `groups = [group.name for group in request.user.ak_groups.all()]` into the token in the first place.
- **Depended on by:** nothing in-cluster — this is a leaf manifest consumed only by kube-apiserver's RBAC authorizer at request time, not referenced by any other app.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/security/oidc-rbac/app/clusterrolebinding.yaml` | `ClusterRoleBinding` `oidc-k8s-admins` |
| `kubernetes/apps/security/oidc-rbac/app/agent-readonly.yaml` | `ClusterRole` `agent-readonly` and two bindings (this role and `view`) for the group `agents:readonly` |
| `kubernetes/apps/security/oidc-rbac/app/kustomization.yaml` | Kustomize resource list |
| `kubernetes/apps/security/oidc-rbac/ks.yaml` | Flux `Kustomization`, `interval: 1h`, `prune: true` |

## Secrets
None. No `ExternalSecret` in this app's directory — the OIDC client itself is a *public* client (no client secret; PKCE-based), configured entirely on the Authentik side (`kubernetes/apps/security/authentik/app/blueprints/08-kubernetes-oidc.yaml`, `client_type: public`).

## Routing & access
No `HTTPRoute` or `CiliumNetworkPolicy` — this app exposes nothing over the network itself. The access path it grants:
1. A user authenticates to Authentik and requests a token from the `kubernetes` application (`meta_launch_url: https://k8s.${SECRET_DOMAIN}:6443` per the blueprint, though the actual sign-in typically happens via a `kubectl`/`kubelogin`-style OIDC plugin rather than a browser hitting that URL directly).
2. The ID token's `groups` claim includes every Authentik group the user belongs to (from the `kubernetes-scope-mapping` scope mapping).
3. kube-apiserver validates the token against issuer `https://id.${SECRET_DOMAIN}/application/o/kubernetes/` and audience `kubernetes` (`talos/patches/control-plane/10-cluster.yaml.tpl`), then prefixes the username and each group with `oidc:`.
4. If the resulting identity includes group `oidc:k8s-admins`, this `ClusterRoleBinding`'s subject match grants `cluster-admin` — cluster-wide, no scoping.

This is explicitly **additive**, not a replacement: the comment in `talos/patches/control-plane/10-cluster.yaml.tpl` (above `KubeAuthenticationConfig`) states the Talos-generated client-cert admin kubeconfig keeps working as a break-glass fallback.

Only admin identities (username ending in `-cmd`) can sign in to the `kubernetes` application at all (`blueprints/12-cisotop-family.yaml`). Membership in the `k8s-admins` Authentik group is **not managed by this app or by GitOps at all** — the blueprint's own comment says membership is added manually via the Authentik UI (Directory > Groups > k8s-admins > Users) after the blueprint reconciles. Anyone added there gets full `cluster-admin` the next time they authenticate.

## Storage
None.

## Known quirks
- **The read-only tier is a guard rail, not a wall.** Nobody is a member of `agents:readonly`. An admin login impersonates it, so whoever can use that login can also drop the impersonation. It prevents accidental changes and shows agent requests separately in the audit log (`impersonatedUser`). A hard boundary would need an identity of its own.
- **Access grant lives outside git.** Because Authentik group membership is UI-managed, reviewing "who currently has cluster-admin via OIDC" requires checking Authentik directly — it's invisible to `git log` or `flux diff`.
- **Short-lived tokens.** The `kubernetes-oidc-provider` in the blueprint sets `access_token_validity: minutes=10` / `refresh_token_validity: days=30` — an interactive `kubectl` session will exercise the OIDC refresh flow frequently.

## Common operations
- **Log in with kubectl or k9s:** the `oidc@kubernetes` context in `~/.kube/config` runs `kubectl oidc-login get-token` with `--listen-address=127.0.0.1:18000` and a self-signed certificate for `localhost` (`--local-server-cert`, `--local-server-key`), which the Mac has to trust. Address and port must match `redirect_uris` in the blueprint. Test: `kubectl --context oidc@kubernetes auth whoami`.
- **Emergency login without authentik:** the admin certificate is kept in 1Password, not on the Mac. Put it back as `kubeconfig` in the main checkout, run `ADMIN_KUBECONFIG=$PWD/kubeconfig kubectl …`, delete it afterwards. `talos/upgrade.sh` needs it too; bootstrap creates a new one.
- **Work read-only (agents):** `kubectl --as=agent --as-group=agents:readonly …`, or a context whose user entry has `as: agent` and `as-groups: ["agents:readonly"]`. Test: `kubectl --as=agent --as-group=agents:readonly auth can-i get secrets -A` must answer `no`.
- **Grant/revoke cluster-admin:** add or remove the user from Authentik's `k8s-admins` group (Directory > Groups > k8s-admins > Users in the Authentik UI) — no change to this repo required.
- **A new CRD is not readable for agents:** add its group and resources to `agent-readonly.yaml`. Wildcards are not used, so nothing becomes readable by accident.
- **Force reconcile:** `flux reconcile kustomization oidc-rbac -n security` (`interval: 1h` per `ks.yaml`).

## TODOs / unknowns
- Single commit in this app's history (`fef017b`, 2026-07-04) — no evidence yet of this binding being exercised against a live login or touched by any incident.

---
_Cite every non-obvious claim with a repo-root-relative file path (e.g. `kubernetes/apps/security/authentik/app/helmrelease.yaml`), not a bare filename — this doc lives under `docs/apps/`, so relative paths must resolve from there._
