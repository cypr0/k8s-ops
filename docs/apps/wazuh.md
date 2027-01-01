# Wazuh

> **Namespace**  wazuh
> **Source**     plain manifests, derived from [wazuh/wazuh-kubernetes](https://github.com/wazuh/wazuh-kubernetes) tag `v5.0.0`
> **Hostname**   `wazuh.${SECRET_DOMAIN}` (internal only), agents connect to `192.168.10.111:1517` (v5) or `:1514/1515` (4.x)

## What it does here

Host-based SIEM/XDR for machines *outside* the cluster: the MacBook, the
Proxmox host the Talos cluster runs on, the n8n sandbox VM, and the firewall
(OPNsense with Suricata, through the `os-wazuh-agent` plugin).

It deliberately does not watch the Kubernetes nodes. Talos has no package
manager and no writable root filesystem, so a Wazuh agent cannot run there;
that layer is covered by Falco, Trivy and Kyverno instead.

## Architecture at a glance

| Workload | Image | Role |
| --- | --- | --- |
| `wazuh-manager-master` (StatefulSet) | `wazuh/wazuh-manager` | Agents, event decoding, vulnerability detection, Wazuh API |
| `wazuh-indexer` (StatefulSet) | `wazuh/wazuh-indexer` | OpenSearch 3.6 fork; stores everything, and since v5 also evaluates rules, alerts and notifications |
| `wazuh-dashboard` (Deployment) | `wazuh/wazuh-dashboard` | OpenSearch Dashboards fork with the Wazuh plugin |

- **Depends on:** cert-manager (internal PKI), external-secrets → 1Password item
  `wazuh`, Authentik (OIDC login), Envoy Gateway (`envoy-internal`), Cilium LB
  IPAM (the agent VIP), `zfs-nfs` StorageClass, `cti.wazuh.com` (rules,
  decoders, IOCs, vulnerability feed).
- **Depended on by:** nothing. Wazuh being down costs visibility, not service.

The indexer is Wazuh's own and cannot be replaced by a shared OpenSearch.

## Version 5

v5 (2026-12-28) is a new installation, not an upgrade: no component reads the
data of 4.x. Renovate merged the major version on 2026-12-28 at 00:06; the v5
images refused the v4 manifests, so there are **no security events from then
until the agents were connected to v5**.

- **The v4 volumes still exist** and are not used by anything:
  `wazuh-indexer-wazuh-indexer-0`, `wazuh-manager-master-wazuh-manager-master-0`.
  A verified copy of both is on the claim `wazuh-4x-backup` (`*.tar.gz` plus
  checksums). The StorageClass deletes a volume together with its claim.
- **v4 alerts** can be copied over with a reindex from a temporary 4.14
  indexer on the old volume.
- **Agents** kept their IDs and keys (imported on 2026-12-28 with Wazuh's
  `wazuh-migrate-identity.py`). The gate for
  that is the pod label `agents-admitted` in `statefulset-manager.yaml`: only
  `"yes"` gives the `wazuh-agents` Service an endpoint. An agent that reaches a
  manager which does not know it enrolls again under a new ID.
- **4.x agents** still deliver events over 1514, but no inventory, FIM state,
  vulnerabilities or active response. OPNsense stays on 4.x: there is no v5
  agent for BSD.

### Not ported

| v4 | v5 |
| --- | --- |
| VirusTotal lookups | no equivalent; hashes are looked up in Wazuh's own threat feed |
| "SSH login from a listed attacker" | the feed lists addresses with their port, so a client address never matches |
| Quarantine on the MacBook | open: active-response channel plus monitor, the script needs a new input format |

## Own decoders and rules

`config/ruleset/` holds them as code; the setup Job loads them into the space
`custom`, which runs next to Wazuh's `standard` space.

| Integration | Events | Rules |
| --- | --- | --- |
| `opnsense` | packet filter, DNS queries, audit log (logins, configuration changes, backend actions), Suricata alerts | traffic to and lookups of known malicious targets, logins, configuration changes, IDS alerts caused from inside |
| `falco` | Falco alerts | by priority; known malicious targets |
| `kube-audit` | Kubernetes API audit, prefiltered by Fluent Bit | RBAC and webhook changes outside Flux, exec, secrets, denied and anonymous requests |
| `isms` | summary lines of Proxmox and OPNsense | none |

- **Own instead of shipped:** the shipped `pfsense` decoder does not know
  OPNsense's line format, `suricata` rates internet scans as high, and
  `kubernetes` loses the verb. They stay disabled.
- **How a change goes live:** `ruleset.py` rebuilds `draft`, promotes it to `test`,
  checks the lines in `samples.py`, and only then promotes to `custom`. A failed
  sample leaves the running rules alone; see `kubectl logs job/wazuh-setup -c ruleset`.
- A rule only runs if a *detector* lists it. The Job maintains one per
  integration. The manager picks up new decoders within a few minutes.
- **Counting** ("six failed logins") is not possible in a rule. Those are monitors
  (`COUNTS` in `alerts.py`).
- **Test it:** open a TCP connection to `192.0.2.100:31337` from inside the LAN.
  The address is Wazuh's own entry in the threat feed and exists nowhere.

### Cluster events

The v5 manager has no syslog input. `statefulset-syslog.yaml` receives Falco and
Kubernetes audit events on the Service `wazuh-syslog` and passes them on through
its own agent, `k8s-events.${SECRET_DOMAIN}`. The agent's identity is on the
volume. If the volume is lost, the agent has to enroll again: create a token in
the manager pod (`wazuh-manager-authd --create-enrollment-token --address
192.168.10.111 --ttl 30m --max-uses 1 --embed-ca`), store it as key `token` in
the Secret `wazuh-syslog-enrollment`, restart the pod and delete the Secret.

## Repo layout

| File | Purpose |
| --- | --- |
| `kubernetes/apps/security/wazuh/ks.yaml` | Two Flux Kustomizations: `wazuh` (app) and `wazuh-config` (post-install setup, `force: true`) |
| `kubernetes/apps/security/wazuh/app/certificate.yaml` | Internal CA and the certificates of indexer, admin, dashboard, API and agent listener |
| `kubernetes/apps/security/wazuh/app/configmap-indexer.yaml` | Login domains, role mapping, retention |
| `kubernetes/apps/security/wazuh/app/configmap-manager.yaml` | `wazuh-manager.conf` |
| `kubernetes/apps/security/wazuh/app/configmap-agents.yaml` | `agent.conf`, the central agent configuration |
| `kubernetes/apps/security/wazuh/app/configmap-dashboard.yaml` | `opensearch_dashboards.yml` — OIDC, plain-HTTP backend, API connection |
| `kubernetes/apps/security/wazuh/app/externalsecret*.yaml` | Credentials, OIDC client |
| `kubernetes/apps/security/wazuh/app/service-agents.yaml` | The LoadBalancer agents connect to |
| `kubernetes/apps/security/wazuh/app/ciliumnetworkpolicy.yaml` | Five policies (manager, indexer, dashboard, setup Job, syslog receiver) |
| `kubernetes/apps/security/wazuh/config/job-setup.yaml` | Pushes the security configuration and converges the read-only accounts (`isms-access.py`) and the Pushover alerts (`alerts.py`), both in `configmap-setup.yaml`; loads the own rules; sets up the AI Assistant |
| `kubernetes/apps/security/wazuh/config/ai-assistant.js` | Privacy mode and model provider of the AI Assistant |
| `kubernetes/apps/security/wazuh/config/ruleset/` | Own decoders and rules (`content.py`), test lines (`samples.py`), loader (`ruleset.py`) |
| `kubernetes/apps/security/wazuh/app/statefulset-syslog.yaml`, `syslog/receiver.py` | Receiver for Falco and Kubernetes audit events |
| `kubernetes/apps/security/authentik/app/blueprints/09-wazuh-oidc.yaml` | Authentik provider, application, groups |

## Secrets

| ExternalSecret | 1Password fields | Used for |
| --- | --- | --- |
| `wazuh-5-credentials` | item `wazuh`: `WAZUH5_INDEXER_ADMIN_PASSWORD`, `WAZUH5_INDEXER_KIBANASERVER_PASSWORD`, `WAZUH5_INDEXER_MANAGER_PASSWORD`, `WAZUH5_API_PASSWORD`, `WAZUH5_WUI_PASSWORD` | the built-in accounts: indexer `admin`, `kibanaserver`, `wazuh-manager`; API `wazuh`, `wazuh-internal-client` |
| `wazuh-authd-pass` | item `wazuh`: `WAZUH_AUTHD_PASS` | enrollment password, 4.x agents only (OPNsense) |
| `wazuh-cluster-key` | item `wazuh`: `WAZUH_CLUSTER_KEY` | manager cluster key, exactly 32 alphanumeric characters; mounted as `/wazuh-cluster-key/cluster.key`, which the image's init script reads |
| `wazuh-dashboard-oidc` | item `wazuh`: `WAZUH_OIDC_CLIENT_ID`, `WAZUH_OIDC_CLIENT_SECRET`, `WAZUH_COOKIE_SECRET`, `WAZUH_AI_ENCRYPTION_KEY` | dashboard login; encryption of the AI Assistant's provider keys |
| `wazuh-pushover` | item `pushover`: `ALERTMANAGER_PUSHOVER_API_TOKEN`, `PUSHOVER_USER_KEY` | Pushover alerts, written into the indexer by the setup Job |
| `wazuh-ai-assistant` | item `wazuh`: `WAZUH_OPENROUTER_API_KEY`, `WAZUH_AI_ENCRYPTION_KEY` | AI Assistant, written into the indexer by the setup Job |
| `wazuh-isms-collector` | item `isms-collector`: `wazuh_api_password`, `wazuh_indexer_password`, `siem_liveness_password` | read-only accounts, created by the setup Job |

- **Password rule of v5:** 12–64 characters from `A-Za-z0-9.,_+:@%^=~-`, with an
  upper and a lower case letter, a digit and a symbol. Any other character
  stops the container (`credentials: …` in its log).
- **The built-in passwords are read on the first start only.** To rotate one,
  change it in 1Password *and* run `/password-tool.sh --user <account>` in the
  container that owns it (indexer or manager), then restart the components that
  use it.
- The images take credentials and certificates only as regular files owned by
  root. That is why each workload has an `install-files` init container, starts
  as root and has no `fsGroup`.

## Routing & access

- **Dashboard:** `wazuh.${SECRET_DOMAIN}` → `envoy-internal` → `dashboard:5601`.
  LAN and VPN only, never through Cloudflare Tunnel.
- **SSO:** Authentik OIDC, validated by the security plugin *on the indexer*.
  `Wazuh Admins` maps to `all_access`, `Wazuh Users` to read-only. The blueprint
  creates the groups; members are added by hand in Authentik.
- **Agents:** `192.168.10.111`, its own Cilium VIP. LAN and VPN only.
- **Wazuh API (55000):** cluster-internal. Clients: dashboard, setup Job, ISMS
  collector (`agent:read` only).
- **Read-only indexer accounts:** `isms-collector` (events, findings,
  vulnerabilities, SCA, packages of three hosts, selected fields) and
  `siem-liveness` (event timestamps only, for Gatus "Wazuh Event Flow").

Browsers get the Let's Encrypt wildcard from Envoy. Everything else uses the
CA of this namespace: indexer, API and, new in v5, the agent listener. v5 agents
verify it, so the certificate `wazuh-manager-remoted` must carry every address
an agent dials.

## Storage

| PVC | Size | Contents |
| --- | --- | --- |
| `local-wazuh-indexer-0` | 30 Gi | All indices, on the local disk of `k8s-wrk-3` |
| `data-wazuh-manager-master-0` | 10 Gi | Configuration, agent keys, queues, vulnerability feed |

The manager volume is on `zfs-nfs`. **Neither is covered by Velero.** What cannot be
rebuilt is `client.keys` on the manager volume and the internal CA (Secret
`wazuh-indexer-ca`): losing either means setting up every agent again. The
CronJob `config-backup-wazuh` stores both every day, encrypted, in the bucket
`k8s-config-backup`.

**Restore them** (not rehearsed): decrypt the archive as in
[config-backup.md](config-backup.md). Create the Secret `wazuh-indexer-ca`
(`tls.crt`, `tls.key`, and `ca.crt` = `tls.crt`) before Flux applies the
certificates, so cert-manager keeps it. Then scale the manager to 0, put
`client.keys` on its volume at `wazuh/etc/wazuh-manager/` (owner 101:101, mode
0660) and start it again. Do both before the agents can reach the new manager.

**Retention** (`wazuh-indexer-setup` in `configmap-indexer.yaml`): findings at
least 90 days, raw events 14 to 21 days, metrics 30 to 37 days. The shipped
policies only roll over at 20 GB per stream, so a small installation would never
delete anything. `wazuh-states-*` holds the current state and is not expired.

## Alerts

The setup Job writes a notification channel `pushover` and its monitors
(`alerts.py`). `pushover-critical` and `pushover-high` check the findings every
minute:

- One message per rule and agent when the first finding appears, then at most
  one reminder a day while findings keep coming.
- After 6 hours without a finding the group closes and the next one alerts again.
- This holds for up to 300 open groups per monitor (`MAX_GROUPS` in `alerts.py`).
  Above that OpenSearch ignores the limit per group and sends one message a minute.
- Server-side dry runs (`kubectl apply --dry-run=server`) do not count as changes.
- Medium and lower findings only show up in the dashboard.
- Not reported: "Firewall rule deleted" caused by the user `ansible`; ufw rebuilds
  its chains in every nightly run.

`count-opnsense-logins` (6 failed logins) and `count-k8s-denied` (10 denied
requests) count events per user over 5 minutes.

Changes made in the dashboard are overwritten by the next run of the Job. v5
allows 10 own monitors.

## AI Assistant

*Home > AI Assistant* answers questions about agents, findings and
vulnerabilities. It only reads, with the permissions of the logged-in user.

- **What leaves the cluster:** the question and a summary of the query results go
  to the model provider. Privacy mode replaces host names, IPs, user names and
  command lines with placeholders. Wazuh ships it off; the setup Job turns it on.
  A user can still switch it off for a chat.
- **Set up by the setup Job** (`config/ai-assistant.js`): privacy mode and the
  provider OpenRouter. The model is `PROVIDER_MODEL` in `job-setup.yaml`. It must
  support tool calling, otherwise it invents data. Wazuh has no setting for this in
  `opensearch_dashboards.yml`; the script writes to the indexer's
  `/_plugins/_setup/ai_assistant` API with the plugin's own cipher. Check it after a
  Wazuh update: `kubectl -n wazuh logs job/wazuh-setup -c ai-assistant`.
- **Changes in the dashboard** to the provider or the privacy default are
  overwritten by the next run of the Job. A changed field policy stays.
- **New key:** after changing `WAZUH_OPENROUTER_API_KEY` or
  `WAZUH_AI_ENCRYPTION_KEY` (`openssl rand -base64 32`), bump `setup-version` in
  `job-setup.yaml`.
- **Zero data retention** cannot be requested by the assistant; enforce it in
  OpenRouter for the key or the account.
- **Another provider** also needs its host name in the `wazuh-dashboard` policy.
- **Conversations** are deleted after 7 days at the latest (shipped policy).

## Agents

### Versions

The manager distributes agent upgrades together with its CA (dashboard: Agents
management, or `agent_upgrade -a <id>` in the manager pod). A 4.x agent gets
the task within 15 minutes and needs port 1517 for v5. The playbooks for Proxmox
and the n8n sandbox only hold the package and keep the agent running. The
OPNsense plugin has no v5 agent, so the firewall stays on 4.x.

A new host enrolls with a one-time token: "Deploy new agent" in the dashboard
prints the install command. Afterwards run `apt-mark hold wazuh-agent`.

### Agent configuration is central

`agent.conf` in `configmap-agents.yaml` is pushed to every agent
(all are in the `default` group) with per-OS `<agent_config os="…">` blocks,
and *adds* to each host's local `ossec.conf`. Highlights:

- **macOS:** `/etc` is a symlink to `/private/etc` and FIM does not follow
  symlinks, so the packaged `/etc` entry monitored nothing — `/private/etc` is
  now listed explicitly. Plus LaunchAgents/LaunchDaemons (persistence),
  `~/Downloads` and `/Applications` (arrival paths), every 4 h. Rootcheck's
  port check is off: ~300 false "port hidden" alerts a week.
- **Linux (Proxmox):** real-time FIM on `/etc/ssh`, `/etc/sudoers.d`,
  `/etc/cron.d`, `/etc/systemd/system`, `/etc/pam.d`, `/root/.ssh`, crontabs.
- **FreeBSD (OPNsense):** rootcheck ignores the FAT EFI partition.

`report_changes` (diffs) is only on for LaunchAgent plists. Anywhere with
private keys (`/etc/ssh`, `~/.ssh`, `/private/etc`) it stays off, since a diff
would copy key material into the indexer.

Things considered and left out: remote `full_command` localfiles (e.g.
`pkg audit` on OPNsense) need `logcollector.remote_commands=1` on the agent,
which lets whoever controls the manager run commands as root on the firewall.
XProtect's unified log is ~50k lines a day of routine scan chatter with no
stable detection message to key a rule on.

### Command auditing on Proxmox

proxmox-ansible installs auditd with `/etc/audit/rules.d/60-wazuh.rules`, and
`agent.conf` (os="Linux") reads `/var/log/audit/audit.log`:

- `execve` with `auid!=unset` → key `audit-wazuh-c` → rule **80792 "Audit:
  Command"**. `auid` is unset for daemons, which keeps pvestatd & co. out; SSH,
  console and Ansible sessions are all in.
- Watches on SSH keys/config, sudoers, passwd/shadow/group → `audit-wazuh-w` →
  rule **80780 "Write access"**.

## Known quirks

- **`/api/status` is only unauthenticated because this repo says so.** With
  `opensearch_security.auth.type: "openid"`, the security plugin intercepts
  every route unless it is listed in
  `opensearch_security.auth.unauthenticated_routes` — and the default for that
  setting in the plugin shipped with this dashboard version is
  `["/api/reporting/stats"]`, **not** `["/api/status"]` as older OpenSearch
  Dashboards releases used (verified in the running pod,
  `plugins/securityDashboards/server/index.js`). Gatus's "Wazuh Dashboard"
  check was therefore permanently red on a 401 against a dashboard that was
  healthy and reachable; `configmap-dashboard.yaml` now whitelists that one
  route explicitly. If the check goes red with a 401 again, look there first —
  and note the dashboard's own readinessProbe is a bare `tcpSocket`, so it
  will not catch this class of problem for you.
- **`allow_default_init_securityindex` only seeds the FIRST boot.** After that
  the security index ignores the mounted files, which is why
  `config/job-setup.yaml` exists. Bump its `setup-version` annotation to re-run
  it. It never pushes `internal_users.yml`: the password hashes only exist
  inside the indexer container.
- **`"admin"` must stay in `all_access.backend_roles`,** and the role mappings
  that ship with the image (`dashboard_server`, `wazuh_manager`, …) must stay in
  `roles_mapping.yml`: a mounted file replaces the image's one completely.
- **The indexer needs a local disk.** Wazuh 5.0 refreshes the index after every
  single rule it loads. On NFS that never finishes
  ([wazuh-indexer#2244](https://github.com/wazuh/wazuh-indexer/issues/2244)): the
  manager logs `Synchronization skipped`, and no event is indexed. On the local
  disk it takes about a minute, just short of the default limit of 60 s, hence the
  higher `sync_timeout_seconds` in the StatefulSet. The
  volume in `persistentvolume-indexer.yaml`: a Talos user volume on `k8s-wrk-3`
  (`talos/patches/node/k8s-wrk-3/10-user-volumes.yaml`). The indexer pauses while that node reboots, and its
  indices are lost if the node is reset. They are in no backup.
- **`run_as: true` is mandatory.** With `false` the dashboard only shows its
  health-check page (503). The API is called as the logged-in user, so the setup
  Job creates rules that map `Wazuh Admins` to the API role `administrator` and
  `Wazuh Users` to `readonly`.
- **The dashboard image wants a server certificate even with TLS off.** It gets
  one that nobody ever sees.
- **A new Authentik OIDC provider needs an explicit `grant_types`.** The
  providers that predate the field were backfilled with the full list by a
  migration; one newly created from a blueprint gets an empty list and permits
  nothing. Authentik then answers every authorize request with
  `invalid_request` / "The request is otherwise malformed", the dashboard
  retries, and the browser shows `ERR_TOO_MANY_REDIRECTS`. The reason appears
  only in Authentik's own log, as "Invalid grant_type for provider".
- **Three separate hops need an Envoy network-policy entry, not one.** The
  dashboard reaching Authentik, the *indexer* reaching Authentik, and Envoy
  reaching the dashboard are three different rules, and Envoy's ingress
  allow-list names each client individually. They fail in ways that do not look
  like networking at all:

  | Missing rule | Symptom |
  | --- | --- |
  | dashboard → Envoy :10443 | container exits on the securityDashboards 30s setup timeout |
  | indexer → Envoy :10443 | login succeeds, then every request is a bare 401 |
  | Envoy → dashboard :5601 | 503 from the gateway |

  The token is validated by the **indexer**, not the dashboard — that is why the
  indexer needs its own path to Authentik for the JWKS. Always use the
  post-DNAT container port (10443), never the Service port 443.
- **No privileged init container.** `vm.max_map_count` is raised on every node by
  `talos/patches/all/50-sysctls.yaml`, which lets this namespace keep a
  `baseline` Pod Security level.
- **`zfs-nfs` keys directories by PVC *name*, not UID.** Deleting and recreating
  a PVC under the same name inherits the old state.
- **A dead daemon does not end the container.** The probes ask for every
  daemon, and Gatus checks from outside that events arrive. Reason:
  `docs/incidents/2026-12-08-wazuh-analysisd-dies-silently.md`.

## Common operations

- **Check the manager configuration** before merging a change. An error stops
  the manager:
  ```sh
  kubectl exec -i -n wazuh wazuh-manager-master-0 -c wazuh-manager -- \
    sh -c 'cat > /tmp/new.conf; /var/wazuh-manager/bin/wazuh-manager-conf -f /tmp/new.conf validate'
  ```
- **Status of the daemons:**
  ```sh
  kubectl exec -n wazuh wazuh-manager-master-0 -c wazuh-manager -- \
    /var/wazuh-manager/bin/wazuh-manager-control status
  ```
- **Enroll an agent:** in the dashboard under *Agents → Deploy new agent*, with
  the address `192.168.10.111`.
- **Re-run the setup Job:** bump `setup-version` in
  `kubernetes/apps/security/wazuh/config/job-setup.yaml`.
- **Pause reconciliation:** `flux suspend kustomization wazuh -n security`.

macOS agents:

- The manager is reachable on the LAN and over the VPN only, so a roaming
  MacBook goes quiet while disconnected and catches up on reconnect. Expect
  `disconnected` in the agent list to be the normal state, not an alert.
- macOS needs **Full Disk Access** for `/Library/Ossec/bin/wazuh-agentd` under
  *System Settings → Privacy & Security*, otherwise FIM and log collection
  silently return nothing for `~/Library`, `/Users` and the unified log. The
  agent does not warn about this — it simply reports an empty scan.

### Agent naming

Wazuh registers an agent under the host's **short** hostname unless told
otherwise, which is why the firewall arrived as `secsrv.${SECRET_DOMAIN}` (its
hostname *is* the FQDN) while Proxmox arrived as bare `proxmox`. Set the name
explicitly at enrollment instead:

| Host | Mechanism |
| --- | --- |
| Proxmox | `<enrollment><agent_name>` in the agent's `ossec.conf` plus `agent-auth -A proxmox.${SECRET_DOMAIN}` (agent stopped meanwhile), both driven by the Ansible playbook |
| macOS | `WAZUH_AGENT_NAME` in `/tmp/wazuh_envs` before `installer` |
| OPNsense | nothing to do — already enrolls as its FQDN |

Do **not** rename the Proxmox node to fix this. A PVE node rename rewrites
`/etc/pve/nodes/<name>` and every guest, storage and replication entry beneath
it — far too much blast radius for a display name. Editing `/etc/hosts` would
not help either: the agent reads the kernel hostname, not the resolver's FQDN.

`agent-auth` alone is not enough: an agent re-enrolls by itself whenever its
key stops working, and then uses the short hostname again. Until 2026-12-06
that happened every night on Proxmox: `agent-auth` re-keyed the running agent
to the FQDN, the agent re-enrolled as `proxmox` six minutes later, and the FQDN
entry stayed `never connected` (IDs 001–025 alternate between the two names).
Pinning `agent_name` in the agent's own `<enrollment>` block closes that loop.

Renaming produces a **new** agent ID; the old entry lingers as `disconnected`
and has to be removed by hand in the dashboard (*Agents*).

## TODOs / unknowns

- Quarantine on the MacBook, see [Not ported](#not-ported).
- `client.keys` is not backed up; see Storage.
