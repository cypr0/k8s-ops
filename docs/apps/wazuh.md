# Wazuh

> **Namespace**  wazuh
> **Source**     plain manifests, derived from [wazuh/wazuh-kubernetes](https://github.com/wazuh/wazuh-kubernetes) tag `v4.14.7`
> **Hostname**   `wazuh.${SECRET_DOMAIN}` (internal only), agents connect to `192.168.10.111:1514/1515`

## What it does here

Host-based SIEM/XDR for machines *outside* the cluster: the MacBook, the
Proxmox host the Talos cluster runs on, and any VMs added later. It gives those
hosts file integrity monitoring, rootcheck, software inventory and vulnerability
detection, and correlates the resulting alerts — none of which the raw syslog
feed it replaced ever provided.

Since 2026-09-20 it is also where the firewall reports: OPNsense and its
Suricata IDS run the `os-wazuh-agent` plugin, so their events arrive decoded
against Wazuh's bundled pfSense and Suricata rulesets instead of as text.

It deliberately does not watch the Kubernetes nodes. Talos has no package
manager and no writable root filesystem, so a Wazuh agent cannot run there;
that layer is covered by Falco, Trivy and Kyverno instead.

## Architecture at a glance

Three workloads, all single-replica:

| Workload | Image | Role |
| --- | --- | --- |
| `wazuh-manager-master` (StatefulSet) | `wazuh/wazuh-manager:4.14.7` | Agent enrollment + event reception, rule engine, Wazuh API |
| `wazuh-indexer` (StatefulSet) | `wazuh/wazuh-indexer:4.14.7` | OpenSearch 2.19 fork; stores alerts and vulnerability state |
| `wazuh-dashboard` (Deployment) | `wazuh/wazuh-dashboard:4.14.7` | OpenSearch Dashboards fork with the Wazuh plugin |

- **Depends on:** cert-manager (internal PKI), external-secrets → 1Password item
  `wazuh`, Authentik (OIDC login), Envoy Gateway (`envoy-internal`), Cilium LB
  IPAM (the agent VIP), `zfs-nfs` StorageClass.
- **Depended on by:** nothing. Wazuh being down costs visibility, not service.

### Why its own indexer rather than the cluster's shared one

Two independent reasons:

1. Wazuh's [OpenSearch integration](https://documentation.wazuh.com/current/integrations-guide/opensearch/index.html)
   is a *forwarder* (Logstash reading from the Wazuh indexer and writing
   elsewhere). It does not replace the Wazuh indexer — that stays mandatory.
2. Wazuh 4.14 is built against OpenSearch 2.19; the cluster in `logging` ran
   3.8.0. Pointing Wazuh at it would also have meant editing that cluster's
   working `securityconfig` — historically the most fragile part of that setup.

That shared cluster no longer exists: OpenSearch was removed on 2026-09-20 and
Wazuh's own indexer is now the only one in the cluster. The reasoning is kept
because it is the answer to "why not reuse the logging cluster" whenever a
shared search backend is proposed again.

## Repo layout

| File | Purpose |
| --- | --- |
| `kubernetes/apps/security/wazuh/ks.yaml` | Two Flux Kustomizations: `wazuh` (app) and `wazuh-config` (post-install setup, `force: true`) |
| `kubernetes/apps/security/wazuh/app/certificate.yaml` | Self-signed CA + node/admin/filebeat/dashboard leaf certs |
| `kubernetes/apps/security/wazuh/app/configmap-indexer.yaml` | `opensearch.yml` — TLS paths, DN matching, discovery |
| `kubernetes/apps/security/wazuh/app/configmap-manager.yaml` | `ossec.conf` — remoted, authd, indexer connection, list registrations; its FIM/rootcheck blocks affect the manager container only |
| `kubernetes/apps/security/wazuh/app/configmap-manager-ruleset.yaml` | `agent.conf` (centralised agent config, per OS) and `local_rules.xml` (threat-intel + noise rules) |
| `kubernetes/apps/security/wazuh/app/configmap-manager-integrations.yaml` | `custom-pushover` integration (wrapper + Python) |
| `kubernetes/apps/security/wazuh/app/cronjob-ioc-feeds.yaml` | Daily IOC feed refresh into the `ioc-*` CDB lists via the Wazuh API |
| `kubernetes/apps/security/wazuh/app/configmap-dashboard.yaml` | `opensearch_dashboards.yml` — OIDC, plain-HTTP backend |
| `kubernetes/apps/security/wazuh/app/externalsecret*.yaml` | Credentials, security plugin config, OIDC client, VirusTotal key |
| `kubernetes/apps/security/wazuh/app/service-agents.yaml` | The LoadBalancer agents connect to |
| `kubernetes/apps/security/wazuh/app/service-manager.yaml` | Headless `wazuh-cluster`, API `wazuh`, and `wazuh-syslog` (in-cluster remote syslog for Falcosidekick) |
| `kubernetes/apps/security/wazuh/app/httproute.yaml` | Dashboard on `envoy-internal` |
| `kubernetes/apps/security/wazuh/app/ciliumnetworkpolicy.yaml` | Five policies (manager, indexer, dashboard, setup jobs, IOC feeds) |
| `kubernetes/apps/security/wazuh/config/job-setup.yaml` | Pushes security config, creates the retention policy, converges the ISMS collector's read-only accounts (`isms-access.py` in `configmap-setup.yaml`) |
| `kubernetes/apps/security/authentik/app/blueprints/09-wazuh-oidc.yaml` | Authentik provider, application, groups |

## Secrets

All from the single 1Password item **`wazuh`**, via `ClusterSecretStore/onepassword`.

| ExternalSecret | Fields pulled | Consumed by |
| --- | --- | --- |
| `wazuh-api-cred` | `WAZUH_API_PASSWORD` | manager (creates the `wazuh-wui` user), dashboard (`API_PASSWORD`) |
| `wazuh-authd-pass` | `WAZUH_AUTHD_PASS` | manager, mounted at `/wazuh-config-mount/etc/authd.pass`; this is the agent enrollment password |
| `wazuh-cluster-key` | `WAZUH_CLUSTER_KEY` | manager env `WAZUH_CLUSTER_KEY` (unused while clustering is off) |
| `indexer-cred` | `WAZUH_INDEXER_PASSWORD` | manager + dashboard env, and the setup Job |
| `dashboard-cred` | `WAZUH_DASHBOARD_PASSWORD` | dashboard env (`kibanaserver` account) |
| `wazuh-securityconfig` | `WAZUH_INDEXER_HASH`, `WAZUH_DASHBOARD_HASH` | indexer, as `internal_users.yml` / `config.yml` / `roles_mapping.yml` |
| `wazuh-pushover` | `ALERTMANAGER_PUSHOVER_API_TOKEN`, `PUSHOVER_USER_KEY` (item `pushover`) | manager init container `render-config`, substituted into `ossec.conf` |
| `wazuh-virustotal` | `VIRUSTOTAL_API_KEY` | manager init container `render-config`, substituted into `ossec.conf` |
| `wazuh-dashboard-oidc` | `WAZUH_OIDC_CLIENT_ID`, `WAZUH_OIDC_CLIENT_SECRET`, `WAZUH_COOKIE_SECRET` | dashboard, via `envFrom` |
| `wazuh-isms-collector` (item `isms-collector`) | `wazuh_api_password`, `wazuh_indexer_password` | setup Job, container `isms-access`; plaintext only, the indexer hashes a REST-created user itself |
| `authentik-wazuh-oidc` (security ns) | `WAZUH_OIDC_CLIENT_ID`, `WAZUH_OIDC_CLIENT_SECRET` | Authentik, so blueprint `!Env` lookups resolve |

**The two `*_HASH` fields are not optional.** Unlike the operator-managed
OpenSearch cluster this repo used to run, a bare `wazuh-indexer` does not hash
passwords — it wants finished bcrypt in `internal_users.yml`. Generate with:

```sh
htpasswd -bnBC 12 "" '<password>' | tr -d ':\n'
```

and store the hash next to the plaintext in the same 1Password item.

## Routing & access

- **Dashboard:** `wazuh.${SECRET_DOMAIN}` → `envoy-internal` → `dashboard:5601`.
  LAN clients resolve it through k8s-gateway's split DNS; from outside, over the
  VPN. Never exposed through Cloudflare Tunnel.
- **SSO:** Authentik OIDC, terminated by the OpenSearch security plugin *on the
  indexer*, not by a proxy in front. Blueprint:
  `kubernetes/apps/security/authentik/app/blueprints/09-wazuh-oidc.yaml`.
  Membership in the `Wazuh Admins` group maps to the indexer's `all_access`
  role; `Wazuh Users` maps to read-only. Groups are created by the blueprint but
  members have to be added by hand in Authentik.
- **Agents:** `192.168.10.111`, its own Cilium VIP, ports 1514 (events) and 1515
  (enrollment). LAN and VPN only — no port forward on OPNsense.
- **Wazuh API (55000):** cluster-internal only. Clients: the dashboard, the IOC
  feed CronJob, hermes-agent's `wazuh-mcp` (`hermes-soc`), the setup Job and the
  ISMS collector (`isms-collector`, role `isms_collector`: `agent:read`,
  `sca:read` and `syscollector:read` only; on the indexer `search` on
  `wazuh-alerts-*` and `wazuh-states-vulnerabilities-*` with DLS/FLS).

### Certificates — two separate layers

Worth being explicit about, because it looks like duplication and is not:

- Browsers get the **Let's Encrypt wildcard**, terminated by Envoy. The
  dashboard pod itself runs with `SERVER_SSL_ENABLED=false`, since Envoy's
  HTTPRoute model expects a plain-HTTP backend.
- The **cert-manager CA in this namespace** exists only for the OpenSearch
  security plugin, which authenticates the transport layer and `securityadmin`
  with client certificates whose Subject DN it matches against
  `plugins.security.nodes_dn` / `admin_dn`. A public CA cannot issue those.
  Nothing from this CA is ever presented to a browser or an agent.
- The same CA also issues the **Wazuh API's server certificate**
  (`wazuh-manager-api`, since 2026-12). The entrypoint copies it from
  `/wazuh-config-mount/api/configuration/ssl/` into the PVC on every start;
  Reloader restarts the manager when cert-manager renews it. The setup Job and
  the ISMS collector verify the API against the CA (the collector pins the
  public CA certificate). The dashboard, the IOC feed CronJob and `wazuh-mcp`
  still connect without verification.
- **Agents** do not verify the manager's certificate at all
  (`ssl_verify_host: no`); enrollment is authenticated by the shared password.

## Storage

| PVC | Size | Contents |
| --- | --- | --- |
| `wazuh-indexer-wazuh-indexer-0` | 20 Gi | Alert indices, vulnerability state |
| `wazuh-manager-master-wazuh-manager-master-0` | 10 Gi | `/var/ossec/{etc,logs,queue,…}`, filebeat state |

Both on `zfs-nfs`. **Not covered by Velero**
(`kubernetes/apps/velero/schedules/schedule-daily.yaml`): alert data is
reproducible and configuration lives in Git. The one genuinely
non-reproducible file is `/var/ossec/etc/client.keys` — losing the manager PVC
means re-enrolling every agent.

Retention is an ISM policy (`wazuh-retention`, created by the setup Job):
`wazuh-alerts-*` and `wazuh-archives-*` are deleted after 90 days and pinned
to zero replicas. `wazuh-states-*` (current vulnerability and inventory state,
one index per kind) is deliberately not covered: deleting it at 90 days of
index age would wipe every open finding until the next full rescan. The setup
Job releases any states index the policy already manages.

## Threat intel and detection

Wazuh has no antivirus engine. What it calls malware detection is the sum of
rootcheck (ancient signature files plus anomaly checks), FIM hashes matched
against CDB lists, and whatever other tools log (Suricata, firewall, DNS).
This repo wires up the list part properly:

| List (`etc/lists/…`) | Sources (all free, no account) | TTL | Matched by |
| --- | --- | --- | --- |
| `ioc-c2-ip` | abuse.ch Feodo Tracker, ThreatFox ip:port | 30 d | firewall pass/block to C2 (100110/100111), Suricata src/dst (100112, 100113 at level 7: an outside host on the list hitting the WAN address, already dropped), SSH login from C2 (100131) |
| `ioc-scanner-ip` | blocklist.de, CINS Army, ET compromised | 7 d | *successful* SSH login from an attacker IP (100130) — failed ones are not raised |
| `ioc-domains` | ThreatFox domains, URLhaus hostfile | 30 d | Unbound queries: A/AAAA (100120), any type incl. HTTPS (100121) |
| `ioc-sha256` | ThreatFox SHA256, MalwareBazaar recent | 30 d | FIM added/modified file (100100) |

- **Refresh:** `cronjob-ioc-feeds.yaml`, daily 05:23. Merges into the uploaded
  list (rolling window, since the abuse.ch "recent" exports only span 48 h),
  uploads through `PUT /lists/files/{name}`, then restarts the manager
  (`PUT /manager/restart`) and waits until analysisd, remoted and wazuh-db
  report `running`. It used `PUT /manager/analysisd/reload` until 2026-12-09:
  on 4.14.11 the hot reload twice left `wazuh-analysisd` dead a few minutes
  later (2026-12-02, 2026-12-08). Nothing was logged, there was no OOM, and
  the pod stayed Ready, so no alerts were written for 4.5 and 1.5 days. A
  restart only drops agent connections for seconds; the agents resend from
  their buffer. A failing source makes the Job fail but never empties
  a list. Run it by hand with
  `kubectl create job -n wazuh --from=cronjob/wazuh-ioc-feeds ioc-manual`.
- **Shared platforms are allowlisted** (`ALLOW_DOMAINS`, `ALLOW_NETS` in the
  script): the feeds list `github.com`, `www.google.com` or the GitHub Pages
  addresses as soon as one page there hosted malware, and Flux and every
  `git pull` then trip 100110/100120. Exact hostnames only, so single-tenant
  names (S3 buckets, `workers.dev`) stay listed. The price: malware on an
  allowlisted host no longer raises these rules. The job log names what it
  dropped.
- **Why not `malicious-ioc/*`:** those are the image's ~200-entry samples and
  are listed in `PERMANENT_DATA_EXCP` (`/permanent_data.env`), i.e. reset from
  the image on every start. Anything written there is lost.
- **The Wazuh API reports most failures as HTTP 200.** A missing list, a
  rejected upload and a failed reload all come back 200 with `"error": 1` (or
  `total_failed_items > 0`) in the JSON body, and `GET …?raw=true` returns that
  JSON instead of list text. The first run after the initial deploy merged such
  an error body into the lists and every upload was silently rejected; the
  script now checks the body of every call.
- **A missing list only warns.** analysisd logs `(7616) List … could not be
  loaded. Rule … will be ignored` and starts normally, so a fresh PVC is fine —
  the rules come alive with the Job's first restart.
- **A dead daemon does not make the pod unready.** The daemons are child
  processes of the container, so a crashed `wazuh-analysisd` left the pod
  `Running` and Ready for days (see Refresh above). A liveness probe now runs
  `wazuh-control status` every 30 s and restarts the container when analysisd,
  remoted or wazuh-db has been down for two minutes. While analysisd is down,
  the API log says `Some Wazuh daemons are not ready yet … (wazuh-analysisd->failed)`
  every five minutes, and agents keep re-enrolling (`Duplicate name … rejecting
  enrollment` in `ossec.log`).
- **Alert flow is watched from outside.** The probe only sees processes. Gatus
  ("Wazuh Alert Flow") counts the alerts of the last 15 minutes in the indexer
  every 5 minutes and alarms over Pushover when there are none, so it also
  catches a stuck Filebeat, a full indexer or silent agents. It runs as the
  indexer user `siem-liveness`: role `siem_liveness`, search on `wazuh-alerts-*`,
  FLS `timestamp` only, converged by the setup Job. Its password is the field
  `siem_liveness_password` in the 1Password item `isms-collector`. Gatus trusts
  the indexer CA through `SSL_CERT_DIR` (ConfigMap `gatus-wazuh-ca`, a pinned
  copy). The longest gap between two alerts was 1 minute on 2026-12-10, so an
  empty window means the chain is broken.
- **Domain keys are stored twice** (with and without trailing dot): the image's
  Unbound decoder keeps the dot on AAAA queries but strips it on A queries, and
  CDB lookups are exact.
- **CIDR feeds (Spamhaus DROP, FireHOL) are deliberately absent.** CDB lookups
  do not do arbitrary prefix matching; those belong in OPNsense aliases.

### OPNsense log decoding

Since 2026-09-27 OPNsense ships Unbound queries and its `audit` log through
the agent (`/var/ossec/logs/opnsense_syslog.log`). Two gaps in the image's
decoders are closed by `local_decoder.xml`:

- **Unbound, non-A/AAAA types** (HTTPS/type 65 — Apple clients send one with
  every lookup). The image's `unbound-a` child has no `prematch`, so it is
  *always* the child picked and a differently-named sibling never runs. The
  local decoder therefore reuses the name `unbound-a` (same-name siblings are
  evaluated as one decoder) and writes separate fields `dns_client`,
  `dns_query`, `dns_type` so nothing clashes with `srcip`/`url`.
- **OPNsense authentication** (`audit[…]: user root authenticated successfully
  for sshd`) collides with the Solaris BSM decoder, which claims program name
  `audit`, and died at level 0. `opnsense-audit` is a child of `solaris_bsm`;
  rules 100150 (success, 3), 100151 (failure, 5), 100152 (6 failures in 2 min,
  10). These lines carry no source IP.
- **Firewall block floods are not pages.** Stock 87702 ("multiple blocks from
  the same source", level 10, 18 in 45 s) fired 533 times between 20 Sep and
  11 Oct, 523 of them internet scans (80/443/8080/8000/23 ...) aimed at the WAN address
  `192.168.100.1`, which the firewall drops anyway. Child rule **100901**
  (`if_sid` 87702, `dstip` the WAN address, level 0) drops those; each block is
  still its own level-5 alert, and a flood towards an *inside* address keeps
  level 10.

Rules can be tried without touching the running ruleset: a `PUT /logtest`
session (or the `wazuh-logtest` CLI, which prints on stderr) loads rules and
decoders from disk at session start, so temporary copies in `etc/rules/` /
`etc/decoders/` can be tested and removed again before any reload. New child
rules can keep their final IDs in the temporary file because the live
analysisd has not loaded them; **delete the file before the pod restarts**, a
duplicate rule ID once the ConfigMap ships the same rule stops the manager from
starting. Frequency rules need their full count in one session (87702: 18
identical events).

### VirusTotal

Hash lookups via Wazuh's bundled integration (`<integration>` in
`configmap-manager.yaml`), free public API key from 1Password `wazuh` field
`VIRUSTOTAL_API_KEY` (ExternalSecret `wazuh-virustotal`).

- **Nothing is uploaded.** `integrations/virustotal.py` sends only the file's
  MD5 as `GET vtapi/v2/file/report`. VirusTotal learns that this key asked for
  that hash, not the file's content, name or path. The real leak risk is
  uploading files through the VT web UI, where paying customers can download
  them — don't.
- **Scope:** only rule 100160 (macOS `~/Downloads`, `/Applications/*.app/Contents/MacOS/`,
  LaunchAgents/LaunchDaemons) and feed hits (100100) are sent. Free tier is
  4 lookups/min, 500/day; an app update can briefly exceed that, which shows
  up as 87101 "rate limit reached" and those files are simply not looked up.
- **Results:** 87103 (unknown to VT), 87104 (clean), **87105 (level 12,
  N engines detected this file)**, 87102 means a bad key.
- **The key is not in Git or the ConfigMap.** `<api_key>` takes a literal
  only, so `ossec.conf` carries the placeholder `__VIRUSTOTAL_API_KEY__` and
  the `render-config` init container substitutes it into an in-memory
  emptyDir the manager mounts instead of the ConfigMap. It refuses to start
  the pod unless the key is 64 hex characters. After rendering, the key does
  sit in `/var/ossec/etc/ossec.conf` on the PVC and is visible to Wazuh admins
  through `GET /manager/configuration` — unavoidable with this integration.
- **Rule order:** 100100 (feed hash) is also a child of 100160, otherwise a
  known-malware file in Downloads would stop at the level-5 rule.

### Notifications

`custom-pushover` (`configmap-manager-integrations.yaml`) sends every alert at
**level 10 and above** to Pushover, reusing the Alertmanager/Falcosidekick app
(1Password item `pushover`, ExternalSecret `wazuh-pushover`). Level 12+ goes out
at high priority, which bypasses quiet hours. Title is `Wazuh L<level> | <agent>`,
body the rule description plus whichever of srcip/dstip/DNS/file/VirusTotal
fields the alert carries.

- Same wrapper + `.py` shape as the image's own integrations. integratord runs
  as `wazuh` and the entrypoint copies files in as root:root, hence mode 0755.
- The embedded Python has no system CA bundle; the script uses `requests`,
  which brings certifi. A bare `urllib` call would fail TLS.
- **Throttled, because the Pushover quota is shared.** The plan allows 10,000
  messages a month. Alertmanager uses the same app token as this script;
  Gatus and Authentik use their own tokens, yet the limits API reports one
  identical counter for all three (checked 2026-10-11; why Pushover accounts it
  that way was not established). Falcosidekick has no Pushover output, Falco
  pages through Wazuh. Rule 100406 alone sent ~800 a day (92% of all level
  10+ alerts) and, with the rest, used 9,100 of October's in 11 days
  (`docs/incidents/2026-10-11-wazuh-pushover-quota-exhaustion.md`).
  Now, per message:
  - the same message (rule, title and body, timestamp aside) goes out at most
    **once per 6 h** (once per 1 h at level 12+); the next one that gets through
    says `+N identical alerts held back`;
  - at most **40 a day at level 10-11 and 100 at level 12+** (UTC day, separate
    counters, so a flood of 10s cannot hold back a malware hit). The first
    message over the cap sends one `Wazuh: Pushover cap reached` notice, the
    rest are dropped; midnight UTC resets it;
  - state lives in `/var/ossec/logs/pushover-throttle.json` (PVC, survives
    restarts), under an exclusive `flock`, and a post that fails is not
    recorded. If the file cannot be used the alert is sent unthrottled: a
    broken notifier must never swallow an alert.
  Held-back alerts are not lost, they are in the dashboard like any other.
  The throttle is a safety net, not a tuning tool: if a rule trips it, fix the
  rule (a child rule with `level="0"` and `if_sid`, see 100411-100414 and
  100901), and check the quota with
  `GET https://api.pushover.net/1/apps/limits.json?token=<app token>`, which
  does not cost a message.

### Command auditing on Proxmox

proxmox-ansible installs auditd with `/etc/audit/rules.d/60-wazuh.rules`, and
`agent.conf` (os="Linux") reads `/var/log/audit/audit.log`:

- `execve` with `auid!=unset` → key `audit-wazuh-c` → rule **80792 "Audit:
  Command"**. `auid` is unset for daemons, which keeps pvestatd & co. out; SSH,
  console and Ansible sessions are all in.
- Watches on SSH keys/config, sudoers, passwd/shadow/group → `audit-wazuh-w` →
  rule **80780 "Write access"**.

### Active response: quarantine on the MacBook

A file that is confirmed malicious is **moved**, never deleted, into
`/Library/Ossec/quarantine/` (root-only 0700, file mode 0000).

| Trigger | Meaning |
| --- | --- |
| 100165 | child of 87105 with **≥ 5** VirusTotal engines (single-engine hits stay a plain 87105: adware/PUA flags on legitimate tools) |
| 100101 | child of 100100 (feed SHA256 hit) in a macOS path |

- **The script is not deployed by Flux.** It lives in
  `kubernetes/apps/security/wazuh/agents/macos/quarantine` and has to be
  installed on the Mac by hand, and again after every change to it:
  ```sh
  sudo install -m 0750 -o root -g wazuh kubernetes/apps/security/wazuh/agents/macos/quarantine \
    /Library/Ossec/active-response/bin/quarantine
  ```
  Without it, execd logs that the script is missing and nothing is moved;
  the detection alerts and Pushover still work.
- **Scope is enforced twice:** by the trigger rules' path regex and by the
  script's own allow-list (Downloads, `/Applications`, LaunchAgents,
  LaunchDaemons). A feed false positive on a system binary is logged as
  `skipped`, never moved.
- **JSON parsing uses `plutil -extract … raw`**, which is always on macOS;
  python3 is not.
- **Outcome comes back as an alert** via `active-responses.log` (collected
  through `agent.conf`): 100170 quarantined (12), 100171 failed (12), 100172
  skipped (5). Both 12s go out on Pushover.
- **Restore** is deliberate and manual:
  `sudo mv /Library/Ossec/quarantine/<stamp>-<name> <original path>` and
  `sudo chmod 0644` (or 0755 for a binary). A moved LaunchAgent plist stays
  loaded until logout/reboot; `launchctl bootout` it if needed.
- **Why no automatic C2 block:** the bundled firewall scripts block the
  alert's *source* IP, which for outbound C2 traffic is the LAN host itself,
  i.e. an unintended isolation. Known C2 IPs are blocked at OPNsense through
  a URL-table alias fed by the same Feodo/ThreatFox lists instead.

### Falco (Kubernetes runtime alerts)

Falcosidekick sends warning+ events as JSON over remote syslog to the
`wazuh-syslog` ClusterIP Service (514/UDP). `<allowed-ips>` includes the pod
CIDR 10.42.0.0/16; the wazuh-manager CiliumNetworkPolicy narrows 514/UDP to
the falcosidekick pods.

| Rule | Falco priority | Level |
| --- | --- | --- |
| 100301 | Critical / Alert / Emergency | 12 (Pushover, high) |
| 100302 | Error | 10 (Pushover) |
| 100303 | Warning | 6 |
| 100304 | Notice and below | 3 |
| 100310/100311 | any, with `fd.sip`/`fd.rip` on `ioc-c2-ip` | 13 |

- **Decoding needed two local decoders.** The image's `json` decoder only
  fires when the line starts with `{`, so JSON behind a syslog header is not
  decoded at all. And Go's `log/syslog` stamps RFC3339 with `Z` for UTC,
  which Wazuh's pre-decoder does not recognise as a header. `falcosidekick`
  handles a recognised header (program_name `Falco`), `falcosidekick-raw`
  skips an unrecognised one by `prematch` and decodes `after_prematch`.
- **Rule 100300 has no `decoded_as`**, so plain-JSON, either decoder, same
  rule tree; `source`/`rule`/`priority` pin it to Falco.
- Alerts carry agent `wazuh-manager-master-0`; the node is `data.hostname`,
  the pod `data.output_fields.k8s.*`. Pushover titles read `falco@<node>`.
- **Suppress noise in Falco** (`homelab-rules.yaml`), not in Wazuh, so Loki
  and Wazuh agree.

### Kubernetes API audit

Talos writes the kube-apiserver audit log at Metadata level for every request
to `/var/log/audit/kube/kube-apiserver.log` on each control-plane node — about
100 MB per 15 minutes per node. Fluent Bit (already a DaemonSet on all nodes,
with `/var/log` mounted) tails it and **`kube_audit.lua` drops all but the
security-relevant events** before sending them to `wazuh-syslog` (BSD syslog,
program `kube-audit`). On a 1-hour sample that left 1 event of ~11,300.

Kept by the Lua filter: pods exec/attach/portforward, nodes/proxy; any write
or secret access by a non-`system:` user; writes to RBAC, secrets,
serviceaccounts, webhooks, CRDs, network/Kyverno policies and namespaces by
anyone (minus status/token subresources); 401/403; anonymous requests other
than the kubelet's `/readyz`/`/livez` probes.

| Rule | Event | Level |
| --- | --- | --- |
| 100401 | anything else the filter kept (mostly Flux/controllers) | 3 |
| 100402 / 100403 | pods exec/attach/portforward, nodes/proxy | 8 |
| 100404 | a human reads/lists/changes a Secret | 6 |
| 100405 | a human writes anything | 5 |
| **100406** | RBAC or admission-webhook change **not by Flux** | **10** (pages) |
| 100411-100414 | child of 100406: Kyverno (`kyverno-admission/cleanup-controller` on `kyverno-*`), cert-manager cainjector (`cert-manager-webhook`), the CNPG operator (roles/rolebindings), Envoy Gateway certgen (`envoy-gateway-*`) | 0 (suppressed) |
| 100407 / 100408 / 100409 | 403 / 401 / anonymous | 5 / 7 / 7 |
| **100410** | same user denied 10× in 2 min | **10** |

- **100411-100414 exist because operators rewrite their own webhooks.**
  Without them 100406 fired ~800 times a day (10,993 times between 27 Sep and
  11 Oct: Kyverno updates each of its eight webhook configurations about every
  15 minutes, the CNPG operator issues a `create` for its `postgres`
  RoleBinding roughly 30 times a day, cainjector patches the `caBundle` of the
  cert-manager webhooks).  Counts here are unique alert IDs; `alerts.json` and
  the dated file overlap, so a naive `grep -c` over both overstates by ~4%. Each exception names the service account
  **and** the object it owns, so the same account touching anything else, or
  any other account (a human, `admin`) touching these objects, still raises
  100406. Verified with `wazuh-logtest` against seven real events (all
  suppressed) and six tampered variants (all still level 10). A new operator
  that does this will show up as 100406 pages; add it as another child rule
  rather than loosening the parent.
- The Talos admin kubeconfig authenticates as `admin`, so every `kubectl`
  action of yours shows up as 100402/100404/100405 — that is the point.
- Syslog_MaxSize is raised to 65000: the Fluent Bit default of 1 KiB would
  truncate every audit event.
- If an event you care about is missing, the filter in Fluent Bit is where
  it was dropped; the raw log on the node has everything.

### Agent configuration is central

`agent.conf` in `configmap-manager-ruleset.yaml` is pushed to every agent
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
- **`replica_count` comes from ISM, not an index template.** Composable index
  templates do not merge — the single highest-priority match wins outright, so a
  template carrying only `number_of_replicas` would shadow Wazuh's own templates
  and take their mappings with it. See the comment in
  `kubernetes/apps/security/wazuh/config/configmap-setup.yaml`.
- **`securityadmin.sh` talks to port 9200, not 9300.** The transport client was
  removed in OpenSearch 2.0; plenty of older documentation still says 9300.
- **`allow_default_init_securityindex` only seeds the FIRST boot.** After that
  the `.opendistro_security` index ignores the mounted files, which is why
  `config/job-setup.yaml` exists. Bump its `setup-version` annotation to re-run
  it; the `wazuh-config` Kustomization sets `force: true` because a Job's pod
  template is immutable.
- **The ISMS collector's accounts are created over REST, not in the
  securityconfig files.** Wazuh API RBAC lives in the manager's database, and an
  indexer user created through `/_plugins/_security/api` is hashed by the
  indexer, so no bcrypt hash is needed. The catch: every `securityadmin` push
  replaces `internalusers` and `rolesmapping` with the files, which deletes
  `isms-collector` and its mapping. The `isms-access` container therefore runs
  in the same Job, after the push, and rewrites both on every run. Anything
  that pushes the security config by hand must re-run the Job afterwards.
  The script refuses to run if the API's `rbac_mode` is not `white`: in `black`
  mode an allow-list role would restrict nothing.
- **`"admin"` must stay in `all_access.backend_roles`.** Replacing it with only
  OIDC groups locks the internal admin account out of the REST API entirely —
  the same mistake once made on the logging cluster.
- **`RUN_AS=false` is load-bearing, not a default.** The dashboard image
  defaults it to `true`, which makes the Wazuh app call the API as the
  logged-in user and map them onto a Wazuh RBAC role via an
  authorization-context rule. With no such rule the user logs in fine, holds
  `all_access` on the indexer, and still has no administrable anything — the
  two permission systems are independent. `false` makes everyone act as
  `wazuh-wui` (`administrator`), which is the deliberate trade-off here: OIDC
  already gates who may log in at all, and this cluster has one admin.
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
- **No privileged init container.** Upstream ships one that sets
  `vm.max_map_count`. Instead the value is raised to 262144 on every node via
  `talos/patches/global/machine-sysctls.yaml`, which is what lets this namespace
  keep a `baseline` Pod Security level. The kernel default of 65530 fails
  OpenSearch's bootstrap check outright — the indexer will not start.
  Careful: reading `/proc/sys/vm/max_map_count` from inside an arbitrary pod
  proves nothing about the cluster, because the opensearch-cluster operator
  raises it per-node with its own privileged init container. Check with
  `talosctl -n <ip> read /proc/sys/vm/max_map_count` across all nodes.
- **`zfs-nfs` keys directories by PVC *name*, not UID.** Deleting and recreating
  the indexer PVC under the same name inherits the old cluster state. On a
  genuine rebuild, clear `/data/nodes/0/_state/` on the NFS server first.

## Common operations

- **Enroll an agent** (Debian/Proxmox):
  ```sh
  curl -sO https://packages.wazuh.com/4.x/apt/pool/main/w/wazuh-agent/wazuh-agent_4.14.7-1_amd64.deb
  WAZUH_MANAGER='192.168.10.111' WAZUH_REGISTRATION_PASSWORD='<WAZUH_AUTHD_PASS>' \
    dpkg -i ./wazuh-agent_4.14.7-1_amd64.deb
  systemctl enable --now wazuh-agent
  ```
- **Enroll an agent** (macOS, Apple Silicon — use `intel64` instead of `arm64`
  on an Intel Mac):
  ```sh
  curl -O https://packages.wazuh.com/4.x/macos/wazuh-agent-4.14.7-1.arm64.pkg
  echo "WAZUH_MANAGER='192.168.10.111'
  WAZUH_AGENT_NAME='macbook.cisotop.de'
  WAZUH_REGISTRATION_PASSWORD='<WAZUH_AUTHD_PASS>'" > /tmp/wazuh_envs
  sudo installer -pkg wazuh-agent-4.14.7-1.arm64.pkg -target /
  sudo launchctl bootstrap system /Library/LaunchDaemons/com.wazuh.agent.plist
  ```
  Two things worth knowing before you do this:

  - The manager is reachable on the LAN and over the VPN only, so a roaming
    MacBook goes quiet while disconnected and catches up on reconnect. Expect
    `disconnected` in the agent list to be the normal state, not an alert.
  - macOS needs **Full Disk Access** for `/Library/Ossec/bin/wazuh-agentd` under
    *System Settings → Privacy & Security*, otherwise FIM and log collection
    silently return nothing for `~/Library`, `/Users` and the unified log. The
    agent does not warn about this — it simply reports an empty scan.

### Agent naming

Wazuh registers an agent under the host's **short** hostname unless told
otherwise, which is why the firewall arrived as `secsrv.cisotop.de` (its
hostname *is* the FQDN) while Proxmox arrived as bare `proxmox`. Set the name
explicitly at enrollment instead:

| Host | Mechanism |
| --- | --- |
| Proxmox | `<enrollment><agent_name>` in the agent's `ossec.conf` plus `agent-auth -A proxmox.cisotop.de` (agent stopped meanwhile), both driven by the Ansible playbook |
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
and has to be removed by hand:

```sh
kubectl exec -n wazuh wazuh-manager-master-0 -- \
  /var/ossec/bin/manage_agents -r <old-id>
```
- **Re-run the setup Job:** bump `setup-version` in
  `kubernetes/apps/security/wazuh/config/job-setup.yaml`, commit, push.
- **Rotate a credential:** update the 1Password item, then
  `kubectl annotate externalsecret <name> -n wazuh force-sync=$(date +%s)`.
  Changing an indexer password also means regenerating its bcrypt hash and
  re-running the setup Job. The `isms-collector` passwords need no hash, only
  the Job re-run.
- **Pause reconciliation:** `flux suspend kustomization wazuh -n security`.
- **Check ingestion:**
  ```sh
  kubectl exec -n wazuh wazuh-indexer-0 -- \
    curl -sk -u admin:<pw> https://localhost:9200/_cat/indices/wazuh-*?v
  ```

## TODOs / unknowns

- Wazuh is now the only place security events land, and the only place they are
  queryable. Everything else moved to Loki or disappeared with OpenSearch on
  2026-09-20, so an outage here is a genuine blind spot rather than a degraded
  view. Gatus watches the agent listener on 1514 for exactly this reason.
- `client.keys` is not backed up; see Storage.
- Wazuh 5.0 is still in beta as of 2026-09. The upgrade path from 4.14 will need
  its own review — 5.x agents enroll over a single HTTPS channel on port 1517,
  which changes `service-agents.yaml`.
- **OPNsense filterlog not yet confirmed.** Unbound and audit lines arrive
  since 2026-09-27; no filterlog line was seen in the first sample, so rules
  100110/100111 (firewall pass/block to C2) are unverified against live data.
- **Ansible's nightly run shows up in the audit log.** auditd captures every
  execve from a login session, and the playbook runs as `ansible` over SSH, so
  each night adds a burst of level-3 "Audit: Command" alerts. Deliberately not
  filtered (a stolen Ansible key should stay visible); revisit if the volume
  turns out to hurt.
- **Proxmox SSH faces the internet:** ~5,000 invalid-user attempts a week
  from ~550 IPs, most of the alert volume. Key-only auth makes it harmless, but
  restricting port 22 at the provider firewall would remove the noise at source.
