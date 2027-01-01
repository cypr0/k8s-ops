"""Log lines ruleset.py checks the content with. Addresses and names are examples."""
import json

FW = "Dec 28 15:05:31 fw.example.com filterlog[71883]: "


def kube(verb, resource, user, code=200, uri="/api", **ref):
    return json.dumps({"kind": "Event", "apiVersion": "audit.k8s.io/v1", "auditID": "1", "verb": verb,
                       "stage": "ResponseComplete", "requestURI": uri, "userAgent": "kubectl",
                       "user": {"username": user}, "sourceIPs": ["192.168.1.5"],
                       "objectRef": {"resource": resource, "namespace": "demo", "name": "x", **ref},
                       "responseStatus": {"code": code}})


def falco(priority, **fields):
    return json.dumps({"hostname": "node-0", "output": "text", "priority": priority, "rule": "Terminal shell in container",
                       "source": "syscall", "output_fields": {"k8s_ns_name": "demo", "k8s_pod_name": "web", **fields}})


def suricata(signature, src, severity=2):
    return json.dumps({"timestamp": "2026-12-28T15:05:32.306213+0100", "flow_id": 1, "event_type": "alert", "src_ip": src,
                       "src_port": 1024, "dest_ip": "203.0.113.9", "dest_port": 80, "proto": "TCP",
                       "alert": {"action": "allowed", "signature_id": 2000001, "signature": signature, "category": "Misc",
                                 "severity": severity}})


SAMPLES = [
    {"name": "filterlog v4 tcp block", "integration": "opnsense",
     "event": FW + "8,,,02f4bab0,vtnet0,match,block,in,4,0x0,,55,65352,0,none,6,tcp,44,203.0.113.7,192.168.1.1,10049,80,0,S,"
                   "1607993438,,20371,,mss",
     "fields": {"event.dataset": "opnsense.firewall", "event.action": "connection-denied", "source.ip": "203.0.113.7",
                "destination.port": 80, "network.transport": "tcp", "network.direction": "ingress"}, "rules": []},
    {"name": "filterlog v4 udp pass", "integration": "opnsense",
     "event": FW + "81,,,6125cb20,vtnet0,match,pass,out,4,0xb8,,64,1262,0,none,17,udp,76,192.168.1.1,203.0.113.8,123,123,56",
     "fields": {"event.action": "connection-allowed", "destination.ip": "203.0.113.8", "destination.port": 123}, "rules": []},
    {"name": "filterlog v4 icmp", "integration": "opnsense",
     "event": FW + "81,,,6125cb20,vtnet0,match,pass,out,4,0x0,,64,1262,0,none,1,icmp,84,192.168.1.1,203.0.113.8,datalength=64",
     "fields": {"event.action": "connection-allowed", "destination.ip": "203.0.113.8", "network.transport": "icmp"}, "rules": []},
    {"name": "filterlog v6 udp", "integration": "opnsense",
     "event": FW + "81,,,6125cb20,vtnet0,match,block,in,6,0x00,0x00000,64,udp,17,50,2001:db8::1,2001:db8::2,5353,53,50",
     "fields": {"event.action": "connection-denied", "source.ip": "2001:db8::1", "destination.port": 53,
                "network.transport": "udp"}, "rules": []},
    # logtest does not look up addresses, "ioc" adds what the lookup would. For a
    # test with real traffic: 192.0.2.100:31337 is Wazuh's own entry in the feed.
    {"name": "known malicious address, allowed", "integration": "opnsense",
     "event": FW + "81,,,6125cb20,vtnet0,match,pass,out,4,0x0,,64,1262,0,DF,6,tcp,60,192.168.1.20,192.0.2.100,40000,31337,0,S,"
                   "1,,64240,,mss",
     "ioc": "connection", "fields": {"event.action": "connection-allowed"},
     "rules": ["OPNsense: {{source.ip}} reached the known malicious address {{destination.ip}}"]},
    {"name": "unbound query", "integration": "opnsense",
     "event": "Dec 28 15:05:30 fw.example.com unbound[92318]: [92318:0] info: 192.168.1.20 www.example.com. HTTPS IN",
     "fields": {"event.dataset": "opnsense.dns", "dns.question.name": "www.example.com", "dns.question.type": "HTTPS",
                "source.ip": "192.168.1.20"}, "rules": []},
    {"name": "known malicious domain", "integration": "opnsense",
     "event": "Dec 28 15:05:30 fw.example.com unbound[92318]: [92318:0] info: 192.168.1.20 bad.example.com. A IN",
     "ioc": "url_domain", "fields": {},
     "rules": ["OPNsense: {{source.ip}} looked up the known malicious domain {{dns.question.name}}"]},
    {"name": "malicious scanner, blocked", "integration": "opnsense",
     "event": FW + "8,,,02f4bab0,vtnet0,match,block,in,4,0x0,,55,65352,0,none,6,tcp,44,203.0.113.7,192.168.1.1,10049,80,0,S,"
                   "1607993438,,20371,,mss", "ioc": "connection", "fields": {}, "rules": []},
    {"name": "login", "integration": "opnsense",
     "event": "Dec 28 15:05:30 fw.example.com audit[123]: user root authenticated successfully for sshd [using x]",
     "fields": {"user.name": "root", "event.outcome": "success", "service.name": "sshd"},
     "rules": ["OPNsense: {{user.name}} logged in to {{service.name}}"]},
    {"name": "failed login", "integration": "opnsense",
     "event": "Dec 28 15:05:30 fw.example.com audit[123]: user root could not authenticate for sshd. [using x]",
     "fields": {"user.name": "root", "event.outcome": "failure", "service.name": "sshd"},
     "rules": ["OPNsense: login of {{user.name}} to {{service.name}} failed"]},
    {"name": "configuration change", "integration": "opnsense",
     "event": "Dec 28 15:05:30 fw.example.com audit[123]: user root@192.168.1.20 changed configuration to "
              "/conf/backup/config-1.xml in /api/firewall/filter/addRule /api/firewall/filter/addRule made changes",
     "fields": {"user.name": "root@192.168.1.20", "event.action": "configuration-changed"},
     "rules": ["OPNsense: {{user.name}} changed the configuration"]},
    {"name": "expired session", "integration": "opnsense",
     "event": "Dec 28 15:05:30 fw.example.com audit[123]: session expired (root @ 192.168.1.20)",
     "fields": {"event.dataset": "opnsense.audit", "message": "session expired (root @ 192.168.1.20)"}, "rules": []},
    {"name": "backend action", "integration": "opnsense",
     "event": "Dec 28 15:05:30 fw.example.com configd.py[321]: action allowed syslog.list.applications for user root",
     "fields": {"event.dataset": "opnsense.configd",
                "message": "action allowed syslog.list.applications for user root"}, "rules": []},
    {"name": "ids from inside", "integration": "opnsense", "event": suricata("ET MALWARE Test", "192.168.1.20"),
     "fields": {"rule.name": "ET MALWARE Test", "event.severity": 2}, "rules": ["IDS: {{rule.name}} from {{source.ip}}"]},
    {"name": "ids from outside", "integration": "opnsense", "event": suricata("ET DROP Test", "203.0.113.7"),
     "fields": {"source.ip": "203.0.113.7"}, "rules": []},
    {"name": "ids app detection", "integration": "opnsense", "event": suricata("OPN_Social Test", "192.168.1.20"),
     "fields": {}, "rules": []},
    {"name": "falco critical", "integration": "falco", "event": falco("Critical", proc_cmdline="sh -i"),
     "fields": {"orchestrator.namespace": "demo", "log.level": "critical", "process.command_line": "sh -i"},
     "rules": ["Falco critical: {{rule.name}} in {{orchestrator.namespace}}"]},
    {"name": "falco warning", "integration": "falco", "event": falco("Warning", fd_sip="203.0.113.9", fd_sport=443),
     "fields": {"destination.ip": "203.0.113.9", "destination.port": 443}, "rules": ["Falco warning: {{rule.name}} in {{orchestrator.namespace}}"]},
    {"name": "rbac change by a person", "integration": "kube-audit", "event": kube("patch", "clusterroles", "admin"),
     "fields": {"user.name": "admin", "event.action": "patch", "orchestrator.resource.type": "clusterroles"},
     "rules": ["K8s: {{user.name}} changed {{orchestrator.resource.type}} {{orchestrator.resource.name}}, not Flux",
               "K8s: {{user.name}} changed {{orchestrator.resource.type}} in {{orchestrator.namespace}}"]},
    {"name": "dry run of an rbac change", "integration": "kube-audit",
     "event": kube("patch", "clusterroles", "admin", uri="/api?dryRun=All&fieldManager=x"),
     "fields": {"event.action": "patch", "event.reason": "dry-run"}, "rules": []},
    {"name": "dry run as the last parameter", "integration": "kube-audit",
     "event": kube("patch", "clusterroles", "admin", uri="/api?fieldManager=x&dryRun=All"),
     "fields": {"event.reason": "dry-run"}, "rules": []},
    {"name": "rbac change that only looks like a dry run", "integration": "kube-audit",
     "event": kube("patch", "clusterroles", "admin", uri="/api?fieldManager=dryRun=All"),
     "fields": {"event.reason": None},
     "rules": ["K8s: {{user.name}} changed {{orchestrator.resource.type}} {{orchestrator.resource.name}}, not Flux",
               "K8s: {{user.name}} changed {{orchestrator.resource.type}} in {{orchestrator.namespace}}"]},
    {"name": "rbac change by flux", "integration": "kube-audit",
     "event": kube("patch", "clusterroles", "system:serviceaccount:flux-system:kustomize-controller"), "fields": {}, "rules": []},
    {"name": "kyverno and its webhook", "integration": "kube-audit",
     "event": kube("update", "validatingwebhookconfigurations", "system:serviceaccount:kyverno:kyverno-admission-controller",
                   name="kyverno-policy"), "fields": {}, "rules": []},
    {"name": "kyverno and a foreign webhook", "integration": "kube-audit",
     "event": kube("update", "validatingwebhookconfigurations", "system:serviceaccount:kyverno:kyverno-admission-controller",
                   name="other"), "fields": {},
     "rules": ["K8s: {{user.name}} changed {{orchestrator.resource.type}} {{orchestrator.resource.name}}, not Flux"]},
    {"name": "exec", "integration": "kube-audit", "event": kube("get", "pods", "admin", 101, subresource="exec"),
     "fields": {"orchestrator.resource.type": "pods/exec"},
     "rules": ["K8s: {{user.name}} opened {{orchestrator.resource.type}} in {{orchestrator.namespace}}"]},
    {"name": "denied", "integration": "kube-audit", "event": kube("list", "secrets", "system:serviceaccount:demo:x", 403),
     "fields": {"http.response.status_code": 403},
     "rules": ["K8s: {{user.name}} was denied access to {{orchestrator.resource.type}}"]},
    {"name": "isms line", "integration": "isms", "event": 'isms-opn-summary: {"schema":1}',
     "fields": {"event.dataset": "isms.summary", "event.action": "isms-opn-summary"}},
]
