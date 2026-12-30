"""Look up every password of a 1Password vault in the list of leaked passwords.

Only the first 5 characters of the SHA-1 hash are sent (k-anonymity, with padding).
Prints item and field names of hits, never a value. Exit status: 0 no hit, 1 at
least one leaked password, 2 the check could not be completed.
"""
import collections
import concurrent.futures
import hashlib
import json
import os
import sys
import time
import urllib.parse
import urllib.request

RANGE_URL = "https://api.pwnedpasswords.com/range/"


def get(url, headers):
    for attempt in range(4):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=20) as res:
                return res.read().decode()
        except OSError:
            if attempt == 3:
                raise
            time.sleep(2 ** attempt)


def passwords(item):
    """(field name, value) of the fields that hold a password or another short secret."""
    for field in item.get("fields", []):
        value = field.get("value") or ""
        if (field.get("type") == "CONCEALED" or field.get("purpose") == "PASSWORD") and value and "\n" not in value:
            yield field.get("label") or field["id"], value


def leaked(prefix):
    """{hash suffix: how often seen} for one hash prefix. Padding entries have count 0."""
    text = get(RANGE_URL + prefix, {"User-Agent": "password-check", "Add-Padding": "true"})
    pairs = (line.split(":") for line in text.split())
    found = {suffix: int(count) for suffix, count in pairs if int(count)}
    if not found:
        raise ValueError("empty answer for a hash range")
    return found


def main():
    host = os.environ["CONNECT_HOST"]
    with open("/secrets/token", encoding="utf-8") as fh:
        auth = {"Authorization": "Bearer " + fh.read().strip()}

    def connect(path):
        return json.loads(get(host + "/v1/vaults" + path, auth))

    query = urllib.parse.urlencode({"filter": 'name eq "%s"' % os.environ["VAULT"]})
    vault = connect("?" + query)[0]["id"]
    items = connect("/%s/items" % vault)
    places = collections.defaultdict(list)
    with concurrent.futures.ThreadPoolExecutor(6) as pool:
        for item in pool.map(lambda i: connect("/%s/items/%s" % (vault, i["id"])), items):
            for name, value in passwords(item):
                digest = hashlib.sha1(value.encode(), usedforsecurity=False).hexdigest().upper()
                places[digest].append("%s / %s" % (item["title"], name))
        if not places:
            raise ValueError("no password found in the vault")
        prefixes = sorted({d[:5] for d in places})
        ranges = dict(zip(prefixes, pool.map(leaked, prefixes)))
    hits = {d: ranges[d[:5]][d[5:]] for d in places if d[5:] in ranges[d[:5]]}
    for digest, count in hits.items():
        print("LEAKED (seen %d times): %s" % (count, "; ".join(places[digest])))
    print("%d items, %d different passwords checked, %d leaked" % (len(items), len(places), len(hits)))
    return int(bool(hits))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # the message must not carry a value
        print("check not completed: %s" % type(exc).__name__, file=sys.stderr)
        sys.exit(2)
