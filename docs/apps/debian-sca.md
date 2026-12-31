# debian-sca

> **Namespace**  automation
> **Source**     plain manifests (one ConfigMap)
> **Used by**    [dnssrv](dnssrv.md), [n8n-sandbox](n8n-sandbox.md)

## What it does here
Holds what the two Debian servers share for CIS Debian 13 v1.1.0: the hardening the DEBIAN13-CIS role leaves open, and the Wazuh SCA policy `isms_cis_debian13_srv` that measures it. The jobs `dnssrv-ansible` and `n8n-sandbox-ansible` mount the ConfigMap at `/sca`.

## Repo layout
| File in `kubernetes/apps/automation/debian-sca/app/files` | Purpose |
| --- | --- |
| `harden.yml` | Tasks after the role: 32-bit audit rules, package sources over https, unused kernel modules, core limit, permissions |
| `sca.yml` | Installs the policy and its script on the host, prints the result in the job log |
| `isms_cis_debian13_srv.yml` | The policy, 220 checks, ids 903000 and up: 184 for CIS Debian 13 and 36 for CIS NGINX 3.1.0 (`nginx-<recommendation>`, pass on a host without nginx). Every check calls the script |
| `isms_srv_sca.sh`, `isms_srv_sca.py` | The checks. `srv-sca <recommendation>` prints one line, `PASS` or `FAIL: reason` |
| `cis_modules.py`, `cis_apt_keys.py` | Helpers of `harden.yml`: which modules can go, whether every package source has its own key |

The target values (approved listeners, SUID files, modules, IPv6 per interface) differ per host: `sca_vars.yml` in the two playbook folders.

## Known quirks
- **Why an own policy:** Wazuh's `cis_debian13` lacks about 160 recommendations, knows only one spelling of a setting, or calls a missing feature "not applicable". A broken own check fails; it never turns "not applicable".
- **Copied from proxmox-ansible:** the checks come from `isms_pve_sca.sh` and `isms_summary.py` there. Fix a shared check in both places.
- **Audit rules need a restart.** The running rules are locked (`-e 2`). `harden.yml` marks the restart; `dnssrv` does it at 04:15, the sandbox VM at the end of its nightly run.
- **arm64 has no older 64-bit calls** (`open`, `chmod`, `rename`): on `dnssrv` the checks ask for the modern ones only. The 32-bit rules list both.
- **A new listener, SUID file or module** fails its check until it is listed in `sca_vars.yml`.

## Common operations
- **Run a check on the host:** `sudo /usr/local/lib/isms/srv-sca 6.2.3.4`, or `--all`.
- **Results in Wazuh:** the agent scans every 12 hours and after a restart.
