"""Own decoders and rules for Wazuh v5, loaded by ruleset.py.

They live in the space "custom", next to Wazuh's own "standard" space. Both
spaces see every event; an event that no decoder here accepts is dropped from
this space only. Known malicious addresses, domains and hashes are looked up by
Wazuh itself (enrichments), there are no own IOC lists. An address only matches
together with its port.

A rule sees one event at a time. Anything that counts is a monitor in alerts.py.
Rule fields must exist in the Wazuh Common Schema. Levels "high" and "critical"
reach Pushover, one message per title and agent, so a title only holds values
that do not change with every event.
"""

ROOT = "decoder/local-root/0"
PRIVATE = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]

# OPNsense writes BSD syslog: "Dec 28 15:05:29 host filterlog[71883]: ...".
HEAD = "<event.start/SYSLOG> <observer.name> <process.name>[<process.pid>]: "


def program(name):
    return f"contains($event.original, ' {name}[')"


def dataset(name, category, kind="event"):
    """First block of every decoder."""
    return {"map": [{"event.kind": kind}, {"event.dataset": name}, {"event.category": f"array_append({category})"},
                    {"data_stream.dataset": name}, {"data_stream.type": "logs"}]}


CLEANUP = {"map": [{"_tmp": "delete()"}, {"_tmp_json": "delete()"}]}
OPNSENSE = {"map": [{"observer.type": "firewall"}, {"observer.vendor": "OPNsense"}]}

CSV_4 = ("<_tmp/csv/rulenr/subrule/anchor/label/interface/reason/action/direction/version/tos/ecn/ttl/id/offset/flags"
         "/protonum/proto/length/src/dst")
CSV_6 = ("<_tmp/csv/rulenr/subrule/anchor/label/interface/reason/action/direction/version/class/flow/hoplimit"
         "/proto/protonum/length/src/dst")
PORTS = "/sport/dport/datalen"
TCP = "/tcpflags/seq/ack/window/urg/options"

DECODERS = {
    "local-core": {"category": "unclassified", "description": "Entry point of the own decoders.", "decoders": [
        {"name": ROOT, "normalize": [{"map": [{"_tmp_json": "parse_json($event.original)"}]}]},
    ]},
    "opnsense": {"category": "network-activity", "description": "OPNsense: packet filter, DNS, logins, IDS.", "decoders": [
        {"name": "decoder/opnsense-filterlog/0", "parents": [ROOT], "check": program("filterlog"),
         "parse|event.original": [HEAD + CSV_4 + PORTS + TCP + ">", HEAD + CSV_4 + PORTS + ">",
                                  HEAD + CSV_6 + PORTS + TCP + ">", HEAD + CSV_6 + PORTS + ">",
                                  HEAD + CSV_4 + "/rest>", HEAD + CSV_6 + "/rest>",
                                  HEAD + CSV_4 + "/rest1/rest2/rest3/rest4>", HEAD + CSV_4 + ">", HEAD + CSV_6 + ">"],
         "normalize": [
             dataset("opnsense.firewall", "network"), OPNSENSE,
             {"map": [{"source.ip": "$_tmp.src"}, {"source.address": "$_tmp.src"},
                      {"destination.ip": "$_tmp.dst"}, {"destination.address": "$_tmp.dst"},
                      {"source.port": "parse_long($_tmp.sport)"}, {"destination.port": "parse_long($_tmp.dport)"},
                      {"network.transport": "lowercase($_tmp.proto)"}, {"network.bytes": "parse_long($_tmp.length)"},
                      {"observer.ingress.interface.name": "$_tmp.interface"}, {"rule.id": "$_tmp.label"},
                      {"related.ip": "array_append_unique($_tmp.src, $_tmp.dst)"},
                      {"event.type": "array_append(connection)"}]},
             {"check": "string_eq($_tmp.direction, in)", "map": [{"network.direction": "ingress"}]},
             {"check": "string_eq($_tmp.direction, out)", "map": [{"network.direction": "egress"}]},
             {"check": "string_eq($_tmp.action, block)",
              "map": [{"event.action": "connection-denied"}, {"event.type": "array_append(denied)"}]},
             {"check": "string_eq($_tmp.action, pass)",
              "map": [{"event.action": "connection-allowed"}, {"event.type": "array_append(allowed)"}]},
             CLEANUP]},
        {"name": "decoder/opnsense-unbound/0", "parents": [ROOT], "check": program("unbound"),
         "parse|event.original": [HEAD + "[<~>] info: <source.ip> <dns.question.name> <dns.question.type> <dns.question.class>"],
         "normalize": [
             dataset("opnsense.dns", "network"), OPNSENSE,
             {"map": [{"source.address": "$source.ip"}, {"network.protocol": "dns"}, {"dns.type": "query"},
                      {"dns.question.name": "trim_end('.')"}, {"event.action": "dns-query"},
                      {"event.type": "array_append(protocol)"}]},
             CLEANUP]},
        {"name": "decoder/opnsense-audit/0", "parents": [ROOT], "check": program("audit"),
         # The last pattern keeps everything else the audit log says (sessions, firmware), so
         # that receipt of the log is visible on days without a login.
         "parse|event.original": [HEAD + "user <user.name> <_tmp.result> to <file.path> in <message>",
                                  HEAD + "user <user.name> <_tmp.result> for <service.name> <~>",
                                  HEAD + "user <user.name> <_tmp.result> for <service.name>",
                                  HEAD + "<message>"],
         "normalize": [
             dataset("opnsense.audit", "authentication"), OPNSENSE,
             {"map": [{"event.type": "array_append(start)"}, {"related.user": "array_append($user.name)"},
                      {"service.name": "trim_end('.')"}]},
             {"check": "string_eq($_tmp.result, 'authenticated successfully')",
              "map": [{"event.action": "logged-in"}, {"event.outcome": "success"}]},
             {"check": "string_eq($_tmp.result, 'could not authenticate')",
              "map": [{"event.action": "authentication-failure"}, {"event.outcome": "failure"}]},
             {"check": "string_eq($_tmp.result, 'changed configuration')",
              "map": [{"event.action": "configuration-changed"}]},
             CLEANUP]},
        # Same log file: which backend action was run for which user.
        {"name": "decoder/opnsense-configd/0", "parents": [ROOT], "check": program("configd.py"),
         "parse|event.original": [HEAD + "<message>"],
         "normalize": [
             dataset("opnsense.configd", "process"), OPNSENSE,
             {"map": [{"event.type": "array_append(info)"}, {"event.action": "backend-action"}]},
             CLEANUP]},
        # Alerts only: http and tls records are routine traffic.
        {"name": "decoder/opnsense-suricata/0", "parents": [ROOT],
         "check": "string_eq($_tmp_json.event_type, alert) AND exists($_tmp_json.flow_id)",
         "normalize": [
             dataset("opnsense.suricata", "intrusion_detection", "alert"), OPNSENSE,
             {"map": [{"source.ip": "$_tmp_json.src_ip"}, {"source.address": "$_tmp_json.src_ip"},
                      {"source.port": "$_tmp_json.src_port"}, {"destination.ip": "$_tmp_json.dest_ip"},
                      {"destination.address": "$_tmp_json.dest_ip"}, {"destination.port": "$_tmp_json.dest_port"},
                      {"network.transport": "lowercase($_tmp_json.proto)"}, {"event.action": "alert-triggered"},
                      {"event.severity": "$_tmp_json.alert.severity"}, {"rule.name": "$_tmp_json.alert.signature"},
                      {"rule.category": "$_tmp_json.alert.category"}, {"rule.id": "to_string($_tmp_json.alert.signature_id)"},
                      {"related.ip": "array_append_unique($_tmp_json.src_ip, $_tmp_json.dest_ip)"}]},
             CLEANUP]},
    ]},
    # receiver.py replaces the dots in Falco's output_fields by underscores.
    "falco": {"category": "security", "description": "Falco runtime alerts from the cluster.", "decoders": [
        {"name": "decoder/falco/0", "parents": [ROOT],
         "check": "exists($_tmp_json.output_fields) AND exists($_tmp_json.rule) AND exists($_tmp_json.priority)",
         "normalize": [
             dataset("falco.alert", "process", "alert"),
             {"map": [{"event.action": "alert-triggered"}, {"event.type": "array_append(info)"},
                      {"rule.name": "$_tmp_json.rule"}, {"log.level": "lowercase($_tmp_json.priority)"},
                      {"message": "$_tmp_json.output"}, {"host.hostname": "$_tmp_json.hostname"},
                      {"orchestrator.type": "kubernetes"}]},
             {"check": "exists($_tmp_json.output_fields.k8s_ns_name)",
              "map": [{"orchestrator.namespace": "$_tmp_json.output_fields.k8s_ns_name"},
                      {"orchestrator.resource.type": "pod"},
                      {"orchestrator.resource.name": "$_tmp_json.output_fields.k8s_pod_name"}]},
             {"check": "exists($_tmp_json.output_fields.proc_cmdline)",
              "map": [{"process.command_line": "$_tmp_json.output_fields.proc_cmdline"}]},
             {"check": "exists($_tmp_json.output_fields.fd_rip)",
              "map": [{"destination.ip": "$_tmp_json.output_fields.fd_rip"},
                      {"destination.address": "$_tmp_json.output_fields.fd_rip"},
                      {"destination.port": "$_tmp_json.output_fields.fd_rport"}]},
             {"check": "exists($_tmp_json.output_fields.fd_sip) AND not_exists($destination.ip)",
              "map": [{"destination.ip": "$_tmp_json.output_fields.fd_sip"},
                      {"destination.address": "$_tmp_json.output_fields.fd_sip"},
                      {"destination.port": "$_tmp_json.output_fields.fd_sport"}]},
             CLEANUP]},
    ]},
    # Only what kube_audit.lua (fluent-bit) lets through.
    "kube-audit": {"category": "cloud-services", "description": "Kubernetes API audit, security-relevant events.", "decoders": [
        {"name": "decoder/kube-audit/0", "parents": [ROOT],
         "check": "string_eq($_tmp_json.kind, 'Event') AND exists($_tmp_json.auditID)",
         "normalize": [
             dataset("kubernetes.audit", "api"),
             {"map": [{"event.id": "$_tmp_json.auditID"}, {"event.action": "$_tmp_json.verb"},
                      {"orchestrator.type": "kubernetes"}, {"user.name": "$_tmp_json.user.username"},
                      {"user_agent.original": "$_tmp_json.userAgent"}, {"url.path": "$_tmp_json.requestURI"},
                      {"source.ip": "$_tmp_json.sourceIPs.0"},
                      {"http.response.status_code": "$_tmp_json.responseStatus.code"},
                      {"orchestrator.namespace": "$_tmp_json.objectRef.namespace"},
                      {"orchestrator.resource.name": "$_tmp_json.objectRef.name"},
                      {"orchestrator.resource.type": "$_tmp_json.objectRef.resource"},
                      {"event.type": "array_append(access)"}]},
             {"check": "exists($_tmp_json.objectRef.subresource)",
              "map": [{"orchestrator.resource.type":
                       "concat($_tmp_json.objectRef.resource, '/', $_tmp_json.objectRef.subresource)"}]},
             # Exactly this query parameter. The bare text could also stand in
             # another one (fieldManager) and hide a real change.
             {"check": "regex_match($_tmp_json.requestURI, '[?&]dryRun=All(&|$)')",
              "map": [{"event.reason": "dry-run"}]},
             CLEANUP]},
    ]},
    # Evidence lines the ISMS collector reads (event.original); no rule needed.
    "isms": {"category": "other", "description": "ISMS evidence lines of Proxmox and OPNsense, read by the ISMS collector.", "decoders": [
        {"name": "decoder/isms-summary/0", "parents": [ROOT],
         "check": "regex_match($event.original, '^isms-(ansible|opn)-summary: ')",
         "parse|event.original": ["<_tmp.name>: <~>"],
         "normalize": [dataset("isms.summary", "configuration"),
                       {"map": [{"event.type": "array_append(info)"}, {"event.action": "$_tmp.name"}]}, CLEANUP]},
    ]},
}

WRITES = ["create", "update", "patch", "delete", "deletecollection"]
IOC = {"wazuh.threat.enrichments.indicator.type": "connection"}


def rule(title, level, detection, technique=None, description=""):
    r = {"metadata": {"title": title, "author": "k8s-ops", "description": description or title},
         "enabled": True, "status": "stable", "level": level, "detection": detection}
    if technique:
        r["tags"] = [f"attack.{technique.lower()}"]
    return r


# Operators that rewrite their own webhooks or RBAC. Each exception is pinned to
# the account and what it owns (docs/incidents/2026-10-11-wazuh-pushover-quota-exhaustion.md).
SA = "system:serviceaccount:"
OPERATORS = {
    "operator_flux": {"user.name|startswith": SA + "flux-system:"},
    "operator_kyverno": {"user.name": [SA + "kyverno:kyverno-admission-controller", SA + "kyverno:kyverno-cleanup-controller"],
                         "orchestrator.resource.name|startswith": "kyverno-"},
    "operator_certmanager": {"user.name": SA + "cert-manager:cert-manager-cainjector",
                             "orchestrator.resource.name": "cert-manager-webhook"},
    "operator_cnpg": {"user.name": SA + "database:cloudnative-pg", "orchestrator.resource.type": ["roles", "rolebindings"]},
    "operator_envoy": {"user.name": SA + "network:envoy-gateway-gateway-helm-certgen",
                       "orchestrator.resource.name|startswith": "envoy-gateway-"},
}

# A server-side dry run changes nothing. Testing chart updates this way gave one
# finding per RBAC object, 56 at once (2027-01-01).
DRY_RUN = {"dry_run": {"event.reason": "dry-run"}}

FALCO = "{{rule.name}} in {{orchestrator.namespace}}"
RULES = {
    "opnsense": [
        rule("OPNsense: {{source.ip}} reached the known malicious address {{destination.ip}}", "high",
             {"selection": {"event.dataset": "opnsense.firewall", "event.action": "connection-allowed", **IOC},
              "inside": {"source.ip|cidr": PRIVATE}, "target_inside": {"destination.ip|cidr": PRIVATE},
              "condition": "selection and inside and not target_inside"}, "T1071"),
        rule("OPNsense: {{source.ip}} was kept from the known malicious address {{destination.ip}}", "medium",
             {"selection": {"event.dataset": "opnsense.firewall", "event.action": "connection-denied", **IOC},
              "inside": {"source.ip|cidr": PRIVATE}, "target_inside": {"destination.ip|cidr": PRIVATE},
              "condition": "selection and inside and not target_inside"}, "T1071"),
        rule("OPNsense: {{source.ip}} looked up the known malicious domain {{dns.question.name}}", "high",
             {"selection": {"event.dataset": "opnsense.dns", "wazuh.threat.enrichments.indicator.type": "url_domain"},
              "condition": "selection"}, "T1071.004"),
        rule("OPNsense: {{user.name}} logged in to {{service.name}}", "low",
             {"selection": {"event.dataset": "opnsense.audit", "event.outcome": "success"}, "condition": "selection"}),
        rule("OPNsense: login of {{user.name}} to {{service.name}} failed", "medium",
             {"selection": {"event.dataset": "opnsense.audit", "event.outcome": "failure"}, "condition": "selection"}, "T1110"),
        rule("OPNsense: {{user.name}} changed the configuration", "low",
             {"selection": {"event.dataset": "opnsense.audit", "event.action": "configuration-changed"},
              "condition": "selection"}),
        # From inside only: scans of the public address are dropped by the
        # firewall anyway. OPN_* are OPNsense's own app-detection signatures.
        rule("IDS: {{rule.name}} from {{source.ip}}", "high",
             {"selection": {"event.dataset": "opnsense.suricata", "event.severity": [1, 2]},
              "inside": {"source.ip|cidr": PRIVATE}, "apps": {"rule.name|startswith": "OPN_"},
              "condition": "selection and inside and not apps"}),
    ],
    "falco": [
        rule("Falco critical: " + FALCO, "critical",
             {"selection": {"event.dataset": "falco.alert", "log.level": ["critical", "alert", "emergency"]},
              "condition": "selection"}),
        rule("Falco error: " + FALCO, "high",
             {"selection": {"event.dataset": "falco.alert", "log.level": "error"}, "condition": "selection"}),
        rule("Falco warning: " + FALCO, "medium",
             {"selection": {"event.dataset": "falco.alert", "log.level": "warning"}, "condition": "selection"}),
        rule("Falco notice: " + FALCO, "low",
             {"selection": {"event.dataset": "falco.alert", "log.level": ["notice", "informational", "debug"]},
              "condition": "selection"}),
        rule("Falco: {{orchestrator.namespace}} talked to the known malicious address {{destination.ip}}", "critical",
             {"selection": {"event.dataset": "falco.alert", **IOC}, "condition": "selection"}, "T1071"),
    ],
    "kube-audit": [
        rule("K8s: {{user.name}} changed {{orchestrator.resource.type}} {{orchestrator.resource.name}}, not Flux", "high",
             {"selection": {"event.dataset": "kubernetes.audit", "event.action": WRITES,
                            "orchestrator.resource.type": ["clusterroles", "clusterrolebindings", "roles", "rolebindings",
                                                           "mutatingwebhookconfigurations", "validatingwebhookconfigurations"]},
              **OPERATORS, **DRY_RUN, "condition": "selection and not dry_run and not 1 of operator_*"}, "T1098"),
        rule("K8s: {{user.name}} opened {{orchestrator.resource.type}} in {{orchestrator.namespace}}", "medium",
             {"selection": {"event.dataset": "kubernetes.audit",
                            "orchestrator.resource.type": ["pods/exec", "pods/attach", "pods/portforward", "nodes/proxy"]},
              "condition": "selection"}, "T1609"),
        rule("K8s: {{user.name}} accessed secrets in {{orchestrator.namespace}}", "low",
             {"selection": {"event.dataset": "kubernetes.audit", "orchestrator.resource.type": "secrets"},
              "system": {"user.name|startswith": "system:"}, "condition": "selection and not system"}, "T1552.007"),
        rule("K8s: {{user.name}} changed {{orchestrator.resource.type}} in {{orchestrator.namespace}}", "low",
             {"selection": {"event.dataset": "kubernetes.audit", "event.action": WRITES},
              "system": {"user.name|startswith": "system:"}, **DRY_RUN,
              "condition": "selection and not system and not dry_run"}),
        rule("K8s: {{user.name}} was denied access to {{orchestrator.resource.type}}", "low",
             {"selection": {"event.dataset": "kubernetes.audit", "http.response.status_code": 403}, "condition": "selection"}),
        rule("K8s: unauthenticated request from {{source.ip}}", "medium",
             {"selection": {"event.dataset": "kubernetes.audit", "http.response.status_code": 401}, "condition": "selection"}),
        rule("K8s: anonymous request from {{source.ip}}", "medium",
             {"selection": {"event.dataset": "kubernetes.audit", "user.name": "system:anonymous"}, "condition": "selection"}),
    ],
}
