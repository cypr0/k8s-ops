# App Documentation

Per-app operational docs, one file per app, generated per the contract in
[`../prompts/app-docs-campaign.md`](../prompts/app-docs-campaign.md) from the
skeleton at [`../templates/app-readme.md`](../templates/app-readme.md).

Every app under `kubernetes/apps/` has a doc; all of them were compared with the
manifests on 2026-12-27. Runbooks that are not about a single app:
[`../talos-upgrade.md`](../talos-upgrade.md), [`../mac-loss.md`](../mac-loss.md).

## Index

| App | Namespace | Doc |
| --- | --- | --- |
| 1Password Connect | security | [onepassword-connect.md](onepassword-connect.md) |
| Alloy | monitoring | [alloy.md](alloy.md) |
| Authentik | security | [authentik.md](authentik.md) |
| Backup Copy | automation | [backup-copy.md](backup-copy.md) |
| Blog | blog | [blog.md](blog.md) |
| Calendar Public | mail | [calendar-public.md](calendar-public.md) |
| cert-manager | cert-manager | [cert-manager.md](cert-manager.md) |
| Cilium | kube-system | [cilium.md](cilium.md) |
| ClamAV | nextcloud | [clamav.md](clamav.md) |
| Cloudflare DNS (external-dns) | network | [cloudflare-dns.md](cloudflare-dns.md) |
| Cloudflare Tunnel | network | [cloudflare-tunnel.md](cloudflare-tunnel.md) |
| CloudNativePG | database | [cloudnative-pg.md](cloudnative-pg.md) |
| Collabora | nextcloud | [collabora.md](collabora.md) |
| config-backup (OPNsense, Proxmox host) | automation | [config-backup.md](config-backup.md) |
| CoreDNS | kube-system | [coredns.md](coredns.md) |
| csi-driver-nfs | kube-system | [csi-driver-nfs.md](csi-driver-nfs.md) |
| DMARC Exporter | mail | [dmarc-exporter.md](dmarc-exporter.md) |
| dnssrv (Raspberry Pi with Pi-hole) | automation | [dnssrv.md](dnssrv.md) |
| Dragonfly | database | [dragonfly.md](dragonfly.md) |
| Echo | echo | [echo.md](echo.md) |
| Elasticsearch (Nextcloud) | nextcloud | [elasticsearch.md](elasticsearch.md) |
| Envoy Gateway | network | [envoy-gateway.md](envoy-gateway.md) |
| external-secrets | security | [external-secrets.md](external-secrets.md) |
| Falco & Falcosidekick | falco | [falco.md](falco.md) |
| firecrawl | hermes-agent | [firecrawl.md](firecrawl.md) |
| Fluent Bit | monitoring | [fluent-bit.md](fluent-bit.md) |
| Flux Instance | flux-system | [flux-instance.md](flux-instance.md) |
| flux-operator | flux-system | [flux-operator.md](flux-operator.md) |
| fritzbox-audit (FRITZ!Box at home, declared state) | automation | [fritzbox-audit.md](fritzbox-audit.md) |
| Gatus | monitoring | [gatus.md](gatus.md) |
| GitLab | gitlab | [gitlab.md](gitlab.md) |
| GitLab Runner | gitlab-runner | [gitlab-runner.md](gitlab-runner.md) |
| Gotenberg | paperless | [gotenberg.md](gotenberg.md) |
| Grafana | monitoring | [grafana.md](grafana.md) |
| hermes-agent | hermes-agent | [hermes-agent.md](hermes-agent.md) |
| Immich | immich | [immich.md](immich.md) |
| isms-collector | security | [isms-collector.md](isms-collector.md) |
| isms-exporter | security | [isms-exporter.md](isms-exporter.md) |
| k8s-gateway | network | [k8s-gateway.md](k8s-gateway.md) |
| kube-prometheus-stack | monitoring | [kube-prometheus-stack.md](kube-prometheus-stack.md) |
| kubelet-csr-approver | kube-system | [kubelet-csr-approver.md](kubelet-csr-approver.md) |
| Kyverno | kyverno | [kyverno.md](kyverno.md) |
| Loki | monitoring | [loki.md](loki.md) |
| Mailu | mail | [mailu.md](mailu.md) |
| Metrics Server | kube-system | [metrics-server.md](metrics-server.md) |
| n8n | n8n | [n8n.md](n8n.md) |
| ISMS checks of the Debian servers (debian-sca) | automation | [debian-sca.md](debian-sca.md) |
| n8n sandbox (VM 300) | automation | [n8n-sandbox.md](n8n-sandbox.md) |
| namespace-baseline | security | [namespace-baseline.md](namespace-baseline.md) |
| Nextcloud | nextcloud | [nextcloud.md](nextcloud.md) |
| nextcloud-exporter | nextcloud | [nextcloud-exporter.md](nextcloud-exporter.md) |
| OIDC RBAC | security | [oidc-rbac.md](oidc-rbac.md) |
| Open Terminal | open-webui | [open-terminal.md](open-terminal.md) |
| Open WebUI | open-webui | [open-webui.md](open-webui.md) |
| paperless-exporter | paperless | [paperless-exporter.md](paperless-exporter.md) |
| paperless-ngx | paperless | [paperless-ngx.md](paperless-ngx.md) |
| password-check (weekly lookup of leaked passwords) | security | [password-check.md](password-check.md) |
| plugin-barman-cloud | database | [plugin-barman-cloud.md](plugin-barman-cloud.md) |
| Proxmox Ansible | automation | [proxmox-ansible.md](proxmox-ansible.md) |
| pve-audit (Proxmox host, declared state) | automation | [pve-audit.md](pve-audit.md) |
| Reloader | kube-system | [reloader.md](reloader.md) |
| retry | velero | [retry.md](retry.md) |
| Spegel | kube-system | [spegel.md](spegel.md) |
| Tika (open-webui) | open-webui | [open-webui-tika.md](open-webui-tika.md) |
| Tika (Paperless) | paperless | [paperless-tika.md](paperless-tika.md) |
| Trivy Operator | trivy-system | [trivy.md](trivy.md) |
| velero | velero | [velero.md](velero.md) |
| Wazuh | wazuh | [wazuh.md](wazuh.md) |
| Web Key Directory | mail | [wkd.md](wkd.md) |
| Whiteboard | nextcloud | [whiteboard.md](whiteboard.md) |
| Zot (image cache) | registry | [zot.md](zot.md) |
