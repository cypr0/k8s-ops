# pve-audit

> **Namespace**  automation
> **Source**     plain manifests (CronJob) with an Ansible playbook
> **Hostname**   none

## What it does here
Holds the declared state of the Proxmox host as code and compares the host with it every morning (06:30). Any difference fails the job and raises `PveAuditFailed` (Pushover). It never corrects anything: a wrong automatic change to the network or a VM would take the whole cluster down.

It covers what [proxmox-ansible](proxmox-ansible.md) does **not** set. That job hardens the host and re-applies its settings every night.

| Area | Declared in |
| --- | --- |
| Network, hosts, DNS, NFS exports, APT sources, kernel command line, storage, node and login settings | `app/files/*.j2`, listed in `pve_files` |
| VMs: CPU, memory, disks, network cards, start order, tags | `pve_vms`, `pve_vm_roles`, `pve_vm_defaults` |
| ZFS filesystems and the properties set by hand | `pve_zfs` |
| Users, tokens, permissions, members of the admin group | `pve_users`, `pve_tokens`, `pve_acl`, `pve_group_members` |
| Failing CIS checks that are accepted | `pve_cis_accepted` |
| Pool health, SMART status, disk wear | `pve_disk_max_wear_percent` |

VMs that are not declared, and settings of a VM that are not declared, count as a difference too. Not covered: the inside of the VMs (the sandbox is converged nightly by [n8n-sandbox-ansible](n8n-sandbox.md), the Talos nodes by `talos/`), and `/etc/hosts` and similar files are compared without comments.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/automation/pve-audit/app/playbooks/pve_state.yml` | The declared state |
| `kubernetes/apps/automation/pve-audit/app/playbooks/audit.yml` | The comparison, read only |
| `kubernetes/apps/automation/pve-audit/app/playbooks/apply.yml` | Sets the harmless VM settings, started by hand |
| `kubernetes/apps/automation/pve-audit/app/scripts/pve_state.py` | Ansible filters that do the comparing |
| `kubernetes/apps/automation/pve-audit/app/cronjob.yaml` | Schedule, environment |

## Secrets
The SSH key comes from the Secret `proxmox-ansible-credentials`. The public addresses and the domain come from `cluster-secrets` (`SECRET_MAIL_PUBLIC_IP`, `SECRET_PVE_IPV6_PREFIX`, `SECRET_DOMAIN`), because this repository is public. In the job log they appear as `<wan-ipv4>` and so on.

## Common operations
- **See the findings:** `kubectl -n automation logs -l app.kubernetes.io/name=pve-audit --tail=60`
- **Run now:** `kubectl create job -n automation --from=cronjob/pve-audit pve-audit-manual`
- **Change something on the host:** change the declared state, merge, change the host, run the audit.
- **Apply start order, autostart, names and tags** (definition only, the running VMs are not touched): `kubectl create job -n automation --from=cronjob/pve-audit pve-apply --dry-run=client -o json | jq '(.spec.template.spec.containers[0].env[] | select(.name=="PVE_PLAYBOOK")).value = "apply.yml"' | kubectl apply -f -`

## Start order
After a reboot of the host: OPNsense (then 90 seconds pause), control plane, workers, sandbox. Everything else routes through OPNsense.

## Known weak spots of the host
- **`rpool` has no redundancy.** Its three NVMe disks form a stripe: if one dies, the pool with all VMs and the NFS data is gone. Backups are the only protection, hence the wear limit and the config backup ([config-backup.md](config-backup.md)).
- **The PVE firewall stays off** (see [proxmox-ansible.md](proxmox-ansible.md)). It would add little:
  - OPNsense filters everything between the networks, and the Talos nodes run their own ingress firewall (`talos/patches/global/machine-firewall.yaml`).
  - OPNsense does not see traffic inside the LAN bridge, which only the Talos nodes, OPNsense and the host share. The host's RPC, NFS and SPICE ports are limited there by its own packet filter.
  - What remains is that the nodes can reach the host's SSH, web interface (8006) and FTP. SSH and NFS are needed; 8006 is not used by anything in the cluster.
- **`/etc/hosts` maps the host name to `10.0.2.15`**, an address left over from the installation. Declared as it is, not corrected.
