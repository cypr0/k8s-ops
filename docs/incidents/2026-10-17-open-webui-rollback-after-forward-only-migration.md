# Open WebUI Upgrade Rolled Back Mid-Migration, Then Neither Version Starts

- **Date:** 2026-10-17
- **Component:** open-webui/open-webui (`kubernetes/apps/open-webui/open-webui/app/helmrelease.yaml`)
- **Severity:** SEV2 — one app down; workaround by hand
- **Duration of impact:** 2026-10-17, from the automatic upgrade to v0.12.3 until the live fix the same morning (exact start not recorded)
- **Data loss:** None

> Written 2026-12-27 from the fixing pull requests, commits and notes of the time, not during the incident.

## TL;DR
The new version migrates its database before it opens its port. That took longer than the liveness probe and Helm allowed, so Helm rolled back to the old version, which cannot read the already migrated database. The fix is a startup probe and a longer Helm timeout, so that a slow start is never treated as a failure.

## Impact
- Open WebUI unavailable
- Tool synchronisation failed as well, because of an unrelated API change in the same release
- All other apps unaffected

## Symptoms
```
alembic.util.exc.CommandError: Can't locate revision identified by '0bd252b206fb'
too many values to unpack (expected 2)          (sync_tools.py)
```

**Key signal:** the crash-looping pod runs the **old** image and complains about an unknown database revision.

## Root cause
**Trigger:** the update from v0.12.0 to v0.12.3: 85 s of image pull (1.6 GB) plus migrations.

**Underlying cause:** `kubernetes/flux/cluster/ks.yaml` sets `RemediateOnFailure` for every HelmRelease, i.e. rollback. That is wrong for an app that migrates its data forward only at startup: after the migration there is no way back. The liveness probe allowed about 60 s, Helm 5 minutes. Nextcloud has the same property and went through several failed releases the same day (35.0.1 to 35.0.2), but recovered by itself.

## Timeline
- 2026-10-17, morning — upgrade, rollback, crash loop
- 10:19 — fix opened, the same probe already applied live
- 10:24 — merged

## Diagnosis process

### What did NOT work
- The automatic rollback itself: it caused the outage

### What DID work
Going forward instead of back: starting the new version with enough time. Postgres runs these migrations in transactions, so an interrupted one continues cleanly.

## Fix applied

### Live remediation
```bash
flux suspend helmrelease open-webui -n open-webui
kubectl -n open-webui set image deployment/open-webui '*=<new image>'
# add the startup probe, wait until the pod is ready, merge the fix, then:
flux resume helmrelease open-webui -n open-webui
```

### Preventive change committed
- `kubernetes/apps/open-webui/open-webui/app/helmrelease.yaml`: startup probe (90 × 10 s) and `timeout: 20m` ([cypr0/k8s-ops#186](https://github.com/cypr0/k8s-ops/pull/186))
- `sync_tools.py`: independent of the number of returned values

## Runbook — if this fires again
1. Which image does the failing pod run, and does it report an unknown revision? Then this is it
2. Suspend the HelmRelease, otherwise Flux rolls back again
3. Start the **new** image, never the old one
4. Give it time: `kubectl logs -f` shows the migrations
5. Fix probe and timeout in Git, then resume

## References
- [cypr0/k8s-ops#186](https://github.com/cypr0/k8s-ops/pull/186)
- `docs/apps/open-webui.md`, `docs/apps/nextcloud.md`

## Action items
- [x] Live fix applied
- [x] Startup probe and timeout committed (`6489eee4`)
- [x] Postmortem written (this file)
- [ ] Check which other apps migrate at startup without a startup probe (known: Open WebUI, Nextcloud)
