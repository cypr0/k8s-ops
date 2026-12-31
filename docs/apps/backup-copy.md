# backup-copy

> **Namespace**  automation
> **Source**     plain manifests (CronJob)
> **Hostname**   none

## What it does here
Keeps a second copy of all backups that the cluster cannot delete.

Velero, barman-cloud and config-backup share one S3 key. It may delete, because their retention needs that. So whoever gets that key can delete every backup. The provider (Intercolo) has no object lock and no versioning, but its API keys can be denied overwriting and deleting per bucket. This job uses such a key.

Every Saturday at 12:00 it copies the buckets `k8s-volume-backup`, `k8s-postgres-backup` and `k8s-config-backup` to `k8s-backup-copy/<year-month>/<bucket>/`. The first run of a month makes a full copy, the later ones add what is new. The data stays inside the provider and never passes the pod.

After that the job tries to overwrite and delete an object it has just written, and to write to the backups. All three have to be refused, otherwise the run fails.

**What it does not cover:** the copy is at the same provider. It helps against a stolen key and mistakes in the cluster, not against the loss of the provider or of its account.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/automation/backup-copy/app/cronjob.yaml` | The weekly job |
| `kubernetes/apps/automation/backup-copy/app/scripts/copy.sh` | Copy, comparison, proof of the missing rights |
| `kubernetes/apps/automation/backup-copy/app/externalsecret.yaml` | S3 key |
| `kubernetes/apps/automation/backup-copy/app/ciliumnetworkpolicy.yaml` | Egress to DNS and S3 only |

## Secrets
| 1Password item | Fields | Rights at the provider |
| --- | --- | --- |
| `intercolo-copy` | `S3_API_KEY`, `S3_API_SECRET` | read on the three backup buckets; read and write **without** overwrite and delete on `k8s-backup-copy` |
| `intercolo` | `S3_REGION`, `S3_ENDPOINT` | only the address, not the key |

The key in `intercolo` must have no rights on `k8s-backup-copy`.

## Known quirks
- **Nothing expires.** The job cannot delete, so delete old months by hand in the provider's dashboard about every three months. The last line of the log lists the months. Keep at least the last complete one.
- **Objects a source rewrites in place keep their first version** (`kopia.maintenance`). They are not needed for a restore.
- **The copy may hold more than the source**, because retention deletes there and not here.

## Common operations
- **Run now:** `kubectl create job -n automation --from=cronjob/backup-copy backup-copy-manual`
- **Alerts:** `KubeJobFailed` for a failed run, `BackupCopyStale` after 9 days without a success.
- **Restore from the copy:**
  - Velero: a second `BackupStorageLocation` with bucket `k8s-backup-copy`, prefix `<year-month>/k8s-volume-backup` and `accessMode: ReadOnly`.
  - Postgres: an `ObjectStore` with `destinationPath: s3://k8s-backup-copy/<year-month>/k8s-postgres-backup/`.
  - Configuration: as in [config-backup.md](config-backup.md), only with the other path.

  A restore from the copy has not been rehearsed.
