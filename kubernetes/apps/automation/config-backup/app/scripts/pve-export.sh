#!/bin/sh
# Runs on the Proxmox host as root, piped in over SSH by fetch-pve.sh. Writes
# one tar.gz to stdout and leaves nothing behind. Read only.
#
# In a function, so that the shell has read all of it before anything runs:
# the script arrives on stdin, which a command could otherwise swallow.
set -eu

main() {
  tmp=$(mktemp -d /run/pve-export.XXXXXX)
  trap 'rm -rf "$tmp"' EXIT
  mkdir "$tmp/inventory"
  cd "$tmp/inventory"

  # What the files in /etc do not say: needed to rebuild disks and datasets,
  # and to compare the host with the declared state.
  pveversion -v > pveversion.txt
  dpkg-query -W -f '${Package}\t${Version}\t${db:Status-Abbrev}\n' > packages.tsv
  apt-mark showmanual > packages-manual.txt
  lsblk -J -o NAME,TYPE,SIZE,FSTYPE,UUID,PARTTYPE,PARTUUID,MODEL,MOUNTPOINTS > lsblk.json
  zpool status -P > zpool-status.txt
  zpool get -Hp -o name,property,value,source all > zpool-properties.tsv
  zfs list -Hp -t filesystem,volume -o name,type,used,refer,volsize,mountpoint > zfs-list.tsv
  # Properties set by hand only; the rest are defaults.
  zfs get -Hp -s local,received -t filesystem,volume -o name,property,value all > zfs-properties.tsv
  ip -j address > ip-address.json
  ip -j route show table all > ip-route.json
  iptables-save > iptables.txt
  ip6tables-save > ip6tables.txt
  efibootmgr -v > efibootmgr.txt 2>&1 || true

  # /etc includes /etc/pve (VMs, storage, users, keys) while pve-cluster runs.
  # Exit code 1 means a file changed while being read, which is fine here.
  rc=0
  tar -czf - --warning=no-file-changed --warning=no-file-ignored \
    -C "$tmp" inventory -C / etc usr/local var/spool/cron || rc=$?
  [ "$rc" -le 1 ]
}

main
