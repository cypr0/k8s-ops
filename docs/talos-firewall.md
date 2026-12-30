# Talos ingress firewall

The nodes drop every incoming connection that no rule names. The rules are
per port and source in `talos/patches/{all,control-plane,worker}/70-firewall.yaml`.

| Port | Service | Nodes | Allowed sources |
|---|---|---|---|
| 50000 | Talos API (apid) | control plane | VPN, all nodes, pods |
| 50000 | Talos API (apid) | workers | VPN, control plane nodes |
| 50001 | trustd | control plane | all nodes |
| 6443 | Kubernetes API | control plane | VPN, all nodes, API VIP, pods |
| 2379-2380 | etcd | control plane | control plane nodes |
| 10250 | kubelet | all | all nodes, pods |
| 4240, 4244 | Cilium health, Hubble | all | all nodes, pods |
| 9100, 9962-9965 | node-exporter, Cilium metrics | all | all nodes, pods |
| 51871/udp | WireGuard between the nodes (Cilium) | all | all nodes |

LoadBalancer IPs and NodePorts are not covered: Cilium redirects that traffic
before it gets here. CiliumNetworkPolicies apply to it.

## Gotchas

- **The LAN is not a source.** The hypervisor and the OPNsense are in the same
  subnet as the nodes, so each node is listed by address. A new node must be
  added to all three files, on every node, before it joins.
- **The API VIP is a source.** The node that holds it opens connections to
  port 6443 with the VIP as its own address.
- **A blocked port times out, it is not refused.** Open connections survive a
  rule change, so an error can show up hours later. Test with new connections.
- **A new host-network service** needs its port here if other nodes or pods
  connect to it.

## Changing a rule

One wrong rule locks us out of the Talos API. Apply it to one node first, with
automatic rollback. The patch file holds only the changed documents:

```sh
talosctl -e <another control plane node> -n <node> patch mc --patch @rules.yaml --mode=try --timeout=5m
```

Talos restores the old rules after five minutes. Within that time check, with
new connections: `talosctl version`, `kubectl get --raw /readyz` through the
node, `kubectl logs` of a pod on it, `etcd status`, Prometheus `up == 0`. Then
apply the same patch with `--mode=no-reboot`, and go on to the next node.
Talos answers "Apply was skipped: no changes detected"; the rules are kept all the
same. `talosctl get mc persistent` shows them only after this second step.
A rule that goes away needs a document with `$patch: delete`.

After a Talos config change, restart Spegel on that node (`docs/apps/zot.md`).

## If the VPN is down

The Talos and Kubernetes APIs accept no connection from the Proxmox host or the
OPNsense. Way in from the Proxmox host: shut down one worker, give its address
to the host's bridge for the time of the repair, and use `talosctl` and
`kubectl` through a control plane node. Remove the address before the worker
starts again. Not tested.
