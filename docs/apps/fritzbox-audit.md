# fritzbox-audit

> **Namespace**  automation
> **Source**     plain manifests (CronJob) with a Python script
> **Hostname**   none

## What it does here
Holds the wanted settings of the FRITZ!Box at home as code and compares the box with them every morning (07:15). Any difference fails the job (alert `KubeJobFailed`). It never changes anything.

Checked: remote access, MyFRITZ!, port shares, UPnP, file sharing, number of users, second factor, DHCP range and DNS server, Wi-Fi encryption, updates. The list is `DECLARED` in `app/scripts/audit.py`.

Not visible through the interface used (TR-064): port shares over IPv6, WPS.

## No automatic backup
The box asks for a second factor (a key press on the box or a phone) for every export of its settings. Switching that off would weaken the box, so the export stays manual: *System → Backup*, after larger changes.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/automation/fritzbox-audit/app/scripts/audit.py` | Declared state and comparison |
| `kubernetes/apps/automation/fritzbox-audit/app/cronjob.yaml` | Schedule, address, certificate fingerprint |

## Requirements outside this repository
- **FRITZ!Box:** "Access for applications" is on. The user of the check has the right "FRITZ!Box Settings" and no access from the internet. The box has no read-only right.
- **1Password:** item `fritzbox` with `username` and `password`.
- **OPNsense:** rule 266 lets the Kubernetes nodes reach the alias `Fritzbox_Host` on port 49443.

## Common operations
- **Run now:** `kubectl create job -n automation --from=cronjob/fritzbox-audit fritzbox-audit-manual`
- **See the findings:** `kubectl -n automation logs -l app.kubernetes.io/name=fritzbox-audit --tail=40`
- **"certificate of the box has changed":** compare the printed fingerprint with the one the box shows from inside the home network, then update `FRITZ_FINGERPRINT` in `cronjob.yaml`.
