#!/usr/bin/env bash
# Rolling upgrade of Talos and Kubernetes to the versions in talenv.yaml, with
# a health check before the start and after every node. Stops at the first
# problem. Nodes already on the target version are skipped, so running it again
# resumes. Called by `just talos upgrade…`, see docs/talos-upgrade.md.
#
#   upgrade.sh check       health and plan, changes nothing
#   upgrade.sh talos       Talos, node by node
#   upgrade.sh kubernetes  Kubernetes (control plane and kubelets)
#   upgrade.sh all         both
#
# Options: --yes (no question), --skip-backup-check, --skip-snapshot
set -euo pipefail
cd "$(dirname "$0")"
# The admin login, not OIDC: authentik itself moves between nodes here. mise
# derives KUBECONFIG from ADMIN_KUBECONFIG.
export ADMIN_KUBECONFIG=${ADMIN_KUBECONFIG:-$(cd .. && pwd)/kubeconfig}
export KUBECONFIG=$ADMIN_KUBECONFIG

NODE_TIMEOUT=${NODE_TIMEOUT:-900}   # seconds for a node and its workloads to recover
MOVE_TIMEOUT=${MOVE_TIMEOUT:-300}   # seconds for guarded pods to leave a node
DRAIN_TIMEOUT=${DRAIN_TIMEOUT:-600} # seconds for all other pods to leave it
STABLE_CHECKS=${STABLE_CHECKS:-3}   # healthy checks in a row before going on
POLL=${POLL:-10}
BACKUP_MAX_HOURS=${BACKUP_MAX_HOURS:-26}

log() { printf '%s  %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { printf '\n%s  STOPPED: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }
k() { kubectl --request-timeout=20s "$@"; }
t() { local ip=$1; shift; talosctl --endpoints "$ip" --nodes "$ip" "$@"; }

mode=${1:-check}; [ $# -eq 0 ] || shift
yes=0 backup_check=1 snapshot=1
for arg in "$@"; do
  case $arg in
    --yes) yes=1 ;;
    --skip-backup-check) backup_check=0 ;;
    --skip-snapshot) snapshot=0 ;;
    *) die "unknown option $arg" ;;
  esac
done
case $mode in check|talos|kubernetes|all) ;; *) die "unknown command $mode" ;; esac

talos_target=$(yq -r '.talosVersion' talenv.yaml)
kube_target=$(yq -r '.kubernetesVersion' talenv.yaml)
nodes=$(yq -r '.nodes[] | .hostname + " " + .ipAddress + " " + (.controlPlane // false | tostring)' talconfig.yaml)
control_ips=$(echo "$nodes" | awk '$3 == "true" {print $2}')
first_cp=$(echo "$control_ips" | head -1)

ip_of() { echo "$nodes" | awk -v n="$1" '$1 == n {print $2}'; }
name_of() { echo "$nodes" | awk -v i="$1" '$2 == i {print $1}'; }
is_control() { echo "$nodes" | awk -v i="$1" '$2 == i {print $3}' | grep -q true; }
talos_version() { t "$1" version --short 2>/dev/null | awk '/Server:/ {s = 1} s && $1 == "Tag:" {print $2; exit}'; }
kubelet_version() { k get node "$1" -o jsonpath='{.status.nodeInfo.kubeletVersion}'; }
api_versions() {
  k -n kube-system get pods -l 'k8s-app in (kube-apiserver, kube-controller-manager, kube-scheduler)' -o json |
    jq -r '.items[].spec.containers[0].image | sub(".*:"; "")' | sort -u
}

# --- versions ---------------------------------------------------------------

# Same version or newer, at most one minor version ahead: upstream supports
# nothing else.
check_step() { # what current target
  local c=${2#v} g=${3#v} cM cm cp gM gm gp
  [[ $c =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $g =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$1: cannot compare '$2' with '$3'"
  IFS=. read -r cM cm cp <<<"$c"; IFS=. read -r gM gm gp <<<"$g"
  [ "$cM" = "$gM" ] || die "$1: $2 -> $3 changes the major version, do that by hand"
  if [ "$gm" -lt "$cm" ] || { [ "$gm" = "$cm" ] && [ "$gp" -lt "$cp" ]; }; then die "$1: $3 is older than the running $2"; fi
  [ $((gm - cm)) -le 1 ] || die "$1: $2 -> $3 skips a minor version, go through $cM.$((cm + 1)) first"
}

# --- health -----------------------------------------------------------------

# Pods that are not fine, without the replica-specific part of the name.
# Compared with the state before the start: what was broken then is not blamed
# on the upgrade.
bad_pods() {
  k get pods -A -o json | jq -r '
    .items[]
    | select(.metadata.deletionTimestamp == null)
    | select((.metadata.ownerReferences // [] | map(.kind) | index("Job")) == null)
    | select(.status.phase != "Succeeded")
    # A reboot leaves failed pods behind that their owner has already replaced.
    | select((.status.phase == "Failed" and .metadata.ownerReferences != null) | not)
    | select(.status.phase != "Running" or any(.status.containerStatuses[]?; .ready | not))
    | .metadata.namespace + "/" + (.metadata.labels["app.kubernetes.io/name"] // .metadata.ownerReferences[0].name // .metadata.name)' | sort -u
}

# Prints every problem; no output means healthy.
problems() {
  local out want have
  if ! out=$(k get --raw /readyz 2>&1) || [ "$out" != ok ]; then echo "the Kubernetes API is not ready"; return 0; fi

  want=$(echo "$nodes" | awk '{print $1}' | sort)
  have=$(k get nodes -o json | jq -r '.items[] | select(any(.status.conditions[]; .type == "Ready" and .status == "True")) | select(.spec.unschedulable != true) | .metadata.name' | sort) || { echo "cannot list the nodes"; return 0; }
  comm -23 <(echo "$want") <(echo "$have") | sed 's/^/node not ready or cordoned: /'

  local status
  if status=$(talosctl --endpoints "$first_cp" --nodes "$(echo "$control_ips" | paste -sd, -)" etcd status 2>&1); then
    # NODE MEMBER DB SIZE IN USE LEADER ...: the leader ID must be the same everywhere.
    echo "$status" | awk -v n="$(echo "$control_ips" | wc -l)" '
      $1 ~ /^[0-9]+\./ { rows++; ids = 0
        for (i = 2; i <= NF; i++) if ($i ~ /^[0-9a-f]{16}$/ && ++ids == 2) leader[$i]
        if ($0 ~ / true /) print "etcd: a member is still a learner" }
      END { c = 0; for (l in leader) c++
        if (rows != n + 0) print "etcd: " rows + 0 " of " n + 0 " members answer"
        else if (c != 1) print "etcd: the members do not agree on one leader" }'
  else
    echo "etcd: status is not available"
  fi
  out=$(talosctl --endpoints "$first_cp" --nodes "$first_cp" etcd alarm list 2>/dev/null | awk 'NR > 1 && NF') || out="alarm list is not available"
  [ -z "$out" ] || echo "etcd alarm: $out"

  k get daemonsets -A -o json | jq -r '.items[] | select(.status.desiredNumberScheduled != (.status.numberReady // 0)) | "daemonset \(.metadata.namespace)/\(.metadata.name): \(.status.numberReady // 0) of \(.status.desiredNumberScheduled) ready"'
  k get clusters.postgresql.cnpg.io -A -o json | jq -r '.items[] | select(.spec.instances != (.status.readyInstances // 0)) | "postgres \(.metadata.namespace)/\(.metadata.name): \(.status.readyInstances // 0) of \(.spec.instances) instances ready"'
  comm -13 <(echo "${baseline-}") <(bad_pods) | sed '/^$/d; s/^/not running: /'
}

# Healthy several times in a row, so that a pod which starts and dies again
# does not count.
wait_healthy() { # what
  local deadline=$((SECONDS + NODE_TIMEOUT)) good=0 found="" last=""
  while :; do
    found=$(problems 2>&1) || found="health check failed: $found"
    if [ -z "$found" ]; then
      good=$((good + 1)); [ "$good" -lt "$STABLE_CHECKS" ] || { log "$1: healthy"; return 0; }
    else
      good=0
      [ "$found" = "$last" ] || { log "$1: waiting for"; echo "$found" | sed 's/^/            /'; last=$found; }
    fi
    [ $SECONDS -lt $deadline ] || { echo "$found" >&2; return 1; }
    sleep "$POLL"
  done
}

check_backups() {
  [ $backup_check = 1 ] || { log "backup check skipped"; return 0; }
  local now velero pg
  now=$(date +%s)
  velero=$(k -n velero get backups.velero.io -o json | jq -r '[.items[] | select(.status.phase == "Completed") | .status.completionTimestamp | fromdate] | max // 0')
  pg=$(k get backups.postgresql.cnpg.io -A -o json | jq -r '[.items[] | select(.status.phase == "completed") | .status.stoppedAt | fromdate] | max // 0')
  [ $(((now - velero) / 3600)) -lt "$BACKUP_MAX_HOURS" ] || die "the last completed Velero backup is older than ${BACKUP_MAX_HOURS}h (--skip-backup-check to go on)"
  [ $(((now - pg) / 3600)) -lt "$BACKUP_MAX_HOURS" ] || die "the last completed Postgres backup is older than ${BACKUP_MAX_HOURS}h (--skip-backup-check to go on)"
  log "backups: Velero $(((now - velero) / 3600))h old, Postgres $(((now - pg) / 3600))h old"
}

# The way back if etcd is lost. Holds the whole cluster state, hence ignored by
# Git (.gitignore). Delete old ones by hand.
take_snapshot() {
  [ $snapshot = 1 ] || { log "etcd snapshot skipped"; return 0; }
  local file
  mkdir -p clusterconfig; file="clusterconfig/etcd-$(date +%Y%m%d-%H%M%S).db"
  log "etcd snapshot -> talos/$file"
  (umask 077; t "$first_cp" etcd snapshot "$file" >/dev/null) || die "etcd snapshot failed"
  [ -s "$file" ] || die "etcd snapshot is empty"
}

# --- Talos ------------------------------------------------------------------

# Pods a drain cannot evict, because their disruption budget allows none. A
# single replica with minAvailable 1 blocks forever; restarting its Deployment
# starts the new pod elsewhere before the old one goes. CloudNativePG moves the
# primary by itself once the node is cordoned.
guarded_pods() { # node -> "namespace pod owner-kind owner-name"
  jq -nr --arg node "$1" \
    --slurpfile pdbs <(k get pdb -A -o json) --slurpfile pods <(k get pods -A --field-selector "spec.nodeName=$1" -o json) '
    ($pdbs[0].items | map(select((.status.disruptionsAllowed // 0) == 0 and (.status.expectedPods // 0) > 0))) as $b
    | $pods[0].items[]
    | select(.status.phase == "Running" and .metadata.deletionTimestamp == null)
    | . as $p
    | select(any($b[]; .metadata.namespace == $p.metadata.namespace
        and ((.spec.selector.matchLabels // {}) | to_entries | all(.value == $p.metadata.labels[.key]))
        and ((.spec.selector.matchExpressions // []) | length == 0)))
    | "\(.metadata.namespace) \(.metadata.name) \(.metadata.ownerReferences[0].kind // "-") \(.metadata.ownerReferences[0].name // "-")"'
}

move_guarded_pods() { # node
  local node=$1 deadline=$((SECONDS + MOVE_TIMEOUT)) left ns pod kind owner deploy restarted=" "
  while :; do
    left=$(guarded_pods "$node")
    [ -n "$left" ] || return 0
    while read -r ns pod kind owner; do
      [ "$kind" = ReplicaSet ] || continue
      deploy=$(k -n "$ns" get replicaset "$owner" -o jsonpath='{.metadata.ownerReferences[0].name}')
      case $restarted in *" $ns/$deploy "*) continue ;; esac
      log "$node: moving $ns/$deploy (its disruption budget blocks the drain)"
      k -n "$ns" rollout restart "deployment/$deploy" >/dev/null
      restarted="$restarted$ns/$deploy "
    done <<<"$left"
    [ $SECONDS -lt $deadline ] || { log "$node: these pods did not leave:"; echo "$left" >&2; return 1; }
    sleep "$POLL"
  done
}

# Control plane first (the etcd leader last), then the workers.
upgrade_order() {
  local leader ip
  leader=$(t "$first_cp" etcd status | awk '$1 ~ /^[0-9]+\./ {n = 0; for (i = 2; i <= NF; i++) if ($i ~ /^[0-9a-f]{16}$/ && ++n == 2) {print $i; exit}}')
  leader=$(t "$first_cp" etcd members | awk -v l="$leader" '$2 == l {print $3}')
  for ip in $control_ips; do [ "$(name_of "$ip")" = "$leader" ] || echo "$ip"; done
  [ -z "$leader" ] || ip_of "$leader"
  echo "$nodes" | awk '$3 != "true" {print $2}'
}

image_of() { # node ip -> installer image incl. schematic, from talconfig.yaml
  # Not through talhelper: it refuses every Talos version it does not know yet.
  local image
  image=$(ip=$1 yq -r '.nodes[] | select(.ipAddress == strenv(ip)) | .talosImageURL // ""' talconfig.yaml)
  [ -n "$image" ] || die "no talosImageURL for $1 in talconfig.yaml"
  echo "$image:$talos_target"
}

rollback_hint() {
  echo "The other nodes are untouched. $2 may still be cordoned." >&2
  echo "  look:      kubectl get nodes; talosctl -e $1 -n $1 dmesg | tail" >&2
  echo "  go back:   talosctl -e $1 -n $1 rollback      (previous Talos version, reboots)" >&2
  echo "  go on:     kubectl uncordon $2, then run the same command again" >&2
}

upgrade_node() { # ip
  local ip=$1 node image now
  node=$(name_of "$ip"); image=$(image_of "$ip")
  case $image in *:"$talos_target") ;; *) die "$node: unexpected installer image '$image'" ;; esac
  log "$node: $(talos_version "$ip") -> $talos_target"

  k cordon "$node" >/dev/null
  if ! move_guarded_pods "$node"; then k uncordon "$node" >/dev/null; die "$node: could not be drained, uncordoned it again, this node was not changed"; fi
  # Drained here and not by talosctl, so that a failure stops before the upgrade.
  if ! kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout="${DRAIN_TIMEOUT}s" >/dev/null; then
    k uncordon "$node" >/dev/null; die "$node: could not be drained, uncordoned it again, this node was not changed"
  fi
  if is_control "$ip"; then t "$ip" etcd forfeit-leadership >/dev/null 2>&1 || true; fi

  if ! t "$ip" upgrade --image "$image" --drain=false --progress plain --timeout 15m; then
    rollback_hint "$ip" "$node"; die "$node: the upgrade failed"
  fi
  now=$(talos_version "$ip")
  if [ "$now" != "$talos_target" ]; then rollback_hint "$ip" "$node"; die "$node: runs '$now' after the upgrade (Talos rolls back by itself if it cannot boot)"; fi
  k uncordon "$node" >/dev/null || true
  if ! wait_healthy "$node"; then rollback_hint "$ip" "$node"; die "$node: the cluster did not recover within ${NODE_TIMEOUT}s"; fi
}

plan_talos() {
  todo=""
  local ip now
  for ip in $(upgrade_order); do
    now=$(talos_version "$ip"); [ -n "$now" ] || die "$(name_of "$ip"): the Talos API does not answer"
    check_step "Talos on $(name_of "$ip")" "$now" "$talos_target"
    if [ "$now" = "$talos_target" ]; then echo "  $(name_of "$ip")  $now  (done)"; else echo "  $(name_of "$ip")  $now -> $talos_target"; todo="$todo $ip"; fi
  done
}

run_talos() {
  local ip
  for ip in $todo; do upgrade_node "$ip"; done
  for ip in $(echo "$nodes" | awk '{print $2}'); do
    [ "$(talos_version "$ip")" = "$talos_target" ] || die "$(name_of "$ip") is not on $talos_target"
  done
  log "Talos: all nodes run $talos_target"
}

# --- Kubernetes -------------------------------------------------------------

plan_kubernetes() {
  kube_todo=0
  local node v
  for v in $(api_versions); do
    check_step "Kubernetes control plane" "$v" "$kube_target"
    echo "  control plane  $v -> $kube_target"; [ "$v" = "$kube_target" ] || kube_todo=1
  done
  for node in $(echo "$nodes" | awk '{print $1}'); do
    v=$(kubelet_version "$node"); check_step "kubelet on $node" "$v" "$kube_target"
    [ "$v" = "$kube_target" ] || { echo "  $node  $v -> $kube_target"; kube_todo=1; }
  done
}

run_kubernetes() {
  local node v
  [ $kube_todo = 1 ] || { log "Kubernetes: already on $kube_target"; return 0; }
  log "Kubernetes: dry run"
  t "$first_cp" upgrade-k8s --to "$kube_target" --dry-run || die "the dry run failed, nothing was changed"
  log "Kubernetes: upgrading to $kube_target"
  t "$first_cp" upgrade-k8s --to "$kube_target" || die "the upgrade failed part way; fix the cause and run the same command again, it continues"
  wait_healthy "Kubernetes" || die "the cluster did not recover within ${NODE_TIMEOUT}s"
  for v in $(api_versions); do [ "$v" = "$kube_target" ] || die "a control plane component still runs $v"; done
  for node in $(echo "$nodes" | awk '{print $1}'); do
    v=$(kubelet_version "$node"); [ "$v" = "$kube_target" ] || die "the kubelet on $node still runs $v"
  done
  log "Kubernetes: control plane and kubelets run $kube_target"
}

# --- main -------------------------------------------------------------------

for tool in kubectl talosctl jq yq; do command -v $tool >/dev/null || die "$tool is missing (mise install)"; done

baseline=""
log "checking the cluster"
found=$(problems)
# Pods that are already broken are shown, but only the rest stops the run.
broken=$(echo "$found" | grep '^not running: ' || true)
found=$(echo "$found" | grep -v '^not running: ' || true)
[ -z "$found" ] || { echo "$found" | sed 's/^/  /' >&2; die "the cluster is not healthy, not starting"; }
[ -z "$broken" ] || { log "already broken, will be ignored:"; echo "$broken" | sed 's/^/  /'; }
baseline=$(echo "$broken" | sed 's/^not running: //')
check_backups

if [ "$mode" != kubernetes ]; then echo; echo "Talos:"; plan_talos; fi
if [ "$mode" != talos ]; then echo; echo "Kubernetes:"; plan_kubernetes; fi
echo
if [ "$mode" = check ]; then
  for node in $(echo "$nodes" | awk '{print $1}'); do
    guarded_pods "$node" | awk -v n="$node" '{print "  " $1 "/" $2 " on " n}'
  done | { out=$(cat); [ -z "$out" ] || { echo "Will be moved before their node is drained:"; echo "$out"; echo; }; }
  log "healthy, nothing was changed"; exit 0
fi

if [ -z "${todo:-}" ] && [ "${kube_todo:-0}" = 0 ]; then log "everything is on the target version, nothing to do"; exit 0; fi

if [ $yes = 0 ]; then
  read -r -p "Start? Every node reboots once for a Talos upgrade. Type 'yes': " answer
  [ "$answer" = yes ] || die "not confirmed, nothing was changed"
fi
take_snapshot
started=$SECONDS
case $mode in talos|all) run_talos ;; esac
case $mode in kubernetes|all) run_kubernetes ;; esac
log "finished after $(((SECONDS - started) / 60)) minutes"
