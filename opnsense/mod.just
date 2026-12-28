set quiet
set shell := ['bash', '-euo', 'pipefail', '-c']
set script-interpreter := ['bash', '-euo', 'pipefail']

ansible_version := "2.22.1"
host := env('OPNSENSE_HOST', '192.168.10.1')
user := env('OPNSENSE_USER', '')
tooling := env('ISMS_TOOLING_DIR', env('HOME') / 'Documents/Repositories/isms/tooling')
cronjob := source_directory() / '../kubernetes/apps/security/isms-collector/v2/cronjob.yaml'

[private]
default:
    just opnsense -l

[doc('Install the ISMS summary script on the firewall, at the version the collector uses (add --check to only compare)')]
[group('opnsense')]
[script]
isms *args:
    commit="$(yq '.. | select(anchor == "tooling")' "{{ cronjob }}")"
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "no tooling commit found in the collector CronJob" >&2; exit 1; }
    git -C "{{ tooling }}" cat-file -e "$commit^{commit}" 2>/dev/null || git -C "{{ tooling }}" fetch --quiet origin
    src="$(mktemp -d)"; trap 'rm -rf "$src"' EXIT
    git -C "{{ tooling }}" archive "$commit" hosts/opnsense | tar -x -C "$src"
    echo "isms/tooling ${commit:0:8} -> {{ host }}"
    echo "sudo password: authentik password and TOTP code, as password;123456"
    # The SSH key comes from the 1Password agent.
    ANSIBLE_NOCOWS=1 uvx --python 3.13 --from "ansible-core=={{ ansible_version }}" ansible-playbook \
        --inventory "{{ host }}," {{ if user != "" { "--user " + quote(user) } else { "" } }} --ask-become-pass --diff \
        --extra-vars "src=$src/hosts/opnsense" {{ args }} "{{ source_directory() }}/isms.yml"
