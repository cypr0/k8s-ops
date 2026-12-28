set quiet
set shell := ['bash', '-euo', 'pipefail', '-c']
set script-interpreter := ['bash', '-euo', 'pipefail']

[private]
default:
    just talos -l

[doc('Apply Talos config to a node, by name or IP (shows a diff and asks first)')]
[group('talos')]
apply-node node mode='auto':
    filter="$(just talos node-filter "{{ node }}")"; topf --nodes-filter "$filter" apply --mode "{{ mode }}"

[doc('Show what applying the config would change on the nodes (changes nothing)')]
[group('talos')]
diff:
    topf apply --dry-run || [ $? -eq 2 ] # 2: there are differences

[doc('Render the machine configs to clusterconfig/ (contain all keys, ignored by Git)')]
[group('talos')]
generate-config:
    umask 077; topf render --output clusterconfig

[doc('Write a new admin talosconfig, valid for a year')]
[group('talos')]
talosconfig:
    umask 077; mkdir -p clusterconfig; topf talosconfig > clusterconfig/talosconfig.new
    mv clusterconfig/talosconfig.new clusterconfig/talosconfig

# An empty or unknown filter would select all nodes or none, without an error.
[private]
node-filter node:
    host="$(node='{{ node }}' yq -e '.nodes[] | select(.host == strenv(node) or .ip == strenv(node)) | .host' topf.yaml 2>/dev/null)" \
        || { just log error "no such node in talos/topf.yaml" node "{{ node }}" >&2; exit 1; }; echo "^$host\$"

# Wipes only STATE and EPHEMERAL, so the nodes boot into maintenance mode.
[confirm("This will destroy your cluster and reset all nodes to maintenance mode — continue? [y/N]")]
[doc('Reset all nodes back to maintenance mode (DESTRUCTIVE)')]
[group('talos')]
reset:
    topf --confirm=false reset --graceful=false --reboot \
        --wipe-mode system-disk --system-labels-to-wipe STATE,EPHEMERAL

[confirm("This will reset the specified node to maintenance mode — continue? [y/N]")]
[doc('Reset a single node, by name or IP, back to maintenance mode (DESTRUCTIVE)')]
[group('talos')]
reset-node node:
    filter="$(just talos node-filter "{{ node }}")"; topf --confirm=false --nodes-filter "$filter" reset --graceful=false --reboot \
        --wipe-mode system-disk --system-labels-to-wipe STATE,EPHEMERAL

[doc('Upgrade Kubernetes, with health checks before and after')]
[group('talos')]
upgrade-k8s *args:
    ./upgrade.sh kubernetes {{ args }}

[doc('Upgrade Talos on a single node, by name or IP (asks first)')]
[group('talos')]
upgrade-node node:
    filter="$(just talos node-filter "{{ node }}")"; topf --nodes-filter "$filter" upgrade

[doc('Check cluster health and show what an upgrade would do (changes nothing)')]
[group('talos')]
upgrade-check:
    ./upgrade.sh check

[doc('Rolling upgrade of Talos, node by node with health checks')]
[group('talos')]
upgrade-talos *args:
    ./upgrade.sh talos {{ args }}

[doc('Rolling upgrade of Talos, then Kubernetes, with health checks')]
[group('talos')]
upgrade-all *args:
    ./upgrade.sh all {{ args }}
