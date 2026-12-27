# Incident Postmortems

One file per notable incident: `YYYY-MM-DD-<slug>.md`, skeleton at
[`../templates/incident.md`](../templates/incident.md). Written per the
contract in [`../prompts/app-docs-campaign.md`](../prompts/app-docs-campaign.md).

Severity scale (sized for a one-operator homelab, no on-call rotation):

| Level | Meaning |
| --- | --- |
| **SEV1** | Full outage of something cluster-wide-depended-on (SSO, DNS, the apiserver itself), or real data-loss risk |
| **SEV2** | A single app degraded/down, or a workaround exists, no data loss |
| **SEV3** | Cosmetic, caught before user impact, or a near-miss worth recording anyway |

## Index

| Date | Severity | Incident |
| --- | --- | --- |
| 2026-07-04 | SEV2 | [Kyverno rollout schedules onto a control-plane node, Talos OOM-kills cgroups mid-rollout](2026-07-04-kyverno-rollout-oom-kills-control-plane-node.md) |
| 2026-07-05 | SEV2 | [Velero server OOM-killed by the first live restore-test (unscoped namespace restore)](2026-07-05-velero-server-oom-unscoped-restore-test.md) |
| 2026-08-15 | SEV1 | [Control-Plane Nodes Run Out of Memory and Look Like a Flapping Network](2026-08-15-control-plane-memory-exhaustion-looks-like-network-flapping.md) |
| 2026-08-16 | SEV1 | [CoreDNS AAAA template rule breaking internal service resolution](2026-08-16-coredns-aaaa-nxdomain-breaks-internal-dns.md) |
| 2026-08-16 | SEV1 | [Authentik GeoIP sidecar crash-loop causing full SSO outage](2026-08-16-authentik-geoip-sidecar-sso-outage.md) |
| 2026-08-16 | SEV2 | [hermes-agent restore-PVC ownership fix broke production](2026-08-16-hermes-agent-restore-pvc-chown-permission-denied.md) |
| 2026-08-16 | SEV3 | [Immich VectorChord extension-image GLIBC mismatch on the shared CNPG cluster](2026-08-16-immich-vectorchord-glibc-mismatch.md) |
| 2026-09-20 | SEV1 | [Missing CiliumNetworkPolicy egress ports silently drop 28% of Prometheus scrape targets](2026-09-20-cilium-cnp-scrape-target-drop.md) |
| 2026-09-20 | SEV1 | [external-dns v0.22.0 annotation-prefix rename silently drops public DNS](2026-09-20-external-dns-annotation-prefix-rename-breaks-public-dns.md) |
| 2026-09-27 | SEV2 | [Mailu Postfix Chart Upgrade Deadlocks: RollingUpdate + Shared RWX PVC Lock File](2026-09-27-mailu-postfix-rollingupdate-rwx-pvc-deadlock.md) |
| 2026-10-11 | SEV3 | [Wazuh rule 100406 burns 83% of the monthly Pushover quota in 11 days](2026-10-11-wazuh-pushover-quota-exhaustion.md) |
| 2026-10-17 | SEV2 | [Authentik 2026.8.4 upgrade stalled by the GeoIP sidecar (third time)](2026-10-17-authentik-upgrade-stalled-geoip-quota.md) |
| 2026-10-17 | SEV2 | [Cilium Leaves Long-Lived UDP Clients Talking to Pods That No Longer Exist](2026-10-17-cilium-socket-lb-strands-udp-clients.md) |
| 2026-10-17 | SEV2 | [Open WebUI Upgrade Rolled Back Mid-Migration, Then Neither Version Starts](2026-10-17-open-webui-rollback-after-forward-only-migration.md) |
| 2026-10-27 | SEV2 | [Object-store write outage fails every backup path, silently](2026-10-27-s3-write-outage-silent-backup-failure.md) |
| 2026-11-16 | SEV2 | [hermes-agent down six days: init containers locked out of /opt/data](2026-11-16-hermes-agent-init-uid-permission-denied.md) |
| 2026-12-08 | SEV2 | [Wazuh Stops Alerting for Days While Its Pod Stays Ready](2026-12-08-wazuh-analysisd-dies-silently.md) |
| 2026-12-20 | SEV2 | [fsGroup on NFS Volumes Makes Every Pod Start Change Every File](2026-12-20-fsgroup-on-nfs-stalls-pod-starts.md) |
| 2026-12-21 | SEV1 | [Postgres Backups Ran Every Night but Could Not Be Restored](2026-12-21-postgres-backups-could-not-be-restored.md) |
