"""Ansible filters that compare the Proxmox host with pve_state.yml.

Each returns a list of findings in plain words; an empty list means no drift.
Pure functions without I/O.
"""
import difflib
import ipaddress
import json
import re


def first_host(network):
    return str(next(ipaddress.ip_network(network, strict=False).hosts()))


def _lines(text, ignore=None):
    out = []
    for line in text.splitlines():
        line = " ".join(line.split())
        if not line or line.startswith("#") or (ignore and re.search(ignore, line)):
            continue
        # storage.cfg: PVE writes this list in another order every time.
        if line.startswith("content "):
            line = "content " + ",".join(sorted(line[8:].split(",")))
        out.append(line)
    return out


def file_drift(actual, declared, path, ignore=None):
    if actual is None:
        return [f"{path}: file is missing"]
    words = {"- ": "missing", "+ ": "not declared"}
    diff = difflib.ndiff(_lines(declared, ignore), _lines(actual, ignore))
    return [f"{path}: {words[d[:2]]}: {d[2:]}" for d in diff if d[:2] in words]


def _vm_config(text):
    """Current settings only: snapshots and pending changes follow in [sections]."""
    config = {}
    for line in text.splitlines():
        if line.startswith("["):
            break
        if ":" in line and not line.startswith("#"):
            key, value = line.split(":", 1)
            config[key.strip()] = value.strip()
    return config


def _parts(value):
    return sorted(re.split(r"[,;]", str(value)))


def vm_declared(vms, defaults, roles):
    result = {}
    for vmid, vm in vms.items():
        merged = {**defaults, **roles.get(vm.get("role"), {}), **vm["config"]}
        result[str(vmid)] = {k: str(v).replace("{id}", str(vmid)) for k, v in merged.items()}
    return result


def vm_drift(actual, declared, ignore):
    """actual: {vmid: config file text}, declared: from vm_declared."""
    found = [f"VM {i}: declared, but not on the host" for i in sorted(declared.keys() - actual.keys())]
    found += [f"VM {i}: on the host, but not declared" for i in sorted(actual.keys() - declared.keys())]
    for vmid in sorted(actual.keys() & declared.keys()):
        have, want = _vm_config(actual[vmid]), declared[vmid]
        for key in sorted(want):
            if key not in have:
                found.append(f"VM {vmid}: {key} is not set, declared {want[key]}")
            elif _parts(have[key]) != _parts(want[key]):
                found.append(f"VM {vmid}: {key} is {have[key]}, declared {want[key]}")
        # Name only: an undeclared value could be a password hash.
        found += [f"VM {vmid}: {key} is set, but not declared" for key in sorted(have.keys() - want.keys() - set(ignore))]
    return found


def vm_changes(actual, declared, keys):
    """[[vmid, key, value]] for the settings apply.yml is allowed to make."""
    changes = []
    for vmid in sorted(actual.keys() & declared.keys()):
        have = _vm_config(actual[vmid])
        for key in keys:
            want = declared[vmid].get(key)
            if want is not None and _parts(have.get(key, "")) != _parts(want):
                changes.append([vmid, key, want])
    return changes


def zfs_drift(listing, properties, declared):
    """listing: `zfs list -H -t filesystem -o name`, properties: name, property, value."""
    have = {name: {} for name in listing.split()}
    for line in properties.splitlines():
        name, prop, value = line.split("\t")
        have.setdefault(name, {})[prop] = value
    found = [f"ZFS {n}: declared, but not on the host" for n in sorted(declared.keys() - have.keys())]
    found += [f"ZFS {n}: on the host, but not declared" for n in sorted(have.keys() - declared.keys())]
    for name in sorted(have.keys() & declared.keys()):
        want = {k: str(v) for k, v in declared[name].items()}
        for prop in sorted(want.keys() | have[name].keys()):
            a, b = have[name].get(prop), want.get(prop)
            if a != b:
                found.append(f"ZFS {name}: {prop} is {a or 'not set'}, declared {b or 'not set'}")
    return found


def access_drift(user_cfg, users, tokens, group_members, acl):
    have = {"user": set(), "token": set(), "acl": set()}
    members = {}
    for line in user_cfg.splitlines():
        f = line.split(":")
        if f[0] in ("user", "token"):
            have[f[0]].add(f[1])
        elif f[0] == "group":
            members[f[1]] = {m for m in f[2].split(",") if m}
        elif f[0] == "acl":
            for who in f[3].split(","):
                for role in f[4].split(","):
                    have["acl"].add(f"{who} has {role} on {f[2]} (propagate {f[1]})")
    want = {
        "user": set(users),
        "token": set(tokens),
        "acl": {f"{a['who']} has {a['role']} on {a['path']} (propagate {a['propagate']})" for a in acl},
    }
    found = []
    for kind in ("user", "token", "acl"):
        found += [f"PVE {kind}: not declared: {x}" for x in sorted(have[kind] - want[kind])]
        found += [f"PVE {kind}: missing: {x}" for x in sorted(want[kind] - have[kind])]
    for group, wanted in group_members.items():
        if members.get(group, set()) != set(wanted):
            found.append(f"PVE group {group}: members are {sorted(members.get(group, set()))}, declared {sorted(wanted)}")
    return found


def cis_drift(report, accepted):
    failed = [line for line in report.splitlines() if re.match(r"\S+ FAIL\b", line)]
    if not re.search(r"^\S+ PASS\b", report, re.M):
        return ["CIS: the check script reported nothing"]
    return [f"CIS {line[:200]}" for line in failed if line.split()[0] not in accepted]


def disk_findings(reports, max_wear):
    """reports: list of `smartctl -j -a` outputs."""
    found = []
    for text in reports:
        data = json.loads(text)
        name = data.get("device", {}).get("name", "unknown disk")
        log = data.get("nvme_smart_health_information_log")
        if not data.get("smart_status", {}).get("passed", False):
            found.append(f"Disk {name}: SMART status is not PASSED")
        if log is None:
            found.append(f"Disk {name}: no NVMe health log")
            continue
        if log["critical_warning"]:
            found.append(f"Disk {name}: critical warning {log['critical_warning']}")
        if log["media_errors"]:
            found.append(f"Disk {name}: {log['media_errors']} media errors")
        if log["percentage_used"] >= max_wear:
            found.append(f"Disk {name}: {log['percentage_used']}% worn (limit {max_wear}%)")
    return found


def mask(findings, secrets):
    """Job logs go to Loki: replace addresses and the domain with their label."""
    out = []
    for text in findings:
        for label, value in secrets.items():
            if value:
                text = text.replace(value, f"<{label}>")
        out.append(text)
    return out


class FilterModule:
    def filters(self):
        return {
            "pve_first_host": first_host,
            "pve_file_drift": file_drift,
            "pve_vm_declared": vm_declared,
            "pve_vm_drift": vm_drift,
            "pve_vm_changes": vm_changes,
            "pve_zfs_drift": zfs_drift,
            "pve_access_drift": access_drift,
            "pve_cis_drift": cis_drift,
            "pve_disk_findings": disk_findings,
            "pve_mask": mask,
        }
