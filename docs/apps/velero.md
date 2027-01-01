# velero

> **Namespace**  velero
> **Source**     Velero controller: HelmRelease chart `velero` from `https://vmware-tanzu.github.io/helm-charts` (`kubernetes/apps/velero/app/helmrelease.yaml`, `kubernetes/apps/velero/app/helmrepository.yaml`). `schedules/` are plain manifests (`Schedule` CRs), no separate chart.
> **Hostname**   none — no HTTPRoute, no user-facing surface anywhere in this app; cluster-internal only

## What it does here
Flux Kustomizations under one logical app (`kubernetes/apps/velero/ks.yaml`, chained `velero` → `velero-schedules`, plus `retry/ks.yaml` and `restore-test/ks.yaml`, each `dependsOn: velero`):
- **`app/`** — the Velero controller + node-agent DaemonSet, doing filesystem (kopia) backup of PVC data to Intercolo S3-compatible storage. No CSI snapshot support exists on this cluster's NFS-backed storage class, so this is the only backup path for volume data (`kubernetes/apps/velero/app/helmrelease.yaml`).
- **`schedules/`** — three GFS (Grandfather-Father-Son) `Schedule` CRs (daily/14d, weekly/90d, monthly/365d) and `interim` (during the day/3d) that actually define what gets backed up and how long it's kept.

- **`restore-test/`** — a weekly CronJob (Sundays 04:00 UTC) that proves the backups can be read back, Velero and Postgres alike (`kubernetes/apps/velero/restore-test/app/restore-test.sh`). See **Restore test** below.

The first restore test (daily, removed on 2026-09-20 with OpenSearch) waited for restored apps to become Ready and failed on side issues in more than half of its runs (`paperless` 0/15, `hermes-agent` 0/6, `mail` 0/2). Its replacement, added on 2026-12-21, checks the data instead of the app.

Together this is the cluster's only backup/disaster-recovery path for application PVC data (`nextcloud`, `paperless`, `open-webui`, `immich`, `mail`, `gitlab`); Postgres has its own separate, non-overlapping path via `plugin-barman-cloud` (see `docs/apps/plugin-barman-cloud.md`) and is deliberately **not** in Velero's scope.

## Architecture at a glance
- **Depends on:** `ExternalSecret` `velero-credentials` → 1Password item `intercolo` (same item as `plugin-barman-cloud`, see Secrets); `external-secrets-stores` (namespace `security`), per `kubernetes/apps/velero/ks.yaml`'s `dependsOn`.
- **Depended on by:** every app whose backup coverage is documented against this app's `schedules/` — `docs/apps/nextcloud.md`, `docs/apps/dragonfly.md`, `docs/apps/cloudnative-pg.md`, and others cite `kubernetes/apps/velero/schedules/schedule-daily.yaml`'s `includedNamespaces` directly to state whether they're covered. Nothing consumes Velero's own output in-cluster any more.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/velero/ks.yaml` | Two Flux Kustomizations, chained: `velero` (controller) → `velero-schedules` (`dependsOn: velero`); `retry/ks.yaml` (see `docs/apps/retry.md`) and `restore-test/ks.yaml` hold their own |
| `kubernetes/apps/velero/app/helmrelease.yaml` | Velero chart values: pinned AWS plugin image, `backupStorageLocation`, node-agent config, resource limits |
| `kubernetes/apps/velero/app/externalsecret.yaml` | S3 credentials + endpoint/region for the `ObjectStore`/HelmRelease (see Secrets) |
| `kubernetes/apps/velero/app/ciliumnetworkpolicy.yaml` | Egress-only policy for the Velero server + node-agent DaemonSet |
| `kubernetes/apps/velero/schedules/schedule-{daily,interim,weekly,monthly}.yaml` | The three GFS `Schedule` CRs and the one during the day — actual namespaces covered, retention, resource exclusions |
| `kubernetes/apps/velero/restore-test/app/` | Weekly restore test: CronJob, script, verifier, scratch Postgres cluster template, RBAC, network policies |

## Secrets
| ExternalSecret | 1Password source | Consumed by |
| --- | --- | --- |
| `velero-credentials` (`kubernetes/apps/velero/app/externalsecret.yaml`) | whole-item `dataFrom.extract` on item `intercolo`, templated down to `S3_ENDPOINT`, `S3_REGION`, and a `cloud` key (AWS-INI format built from `S3_API_KEY`/`S3_API_SECRET`) | `cloud` → mounted into the Velero server/node-agent as `credentials.existingSecret` (`app/helmrelease.yaml`); `S3_ENDPOINT`/`S3_REGION` → injected via the HelmRelease's own `spec.valuesFrom` into `configuration.backupStorageLocation[0].config.{s3Url,region}` (`app/helmrelease.yaml`) |

`velero-credentials` reuses the **same** `intercolo` 1Password item as `plugin-barman-cloud` (`kubernetes/apps/database/plugin-barman-cloud/app/externalsecret.yaml`), but takes the opposite approach to extraction: barman-cloud uses explicit per-key `remoteRef`s because its values feed Flux `postBuild.substituteFrom` (which needs valid envsubst identifiers straight off the Secret); Velero uses a whole-item `dataFrom.extract` because its consumer is a `template` block (ExternalSecrets' own Go-template engine, tolerant of the Login item's non-identifier field names) plus the HelmRelease's `valuesFrom` (helm-controller, not Flux substitution) — so the constraint that forced barman-cloud's workaround doesn't apply here.

## Routing & access
No HTTPRoute anywhere in this app — everything is cluster-internal.

- `kubernetes/apps/velero/app/ciliumnetworkpolicy.yaml`: egress-only for `app.kubernetes.io/name: velero` (server + node-agent) — kube-dns, `kube-apiserver` entity, and `world:443` labeled "S3-compatible backup storage (Intercolo)".

The restore test's own policy (`kubernetes/apps/velero/restore-test/app/ciliumnetworkpolicy.yaml`) selects `app.kubernetes.io/name: velero-restore-test` specifically rather than the generic `batch.kubernetes.io/job-name`, because Velero's own controller spawns other Jobs in this namespace (repo maintenance and similar) that need unrestricted S3 egress. Any future Job added here should follow the same rule.

## Storage
- The Velero server/node-agent own no PVC of their own — they read/write to the existing PVCs of the namespaces they back up, plus the S3 destination.
- Destination bucket: `k8s-volume-backup` (`app/helmrelease.yaml`), a **separate** bucket from Postgres's own `k8s-postgres-backup` (`plugin-barman-cloud`).
- `snapshotsEnabled: false` — this cluster's NFS-backed storage class has no CSI snapshot support, so `defaultVolumesToFsBackup: true` makes kopia filesystem backup (via the node-agent DaemonSet) the only path (`app/helmrelease.yaml`).
- **Coverage — GFS schedule, three `Schedule` CRs plus `interim`, all with identical `includedNamespaces`:** `nextcloud`, `paperless`, `open-webui`, `immich`, `mail`, `gitlab` (`kubernetes/apps/velero/schedules/schedule-{daily,weekly,monthly}.yaml`). `mail`'s `mailu-redis` pod excludes its `tmp` emptyDir (`backup.velero.io/backup-volumes-excludes`, `kubernetes/apps/mail/mailu/app/helmrelease-redis.yaml`) — disposable greylisting/quota counters, not worth backing up; the chart's own Maildir/DB PVC (`persistence.single_pvc`) is still covered.
  - `daily`: `02:00`, `ttl: 336h0m0s` (14d)
  - `interim`: `08:00`, `14:00` and `20:00`, `ttl: 72h0m0s` (3d). Together with `daily` that is a backup every 6 hours. Not retried, because the next run follows soon
  - `weekly`: Sundays `02:00`, `ttl: 2160h0m0s` (90d)
  - `monthly`: 1st of month `02:00`, `ttl: 8760h0m0s` (365d)
  - Every Schedule sets the same long `excludedResources` list (Flux Helm/Kustomize/Source-controller resources, ExternalSecrets, monitoring/Trivy/policy-report CRDs, HTTPRoutes, CiliumNetworkPolicies) — restricting backups to real application data (Deployments, Services, ConfigMaps, Secrets, PVCs), since everything else is already git-managed via Flux and, per `git show 7134f21`, actively dangerous to restore (a restored HelmRelease/Kustomization is picked up cluster-wide regardless of namespace; a restored HTTPRoute can conflict with the live one). Kubescape's CRD types were removed from this list when Kubescape was decommissioned.
  - **Deliberately excluded namespaces:** `database` (CNPG/Postgres has its own barman-cloud path — a filesystem snapshot of a running Postgres cluster's PVCs wouldn't be consistent anyway, per `docs/apps/cloudnative-pg.md`), plus `monitoring`/`logging`/`network`/`security` namespaces per the cross-referencing app docs in this campaign.
  - `paperless-consume-pvc` (`kubernetes/apps/paperless/paperless-ngx/app/pvc.yaml`) carries `velero.io/exclude-from-backup: "true"` — it's a scanner drop-folder statically bound to a fixed PV via `claimRef`, so any restore into a different namespace can never bind (`git show 8f3bfd2`); it's also just a transient inbox with nothing worth backing up.

## Known quirks

> Entries that cite `restore-test/configmap-restore-test.yaml` or `restore-test/cronjob.yaml` refer
> to the first restore test, removed on 2026-09-20 (`git show 1e26442f^:kubernetes/apps/velero/restore-test/...`).
> They are kept because they are properties of **Velero and this storage backend**, not of the test
> harness, and they bite on any manual restore.

- **AWS plugin pinned to v1.8.2, Renovate-excluded, do not bump without live testing.** `app/helmrelease.yaml` — v1.9+ moved to AWS SDK v2, which signs `PutObject` with a chunked trailer signature Intercolo doesn't support ("SigV4 Chunk signatures are not supported", per Intercolo's own compat docs cited in-file). This regressed silently once already (`ca97746` bumped to v1.14.2, `9703a41` re-pinned to v1.8.2 and added the Renovate exclusion in `.renovaterc.json5`). `AWS_REQUEST_CHECKSUM_CALCULATION`/`AWS_RESPONSE_CHECKSUM_VALIDATION=when_required` do **not** work around it for this plugin's upload path — confirmed live 2026-08-09 per the in-file comment.
- **Server OOM-killed mid-restore before `excludedResources` existed.** A namespace-scoped restore without exclusions pulled in every cluster-wide CRD backed up alongside app data, OOM-killing the 512Mi-limited server; fixed by adding `excludedResources` to all three Schedules (and, defense-in-depth, to the restore-test script itself) plus bumping the server memory limit to 1Gi (`git show 7134f21`, comment preserved at `app/helmrelease.yaml`).
- **Restoring more than one namespace at once causes node-agent contention.** The node-agent allows only one restore per node at a time; restoring all 4 covered namespaces simultaneously made a smaller restore hang indefinitely behind a large (1.1GB) one that happened to land on the same node (`git show 8f3bfd2`). This is why the restore-test picks exactly one namespace per run via a shuffled, without-replacement rotation persisted in the `velero-restore-test-state` ConfigMap (`restore-test/configmap-restore-test.yaml`) rather than testing all of them.
- **Restore-test's `itemOperationTimeout` and the CronJob's `activeDeadlineSeconds` were both raised for the same root cause.** Velero's 4h default `itemOperationTimeout` was found to be exactly why paperless's PVC restore (many small files via kopia) always came back `PartiallyFailed` — it was hitting that ceiling on every single run, not genuinely failing (`restore-test/configmap-restore-test.yaml`). Raised to 8h; the CronJob's `activeDeadlineSeconds` (36000s = 10h) must stay above that with margin, purely as a backstop against a truly wedged restore blocking every future run under `concurrencyPolicy: Forbid` — not a target duration (`restore-test/cronjob.yaml`).
- **`HTTP_TIMEOUT` was added to every `urlopen()` call after a real hang.** Per the script's own inline comment, this cluster has a known intermittent apiserver-reachability issue: "Cilium/KubePrism only ever resolves ONE of the three control-plane backends for the `kubernetes.default` ClusterIP — if that one node blips, every apiserver call cluster-wide hangs simultaneously" (`restore-test/configmap-restore-test.yaml`; this matches the still-open `project_cilium_apiserver_single_backend` memory — noted here as background, not independently re-verified for this doc). Before this fix, an unbounded `urlopen()` blocked forever past this script's own 600s `pods_healthy()` deadline and past `cleanup()`'s "always run" guarantee — the only thing that ever stopped it was the CronJob's `activeDeadlineSeconds` SIGKILL-ing the container hours later, which bypasses every `try/finally`, leaving a wedged scratch namespace with no Pushover alert ever sent. Fixed earlier this session by adding `HTTP_TIMEOUT = 15` and passing it to every `urlopen()` call (`restore-test/configmap-restore-test.yaml`) — a bounded per-call timeout turns the hang into a catchable, retryable exception instead.
- **Forces IPv4-only DNS resolution in the restore-test script.** This cluster has no IPv6 routing, but `api.pushover.net` publishes AAAA records; unpatched `getaddrinfo()` often returns those first, failing with "Network unreachable" instead of falling back to IPv4. Monkey-patched globally at the top of `restore_test.py` (`restore-test/configmap-restore-test.yaml`, `git show 7134f21`).
- **`velero-schedules` Kustomization sets `wait: false`.** The `Schedule` CRD's health isn't recognized by Flux, so `wait: true` would just time out (`kubernetes/apps/velero/ks.yaml`).
- **A restore without `persistentvolumes` restores no volume data.** `restore.go` only creates PodVolumeRestores when both `persistentvolumeclaims` and `persistentvolumes` are in the restore's resource list; with PVCs alone the pods get restore-wait and wait forever (found 2026-12-21).
- **Resource modifiers run after Velero's own restore item actions.** By the time a modifier sees a pod, restore-wait is already the first init container; nulling `initContainers` removes it too. The restore test keeps it with a JSON-patch move (`restore-test.sh`, `modifier_rules`).
- **The verifier must fit PodSecurity `baseline`.** From 2026-12-28 (default `baseline`) to 2026-12-30 every restored pod was rejected, because the verifier asked for `DAC_READ_SEARCH`. No scheduled run fell into that time. It uses `DAC_OVERRIDE` now.
- **Restored PVCs keep `volumeName` of the original PV** and cannot bind in another namespace unless it is cleared (a modifier does).
- **A PVC excluded with `velero.io/exclude-from-backup` still has its contents backed up as a pod volume** unless the pod also lists it in `backup.velero.io/backup-volumes-excludes`. On restore Velero then looks the claim up when it creates the pod (PartiallyFailed if missing) and waits for that volume too. Paperless's scan inbox had exactly this (`kubernetes/apps/paperless/paperless-ngx/app/helmrelease.yaml`).
- **Kopia's snapshot size counts symlink targets in some backups only; the PodVolumeRestore's `bytesDone` never does.** The same Nextcloud data (121 links, 5100 bytes) was recorded as 1203837267 bytes on most days and as 1203832167 on 2026-12-19, -22, -27 and -28. Compare file sizes both with and without link target lengths (`restore-test/app/verify.sh`, `restore-test.sh`).

## Restore test
`kubernetes/apps/velero/restore-test/app/restore-test.sh`, weekly, one job:
- **Postgres:** a scratch `Cluster` `pg-restore-test` (`pg-cluster.yaml`, no WAL archiver) recovers from the `postgres-backup` ObjectStore. Pass: healthy within 1h, every `Database` resource of the `postgres` cluster present with tables (`PG_SKIP_DATABASES`, empty by default, can exclude names), `pg_amcheck --all` clean, last replayed transaction at most 6h before the run. CNPG 1.31 replays the WAL in the init container `bootstrap-instance` and then replaces the pod, so the script follows that log while it runs to catch PostgreSQL's "last completed transaction" line.
- **Velero:** one namespace per run, rotating through the `daily` schedule's list without repeats (state in ConfigMap `restore-test-state`), restored into `<ns>-restore-test`. A resource modifier replaces every container with a verifier and keeps only restore-wait as init container, so no app code runs with the restored secrets; the CiliumClusterwideNetworkPolicy `velero-restore-test-scratch` denies all traffic in namespaces labelled `k8s-ops.io/restore-test-scratch`. Pass: every backed-up volume has a completed PodVolumeRestore, and its verifier counts exactly the backup's bytes (with or without symlink targets) and reads 25 random files without error.
- The schedules themselves are alerted on by `VeleroBackupFailed` and `VeleroBackupStaleDaily`/`Interim`/`Weekly`/`Monthly` (same file).
- Scratch resources are always removed. Failures page via `BackupRestoreTestFailed`; `BackupRestoreTestStale` fires after 9 days without a pass (`kubernetes/apps/monitoring/kube-prometheus-stack/app/prometheusrule.yaml`).
- A new namespace in the schedule also needs its `<ns>-restore-test` name in the ClusterRole (`restore-test/app/rbac.yaml`); without it the run fails with that message.
- First manual runs on 2026-12-21: `hermes-agent` (92s), `mail` (6.2 GB, 15 min), `nextcloud` (4.4 GB, 25 min), `gitlab` (3.5 min), `immich` (58 GB, 67 min) and Postgres (15 databases, 13 min, last transaction minutes old) passed; `paperless` needs the next backup after the inbox exclusion.

## Common operations
- Upgrade the Velero chart: edit `app/helmrelease.yaml`'s `chart.spec.version`, commit, push, Flux reconciles within `interval: 1h` (or force with `flux reconcile helmrelease velero -n velero`). **Do not** let Renovate auto-bump the pinned `velero/velero-plugin-for-aws:v1.8.2` init container image — it's explicitly excluded (`.renovaterc.json5`); any bump needs a real backup tested against Intercolo first.
- Rotate S3 credentials: update the `intercolo` 1Password item, then `kubectl annotate externalsecret velero-credentials -n velero force-sync=$(date +%s)` (this also affects `plugin-barman-cloud`, which reads the same item).
- Trigger an on-demand backup: create a `Backup` CR referencing one of the three `Schedule`s' template, or `velero backup create <name> --from-schedule daily` if the Velero CLI is available against this cluster.
- Pause reconciliation: `flux suspend kustomization velero -n velero` / `velero-schedules` (respect the chain — suspending `velero` also blocks the other's health from being meaningfully re-evaluated).
- Run the restore test now, for one part or namespace: `kubectl -n velero create job restore-test-manual --from=cronjob/restore-test --dry-run=client -o json | jq '.spec.template.spec.containers[0].env += [{"name":"RUN_PARTS","value":"velero"},{"name":"VELERO_NAMESPACE","value":"mail"}]' | kubectl create -f -`. Without the env lines it runs Postgres and the next namespace of the rotation. Only one run at a time: they share the modifier ConfigMap.

## TODOs / unknowns
- Whether the 8h `itemOperationTimeout` is enough headroom for the *largest* covered namespace's volume (open-webui's ~1.1GB restore was the one observed contending for a node-agent slot, per `git show 8f3bfd2`) under worse-than-observed conditions is not independently re-verified for this doc — only that it was sufficient in the incidents found in commit history.
- No `docs/incidents/` postmortem exists yet for the OOM-kill (`7134f21`) or node-agent-contention (`8f3bfd2`) events described above — they predate this documentation campaign and are reconstructed here from commit messages/inline comments, not a dedicated incident file.
- Whether `monitoring`/`logging`/`network`/`security` namespaces' exclusion from Velero's scope is documented anywhere *authoritative* beyond the cross-referencing app docs in this campaign (e.g. `docs/apps/dragonfly.md`) was not independently re-derived from a single source of truth in this app's own manifests — the `Schedule` CRs simply don't list them, which is consistent with, but not a citable explanation of, that design choice.

---
_Secret/IP scan: clean — no resolved secret values (both ExternalSecrets are described by 1Password item/field name and template structure only); no real public IPs (only RFC1918-irrelevant `*.svc.cluster.local` names and the already-public-elsewhere vendor name "Intercolo" / `api.pushover.net`, both already used in plaintext in sibling docs and the repo's own comments); no account-identifying paths or vault UUIDs restated._
