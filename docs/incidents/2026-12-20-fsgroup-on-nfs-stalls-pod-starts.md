# fsGroup on NFS Volumes Makes Every Pod Start Change Every File

- **Date:** 2026-12-20
- **Component:** monitoring/loki, immich/immich, nextcloud/nextcloud (StorageClass `zfs-nfs`)
- **Severity:** SEV2 — Loki unavailable and an Immich upgrade rolled back; slow restarts everywhere else
- **Duration of impact:** Loki 2026-10-27 (one start took 37 min); Immich 2026-12-20 (three failed upgrades, old version kept running); Nextcloud 5.5 min per restart until 2026-12-21
- **Data loss:** None

> Written 2026-12-27 from the fixing pull requests, commits and notes of the time, not during the incident.

## TL;DR
A pod with `fsGroup` on a `zfs-nfs` volume makes the kubelet change the owner of every file on the volume before the containers start, on **every** start. The setting that should prevent this, `OnRootMismatch`, never takes effect on this StorageClass. With large volumes the start takes longer than Helm waits. Pods that run as root do not need `fsGroup`, so it was removed.

## Impact
- Loki: no logs could be queried while the pod started (about 190,000 files, 37 minutes)
- Immich: upgrade to v3.4.3 failed three times
- Nextcloud: 5.5 minutes offline at every restart (49,000 files)

## Symptoms
```
VolumePermissionChangeInProgress: Setting volume ownership for ... is taking longer than expected
```

**Key signal:** the pod stays in `ContainerCreating` with this event, and the time grows with the number of files.

## Root cause
**Trigger:** any restart of a pod with `fsGroup` on a big volume.

**Underlying cause:** `OnRootMismatch` skips the work only if the volume's root directory already has the right group and mode including the setgid bit. The StorageClass sets `mountPermissions: "0755"`, and csi-driver-nfs writes that to the root directory on **every** mount. So the condition is never met.

## Timeline
- 2026-10-27 — Loki: Helm timeout raised to 30, then 60 minutes; then a static volume with `mountPermissions: 2775`
- 2026-12-20 — Immich: `OnRootMismatch` tried (#356), no effect; `fsGroup` removed (#357)
- 2026-12-21 — Nextcloud: `fsGroup` removed, start 5.5 min → 1 s
- 2026-12-27 — the last one, the Nextcloud post-install Job

## Diagnosis process

### What did NOT work
- A longer Helm timeout: hides it, every start stays slow
- `fsGroupChangePolicy: OnRootMismatch`: see root cause
- `chmod 2775` on the root directory by hand: reset by the next mount
- Nextcloud: `podSecurityContext` at the top level of the values, which the chart ignores

### What DID work
Removing `fsGroup` where the container runs as root or already owns its files, and `mountPermissions: 2775` on the volume where the group is needed (Loki).

## Fix applied

### Live remediation
None beyond the merged changes. While an old pod is still changing files on the same node, the new one waits for it once.

### Preventive change committed
- Loki: static volume in `kubernetes/apps/monitoring/loki/` ([cypr0/k8s-ops#237](https://github.com/cypr0/k8s-ops/pull/237))
- Immich [cypr0/k8s-ops#357](https://github.com/cypr0/k8s-ops/pull/357), Nextcloud [cypr0/k8s-ops#374](https://github.com/cypr0/k8s-ops/pull/374) and its Job [cypr0/k8s-ops#384](https://github.com/cypr0/k8s-ops/pull/384)

## Runbook — if this fires again
1. `kubectl describe pod <pod>` shows the event above
2. Does the container run as root, or do the files already belong to its user? Remove `fsGroup` and check the rendered manifest, charts add it themselves
3. Otherwise use a static volume with `mountPermissions: 2775`, see Loki

## References
- [cypr0/k8s-ops#237](https://github.com/cypr0/k8s-ops/pull/237)
- [cypr0/k8s-ops#357](https://github.com/cypr0/k8s-ops/pull/357)
- [cypr0/k8s-ops#374](https://github.com/cypr0/k8s-ops/pull/374)
- `docs/apps/immich.md`, `docs/apps/csi-driver-nfs.md`

## Action items
- [x] Loki, Immich, Nextcloud fixed
- [x] Postmortem written (this file)
- [ ] The same combination still exists for Prometheus, Alertmanager, Grafana, Trivy, the Wazuh indexer and manager, Postgres and the DMARC exporter (checked 2026-12-27). Their volumes hold few files, so nothing is slow today; fix it when a start takes noticeably longer
