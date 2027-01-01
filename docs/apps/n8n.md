# n8n

> **Namespace**  n8n
> **Source**     `ghcr.io/bjw-s-labs/helm/app-template` (`kubernetes/apps/n8n/n8n/app/ocirepository.yaml`); images `docker.io/n8nio/n8n` + `docker.io/n8nio/runners` (same version, grouped in `.renovaterc.json5`)
> **Hostname**   `n8n.${SECRET_DOMAIN}` on `envoy-internal` only (LAN/VPN)

## What it does here
Workflow automation (Community edition), added 2026-12-13 to take over the Paperless document pipeline that hermes-agent used to run, and to file receipts from mail into Paperless. Workflows run from n8n's database; exports are kept in `kubernetes/apps/n8n/n8n/workflows/` (see its `README.md`).

## Architecture at a glance
- **Depends on:** CNPG `postgres` cluster (database `n8n`, managed role `n8nusr`), external-secrets (1Password item `n8n`), Envoy Gateway (`envoy-internal`), and for the Assistant the n8n sandbox service on the sandbox VM ([n8n-sandbox.md](n8n-sandbox.md)) plus OpenRouter.
- **Depended on by:** Paperless (its "document added" workflow calls an n8n webhook). Workflow targets are the Paperless API, Mailu (IMAP and CalDAV), Gotenberg and Nextcloud WebDAV; workflows may also use Firecrawl (`http://firecrawl-api.open-webui.svc.cluster.local:3002`, `/v2/search` and `/v2/scrape`). Each new caller or target needs its CiliumNetworkPolicy rule.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/n8n/n8n/app/helmrelease.yaml` | One pod: `app` (n8n) + `runners` (external task runner for the Code node) |
| `kubernetes/apps/n8n/n8n/app/externalsecret.yaml` | `n8n-secret` (encryption key, DB password from 1Password) and `n8n-runners-secret` (generated runner token) |
| `kubernetes/apps/n8n/n8n/app/externalsecret-openrouter.yaml` | `n8n-openrouter-secret`: OpenRouter key as `CREDENTIALS_OVERWRITE_DATA` and `OPENROUTER_API_KEY` (mounted `optional: true`) |
| `kubernetes/apps/n8n/n8n/app/externalsecret-sandbox.yaml` | `n8n-sandbox-secret`: `N8N_SANDBOX_SERVICE_API_KEY` for the sandbox VM (mounted `optional: true`) |
| `kubernetes/apps/n8n/n8n/app/configmap-sandbox-ca.yaml` | CA of the sandbox VM's TLS proxy, mounted at `/etc/n8n-sandbox/ca.crt` for `NODE_EXTRA_CA_CERTS` |
| `kubernetes/apps/n8n/n8n/app/httproute.yaml` | `n8n.${SECRET_DOMAIN}` → :5678 on `envoy-internal` |
| `kubernetes/apps/n8n/n8n/app/ciliumnetworkpolicy.yaml` | Ingress from Envoy, Paperless, Prometheus, Gatus, kubelet; egress DNS, Postgres, sandbox VM `192.168.50.10:8443`, Paperless, Mailu, Gotenberg, Nextcloud, tavily-search, Firecrawl, world 80/443 |
| `kubernetes/apps/database/cloudnative-pg/databases/{database,externalsecret}-n8n.yaml` | Database and role password |

## Secrets
| Key | Source | Notes |
| --- | --- | --- |
| `N8N_ENCRYPTION_KEY` | 1Password `n8n` | Encrypts every stored credential. If it is lost, all credentials in n8n must be re-entered; 1Password is its backup. |
| `DB_POSTGRESDB_PASSWORD` | 1Password `n8n` / `N8N_POSTGRESQL_PASSWORD` | Same field as the CNPG role secret `n8n-db-role` in `database` |
| `N8N_RUNNERS_AUTH_TOKEN` | ExternalSecrets `Password` generator (`refreshPolicy: CreatedOnce`) | Internal only; a lost Secret is simply regenerated |
| `OPENROUTER_API_KEY` | 1Password `n8n` / `OPENROUTER_API_KEY` | A key of its own (not Hermes'), so limit, cost and revocation are separate. Becomes `CREDENTIALS_OVERWRITE_DATA` = `{"openRouterApi":{"apiKey":…}}`: every credential of type *OpenRouter* gets the key at runtime, the field stays empty in the UI and the key never lands in n8n's database. Rotate in 1Password; the pod picks it up on its next restart. |
| Pushover token and user key | 1Password `pushover` | Also part of `CREDENTIALS_OVERWRITE_DATA`, as `httpCustomAuth`, so the credential "Pushover (n8n)" stays empty in the UI. It must remain the only empty credential of type *Custom Auth*. |
| `N8N_SANDBOX_SERVICE_API_KEY` | 1Password `n8n` / `N8N_SANDBOX_API_KEY` | Admin key of the sandbox service (its `SANDBOX_API_KEYS`). The same field feeds the n8n-sandbox-ansible job, so rotating it means re-running that job, then restarting n8n. The item also holds the VM-side `N8N_SANDBOX_REGISTRATION_TOKEN` and `N8N_SANDBOX_RUNNER_API_KEY`, which n8n does not use. |

## Assistant (Instance AI)
- **Model:** `N8N_INSTANCE_AI_MODEL=openrouter/anthropic/claude-sonnet-5.5`, utility calls on `openrouter/anthropic/claude-haiku-5.5`, both through the built-in OpenRouter provider with `OPENROUTER_API_KEY`. A model saved in *Settings → Assistant* wins over the env vars.
- **Sandbox:** workflow building only works with a sandbox. The n8n sandbox service needs a privileged Docker-in-Docker runner (or Sysbox), neither of which fits Talos, so it runs on its own CIS-hardened VM in the SANDBOX segment: `N8N_SANDBOX_SERVICE_URL=https://192.168.50.10:8443`. Sandboxes are created `ephemeral` (deleted once idle). Code in a sandbox runs as uid 1000 without capabilities, can reach the internet on 443 only (OPNsense rule 530) and cannot reach private networks. Details: [n8n-sandbox.md](n8n-sandbox.md).
- **Web search:** `N8N_INSTANCE_AI_SEARXNG_URL` points to [tavily-search](tavily-search.md), because n8n supports only Brave and SearXNG (native model search needs a direct Anthropic or OpenAI key, not OpenRouter). The Assistant asks before each search unless the permission in *Settings → Assistant* says otherwise, and fetches the found pages itself.
- **Path:** pod → node IP (Cilium masquerade) → OPNsense rule 240 (`Mgmt_K8s_Nodes` → `Sandbox_Host:8443`) → VM ufw (only the 7 node IPs) → nginx TLS → sandbox API on `127.0.0.1:8080`.

## Routing & access
- LAN/VPN only. No public DNS record, no Cloudflare Tunnel path.
- Login is n8n's own user management (owner account created on first visit; enable MFA in the user settings). OIDC/SAML SSO is not in the Community edition, and there is no Authentik forward-auth in front.
- Webhooks are served on the same host (`N8N_WEBHOOK_URL`). In-cluster callers use `http://n8n.n8n.svc.cluster.local:5678/webhook/...` and need an ingress rule in `ciliumnetworkpolicy.yaml`.

## Storage
None. Workflows, credentials, executions and binary data (`N8N_DEFAULT_BINARY_DATA_MODE=database`) are in Postgres, which is backed up by Barman Cloud. `/home/node/.n8n` is an emptyDir. Executions are pruned after 14 days (`EXECUTIONS_DATA_MAX_AGE=336`).

## Known quirks
- **Task runners run external.** Internal mode is deprecated since n8n 3.0 and runs Code-node code with access to n8n's credentials. The `runners` sidecar connects to the broker on `127.0.0.1:5679` inside the pod. Its image version must match n8n's, which is why Renovate groups the two.
- **First start runs all DB migrations.** The startup probe allows 10 minutes, the HelmRelease timeout is 15 minutes and the Kustomization timeout 20 minutes, so the cluster-wide `RemediateOnFailure` does not roll back mid-migration.
- **n8n 3.0 defaults** that matter here: Code node and expressions can't read env vars (`N8N_BLOCK_ENV_ACCESS_IN_NODE=true`), Execute Command / Local File Trigger nodes are disabled, Python Code nodes need the external runner (present).

- **Privacy defaults.** `N8N_AI_ALLOW_MODEL_TRAINING=false` (unset means opted in on non-Enterprise plans) and `N8N_DIAGNOSTICS_ENABLED=false`. OpenRouter's own data policy (no training, ZDR) is set per account at openrouter.ai, not by n8n: the OpenRouter node sends no `provider` routing options.

- **Sandbox CA in a ConfigMap.** The VM's TLS proxy uses a private CA (valid to 2036-12-10); n8n trusts it through `NODE_EXTRA_CA_CERTS`, which Node.js reads only at start. After a VM rebuild, replace `configmap-sandbox-ca.yaml` with the new CA; Reloader restarts the pod.

## Failure alerts

- **A workflow run fails:** the workflow "System: Fehlermeldung bei gescheiterten Workflows" (`workflows/fehlermeldung.json`) sends a Pushover message. New workflows need `errorWorkflow` in their settings, see `workflows/README.md`.
- **A workflow is inactive:** Prometheus alert `N8nWorkflowInactive`.
- **n8n is down:** the generic `TargetDown`. Until 2026-12-27 it fired permanently, because port 5678 was missing in the egress list of the `prometheus` CiliumNetworkPolicy.

## Common operations
- First login: open `https://n8n.${SECRET_DOMAIN}`, create the owner account, then enable MFA under *Settings → Personal*.
- Check the sandbox path from the pod: `kubectl exec -n n8n deploy/n8n -c app -- node -e "fetch('https://192.168.50.10:8443/healthz').then(r=>r.text()).then(console.log)"` should print `{"status":"ok"}`.
- Export workflows for review or backup: `kubectl exec -n n8n deploy/n8n -c app -- n8n export:workflow --all --pretty`.
