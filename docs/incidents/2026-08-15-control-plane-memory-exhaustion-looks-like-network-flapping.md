# Control-Plane Nodes Run Out of Memory and Look Like a Flapping Network

- **Date:** 2026-08-15
- **Component:** Talos control-plane nodes (`talos/talconfig.yaml`, `talos/patches/controller/cluster.yaml`)
- **Severity:** SEV1 — apiserver, etcd and controllers stalled repeatedly; workloads in unrelated namespaces lost their connections
- **Duration of impact:** Recurring from 2026-08-13; mitigated 2026-08-16; came back 2026-09-13
- **Data loss:** None

> Written 2026-12-27 from the fixing pull requests, commits and notes of the time, not during the incident.

## TL;DR
The control-plane nodes had 8 GiB each, no taint, and no memory requests on the biggest consumers. Under load the kernel killed pods and stalled the whole node. From outside it looked like a network or Talos problem. Tainting the nodes and giving the static pods requests helped; it came back a month later, and the nodes have 12 GiB today.

## Impact
- Leader elections lost, probes timing out, `kubectl` intermittently refused at the VIP
- CloudNativePG operator and barman-cloud plugin restarting, so no Postgres reconciliation
- 2026-09-13: all three `authentik-server` pods cycling between ready and not ready, close to an SSO outage
- Running workloads on the workers kept serving

## Symptoms
```
cannot proceed to reconciliation due to plugin error
Readiness probe failed: dial tcp ...:9090: connect: connection refused
context deadline exceeded / i/o timeout   (kubelet, etcd, apid, scheduler, at the same moment)
```

**Key signals:** the errors hit many namespaces in the same second, and `talosctl dmesg` shows cgroup OOM kills on some control-plane nodes only (65 on k8s-cp-0, 29 on k8s-cp-1, 2–4 on every other node). The node condition `MemoryPressure` stayed **False** throughout, so it is no usable signal.

## Root cause
**Trigger:** simultaneous bursts, for example a deployment with many new resources and watches.

**Underlying cause:** `kube-apiserver` alone used 2–4 GiB of the 7.1 GiB allocatable. It and the other static pods had no memory requests, so the scheduler considered the nodes nearly empty and placed ordinary workloads there; memory limits added up to 137–160 % of the node. Each shortage meant direct memory reclaim that stalled etcd, kubelet and containerd together.

## Timeline
- 2026-08-13 21:32 — first OOM kill in the kernel log, about when Talos v1.13.8 was rolled out
- 2026-08-15 — investigated because of the Postgres plugin errors
- 2026-08-16 — taint and resource requests rolled out
- 2026-09-13 — recurrence: k8s-cp-0 at 101 % memory, 426 MB available
- 2026-12-27 — checked: 12 GiB per node, 45–70 % in use, no frequent restarts

## Diagnosis process

### What did NOT work
- Suspecting the Talos upgrade of the same evening: all seven nodes ran the same version, only two had the problem
- Suspecting Cilium: the timeouts were a consequence, localhost probes failed as well

### What DID work
Reading the kernel log of every node and comparing: `talosctl -n <ip> dmesg | grep -i oom`. An uneven distribution rules out a version problem.

## Fix applied

### Live remediation
The control-plane taint needs a reboot of each control-plane node, one after the other.

### Preventive change committed
- `talos/patches/controller/cluster.yaml`: `allowSchedulingOnControlPlanes: false`
- Same patch: requests for kube-apiserver, controller-manager and scheduler
- `kubernetes/apps/kube-system/cilium/app/helmrelease.yaml`: requests for the agent

## Runbook — if this fires again
1. `kubectl top nodes` and `talosctl -n <ip> memory`
2. `talosctl -n <cp-ip> dmesg | grep -i oom` on **all** nodes; uneven counts point to memory
3. Look for ordinary workloads on the node: `kubectl get pods -A --field-selector spec.nodeName=<cp>`
4. More memory for the VM is the lasting fix: `kubernetes/apps/automation/pve-audit/app/playbooks/pve_state.yml` holds the declared size

## References
- [Kyverno rollout OOM on a control-plane node](2026-07-04-kyverno-rollout-oom-kills-control-plane-node.md), the same shortage a month earlier

## Action items
- [x] Taint and requests
- [x] More memory for the control-plane VMs (12 GiB, date of the change not recorded)
- [x] Postmortem written (this file)
