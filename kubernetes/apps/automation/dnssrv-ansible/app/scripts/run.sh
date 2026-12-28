#!/bin/sh
# DNSSRV_PLAYBOOK=site.yml (converge) or audit.yml (read only).
# ANSIBLE_CHECK=1: report only, change nothing.
set -eu
umask 077

ROLE_REPO=https://github.com/ansible-lockdown/DEBIAN13-CIS.git
ROLE_TAG=1.1.1
ROLE_COMMIT=25135f9c128e7518d673de871745dfa1b368f15b

apk add --no-cache ansible git openssh-client-default >/dev/null

# 1Password may collapse the key's newlines into spaces: rebuild the PEM.
head='-----BEGIN OPENSSH PRIVATE KEY-----'
tail='-----END OPENSSH PRIVATE KEY-----'
body=$(tr '\n' ' ' < /secrets/ssh_key)
body=${body#*"$head"}
body=${body%%"$tail"*}
{ echo "$head"; printf '%s' "$body" | tr -d ' \r' | fold -w 70; echo; echo "$tail"; } > /tmp/key

if [ "$DNSSRV_PLAYBOOK" = site.yml ]; then
  # Pinned by tag AND commit, so a moved tag cannot slip other code in.
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$ROLE_TAG" \
    "$ROLE_REPO" /tmp/roles/DEBIAN13-CIS
  actual=$(git -C /tmp/roles/DEBIAN13-CIS rev-parse HEAD)
  if [ "$actual" != "$ROLE_COMMIT" ]; then
    echo "DEBIAN13-CIS $ROLE_TAG is $actual, expected $ROLE_COMMIT" >&2
    exit 1
  fi
fi

export ANSIBLE_ROLES_PATH=/tmp/roles
export ANSIBLE_LOCAL_TMP=/tmp/ansible
export ANSIBLE_PIPELINING=True
export ANSIBLE_PYTHON_INTERPRETER=auto_silent
export ANSIBLE_SSH_ARGS="-o UserKnownHostsFile=/scripts/known_hosts -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ControlMaster=auto -o ControlPersist=60s"

check=""
if [ "${ANSIBLE_CHECK:-0}" = 1 ]; then check="--check --diff"; fi
# shellcheck disable=SC2086
exec ansible-playbook -i "192.168.40.250," -u ansible --private-key /tmp/key \
  $check "/scripts/$DNSSRV_PLAYBOOK"
