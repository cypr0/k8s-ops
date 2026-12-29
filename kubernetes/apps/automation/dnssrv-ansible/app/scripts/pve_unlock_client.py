#!/usr/bin/env python3
"""Brings the Proxmox host the passphrase of its encrypted storage after a reboot.

Managed by Ansible (dnssrv-ansible, pve_unlock.yml). Do not edit by hand.

    run    every 30 seconds: does OPNsense answer? Its disk is on that storage,
           so if it does, there is nothing to do. If not, ask the host.
    once   ask the host now and unlock if needed; the morning check uses it

OPNsense also carries the VPN, so the host is asked on its public address. The SSH
key may do nothing there but `status` and `unlock` (pve_unlock.py on the host).
"""
import json
import os
import socket
import subprocess
import sys
import time

DIR = os.environ.get("PVE_UNLOCK_DIR", "/etc/pve-unlock")


def answers(host):
    """One SNTP question, up to three times."""
    for _ in range(3):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(3)
            try:
                sock.connect((host, 123))
                sock.send(b"\x23" + 47 * b"\0")
                if len(sock.recv(512)) >= 48:
                    return True
            except OSError:
                time.sleep(1)
    return False


def ssh(conf, command, data=""):
    cmd = ["ssh", "-F", "/dev/null", "-T", "-i", DIR + "/id_ed25519", "-p", str(conf.get("port", 22)),
           "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
           "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=%s/known_hosts" % DIR,
           "-o", "HostKeyAlias=proxmox", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=10",
           "ansible@" + conf["host"], command]
    try:
        res = subprocess.run(cmd, input=data, capture_output=True, text=True, timeout=90, check=False)
    except subprocess.TimeoutExpired:
        return "", "timeout"
    return res.stdout.strip(), res.stderr.strip()


def once(conf):
    state, error = ssh(conf, "status")
    if state == "locked":
        with open(DIR + "/passphrase", encoding="ascii") as handle:
            state, error = ssh(conf, "unlock", handle.read().strip() + "\n")
        if state == "unlocked":
            return True, "unlocked now"
    lines = error.splitlines()
    return state in ("unlocked", "absent"), state or "no answer: " + (lines[-1] if lines else "?")


def main(mode):
    with open(DIR + "/config.json", encoding="utf-8") as handle:
        conf = json.load(handle)
    if mode == "once":
        good, text = once(conf)
        print(text)
        return 0 if good else 1
    said = None
    while True:
        text = "firewall answers" if answers(conf["firewall"]) else "firewall silent, host: " + once(conf)[1]
        if text != said:
            print(text, flush=True)
            said = text
        time.sleep(30)


if __name__ == "__main__":
    if sys.argv[1:] not in (["run"], ["once"]):
        sys.exit(__doc__)
    sys.exit(main(sys.argv[1]))
