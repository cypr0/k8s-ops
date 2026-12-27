set quiet
set shell := ['bash', '-euo', 'pipefail', '-c']
set script-interpreter := ['bash', '-euo', 'pipefail']

[private]
default:
    just talos -l

[doc('Apply Talos config to a node')]
[group('talos')]
apply-node ip mode='auto':
    talhelper gencommand apply --node "{{ ip }}" --extra-flags "--mode={{ mode }}" | bash

[doc('Generate Talos configuration')]
[group('talos')]
generate-config:
    talhelper genconfig

[confirm("This will destroy your cluster and reset all nodes to maintenance mode — continue? [y/N]")]
[doc('Reset all nodes back to maintenance mode (DESTRUCTIVE)')]
[group('talos')]
reset:
    talhelper gencommand reset \
        --extra-flags="--reboot --system-labels-to-wipe STATE --system-labels-to-wipe EPHEMERAL --graceful=false --wait=false" | bash

[confirm("This will reset the specified node to maintenance mode — continue? [y/N]")]
[doc('Reset a single node back to maintenance mode (DESTRUCTIVE)')]
[group('talos')]
reset-node ip:
    talhelper gencommand reset --node "{{ ip }}" \
        --extra-flags="--reboot --system-labels-to-wipe STATE --system-labels-to-wipe EPHEMERAL --graceful=false --wait=false" | bash

[doc('Upgrade Kubernetes, with health checks before and after')]
[group('talos')]
upgrade-k8s *args:
    ./upgrade.sh kubernetes {{ args }}

[doc('Upgrade Talos on a single node')]
[group('talos')]
upgrade-node ip:
    talhelper gencommand upgrade --node "{{ ip }}" --extra-flags "--timeout=10m" | bash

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
