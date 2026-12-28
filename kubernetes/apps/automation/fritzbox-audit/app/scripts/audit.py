#!/usr/bin/env python3
"""Compares the settings of the FRITZ!Box at home with DECLARED (TR-064 over TLS).

  audit.py        exit 1 on any difference
  audit.py show   only print the settings

Reads only, and only the values listed in QUERIES: no phone numbers, no Wi-Fi
names or keys. The box has a self-signed certificate, so its fingerprint is
pinned. Environment: FRITZ_HOST, FRITZ_FINGERPRINT, FRITZ_USER, FRITZ_PASSWORD.
Standard library only.
"""
import hashlib
import http.client
import os
import re
import secrets
import ssl
import sys
from xml.sax.saxutils import unescape

HOST, PORT = os.environ["FRITZ_HOST"], 49443

# name: (control URL, service, action, value)
QUERIES = {
    "model": ("deviceinfo", "DeviceInfo:1", "GetInfo", "NewModelName"),
    "version": ("deviceinfo", "DeviceInfo:1", "GetInfo", "NewSoftwareVersion"),
    "update available": ("userif", "UserInterface:1", "GetInfo", "NewUpgradeAvailable"),
    "automatic updates": ("userif", "UserInterface:1", "X_AVM-DE_GetInfo", "NewX_AVM-DE_AutoUpdateMode"),
    "login without password": ("lanconfigsecurity", "LANConfigSecurity:1", "X_AVM-DE_GetAnonymousLogin",
                               "NewX_AVM-DE_AnonymousLoginEnabled"),
    "users": ("lanconfigsecurity", "LANConfigSecurity:1", "X_AVM-DE_GetUserList", "NewX_AVM-DE_UserList"),
    "second factor": ("x_auth", "X_AVM-DE_Auth:1", "GetInfo", "NewEnabled"),
    "remote access": ("x_remote", "X_AVM-DE_RemoteAccess:1", "GetInfo", "NewEnabled"),
    "dynamic dns": ("x_remote", "X_AVM-DE_RemoteAccess:1", "GetDDNSInfo", "NewEnabled"),
    "myfritz": ("x_myfritz", "X_AVM-DE_MyFritz:1", "GetInfo", "NewEnabled"),
    "port shares": ("wanipconnection1", "WANIPConnection:1", "GetPortMappingNumberOfEntries",
                    "NewPortMappingNumberOfEntries"),
    "upnp status": ("x_upnp", "X_AVM-DE_UPnP:1", "GetInfo", "NewEnable"),
    "media server": ("x_upnp", "X_AVM-DE_UPnP:1", "GetInfo", "NewUPnPMediaServer"),
    "ftp": ("x_storage", "X_AVM-DE_Storage:1", "GetInfo", "NewFTPEnable"),
    "ftp from internet": ("x_storage", "X_AVM-DE_Storage:1", "GetInfo", "NewFTPWANEnable"),
    "smb": ("x_storage", "X_AVM-DE_Storage:1", "GetInfo", "NewSMBEnable"),
    "dhcp server": ("lanhostconfigmgm", "LANHostConfigManagement:1", "GetInfo", "NewDHCPServerEnable"),
    "dhcp first": ("lanhostconfigmgm", "LANHostConfigManagement:1", "GetInfo", "NewMinAddress"),
    "dhcp last": ("lanhostconfigmgm", "LANHostConfigManagement:1", "GetInfo", "NewMaxAddress"),
    "dhcp dns": ("lanhostconfigmgm", "LANHostConfigManagement:1", "GetInfo", "NewDNSServers"),
    "time server": ("time", "Time:1", "GetInfo", "NewNTPServer1"),
}
for n in (1, 2, 3):
    QUERIES[f"wifi {n}"] = (f"wlanconfig{n}", f"WLANConfiguration:{n}", "GetInfo", "NewEnable")
    QUERIES[f"wifi {n} security"] = (f"wlanconfig{n}", f"WLANConfiguration:{n}", "GetInfo", "NewBeaconType")

# Everything except "version", which changes with the automatic updates.
DECLARED = {
    "model": "FRITZ!Box 6591 Cable (Vodafone)",
    "update available": "0",
    "automatic updates": "all",
    "login without password": "0",
    "users": "2",  # the administrator and the user of this check
    "second factor": "1",
    "remote access": "0",
    "dynamic dns": "0",
    "myfritz": "0",
    "port shares": "0",  # IPv4; TR-064 cannot list the IPv6 ones
    "upnp status": "0",
    "media server": "0",
    "ftp": "0",
    "ftp from internet": "0",
    "smb": "0",
    "dhcp server": "1",
    "dhcp first": "192.168.40.100",
    "dhcp last": "192.168.40.200",
    "dhcp dns": "192.168.40.250",  # dnssrv
    "time server": "time.cloudflare.com",
    "wifi 1": "1",
    "wifi 1 security": "11iandWPA3",
    "wifi 2": "1",
    "wifi 2 security": "11iandWPA3",
    "wifi 3": "1",
    "wifi 3 security": "11iandWPA3",
}


def request(method, path, body, headers):
    ctx = ssl.create_default_context()
    ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE  # replaced by the pinned fingerprint
    c = http.client.HTTPSConnection(HOST, PORT, timeout=30, context=ctx)
    c.connect()
    seen = hashlib.sha256(c.sock.getpeercert(binary_form=True)).hexdigest()
    if seen != os.environ["FRITZ_FINGERPRINT"].replace(":", "").lower():
        sys.exit(f"certificate of the box has changed, new fingerprint: {seen}")
    c.request(method, path, body, headers)
    r = c.getresponse()
    return r.status, r.headers, r.read()


def md5(text):
    return hashlib.md5(text.encode(), usedforsecurity=False).hexdigest()


def authorized(method, path, body, headers):
    """HTTP digest login; the box offers nothing else."""
    status, h, data = request(method, path, body, headers)
    if status != 401:
        return status, data
    asked = dict(re.findall(r'(\w+)="?([^",]+)"?', h["WWW-Authenticate"]))
    user, cnonce = os.environ["FRITZ_USER"], secrets.token_hex(8)
    a1 = md5(f"{user}:{asked['realm']}:{os.environ['FRITZ_PASSWORD']}")
    answer = md5(f"{a1}:{asked['nonce']}:00000001:{cnonce}:auth:{md5(f'{method}:{path}')}")
    login = (f'Digest username="{user}", realm="{asked["realm"]}", nonce="{asked["nonce"]}", uri="{path}", '
             f'qop=auth, nc=00000001, cnonce="{cnonce}", response="{answer}"')
    status, h, data = request(method, path, body, {**headers, "Authorization": login})
    if status == 401:
        sys.exit("login refused")
    return status, data


def action(url, service, name):
    kind = f"urn:dslforum-org:service:{service}"
    body = ('<?xml version="1.0" encoding="utf-8"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
            's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
            f'<u:{name} xmlns:u="{kind}"/></s:Body></s:Envelope>')
    status, data = authorized("POST", f"/upnp/control/{url}", body.encode(),
                              {"Content-Type": 'text/xml; charset="utf-8"', "SOAPAction": f"{kind}#{name}"})
    text = data.decode(errors="replace")
    if status != 200:
        code = re.search(r"<errorCode>(\d+)", text)
        why = re.search(r"<errorDescription>([^<]*)", text)
        return {"error": f"{code[1] if code else status} {why[1] if why else ''}".strip()}
    return {k: unescape(v) for k, v in re.findall(r"<(New[^>/ ]+)>([^<]*)</", text)}


def settings():
    answers, out = {}, {}
    for name, (url, service, act, field) in QUERIES.items():
        key = (url, act)
        if key not in answers:
            answers[key] = action(url, service, act)
        a = answers[key]
        out[name] = f"error {a['error']}" if "error" in a else a.get(field, "missing")
    # The list holds account names: only count them.
    out["users"] = str(out["users"].count("<Username"))
    return out


def main():
    now = settings()
    if sys.argv[1:] == ["show"]:
        print("\n".join(f"{k}: {v}" for k, v in now.items()))
        return
    different = [k for k, v in DECLARED.items() if now.get(k) != v]
    for k in different:
        print(f"{k}: {now.get(k)}, declared: {DECLARED[k]}")
    if different:
        sys.exit(f"{len(different)} of {len(DECLARED)} settings differ")
    print(f"the FRITZ!Box matches its declared state ({len(DECLARED)} settings), version {now['version']}")


if __name__ == "__main__":
    main()
