# config-backup

> **Namespace**  automation
> **Source**     plain manifests (CronJob)
> **Hostname**   none

## What it does here
Keeps the configuration of the firewall and of the Proxmox host restorable, without backing up whole machines.

**OPNsense**

1. OPNsense commits every config change locally and pushes it to the private GitLab project `infra/opnsense-config` once a night (plugin `os-git-backup`). That is the history.
2. The CronJob `config-backup` (06:00) copies the newest `config.xml` to S3, encrypted. That is the disaster copy: GitLab runs in this cluster, behind that firewall and on the same host, so it is gone in exactly the case where the config is needed.

**Proxmox host**

The CronJob `config-backup-pve` (06:15) connects as the `ansible` user and stores one encrypted `pve.tar.gz` per day: all of `/etc` (with `/etc/pve`: VM definitions, storage, users, keys), `/usr/local`, the crontabs, and `inventory/` with disks, ZFS datasets and their local properties, packages, addresses, routes and firewall rules. It holds no VM disks.

**Wazuh manager**

The CronJob `config-backup-wazuh` (06:20, namespace `wazuh`, `kubernetes/apps/security/wazuh/backup/`) stores `client.keys` and the internal CA, encrypted, as `wazuh/<year>/<date>-wazuh.tar.gz.sops`. With both, all agents reconnect to a new manager on their own ([wazuh.md](wazuh.md)).

The Talos VMs need no backup (rebuilt from `talos/`, data in Velero and CNPG backups).

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/automation/config-backup/app/cronjob.yaml` | OPNsense. Four stages: fetch, check, encrypt, upload. Each holds only its own credentials |
| `kubernetes/apps/automation/config-backup/app/cronjob-pve.yaml` | Proxmox host. Fetch, encrypt, upload |
| `kubernetes/apps/automation/config-backup/app/scripts/pve-export.sh` | Runs on the Proxmox host over SSH and writes the archive to stdout |
| `kubernetes/apps/automation/config-backup/app/scripts/` | The stage scripts |
| `kubernetes/apps/automation/config-backup/app/externalsecret.yaml` | Secrets per stage |
| `kubernetes/apps/automation/config-backup/app/ciliumnetworkpolicy.yaml` | Egress to GitLab, OPNsense and S3 |

## Secrets
| Secret | 1Password item | Fields |
| --- | --- | --- |
| Deploy token, `read_repository` only | `config-backup` | `opnsense_git_user`, `opnsense_git_token` |
| OPNsense API user of the ISMS collector | `isms-collector` | `opnsense_key`, `opnsense_secret` |
| SSH key of the host's `ansible` user | `proxmox` | reuses the Secret `proxmox-ansible-credentials` ([proxmox-ansible.md](proxmox-ansible.md)) |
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
- **The Proxmox host key is pinned** in `scripts/known_hosts_pve`. After a reinstall of the host it has to be replaced there.
- **An empty `/etc/pve` is an error.** Without a running `pve-cluster` the directory is empty, so the fetch stage refuses an archive without VM definitions and `storage.cfg`.
- The bucket is part of the weekly protected copy ([backup-copy.md](backup-copy.md)).
- Objects are never deleted; the OPNsense copies add up to roughly 60 MB a year.

## Common operations
- **Run now:** `kubectl create job -n automation --from=cronjob/config-backup config-backup-manual` (or `cronjob/config-backup-pve`)
- **Alerts:** `KubeJobFailed` for a failed run, `ConfigBackupStale` after 50 hours without a success.
- **Restore the Proxmox host:** decrypt `pve/<year>/<date>-pve.tar.gz.sops` as below, reinstall Proxmox VE, then take the parts over one by one: `etc/network/interfaces`, `etc/hosts`, datasets from `inventory/zfs-properties.tsv`, `etc/pve/storage.cfg`, the VM definitions from `etc/pve/nodes/<node>/qemu-server/`. Do not unpack it over a running system. Hardening comes from `proxmox-ansible`. This has not been rehearsed.
- **Restore OPNsense without the cluster:**
  1. Get the S3 credentials (`intercolo`) and the repository's age key from 1Password.
  2. Download `opnsense/<year>/<date>-config.xml.sops` from the bucket `k8s-config-backup`.
  3. Decrypt: `SOPS_AGE_KEY_FILE=age.key sops decrypt --input-type json --output-type binary <file> > config.xml`
  4. Install OPNsense and import `config.xml` under System › Configuration › Backups. On different hardware, check the interface assignment.
  5. Delete the decrypted file.
