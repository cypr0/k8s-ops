# Talos patches

[topf](https://postfinance.github.io/topf/) builds the machine config of each node
from `../topf.yaml` (nodes, versions, installer schematic) and the patches here.
Patches are [strategic merge patches](https://docs.siderolabs.com/talos/latest/configure-your-talos-cluster/system-configuration/patching),
applied in this order and alphabetically within a directory; later ones win:

- `all/`: every node
- `control-plane/` or `worker/`: nodes with that role
- `node/<hostname>/`: that one node

`*.yaml.tpl` files are Go templates, filled per node (`.Node.Host`, `.Node.IP`,
`.Node.Data.*`, `.Data.*` from `topf.yaml`). `*.sops.yaml` files are decrypted on
the fly; a file cannot be both. Lists are appended, not replaced: to replace one,
delete it in an earlier patch (`30-etcd-encryption-reset.yaml`).

`just talos diff` compares the result with the running nodes and changes nothing.
