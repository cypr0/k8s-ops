# Postgres Backups Ran Every Night but Could Not Be Restored

- **Date:** 2026-12-21
- **Component:** database/postgres (`kubernetes/apps/database/plugin-barman-cloud/`, `kubernetes/apps/database/cloudnative-pg/`)
- **Severity:** SEV1 — real risk of data loss: a failure in these days would have meant no working restore
- **Duration of impact:** 2026-12-13 16:10 to 2026-12-21 15:10 UTC (operator update until the fix was merged)
- **Data loss:** None — found by a test, not by a failure

> Written 2026-12-27 from the fixing pull requests, commits and notes of the time, not during the incident.

## TL;DR
Backups and WAL archiving worked and every check was green, but a restore failed: the updated CloudNativePG operator needs a newer version of the backup plugin for restores. Found when the first real restore test was built. The plugin was updated, Renovate now sees it, and a restore test runs every week.

## Impact
- For eight days no backup of the shared Postgres cluster could be restored the documented way
- Databases of authentik, Nextcloud, Paperless, Immich, GitLab, n8n and others were affected alike
- Backups themselves were complete and readable after the plugin update

## Symptoms
```
no plugin supports the restore job hooks capability        (init container bootstrap-instance)
```

**Key signal:** only a restore shows it. `Backup` objects are `completed`, WAL archiving is healthy, no alert.

## Root cause
**Trigger:** the chart update to 0.30.0 (operator 1.31, [cypr0/k8s-ops#320](https://github.com/cypr0/k8s-ops/pull/320)). Since then a restore runs inside the instance pod.

**Underlying cause:** the plugin was pinned to v0.12.0, which cannot do that (it needs v0.15.0). Renovate never proposed an update, because the version sits in a plain download URL that its preset does not recognise. And backups had only been checked for having run, never for being restorable.

## Timeline
- 2026-12-13 16:10 — operator 1.31 merged
- 2026-12-21 — restore test built, first run fails
- 12:02 — fix opened, 15:10 merged
- Same day — second run: 15 databases restored, integrity check clean, last transaction minutes old

## Diagnosis process

### What did NOT work
- Checking the status of the backups: all green
- First version of the test: two bugs of its own, a filter that never matched and a log that was gone when it was read ([cypr0/k8s-ops#370](https://github.com/cypr0/k8s-ops/pull/370))

### What DID work
Restoring into an empty cluster and checking the data: `amcheck`, the list of databases and the age of the last transaction.

## Fix applied

### Live remediation
The plugin update restarts both Postgres instances with a switchover; connections fail for a short time.

### Preventive change committed
- Plugin v0.16.0, and a Renovate rule for versions in download URLs ([cypr0/k8s-ops#368](https://github.com/cypr0/k8s-ops/pull/368))
- Weekly restore test for Postgres and volumes, alerts `BackupRestoreTestFailed` and `BackupRestoreTestStale` ([cypr0/k8s-ops#369](https://github.com/cypr0/k8s-ops/pull/369))

## Runbook — if this fires again
1. Read the test: `kubectl -n velero logs job/<latest restore-test job>`
2. Compare the plugin version with the compatibility notes of the operator, both must match
3. Update the plugin and run the test again: `kubectl -n velero create job --from=cronjob/restore-test restore-test-manual`
4. Before every operator update with a new minor version: look at the plugin first

## References
- [cypr0/k8s-ops#368](https://github.com/cypr0/k8s-ops/pull/368)
- [cypr0/k8s-ops#369](https://github.com/cypr0/k8s-ops/pull/369)
- [cypr0/k8s-ops#370](https://github.com/cypr0/k8s-ops/pull/370)
- `docs/apps/plugin-barman-cloud.md`, `docs/apps/velero.md`
- [S3 write outage](2026-10-27-s3-write-outage-silent-backup-failure.md), the previous silent backup failure

## Action items
- [x] Plugin updated (`21301c15`)
- [x] Weekly restore test with alerts
- [x] Postmortem written (this file)
