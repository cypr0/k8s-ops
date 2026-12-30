#!/usr/bin/env python3
"""Loads content.py into Wazuh's space "custom" (indexer, content manager API).

The space "draft" is rebuilt from scratch, promoted to "test", checked there with
the log lines in samples.py, and only then promoted to "custom", where it takes
effect through one detector per integration. A failed sample leaves "custom" as it was. The policy's description
carries a hash of the content, so a run without a change does nothing.

Nobody else edits "draft": changes made in the dashboard are lost here.
Reads /secrets/INDEXER_PASSWORD. Environment, all optional: INDEXER, INDEXER_CA, STOP_AT_TEST=1.
"""
import base64
import hashlib
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import content  # noqa: E402
import samples  # noqa: E402

INDEXER = os.environ.get("INDEXER", "https://indexer:9200")
TLS = ssl.create_default_context(cafile=os.environ.get("INDEXER_CA", "/certs/ca.crt"))
with open("/secrets/INDEXER_PASSWORD", encoding="utf-8") as fh:
    AUTH = "Basic " + base64.b64encode(f"admin:{fh.read()}".encode()).decode()
API = "/_plugins/_content_manager"
SAP = "/_plugins/_security_analytics"
AUTHOR = "k8s-ops"


def call(method, path, body=None):
    req = urllib.request.Request(INDEXER + path, method=method, data=None if body is None else json.dumps(body).encode())
    req.add_header("Authorization", AUTH)
    req.add_header("Content-Type", "application/json")
    for attempt in range(5):
        try:
            with urllib.request.urlopen(req, timeout=120, context=TLS) as r:
                return json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            text = e.read().decode(errors="replace")
            # 429: the logtest pool is busy.
            if e.code == 429 and attempt < 4:
                time.sleep(3)
                continue
            sys.exit(f"{method} {path}: HTTP {e.code}: {text[:1500]}")


def fingerprint():
    data = json.dumps([content.DECODERS, content.RULES], sort_keys=True)
    return "k8s-ops " + hashlib.sha256(data.encode()).hexdigest()[:16]


def loaded(space):
    r = call("POST", "/wazuh-threatintel-policies-a/_search", {"query": {"term": {"space.name": space}}})
    hits = r["hits"]["hits"]
    return hits[0]["_source"]["document"]["metadata"].get("description") if hits else None


def build_draft(mark):
    call("DELETE", f"{API}/space/draft")
    ids = {}
    for title, spec in content.DECODERS.items():
        ids[title] = call("POST", f"{API}/integrations", {"resource": {
            "metadata": {"title": title, "author": AUTHOR, "description": spec["description"]},
            "category": spec["category"], "enabled": True}})["message"]
    root = None
    for title, spec in content.DECODERS.items():
        for d in spec["decoders"]:
            meta = {"title": d["name"].split("/")[1], "author": AUTHOR, "description": spec["description"]}
            new = call("POST", f"{API}/decoders", {"integration": ids[title],
                                                   "resource": {"enabled": True, "metadata": meta, **d}})["message"]
            if d["name"] == content.ROOT:
                root = new
                policy(mark, root)
    for title, rules in content.RULES.items():
        for r in rules:
            call("POST", f"{API}/rules", {"integration": ids[title], "resource": {**r, "logsource": {"product": title}}})
    policy(mark, root)
    print(f"draft: {len(ids)} integrations, {sum(map(len, content.RULES.values()))} rules")


def policy(mark, root):
    call("PUT", f"{API}/policy/draft", {"resource": {
        "enabled": True, "index_unclassified_events": False, "index_discarded_events": False, "root_decoder": root,
        "enrichments": ["connection", "url_domain", "geo"],
        "metadata": {"title": "Custom space", "author": AUTHOR, "description": mark, "documentation": "docs/apps/wazuh.md",
                     "references": []}}})


def promote(source):
    diff = call("GET", f"{API}/promote?space={source}")["changes"]
    call("POST", f"{API}/promote", {"space": source, "changes": diff})
    print(f"promoted from {source}: " + ", ".join(f"{len(v)} {k}" for k, v in diff.items() if v))


def check():
    """Every sample must give the expected fields and exactly the expected rules."""
    found = call("POST", "/wazuh-threatintel-integrations-a/_search",
                 {"size": 100, "query": {"term": {"space.name": "test"}}})["hits"]["hits"]
    ids = {h["_source"]["document"]["metadata"]["title"]: h["_source"]["document"]["id"] for h in found}
    bad = 0
    for s in samples.SAMPLES:
        r = call("POST", f"{API}/logtest", {"space": "test", "integration": ids[s["integration"]], "queue": 49,
                                            "location": "sample", "event": s["event"], "trace_level": "NONE"})["message"]
        event = r.get("normalization", {}).get("output", {})
        event = json.loads(event) if isinstance(event, str) else event
        if "ioc" in s:
            event.setdefault("wazuh", {})["threat"] = {"enrichments": [{"indicator": {"type": s["ioc"]}}]}
            r["detection"] = call("POST", f"{API}/logtest/detection", {
                "space": "test", "integration": ids[s["integration"]], "input": event})["message"]
        problems = []
        for path, want in s["fields"].items():
            got = event
            for key in path.split("."):
                got = got.get(key) if isinstance(got, dict) else None
            if got != want:
                problems.append(f"{path} is {got!r}, expected {want!r}")
        titles = sorted(m["rule"]["title"] for m in (r.get("detection") or {}).get("matches", []))
        if "rules" in s and titles != sorted(s["rules"]):
            problems.append(f"rules {titles}, expected {sorted(s['rules'])}")
        if problems:
            bad += 1
            print(f"FAILED {s['name']}: " + "; ".join(problems))
            if os.environ.get("VERBOSE"):
                print(json.dumps(r)[:3000])
        else:
            print(f"ok     {s['name']}")
    return bad


def own_detectors():
    found = call("POST", f"{SAP}/detectors/_search", {"size": 200, "query": {"match_all": {}}})["hits"]["hits"]
    return {h["_source"]["name"]: h for h in found if h["_source"]["name"] in content.RULES}


def pause():
    """A promotion is refused if it would leave an enabled detector without rules."""
    for h in own_detectors().values():
        keep = ("type", "name", "detector_type", "threat_intel_enabled", "schedule", "inputs", "triggers")
        call("PUT", f"{SAP}/detectors/{h['_id']}", {**{k: h["_source"][k] for k in keep}, "enabled": False})


def detectors():
    """A rule only runs if a detector of its integration lists it. Rule IDs are
    new after every load, so the lists are compared on every run."""
    found = call("POST", "/wazuh-threatintel-integrations-a/_search",
                 {"size": 100, "query": {"term": {"space.name": "custom"}}})["hits"]["hits"]
    rules = {h["_source"]["document"]["metadata"]["title"]: h["_source"]["document"].get("rules", []) for h in found}
    present = own_detectors()
    for title in content.RULES:
        ids = sorted(rules.get(title, []))
        if len(ids) != len(content.RULES[title]):
            sys.exit(f"{title}: {len(ids)} rules in custom, expected {len(content.RULES[title])}")
        old = present.get(title)
        if old and old["_source"]["enabled"] and sorted(r["id"] for r in old["_source"]["inputs"][0]["detector_input"]["custom_rules"]) == ids:
            print(f"detector {title}: unchanged")
            continue
        body = {"type": "detector", "name": title, "detector_type": title, "enabled": True, "threat_intel_enabled": False,
                "schedule": {"period": {"interval": 1, "unit": "MINUTES"}}, "triggers": [],
                "inputs": [{"detector_input": {
                    "description": "Own rules, kubernetes/apps/security/wazuh/config/ruleset",
                    "indices": ["wazuh-events-v5-" + content.DECODERS[title]["category"]],
                    "custom_rules": [{"id": i} for i in ids], "pre_packaged_rules": []}}]}
        if old:
            call("PUT", f"{SAP}/detectors/{old['_id']}", body)
        else:
            call("POST", f"{SAP}/detectors", body)
        print(f"detector {title}: {len(ids)} rules")


def main():
    mark = fingerprint()
    if loaded("custom") == mark and not os.environ.get("STOP_AT_TEST"):
        print(f"custom is up to date ({mark})")
        detectors()
        return
    build_draft(mark)
    promote("draft")
    bad = check()
    if bad:
        sys.exit(f"{bad} samples failed, custom stays as it is")
    if os.environ.get("STOP_AT_TEST"):
        return
    pause()
    try:
        promote("test")
        print(f"custom loaded ({mark})")
    finally:
        detectors()


if __name__ == "__main__":
    main()
