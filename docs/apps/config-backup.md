# config-backup

> **Namespace**  automation
> **Source**     plain manifests (CronJob)
> **Hostname**   none

## What it does here
Keeps the OPNsense configuration restorable without backing up the VM.

1. OPNsense commits every config change locally and pushes it to the private GitLab project `infra/opnsense-config` once a night (plugin `os-git-backup`). That is the history.
2. The CronJob `config-backup` (06:00) copies the newest `config.xml` to S3, encrypted. That is the disaster copy: GitLab runs in this cluster, behind that firewall and on the same host, so it is gone in exactly the case where the config is needed.

The Talos VMs need no backup (rebuilt from `talos/`, data in Velero and CNPG backups). The Proxmox host's own configuration is not covered yet.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/automation/config-backup/app/cronjob.yaml` | Four stages: fetch, check, encrypt, upload. Each holds only its own credentials |
| `kubernetes/apps/automation/config-backup/app/scripts/` | The stage scripts |
| `kubernetes/apps/automation/config-backup/app/externalsecret.yaml` | Secrets per stage |
| `kubernetes/apps/automation/config-backup/app/ciliumnetworkpolicy.yaml` | Egress to GitLab, OPNsense and S3 |

## Secrets
| Secret | 1Password item | Fields |
| --- | --- | --- |
| Deploy token, `read_repository` only | `config-backup` | `opnsense_git_user`, `opnsense_git_token` |
| OPNsense API user of the ISMS collector | `isms-collector` | `opnsense_key`, `opnsense_secret` |
| S3 | `intercolo` | shared with Velero and barman-cloud |

The SSH key OPNsense pushes with is a write-enabled deploy key of that one project. The private half sits on the firewall and in 1Password, not in the cluster.

## OPNsense side
System › Configuration › Backups › Git:
- URL `ssh://192.168.10.112/infra/opnsense-config.git` (the `gitlab-ssh` Service; an IP because the firewall itself resolves through public DNS), branch `main`, user `git`, no force push.
- GitLab protects the default branch after the first push. The deploy key must then be added under Settings › Repository › Protected branches › Allowed to push, or every later push is rejected.

## Known quirks
- **config.xml contains secrets in clear text** (VPN keys, API tokens, password hashes). The GitLab project must stay private, with no other members. That is why it has its own group instead of living in `isms`, where other roles have access.
- **A quiet week and a dead push look the same in Git**, because OPNsense only commits on change. The check stage therefore compares the last commit with the firewall's own "last config change" and fails if a change is still missing after 26 hours.
- **The bucket needs its own name** (`k8s-config-backup`): Velero marks its storage location unavailable when it finds foreign top-level folders.
- Objects are never deleted; one a day adds up to roughly 60 MB a year.

## Common operations
- **Run now:** `kubectl create job -n automation --from=cronjob/config-backup config-backup-manual`
- **Alerts:** `KubeJobFailed` for a failed run, `ConfigBackupStale` after 50 hours without a success.
- **Restore without the cluster:**
  1. Get the S3 credentials (`intercolo`) and the repository's age key from 1Password.
  2. Download `opnsense/<year>/<date>-config.xml.sops` from the bucket `k8s-config-backup`.
  3. Decrypt: `SOPS_AGE_KEY_FILE=age.key sops decrypt --input-type json --output-type binary <file> > config.xml`
  4. Install OPNsense and import `config.xml` under System › Configuration › Backups. On different hardware, check the interface assignment.
  5. Delete the decrypted file.
