# dnssrv

> **Namespace**  automation (the jobs)
> **Source**     plain manifests (CronJobs) with Ansible playbooks
> **Hostname**   `dnssrv.${SECRET_DOMAIN}` (home network only)

## What it does here
`dnssrv` is a Raspberry Pi 4 in the home network with Pi-hole, the DNS server the Fritzbox hands out. It runs Raspberry Pi OS Lite (Debian 13), Pi-hole and the Wazuh agent, nothing else.

| Job | When | Does |
| --- | --- | --- |
| `dnssrv-ansible` | 04:45 | packages, CIS hardening, Pi-hole update, blocklists and settings, certificate, Wazuh agent |
| `dnssrv-audit` | 07:00 | read-only check, raises `DnssrvAuditFailed` (Pushover) on any finding |

The check covers DNS answers (public, internal, blocked, broken DNSSEC signature), Pi-hole settings and blocklists, open ports, failed units, services, certificate, undervoltage, SSH settings, automatic updates and free space.

## Path
The pods reach the Pi through the site-to-site tunnel: OPNsense rule 224 (`Mgmt_K8s_Nodes` to `Dnssrv_Host`, port 22, logged). The agent uses rule 146 to reach `192.168.10.111:1517`.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/automation/dnssrv-ansible/app/playbooks/vars.yml` | Declared state of Pi-hole: upstream, names, forwarding, blocklists |
| `.../playbooks/base.yml` | Packages, network, automatic updates, kernel command line |
| `.../playbooks/cis_vars.yml` | CIS settings and every deviation with its reason |
| `.../playbooks/sca_vars.yml` | Target values of the ISMS checks: listeners, SUID files, modules ([debian-sca.md](debian-sca.md)) |
| `.../playbooks/pihole.yml` | Installs and configures Pi-hole |
| `.../playbooks/audit.yml` | The morning check |
| `.../app/certificate.yaml` | Let's Encrypt certificate, copied to the Pi by the nightly run |

## Secrets
1Password item `dnssrv`: `DNSSRV_SSH_KEY` (key of the user `ansible`), `DNSSRV_PIHOLE_PASSWORD`. The domains that blocklists must never touch come from `cluster-secrets`.

## DNS
- **Upstream** is the Fritzbox, whose resolver validates DNSSEC. Pi-hole's own validation is off: the own domain is signed in public, its internal answers are not.
- **The own domain and 192.168.10.0/24** go to the cluster's k8s-gateway (`192.168.10.102`), names of the home network to the Fritzbox.
- **The Pi itself** asks the Fritzbox, so updates work while Pi-hole is down.
- Settings declared in `vars.yml` win over the web interface every night. Allowed and denied domains added there by hand are removed as well.

## Certificate
cert-manager issues a six-day Let's Encrypt certificate (profile `shortlived`) and renews it 53 hours before its end. `dnssrv-ansible` copies it to `/etc/pihole/dnssrv.pem` every night and restarts Pi-hole when it changed. The morning check complains when less than 48 hours are left.

## Unlocking the Proxmox host

`pve-unlock.service` brings the Proxmox host the passphrase of its encrypted storage after a reboot; see
[proxmox-ansible, Encrypted storage](proxmox-ansible.md#encrypted-storage). The passphrase comes from the 1Password field
`PVE_ZFS_KEY` and lies in `/etc/pve-unlock`. A new card makes a new SSH key: copy the public key that the nightly run
prints into `PVE_UNLOCK_PUBKEY` of `proxmox-ansible`.

## Setting up a new card or USB medium
1. Raspberry Pi Imager: Raspberry Pi OS Lite (64-bit, Debian 13). Host name `dnssrv`, user `cypr0`, SSH with public key only, no Wi-Fi. A USB stick or SSD works as well as a card. Keep the old card, it is the way back.
2. Shut the Pi down, take the old card out, insert the new medium and start. The Pi tries the SD card first, so with a USB medium the slot has to stay empty. The Fritzbox gives it the same address (fixed lease). Until step 5 is done there is no DNS in the home network.
3. Create the automation user on the Pi:
   ```bash
   sudo useradd --create-home --shell /bin/bash ansible
   sudo install -d -m 700 -o ansible -g ansible /home/ansible/.ssh
   echo '<public key of DNSSRV_SSH_KEY>' | sudo tee /home/ansible/.ssh/authorized_keys
   echo 'ansible ALL=(ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/ansible
   sudo chmod 440 /etc/sudoers.d/ansible
   ```
4. Put the new host key (`ssh-keyscan -t ed25519 192.168.40.250`, compared with `ssh-keygen -lf` on the Pi) into `scripts/known_hosts` and merge.
5. `kubectl -n automation create job --from=cronjob/dnssrv-ansible dnssrv-setup`. DNS is back after about five minutes, the hardening follows. The first run ends at the Wazuh agent, which is not enrolled yet.
6. Enroll the agent ([wazuh.md](wazuh.md), Agents), run the job again, then `dnssrv-audit`.

7. Give the administrator `phiros-cmd` a password (`sudo passwd phiros-cmd`). `accounts.yml` creates the account locked, with the same key as on the Proxmox host; without a password `sudo` does not work for it. The next run then deletes the first user `cypr0` with its home directory and its sudo rule; until then it keeps SSH access, and the run ends with an error in `sudo.yml`.

## Known quirks
- **In-place upgrades between Debian releases are not supported by Raspberry Pi.** Use a new card.
- **Deviations from CIS** beyond those of the n8n sandbox: no separate partitions, no boot loader password (no GRUB), `usb-storage` stays (built into the kernel), root stays locked, sudo without a password for `ansible` only (`sudo.yml` takes it from the first user, who needs a password of their own), a full audit log rotates instead of halting the host.
- **Audit rules on arm64:** the CIS role writes them for x86, and `auditd` then stays down after a restart. `run.sh` adapts the role's template after cloning it. Check that when the role is updated.
- **Restarts:** automatic updates restart the Pi at 04:15 when needed; DNS is away for about a minute.
