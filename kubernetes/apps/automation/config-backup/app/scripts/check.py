"""Refuse to back up a config that is broken or older than the firewall's.

OPNsense only pushes when its config changed, so an old commit alone proves
nothing: a dead push looks the same as a quiet week. The firewall's own "last
config change" settles it. Prints no config content.
"""
import base64
import json
import os
import sys
import time
import urllib.request
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta, timezone

# Pushes run once a night, so a change may be unpushed for about a day.
GRACE = 26 * 3600
OFFSETS = {"CET": 1, "CEST": 2, "UTC": 0}


def parse_change(text):
    """'Mon Dec 21 18:18:00 CET 2026' -> epoch"""
    _, month, day, clock, zone, year = text.split()
    tz = timezone(timedelta(hours=OFFSETS[zone]))
    return datetime.strptime(f"{month} {day} {clock} {year}", "%b %d %H:%M:%S %Y").replace(tzinfo=tz).timestamp()


def verdict(changed, committed, now):
    """None if the commit is current enough, else the reason."""
    if committed + 60 >= changed or now - changed < GRACE:
        return None
    return (
        f"the firewall's config changed {(now - changed) / 3600:.0f}h ago, but the last commit is "
        f"{(changed - committed) / 3600:.0f}h older than that: the push from OPNsense has stopped"
    )


def secret(name):
    with open(f"/secrets/{name}", encoding="utf-8") as fh:
        return fh.read().strip()


def main():
    root = ET.parse("/work/config.xml").getroot()
    missing = [t for t in ("system", "interfaces") if root.find(t) is None]
    if root.tag != "opnsense" or missing:
        sys.exit(f"not a complete OPNsense config (root {root.tag}, missing {missing})")

    auth = base64.b64encode(f"{secret('OPNSENSE_KEY')}:{secret('OPNSENSE_SECRET')}".encode()).decode()
    request = urllib.request.Request(
        f"{os.environ['OPNSENSE_URL']}/api/diagnostics/system/system_time", headers={"Authorization": f"Basic {auth}"}
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        changed = parse_change(json.load(response)["config"])
    with open("/work/commit_time", encoding="ascii") as fh:
        committed = int(fh.read())

    problem = verdict(changed, committed, time.time())
    if problem:
        sys.exit(problem)
    print("config is complete and current")


if __name__ == "__main__":
    main()
