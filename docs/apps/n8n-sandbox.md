# n8n sandbox (VM 300 + n8n-sandbox-ansible)

> **Namespace**  automation (the job); the service itself runs outside Kubernetes on VM 300
> **Source**     plain manifests: `CronJob` + generated `ConfigMap` (`kubernetes/apps/automation/n8n-sandbox-ansible/app/`); upstream `n8n-io/n8n-sandbox-service` 1.20.0 (images digest-pinned in `sandbox.yml`); CIS role `ansible-lockdown/DEBIAN13-CIS` 1.1.1 (MIT, pinned tag + commit in `run.sh`)
> **Hostname**   none. The sandbox API is `https://192.168.50.10:8443`, reachable only from the K8s nodes

## What it does here
The n8n Assistant (Instance AI) can only build workflows with a code sandbox. The self-hosted n8n sandbox service runs every sandbox inside a privileged Docker-in-Docker runner (or Sysbox), and neither fits Talos. So it runs on its own small VM in an isolated network segment, hardened to CIS Debian 13 Level 2, and n8n talks to it over TLS. The `n8n-sandbox-ansible` CronJob builds and re-converges that VM every night.

## Architecture at a glance
- **VM 300 `n8n-sandbox`** on the Proxmox host: Debian 13, 4 vCPU, 6 GiB, OVMF with Secure Boot. Disks: 16 GiB root and 64 GiB LVM (`vg_sys`: `/var`, `/var/tmp`, `/var/log`, `/var/log/audit`, `/home`, `/tmp`, and 30 GiB `/var/lib/docker`). Bridge `vmbr2` has no host IP. The only gateway is OPNsense interface `SANDBOX` (opt2, `192.168.50.1/24`).
- **Sandbox stack** in `/opt/n8n-sandbox` (docker compose, systemd unit `n8n-sandbox.service`):
  - `sandbox-certs`: one-shot that creates the API↔runner mTLS material.
  - `sandbox-api`: HTTP on `127.0.0.1:8080` only.
  - `sandbox-runner-1`: privileged DinD, never published.
- **TLS proxy:** nginx on the host (not in Docker, so ufw's INPUT rules apply) serves TLS 1.3 on `192.168.50.10:8443` and forwards to `127.0.0.1:8080`. Its certificate comes from a private CA on the VM (`/etc/n8n-sandbox/tls`). The CA key never leaves the VM. Requests for any other host name are closed without an answer (`return 444`); the handshake itself cannot be refused, because n8n connects to the address, without SNI. Session tickets are off (ISMS exception, CVE-2026-97629).
- **Depended on by:** n8n ([n8n.md](n8n.md)) via `N8N_SANDBOX_SERVICE_URL`.
- **Depends on:**
  - OPNsense rules (outside the repo).
  - Wazuh manager: agent `n8n-sandbox.${SECRET_DOMAIN}`.
  - 1Password items `n8n` and `wazuh`.
  - GitHub, for the role clone.

## Network path and firewall
- **n8n → sandbox:** n8n pod → node IP (Cilium masquerade, `ipv4-native-routing-cidr` 10.42.0.0/16) → OPNsense LAN rule 240 (`Mgmt_K8s_Nodes` → `Sandbox_Host:8443`) → VM ufw (8443 only from the 7 Talos node IPs) → nginx → API.
- **Job → VM:** OPNsense LAN rule 222 (`Mgmt_K8s_Nodes` → `Sandbox_Host:22`). The job pins the VM's host key (`scripts/known_hosts`).
- **Admin access:** VPN rule 122 (`Mgmt_Admins` → `Sandbox_Host:22`). Login as `ansible` with key only (sshd `AllowUsers ansible`).
- **Everything else into the segment** is blocked by LAN rule 285 (block any → opt2, logged).
- **Out of the segment** (rules 510–590): DNS to OPNsense, Wazuh 1517, `!Private_Nets` on 443/tcp and 123/udp. Everything else is blocked and logged. Sandboxes therefore reach the internet on 443 only (pip, npm, APIs), never the LAN. The runner adds its own block on RFC1918, link-local and CGNAT on top (`egress: public`).
- **VM ufw outbound:** 53, 123, 443, 1514, 1515. Container traffic is forwarded and does not pass ufw's OUTPUT chain; OPNsense is the control there.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/automation/n8n-sandbox-ansible/ks.yaml` | Flux Kustomization. **No** `postBuild` substitution: the playbooks use `${VAR}` for the shell and compose |
| `.../app/cronjob.yaml` | Nightly 03:45 UTC, plain `alpine`, workers only, `activeDeadlineSeconds: 3600` |
| `.../app/externalsecret.yaml` | `n8n-sandbox-ansible-secret` (see Secrets) |
| `.../app/ciliumnetworkpolicy.yaml` | Egress: DNS, `192.168.50.10:22`, world 443 (apk, GitHub) |
| `.../app/kustomization.yaml` | `configMapGenerator`: every file below lands flat in `/scripts` |
| `.../app/scripts/run.sh` | Installs Ansible, clones the CIS role at tag 1.1.1, checks it against commit `25135f9c`, runs `site.yml` |
| `.../app/scripts/fix_key.py`, `known_hosts` | Repairs a 1Password-collapsed SSH key; the VM's pinned ed25519 host key |
| `.../app/playbooks/site.yml` | Imports the plays below in order |
| `.../app/playbooks/prepare.yml` | Guest agent, root break-glass password, one-time LVM migration (only while `/var` is not yet a mountpoint) |
| `.../app/playbooks/cis.yml` + `cis_vars.yml` | DEBIAN13-CIS L1+L2 with the deviations below, plus local follow-ups (AppArmor fix, MTA removal, LLMNR off, AppArmor on the kernel command line) |
| `.../app/playbooks/sca_vars.yml` | Target values of the ISMS checks: listeners, SUID files, modules ([debian-sca.md](debian-sca.md)) |
| `.../app/playbooks/docker.yml` | Docker from Debian (`docker.io`, `docker-cli`, `docker-compose`), daemon.json, overlay/br_netfilter, forwarding sysctls, AIDE exclusion |
| `.../app/playbooks/sandbox.yml` | CA and server cert, compose stack, systemd unit, nginx, ufw rules for 8443 |
| `.../app/playbooks/wazuh.yml` | Keeps the Wazuh agent held and running; the manager upgrades it |

## Secrets
| Key | Source | Used for |
| --- | --- | --- |
| `N8N_SANDBOX_SSH_KEY` | 1Password `n8n` | Private key of the VM's `ansible` user, mounted at `/secrets/ssh_key` |
| `N8N_SANDBOX_GRUB_PW_HASH` | 1Password `n8n` | `grub.pbkdf2…` hash for the GRUB password (CIS 1.4.1). Boot stays unrestricted (`--unrestricted`); editing entries needs the password |
| `N8N_SANDBOX_ROOT_PW_HASH` | 1Password `n8n` | yescrypt hash of root's password (CIS 5.4.2.4). Console only: sshd refuses root |
| `N8N_SANDBOX_API_KEY` | 1Password `n8n` | The service's `SANDBOX_API_KEYS`; n8n sends it as `X-Api-Key` (`N8N_SANDBOX_SERVICE_API_KEY`) |
| `N8N_SANDBOX_REGISTRATION_TOKEN` | 1Password `n8n` | Runner → API registration (`SANDBOX_*_REGISTRATION_TOKEN`) |
| `N8N_SANDBOX_RUNNER_API_KEY` | 1Password `n8n` | API → runner HTTP (`SANDBOX_API_RUNNER_API_KEY` / `SANDBOX_RUNNER_API_KEYS`) |

The clear-text GRUB and root passwords themselves belong in 1Password next to their hashes; the job only needs the hashes. On the VM, the stack secrets sit in `/opt/n8n-sandbox/.env` (root, 0600).

## CIS Debian 13 deviations
Benchmark 1.0.0 via DEBIAN13-CIS 1.1.1, Level 1 + 2, `disruption_high`. Everything is set in `cis_vars.yml`.

| Control | Deviation | Why / compensating control |
| --- | --- | --- |
| 1.1.1.6 overlay module | not disabled | Docker's overlay2 storage driver |
| 3.3.1.1–3.3.1.3 forwarding | `ip_forward=1` | Docker container networking. The VM has one interface in its own segment and routes for nobody else. (The role's sysctl template ignores `deb13cis_is_router`, so the rules are switched off explicitly) |
| 5.2.4 sudo password | `ansible` has NOPASSWD sudo | Automation user without a password. Key-only SSH, `AllowUsers ansible`, every sudo call audited. Same decision as the PVE host |
| 6.1.1.2.x journal-remote | off | No journal-remote server; logs reach Wazuh through the agent |
| 6.2.2.2 audit log retention | `max_log_file_action = rotate` (50 MB) | `keep_logs` would fill `/var/log/audit` and then halt; disk-full and admin-space-left still halt |
| 2.1.19 web server | nginx stays installed | It is the TLS proxy for the sandbox API. Without the exception the role removes it every night and `sandbox.yml` reinstalls it minutes later (TLS outage in between) |
| 7.1.11 world-writable files | reported, not changed (`deb13cis_no_world_write_adjust: false`) | The role's scan walks every local mount, including Docker storage and container overlays, and would rewrite files inside the runner's volume. Sticky bits on world-writable directories are still set |
| 1.3.1.3 AppArmor enforcing | implemented in `cis.yml`, not by the role | The role's blanket `aa-enforce /etc/apparmor.d/*` breaks Docker (see Known quirks). Result: 0 profiles in complain mode, shipped unconfined profiles stay unconfined |

Beyond the role, `cis.yml`:
- sets an explicit SHA-2-only MAC list for sshd;
- turns `AllowUsers` on (the role needs `deb13cis_sshd_limited`);
- adds `apparmor=1 security=apparmor` to the kernel command line;
- removes exim4 and turns off LLMNR/mDNS.

Wazuh's stock SCA policy `cis_debian13` scored 76 % after hardening. Most of the remaining failures are artifacts of that policy:
- It is Debian-12-based, and auditd 4.x lists watches as `-S all -F path=`, so the 6.2.3.x regexes miss.
- It counts the nftables/iptables variants against the chosen ufw.
- It counts rsyslog against the chosen journald.
- It counts the deviations above.

The ISMS therefore reads the affected recommendations from the own policy `isms_cis_debian13_srv` ([debian-sca.md](debian-sca.md)).

## Known quirks
- **DEBIAN13-CIS 1.3.1.3 breaks Docker.** The role runs `aa-enforce /etc/apparmor.d/*`, which strips `flags=(unconfined)` from the ~90 userns-only profiles that apparmor 4.x ships (runc, crun, buildah, …). After that, runc cannot even load `libseccomp.so.2`, and Docker fails with "runc did not terminate successfully: exit status 127".
  - Fix in `cis.yml`: the rule is off, and a one-shot task deletes the modified conffiles and reinstalls apparmor with `--force-confmiss`. `--force-confnew` does *not* restore conffiles on a same-version reinstall. The marker is `/etc/apparmor.d/local/.k8s-ops-restored`.
  - Afterwards, only the profiles shipped in complain mode are enforced.
- **The role does not reboot** after loading the immutable audit rules (`-e 2`). `restart.yml` restarts the VM at the end of a nightly run when new audit rules or a new kernel wait for it; n8n's code sandbox is away for about a minute.
- **`docker-cli` is only a Recommends** of `docker.io` in trixie. With `install_recommends: false` you get a daemon without the `docker` command.
- **Minimal cloud image:** it has no `gpg` and no `python3-debian`. The Wazuh repo is therefore a plain deb822 `.sources` file with the armored `.asc` key.
- **sandbox-certs runs on every `docker compose up`.** It is a one-shot that exits when the mTLS material exists. The playbook ignores it when deciding whether anything changed.
- **Published Docker ports bypass ufw.** That is why the API is published on `127.0.0.1` only and TLS is done by host nginx.

## Common operations
- **Manual run:** `kubectl create job -n automation --from=cronjob/n8n-sandbox-ansible n8n-sandbox-ansible-manual`, then `kubectl logs -n automation -f job/n8n-sandbox-ansible-manual`.
- **Dry run (check mode + diff):** `kubectl create job -n automation --from=cronjob/n8n-sandbox-ansible n8n-sandbox-ansible-check --dry-run=client -o yaml | yq '.spec.template.spec.containers[0].env += [{"name":"ANSIBLE_CHECK","value":"1"}]' | kubectl apply -f -`. It ends with a failure in `prepare.yml`: check mode skips the `findmnt` probe, so the play lists the first-time disk migration and a reboot. Nothing is changed.
- **Health:** from an n8n pod, `node -e "fetch('https://192.168.50.10:8443/healthz').then(r=>r.text()).then(console.log)"`. On the VM, `sudo docker compose -f /opt/n8n-sandbox/compose.yaml ps` and `… logs sandbox-runner-1`.
- **Upgrade the sandbox service:** Renovate opens one pull request for the three images in `sandbox.yml` (`n8n-sandbox` group, no automerge); upstream supports them only as one release. The nightly run rolls them out. Debian packages, Docker included, are updated by every nightly run (CIS 1.2.2.1); a new kernel is started by the same run.
- **Rotate a stack secret:** change it in 1Password, run the job (the stack is recreated), then restart n8n if the API key changed.
- **Renew the TLS server cert** (825 days, issued 2026-12-13): delete `/etc/n8n-sandbox/tls/server.crt` on the VM and run the job. The CA (valid to 2036-12-10) stays, so n8n needs no change.
- **Rebuild the VM:**
  1. Recreate VM 300 from the Debian 13 cloud image, with the `ansible` user's public key via cloud-init.
  2. Update `scripts/known_hosts`.
  3. Run the job. `prepare.yml` migrates to LVM and reboots.
  4. Put the new CA from the "Show the CA certificate" task into `kubernetes/apps/n8n/n8n/app/configmap-sandbox-ca.yaml`.
