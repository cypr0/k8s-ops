#!/bin/sh
# Pull the host's configuration over SSH as the ansible user (sudo).
set -eu
umask 077

# 1Password may collapse the key's newlines into spaces: rebuild the PEM.
head='-----BEGIN OPENSSH PRIVATE KEY-----'
tail='-----END OPENSSH PRIVATE KEY-----'
body=$(tr '\n' ' ' < /secrets/ssh_key)
body=${body#*"$head"}
body=${body%%"$tail"*}
{ echo "$head"; printf '%s' "$body" | tr -d ' \r' | fold -w 70; echo; echo "$tail"; } > /tmp/key

ssh -i /tmp/key -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=20 \
  -o UserKnownHostsFile=/scripts/known_hosts_pve -o StrictHostKeyChecking=yes \
  "ansible@${PVE_HOST}" 'sudo -n sh -s' < /scripts/pve-export.sh > /work/pve.tar.gz

# Without a running pve-cluster, /etc/pve is an empty directory: such an
# archive must not pass as a backup.
tar -tzf /work/pve.tar.gz > /tmp/list
for want in '^etc/network/interfaces$' '^etc/pve/storage\.cfg$' '^etc/pve/nodes/[^/]*/qemu-server/[0-9]*\.conf$' '^inventory/zfs-properties\.tsv$'; do
  grep -q "$want" /tmp/list || { echo "archive is incomplete: nothing matches $want" >&2; exit 1; }
done
echo "fetched $(wc -c < /work/pve.tar.gz) bytes, $(wc -l < /tmp/list) entries"
