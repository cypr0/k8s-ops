# Nextcloud

> **Namespace**  nextcloud
> **Source**     `nextcloud` HelmRepository, chart `nextcloud` (`kubernetes/apps/nextcloud/nextcloud/app/helmrelease.yaml`, `helmrepository.yaml`), image `docker.io/library/nextcloud` (`-fpm-alpine`, digest-pinned)
> **Hostname**   `cloud.${SECRET_DOMAIN}` (public via `envoy-external`, and internally via `envoy-internal` — see Routing)

## What it does here
File sync/share and groupware (calendar, contacts, mail) for personal/household use, backed by CNPG postgres, Dragonfly (cache + PHP sessions), and a set of sibling apps under `kubernetes/apps/nextcloud/` that this deployment integrates with rather than bundles: Collabora (Office document editing), ClamAV (upload antivirus scanning), Elasticsearch (full-text search backend), Whiteboard, and a dedicated metrics exporter.

## Architecture at a glance
- **Depends on:** CNPG postgres (database `nextcloud`, `externalDatabase` block in `helmrelease.yaml`), Dragonfly (`dragonfly.database.svc.cluster.local`, redis db 1 for cache, db 3 for PHP sessions — via the `before-starting` hook), Authentik (OIDC), Mailu (notification mail, port 587), 1Password (`nextcloud-env` and `nextcloud-postgres` ExternalSecrets).
- **Depended on by:** `collabora` (WOPI callback — see Routing), `whiteboard`, `nextcloud-exporter`, `clamav` (upload-scan hook), `elasticsearch` (search backend) — all separate Kustomizations under `kubernetes/apps/nextcloud/` with no Flux `dependsOn` on this one. Open WebUI's `nextcloud_full` Tool (as the admin account) and n8n's DATEV filing workflow use WebDAV.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/nextcloud/nextcloud/app/helmrelease.yaml` | Chart version, PHP config (`configs`/`phpConfigs`), init containers, resources, `postRenderers` patch that removes `fsGroup` |
| `kubernetes/apps/nextcloud/nextcloud/app/externalsecret.yaml` | Two ExternalSecrets — app credentials (`nextcloud-env`) and postgres creds (`nextcloud-postgres`) |
| `kubernetes/apps/nextcloud/nextcloud/app/httproute.yaml` | Dual-gateway routing (see Routing) |
| `kubernetes/apps/nextcloud/nextcloud/app/ciliumnetworkpolicy.yaml` | Ingress allow-list: envoy, same-namespace siblings, Gatus, Open WebUI, n8n |
| `kubernetes/apps/nextcloud/nextcloud/app/post-install-job.yaml` | Setup Job: enables apps and writes OIDC, Collabora, ClamAV, Whiteboard and full-text-search settings; re-run regularly (see Known quirks) |
| `kubernetes/apps/nextcloud/nextcloud/app/configure-assistant.php` | Connects Nextcloud Assistant to OpenRouter; run by the setup Job |
| `kubernetes/apps/nextcloud/nextcloud/app/assistant-worker.yaml` | Deployment with the workers that run the AI tasks |
| `kubernetes/apps/nextcloud/nextcloud/app/fulltext-index.yaml` | Nightly run of the full-text index |
| `kubernetes/apps/nextcloud/nextcloud/app/pvc.yaml` | `nextcloud-pvc` (app/config) + `nextcloud-data-pvc` (user data) |

## Secrets
| ExternalSecret | 1Password source | Consumed by |
| --- | --- | --- |
| `nextcloud-env` → `nextcloud-credentials` | `nextcloud` + `dragonfly` + `mailu` items — admin creds, SMTP login, Dragonfly password, OIDC client id/secret | Nextcloud container env, `existingSecret` admin bootstrap |
| `nextcloud-postgres` → `nextcloud-postgres-credentials` | postgres host/db/user/password | `externalDatabase` block |
| `nextcloud-openrouter` | `openrouter` item, field `OPENROUTER_NEXTCLOUD_API_KEY` | Setup Job (`configure-assistant.php`) |

## Routing & access
- **Dual-gateway HTTPRoute**, same pattern as Authentik: `cloud.${SECRET_DOMAIN}` is attached to both `envoy-external` (public) and `envoy-internal`. The internal attachment exists specifically for Collabora's WOPI `CheckFileInfo` server-to-server callback — over the public Cloudflare hairpin, Nextcloud saw the connection arrive from Cloudflare's edge IP, which `richdocuments`' `wopi_allowlist` (RFC1918-only) rejected with a 403 ("Unauthorised WOPI host"). CoreDNS's split-horizon `hosts` rule resolves `cloud.${SECRET_DOMAIN}` in-cluster to the internal gateway ClusterIP so the connection lands inside the pod CIDR instead.
- 1h request/backend timeouts on the HTTPRoute (`httproute.yaml`) — accommodates large file uploads/long-running WebDAV operations.
- SSO: OIDC via Authentik, client credentials in `nextcloud-env` (`OIDC_CLIENT_ID`/`OIDC_CLIENT_SECRET`); the actual OAuth2Provider blueprint lives under `security/authentik/app/blueprints/06-nextcloud-oidc.yaml`.
- CiliumNetworkPolicy allows ingress only from: `envoy` (network ns), same-namespace siblings (Collabora/Whiteboard callbacks, the exporter), Gatus (`monitoring` ns) for the `/status.php` health check, Open WebUI and n8n.

## Storage
Two PVCs (`persistence.existingClaim`/`nextcloudData.existingClaim` in `helmrelease.yaml`): `nextcloud-pvc` (app root/config/custom_apps) and `nextcloud-data-pvc` (user files). The pod has no `fsGroup` (removed after rendering, see `helmrelease.yaml`): on zfs-nfs it made the kubelet chown all ~49k files on every start, 5.5 minutes before the containers could start; every writing container runs as uid/gid 82 and the files belong to 82. Both are backed up: the `nextcloud` namespace is in the Velero schedules (`kubernetes/apps/velero/schedules/`) and in the weekly restore test (`docs/apps/velero.md`).

## Assistant (AI)
- Apps `assistant` (interface) and `integration_openai` (connector), installed by the setup Job. The connector talks to OpenRouter with a key of its own, which has a monthly limit there.
- **Models** are set in `configure-assistant.php`: one each for text, images, dictation and reading aloud. Requests, including attached files, leave the cluster.
- **No data retention:** text requests demand a provider that neither stores nor trains on the data. The connector cannot demand that for images and speech, so those models are ones that OpenRouter offers only through providers without retention. Check this again when a model changes (the two URLs are in the file).
- **Limits:** changing an image failed for files of 1.5 MB and more and worked at 0.7 MB (2027-01-01, two different models), so shrink photos first. Subtitles are switched off, because OpenRouter returns none.
- **Workers:** a task waits in the database until a worker takes it. The cron job would do that only every five minutes, so `assistant-worker.yaml` runs `occ taskprocessing:worker` (not `background-job:worker`, which the manual named before 32.0.7). Each pod handles one task at a time; raise `replicas` if tasks queue up.
- A worker knows only the apps and settings it started with and is replaced every minute, so a change needs up to that long.
- The image in `assistant-worker.yaml` has to match the one in `helmrelease.yaml`.
- Look at tasks: `php occ taskprocessing:task:list` (status 1 = waiting, 3 = done, 4 = failed) and `php occ taskprocessing:task:get <id>`.

## Full-text search
- Apps `fulltextsearch`, `fulltextsearch_elasticsearch` and `files_fulltextsearch`; the index is in [Elasticsearch](elasticsearch.md). PDF, Office and text files up to 20 MB are searched by content. Scans without a text layer are not (no OCR).
- Changed files are indexed by the Nextcloud cron job every 12 minutes, and all files are checked every night by `fulltext-index.yaml`.
- **Was off from the upgrade to 34 or 35 until 2027-01-01:** the upgrade switched off the apps, because they were still at 33, and the setup Job could only enable or install, not update. It updates them now.
- Test the connection: `php occ fulltextsearch:test`. Search as a user: `php occ fulltextsearch:search <user> <word>`.
- The image in `fulltext-index.yaml` has to match the one in `helmrelease.yaml`.

## Known quirks
- **Two ownership-fixing init containers, for different reasons.** `validate-subpaths` (best-effort `chown`/`chmod`, `|| echo WARN` — never fatal) checks all the chart's various subPath mounts exist and are owned correctly; `fix-data-permissions` does the same specifically for the data PVC, but **without** the best-effort guard (`chown`/`chmod` run unguarded). Given this session's own hermes-agent incident (`docs/incidents/2026-08-16-hermes-agent-restore-pvc-chown-permission-denied.md`) confirmed that a long-lived NFS-backed mount can reject `chown` outright even under `CAP_CHOWN`, `fix-data-permissions` here carries the same latent risk if `nextcloud-data-pvc` is ever restored from backup or otherwise becomes a long-lived mount past its first provisioning — worth hardening the same way if it's ever hit.
- **The image is digest-pinned (`tag: <version>@sha256:…`).** Docker Hub rebuilds `library/nextcloud` tags in place when the PHP base image changes, for example `35.0.2-fpm-alpine` moving from PHP 8.5.11 to 8.5.12 for PHP2Shell on 2026-10-23. With `imagePullPolicy: IfNotPresent`, a tag alone keeps the old cached image, and only a digest change triggers a rollout.
- **`deploymentStrategy: Recreate`**, not `RollingUpdate` — `replicaCount: 1`, so the old and new pod never run against the same installation at once (the PVCs themselves are `ReadWriteMany`).
- **The post-install Job is not one-time.** It has `ttlSecondsAfterFinished: 600`, so Flux recreates it on a later reconcile and it re-applies its `occ` settings. A setting changed in the admin UI that the Job also writes gets overwritten.
- **`trusted_proxies` is the pod CIDR only**, not `10.0.0.0/8`, which would also cover the VPN clients and make Nextcloud skip their address in `X-Forwarded-For` (comment in `helmrelease.yaml`).
- **PHP sessions are Redis-backed via a raw `.ini` file dropped by the `before-starting` hook**, not a chart-native option — necessary so sessions (and OIDC state) survive across the single replica's restarts and would survive a future multi-replica setup. Uses `$$` escaping throughout `configs`/`hooks` blocks to keep these as runtime shell/PHP variable references, not Flux `postBuild` substitution targets.
- **This app was the surfaced victim of the 2026-08-16 CoreDNS incident** (`docs/incidents/2026-08-16-coredns-aaaa-nxdomain-breaks-internal-dns.md`) — its `nginx` startup probe (`GET /status.php`, `failureThreshold: 360` — very tolerant, ~1h) is exactly what made the DNS regression visible fast, since it retries every 10s and fails loudly, unlike many other apps that might have degraded more silently.

## Common operations
- Upgrade chart: edit `helmrelease.yaml` `spec.chart.spec.version`, commit, push. Given `deploymentStrategy: Recreate` and a 30m install/upgrade timeout, expect a real downtime window during any change that recreates the pod.
- Run `occ` commands: `kubectl exec -n nextcloud deploy/nextcloud -c nextcloud -- php occ <command>`.
- Force reconcile: `flux reconcile helmrelease nextcloud -n nextcloud`.

## TODOs / unknowns
- Whether `fix-data-permissions`' unguarded `chown` has ever actually failed against `nextcloud-data-pvc` in this cluster is unconfirmed — flagged above as a latent risk, not an observed incident.
