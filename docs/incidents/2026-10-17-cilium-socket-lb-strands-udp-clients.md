# Cilium Leaves Long-Lived UDP Clients Talking to Pods That No Longer Exist

- **Date:** 2026-10-17
- **Component:** kube-system/cilium, mail/mailu-rspamd, monitoring/fluent-bit
- **Severity:** SEV2 — spam filter and audit log forwarding degraded for six days, unnoticed
- **Duration of impact:** 2026-10-11 12:15 to 2026-10-17 18:06 UTC (rspamd also after 2026-09-12)
- **Data loss:** Kubernetes audit events of these six days never reached Wazuh

> Written 2026-12-27 from the fixing pull requests, commits and notes of the time, not during the incident.

## TL;DR
Programs that open one UDP socket and keep it lost their connection whenever the pod behind the Service was replaced. rspamd stopped resolving names after a CoreDNS update, so spam checks scored zero. Fluent Bit stopped delivering audit logs to Wazuh after a restart there. The fix is to let Cilium choose the backend per packet instead of once per socket.

## Impact
- rspamd: SPF, DKIM, DMARC and all blocklists without effect; spam in the inbox, legitimate receipts scored as suspicious
- Fluent Bit: 0 audit records delivered to Wazuh, so no detection based on them
- Nothing alerted: both programs kept running

## Symptoms
```
cannot send DNS request: Destination address required      (rspamd)
[engine] failed to flush chunk                             (fluent-bit)
```

**Key signal:** starts exactly with the replacement of a backend pod, and only programs with a permanent UDP socket are affected.

## Root cause
**Trigger:** the replacement of the CoreDNS and the Wazuh manager pods on 2026-10-11.

**Underlying cause:** with socket load balancing inside pods, Cilium binds a connected UDP socket to one backend. When that backend goes away it closes the socket, which some programs never handle. If its table `cilium_lb4_reverse_sk` is full, it does not even do that, and the socket keeps sending to an address that may meanwhile belong to another pod. The table was full on k8s-wrk-3 (68,561 of 68,834 entries, almost all from DNS).

## Timeline
- 2026-09-12 — CoreDNS update, rspamd without DNS for the first time, unnoticed
- 2026-10-11 12:15 — last audit record delivered to Wazuh
- 2026-10-17 — found while investigating spam in the inbox
- 17:07 — rspamd gets its own resolver
- 18:06 — Fluent Bit restarted, records arrive again
- 19:12 — Cilium changed on all nodes

## Diagnosis process

### What did NOT work
- Tuning spam scores first: without DNS every rule based on it stays at zero
- `terminatePodConnections: false`: makes it worse
- Relying on Cilium closing the sockets: unreliable once the table is full

### What DID work
Listing every open UDP socket and looking for pod addresses that belong to a Service: `talosctl -n <ip> netstat -u -k -p | grep ESTABLISHED`. The change was tried on one node first (`CiliumNodeConfig`), because the opposite setting had been chosen in June for a login problem; that problem did not return (40 of 40 logins).

## Fix applied

### Live remediation
```bash
kubectl -n monitoring rollout restart daemonset/fluent-bit
```

### Preventive change committed
- `kubernetes/apps/kube-system/cilium/app/helmrelease.yaml`: `socketLB.hostNamespaceOnly: true` ([cypr0/k8s-ops#198](https://github.com/cypr0/k8s-ops/pull/198))
- rspamd with its own resolver in the pod ([cypr0/k8s-ops#195](https://github.com/cypr0/k8s-ops/pull/195))
- Alert `FluentBitOutputStalled`

## Runbook — if this fires again
1. Restart the affected client; it works again at once
2. `talosctl -n <ip> netstat -u -k -p | grep ESTABLISHED`: a peer in `10.42.0.0/16` that is a Service backend means the setting is not active
3. `cilium-dbg status --verbose` in the agent must say `Socket LB Coverage: Hostns-only`

## References
- [cypr0/k8s-ops#195](https://github.com/cypr0/k8s-ops/pull/195)
- [cypr0/k8s-ops#198](https://github.com/cypr0/k8s-ops/pull/198)
- `docs/apps/cilium.md`, `docs/apps/mailu.md`

## Action items
- [x] Live fix applied
- [x] Cilium setting committed (`7981c13d`)
- [x] Alert for a stalled log output
- [x] Postmortem written (this file)
