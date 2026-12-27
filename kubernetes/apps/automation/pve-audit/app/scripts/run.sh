#!/bin/sh
# PVE_PLAYBOOK=audit.yml (default, read only) or apply.yml.
set -eu
umask 077
apk add --no-cache ansible-core openssh-client-default >/dev/null

# 1Password may collapse the key's newlines into spaces: rebuild the PEM.
head='-----BEGIN OPENSSH PRIVATE KEY-----'
tail='-----END OPENSSH PRIVATE KEY-----'
body=$(tr '\n' ' ' < /secrets/ssh_key)
body=${body#*"$head"}
body=${body%%"$tail"*}
{ echo "$head"; printf '%s' "$body" | tr -d ' \r' | fold -w 70; echo; echo "$tail"; } > /tmp/key

export ANSIBLE_LOCAL_TMP=/tmp/ansible
export ANSIBLE_FILTER_PLUGINS=/scripts
export ANSIBLE_PIPELINING=True
export ANSIBLE_PYTHON_INTERPRETER=auto_silent
export ANSIBLE_SSH_ARGS="-o UserKnownHostsFile=/scripts/known_hosts -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -o ConnectTimeout=20 -o ControlMaster=auto -o ControlPersist=60s"
exec ansible-playbook -i "$PVE_HOST," -u ansible --private-key /tmp/key \
  "/scripts/${PVE_PLAYBOOK:-audit.yml}"
