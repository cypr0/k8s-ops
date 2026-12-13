# hermes-agent

> **Namespace**  hermes-agent
> **Source**     plain manifests, hand-rolled (not the upstream `ultraworkers/hermes-agent-helm-chart` — see Known quirks), image `nousresearch/hermes-agent:v0.23.3` (upstream switched from CalVer to SemVer tags; `.renovaterc.json5` pins Renovate to `v0.x`) (`kubernetes/apps/hermes-agent/hermes-agent/app/deployment.yaml`)
> **Hostname**   none — no Service, no HTTPRoute

## What it does here
A vanilla hermes-agent: the plain gateway process (OpenRouter-backed) with **Telegram as the only channel**, plus the stock toolsets (web search via the self-hosted Firecrawl, browser, memory, skills, …). `HERMES_HOME` (`/opt/data`) holds mutable state (sessions, memory, skills) that must survive pod restarts.

Since 2026-12-13. Before that this app ran a Chief of Staff with ten specialist profiles (Kanban delegation), seven cron jobs, eight MCP servers (paperless, nextcloud, mailu, immich, wazuh, proxmox, opnsense, portfolio) plus `flux-operator-mcp`, a webhook receiver for the Paperless document pipeline and Open WebUI's `hermes_agent` Tool, an OpenAI-compatible API server for Open WebUI, the Hermes Desktop backend behind Authentik OIDC, WhatsApp, and read-only `kubectl`. All of that is in git history before the commit that introduced this paragraph. The Paperless document pipeline moves to n8n.

## Architecture at a glance
- **Depends on:** OpenRouter (LLM API), Telegram Bot API (outbound long polling), Firecrawl (`kubernetes/apps/hermes-agent/firecrawl/`) as `web.backend`.
- **Depended on by:** nothing in the cluster. The CiliumNetworkPolicy has no ingress rules at all.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/hermes-agent/hermes-agent/app/deployment.yaml` | Two init containers (`fix-home-owner`, `bootstrap-config`) + the gateway container |
| `kubernetes/apps/hermes-agent/hermes-agent/app/config/config.yaml` | Bootstrap `config.yaml`: model, fallbacks, zero-data-retention routing, Firecrawl. Shipped as a hash-suffixed ConfigMap, so an edit rolls the pod |
| `kubernetes/apps/hermes-agent/hermes-agent/app/externalsecret.yaml` | OpenRouter key, Telegram bot token and chat ID |
| `kubernetes/apps/hermes-agent/hermes-agent/app/pvc.yaml` | `hermes-agent-home`, 5Gi, `zfs-nfs`, RWO |
| `kubernetes/apps/hermes-agent/hermes-agent/app/ciliumnetworkpolicy.yaml` | Egress only: DNS, world 80/443, Firecrawl 3002 |

## Secrets
| Key (in `hermes-agent-secrets`) | 1Password source | Consumed by |
| --- | --- | --- |
| `OPENROUTER_API_KEY` | `openrouter` item (field `OPENROUTER_HERMES_API_KEY`) | main container envFrom |
| `TELEGRAM_BOT_TOKEN` / `TELEGRAM_CHAT_ID` | `telegram` item | Telegram; the chat ID is both `TELEGRAM_ALLOWED_USERS` and `TELEGRAM_HOME_CHANNEL` (DM) |

The `hermes-agent` 1Password item (webhook secret, API server key) and the `SECRET_HERMES_*` keys in `cluster-secrets` are no longer read by anything.

## Storage
`hermes-agent-home` (5Gi, `zfs-nfs`, `ReadWriteOnce`). Single replica and `strategy: Recreate`, because `HERMES_HOME` can't be shared between concurrent writers. The previous claim `hermes-agent-data` (with the profiles, cron jobs and WhatsApp session) was pruned on the switch to vanilla; Velero backups of the namespace from before 2026-12-13 still hold it.

## Known quirks
- **Hand-rolled Deployment, not the upstream Helm chart.** The `ultraworkers/hermes-agent-helm-chart` had a wrong default image tag and a wrong ExternalSecret `apiVersion` on first deploy.
- **No `fsGroup`, and `/opt/data` must not be group-writable.** hermes v0.23 refuses its gateway control socket when `HERMES_HOME` is writable by group or other (`unsafe_control_permissions`). With `fsGroup` the kubelet re-applied group-write on every start. `bootstrap-config` runs `chmod go-w /opt/data` for volumes restored from older pod specs.
- **`bootstrap-config` runs as uid 10000, the image's runtime user.** The image's boot hook chowns `/opt/data` to `hermes` (uid 10000) and hermes chmods it to `0700` whenever it writes a secret file, so only uid 10000 can enter it. Any other uid fails with "Permission denied" (incidents 2026-08-16 and 2026-11-16).
- **A fresh or restored volume needs `fix-home-owner` first.** csi-driver-nfs creates the directory as `root:root 0755`, and the image's own chown only happens in the main container, which never starts while `bootstrap-config` fails. `fix-home-owner` (root, only `CAP_CHOWN`; the NFS export does not squash root) chowns `/opt/data` to `10000:1000` when the owner is wrong and is a no-op otherwise. Seen on 2026-12-13 with the new `hermes-agent-home` claim.
- **The main container runs as root** because the image's entrypoint is s6-overlay, which must own `/run` at boot; it drops the hermes processes to uid 10000 itself.
- **`config.yaml` is overwritten on every start.** Changes made at runtime (`/model`, `hermes config set`) last until the next pod restart. Keys written to `/opt/data/.env` and installed skills persist on the PVC.
- **Telegram IDs via `secretKeyRef`, not Flux substitution:** an all-digit value would render as a YAML number and fail validation of a string field.

## Common operations
- Change the config: edit `config/config.yaml`, commit, push. The ConfigMap name changes and the pod rolls by itself.
- Talk to the CLI: `kubectl exec -it -n hermes-agent deploy/hermes-agent -- hermes …`.

---
_See also: `docs/incidents/2026-08-16-hermes-agent-restore-pvc-chown-permission-denied.md`, `docs/incidents/2026-11-16-hermes-agent-init-uid-permission-denied.md`._
