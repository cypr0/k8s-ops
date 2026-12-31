#!/bin/bash
set -euo pipefail
umask 077
# Five fields would mean a changed format, no agent an empty volume.
agents="$(awk 'NF == 4 && $1 ~ /^[0-9]+$/ && $2 !~ /^[!#]/' /manager/client.keys | wc -l)"
[ "$agents" -gt 0 ] || { echo "client.keys lists no agent" >&2; exit 1; }
mkdir /work/wazuh
cp /manager/client.keys /work/wazuh/client.keys
cp /ca/tls.crt /work/wazuh/ca.crt
cp /ca/tls.key /work/wazuh/ca.key
[ -s /work/wazuh/ca.key ] || { echo "no CA key" >&2; exit 1; }
tar -C /work -czf /work/wazuh.tar.gz wazuh
rm -r /work/wazuh
echo "collected the keys of ${agents} agents and the CA"
