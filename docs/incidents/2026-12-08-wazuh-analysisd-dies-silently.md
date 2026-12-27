# Wazuh Stops Alerting for Days While Its Pod Stays Ready

- **Date:** 2026-12-08
- **Component:** wazuh/wazuh-manager-master (`kubernetes/apps/security/wazuh/`)
- **Severity:** SEV2 — security monitoring without alerts, twice, noticed late
- **Duration of impact:** 2026-12-02 ~05:30 to 2026-12-06 17:54 (about 4.5 days) and 2026-12-08 05:30 to 2026-12-09 18:48 UTC (about 37 hours)
- **Data loss:** Yes — events of all agents in these two periods were not analysed and are not in the index

> Written 2026-12-27 from the fixing pull requests, commits and notes of the time, not during the incident.

## TL;DR
`wazuh-analysisd`, the process that turns events into alerts, died a few minutes after the daily job had reloaded its lists through the API. It is a child process, so the container kept running and Kubernetes saw nothing wrong. Now a probe restarts the container when the process is missing, the job restarts the manager instead of hot-reloading it, and an outside check alerts when no alerts arrive.

## Impact
- No alerts from any agent (Proxmox host, OPNsense, sandbox, Mac)
- No notification about it
- Agents, API and dashboard looked normal

## Symptoms
```
remoted: (1210): Queue 'queue/sockets/queue' not accessible
API:     Some Wazuh daemons are not ready yet ... (wazuh-analysisd->failed)
ossec.log: Duplicate name ... rejecting enrollment       (agents re-enrolling every ~6 min)
```

**Key signal:** no new daily file under `alerts/`, while the pod is `Running` and `Ready`.

## Root cause
**Trigger:** the IOC feed job calling `PUT /manager/analysisd/reload` at 05:23.

**Underlying cause:** two things. The hot reload sometimes kills the process on 4.14.11, even though that release contains the upstream fix #40907 (it worked on 12-01 and 12-07); why is not known. And nothing checked the process itself: the pod's readiness says only that the container runs. It was no memory problem (877 of 1536 MiB, no OOM event).

## Timeline
- 12-02 05:23 — reload, process gone about 7 minutes later
- 12-06 17:54 — back by chance, a rollout restarted the pod
- 12-08 05:30:40 — dead again
- 12-09 18:48 — restarted by hand; 18:57 fix merged
- 12-12 — alert flow is watched from outside

## Diagnosis process

### What did NOT work
- Looking for a memory problem: all counters were 0
- Relying on the pod status and on the container log

### What DID work
`wazuh-control status` in the manager container lists every process.

## Fix applied

### Live remediation
```bash
kubectl -n wazuh exec wazuh-manager-master-0 -- /var/ossec/bin/wazuh-control restart
```

### Preventive change committed
- Liveness probe on analysisd, remoted and wazuh-db ([cypr0/k8s-ops#303](https://github.com/cypr0/k8s-ops/pull/303))
- IOC feed job: `PUT /manager/restart`, then waits for the three processes
- Gatus check "Wazuh Alert Flow": at least one alert in 15 minutes ([cypr0/k8s-ops#307](https://github.com/cypr0/k8s-ops/pull/307))

## Runbook — if this fires again
1. `kubectl -n wazuh exec wazuh-manager-master-0 -- /var/ossec/bin/wazuh-control status`
2. Restart as above and check that alerts arrive
3. If the probe restarts the container again and again, read `ossec.log` from before the restart and stop the IOC feed job (`kubectl -n wazuh get cronjobs`)

## References
- [cypr0/k8s-ops#303](https://github.com/cypr0/k8s-ops/pull/303)
- [cypr0/k8s-ops#307](https://github.com/cypr0/k8s-ops/pull/307)
- `docs/apps/wazuh.md`

## Action items
- [x] Live fix applied
- [x] Probe and restart committed (`4b70df99`)
- [x] Outside check on the alert flow
- [x] Postmortem written (this file)
- [ ] Record both gaps as security events in the ISMS
