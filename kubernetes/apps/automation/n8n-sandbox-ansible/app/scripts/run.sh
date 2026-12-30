#!/bin/sh
# Runs the n8n sandbox VM playbooks (site.yml) against VM 300 over SSH.
# No Flux postBuild substitution on this Kustomization, so plain ${VAR} is
# safe here and in the playbooks (sandbox.yml's compose file needs it).
set -eu

ROLE_REPO=https://github.com/ansible-lockdown/DEBIAN13-CIS.git
ROLE_TAG=1.1.1
ROLE_COMMIT=25135f9c128e7518d673de871745dfa1b368f15b
HOST=192.168.50.10

apk add --no-cache ansible openssh-client git >/dev/null
echo "$(ansible --version | head -1)"

work=/tmp/work
mkdir -p "$work/roles" "$work/ssh" "$work/local-tmp"
chmod 700 "$work/ssh"

# CIS role, pinned by tag AND verified against the commit, so a moved tag
# cannot slip other code in.
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$ROLE_TAG" \
  "$ROLE_REPO" "$work/roles/DEBIAN13-CIS"
actual=$(git -C "$work/roles/DEBIAN13-CIS" rev-parse HEAD)
if [ "$actual" != "$ROLE_COMMIT" ]; then
  echo "DEBIAN13-CIS $ROLE_TAG is $actual, expected $ROLE_COMMIT - refusing to run" >&2
  exit 1
fi
echo "DEBIAN13-CIS $ROLE_TAG @ $actual"

# 1Password may collapse the key's newlines into spaces.
python3 /scripts/fix_key.py /secrets/ssh_key "$work/ssh/id_ed25519"
chmod 600 "$work/ssh/id_ed25519"
cp /scripts/known_hosts "$work/ssh/known_hosts"

cat > "$work/inventory.ini" <<EOF
[n8n_sandbox]
n8n-sandbox ansible_host=$HOST ansible_user=ansible ansible_ssh_private_key_file=$work/ssh/id_ed25519
EOF

export ANSIBLE_ROLES_PATH="$work/roles"
export ANSIBLE_LOCAL_TMP="$work/local-tmp"
export ANSIBLE_HOST_KEY_CHECKING=True
export ANSIBLE_SSH_ARGS="-o UserKnownHostsFile=$work/ssh/known_hosts -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -o ConnectTimeout=30 -o ControlMaster=auto -o ControlPersist=60s"
export ANSIBLE_PIPELINING=True
export ANSIBLE_PYTHON_INTERPRETER=auto_silent

# Playbooks read their secrets from /secrets (see cronjob.yaml).
# The domain comes from cluster-secrets (cronjob.yaml), not from this public repo.
CLUSTER_DOMAIN=$(cat /secrets/cluster_domain)
export N8N_SANDBOX_AGENT_NAME="n8n-sandbox.${CLUSTER_DOMAIN:?}"

# ANSIBLE_CHECK=1: report only (check mode + diff), change nothing.
check=""
if [ "${ANSIBLE_CHECK:-0}" = "1" ]; then
  check="--check --diff"
  echo "DRY RUN: nothing will be changed"
fi

# $check is unquoted on purpose: two words, or none.
# shellcheck disable=SC2086
exec ansible-playbook -i "$work/inventory.ini" $check /scripts/site.yml
