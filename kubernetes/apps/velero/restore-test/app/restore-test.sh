#!/bin/bash
# Weekly restore test: proves that the backups can be read back, not just
# that they were written.
#
# Postgres: a scratch CloudNativePG cluster recovers from the barman-cloud
# object store (latest base backup plus all archived WAL). It passes when the
# cluster becomes healthy, every declared database is there with tables in
# it, pg_amcheck finds no corruption and the last replayed transaction is
# recent (so WAL archiving has no gap).
#
# Velero: one backed-up namespace per run, rotating, restored into a scratch
# namespace "<ns>-restore-test". Only the data is checked, not whether the
# app starts: a resource modifier swaps every container for a small verifier
# and keeps Velero's restore-wait as the only init container, so no app code
# runs with the restored secrets, and a CiliumClusterwideNetworkPolicy cuts
# the scratch namespace off the network. It passes when every pod volume
# restore completed with the bytes of the backup and each verifier counted
# the same bytes and read a sample of files without error.
#
# Scratch resources are always removed, also after a failure. The job exits
# non-zero on any failure; the CronJob alerts in kube-prometheus-stack turn
# that into a page.
set -uo pipefail

RUN="$(date -u +%Y%m%d-%H%M)"
START="$(date -u +%s)"
STATE_CM=restore-test-state
MOD_CM=restore-test-modifiers
SCRATCH_LABEL=k8s-ops.io/restore-test-scratch
PG=pg-restore-test
FAILED=0
SUMMARY="[]"
RESTORE=""
SCRATCH=""

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }
record() {
  # record <component> <ok|fail> <detail>
  [ "$2" = ok ] || FAILED=1
  log "RESULT $1: $2 -- $3"
  SUMMARY="$(jq -c --arg c "$1" --arg s "$2" --arg d "$3" '. + [{component: $c, status: $s, detail: $d}]' <<<"${SUMMARY}")"
}
since() { echo $(( $(date -u +%s) - $1 )); }

# ---------------------------------------------------------------- cleanup --
stop_streamer() {
  if [ -n "${streamer:-}" ]; then
    # Give the follower a moment to flush the container's last lines.
    sleep 5
    kill "${streamer}" 2>/dev/null || true
    wait "${streamer}" 2>/dev/null || true
    streamer=""
  fi
}
cleanup_pg() {
  kubectl -n database delete clusters.postgresql.cnpg.io "${PG}" --ignore-not-found --wait=true --timeout=10m >/dev/null 2>&1 \
    || log "WARN: could not delete cluster ${PG}"
}
cleanup_velero() {
  if [ -n "${RESTORE}" ]; then
    kubectl -n velero delete restores.velero.io "${RESTORE}" --ignore-not-found --wait=false >/dev/null 2>&1 \
      || log "WARN: could not delete restore ${RESTORE}"
  fi
  kubectl -n velero delete configmap "${MOD_CM}" --ignore-not-found >/dev/null 2>&1 || true
  if [ -n "${SCRATCH}" ]; then
    kubectl delete namespace "${SCRATCH}" --ignore-not-found --wait=true --timeout=15m >/dev/null 2>&1 \
      || log "WARN: could not delete namespace ${SCRATCH}"
  fi
}
on_exit() {
  log "Cleanup"
  cleanup_velero
  cleanup_pg
}
trap on_exit EXIT
trap 'log "Terminated"; exit 143' TERM INT

# --------------------------------------------------------------- postgres --
test_postgres() {
  local t0 image phase reason deadline expected restored missing db n empty="" amcheck last ts lag streamer=""
  t0="$(date -u +%s)"
  log "Postgres: recovering ${PG} from the object store"
  image="$(kubectl -n database get clusters.postgresql.cnpg.io "${SOURCE_CLUSTER}" -o jsonpath='{.spec.imageName}')"
  cleanup_pg
  if ! sed -e "s|__IMAGE__|${image}|" -e "s|__SOURCE__|${SOURCE_CLUSTER}|" /config/pg-cluster.yaml | kubectl create -f - >/dev/null; then
    record postgres fail "could not create the scratch cluster"
    return
  fi

  # CNPG replays the WAL in the init container bootstrap-instance and then
  # replaces the pod, taking that log with it. Follow it while it exists:
  # PostgreSQL logs the time of the last replayed transaction there.
  : > /tmp/pg-recovery.log
  deadline=$(( $(date -u +%s) + PG_TIMEOUT ))
  while :; do
    if ! { [ -n "${streamer}" ] && kill -0 "${streamer}" 2>/dev/null; } \
       && ! grep -q 'last completed transaction' /tmp/pg-recovery.log \
       && [ -n "$(kubectl -n database get pod "${PG}-1" -o jsonpath='{.status.initContainerStatuses[?(@.name=="bootstrap-instance")].state.running}' 2>/dev/null)" ]; then
      kubectl -n database logs -f "${PG}-1" -c bootstrap-instance > /tmp/pg-recovery.log 2>&1 &
      streamer=$!
    fi
    phase="$(kubectl -n database get clusters.postgresql.cnpg.io "${PG}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [ "${phase}" = "Cluster in healthy state" ] && break
    case "${phase}" in
      *unrecoverable*|*"needs manual intervention"*)
        reason="$(kubectl -n database get clusters.postgresql.cnpg.io "${PG}" -o jsonpath='{.status.phaseReason}' 2>/dev/null)"
        record postgres fail "recovery failed: ${phase}: ${reason}"
        tail -20 /tmp/pg-recovery.log | sed 's/^/  /'
        stop_streamer
        cleanup_pg
        return ;;
    esac
    if [ "$(date -u +%s)" -gt "${deadline}" ]; then
      record postgres fail "not healthy after ${PG_TIMEOUT}s (phase: ${phase:-none})"
      stop_streamer
      cleanup_pg
      return
    fi
    sleep 20
  done
  stop_streamer
  log "Postgres: healthy after $(since "${t0}")s"

  q() { kubectl -n database exec "${PG}-1" -c postgres -- psql -X -At -v ON_ERROR_STOP=1 "$@"; }
  expected="$(kubectl -n database get databases.postgresql.cnpg.io -o json \
    | jq -r --arg c "${SOURCE_CLUSTER}" --arg skip " ${PG_SKIP_DATABASES:-} " \
        '.items[] | select(.spec.cluster.name == $c and (.spec.ensure // "present") == "present")
         | .spec.name | select(. as $n | $skip | contains(" " + $n + " ") | not)' | sort)"
  restored="$(q -d postgres -c 'select datname from pg_database where not datistemplate' | sort)"
  missing="$(comm -23 <(echo "${expected}") <(echo "${restored}") | tr '\n' ' ')"
  for db in ${restored}; do
    n="$(q -d "${db}" -c "select count(*) from pg_class c join pg_namespace s on s.oid = c.relnamespace
         where c.relkind in ('r','p') and s.nspname not in ('pg_catalog','information_schema') and s.nspname not like 'pg_toast%'")"
    log "  ${db}: ${n} tables"
    if echo "${expected}" | grep -qx "${db}" && [ "${n}" -eq 0 ]; then empty="${empty}${db} "; fi
  done

  # amcheck verifies heap and B-tree structure of every relation. The
  # extension is installed into the scratch copy only.
  if amcheck="$(kubectl -n database exec "${PG}-1" -c postgres -- pg_amcheck --all --install-missing 2>&1)"; then
    amcheck=ok
  else
    amcheck="$(echo "${amcheck}" | head -5 | tr '\n' ' ')"
  fi

  # Recovery ends at the last archived WAL; PostgreSQL logs the commit time
  # of the last transaction it replayed. A large gap means WAL archiving
  # stopped or lost segments.
  last="$(cat /tmp/pg-recovery.log \
    | grep -o 'last completed transaction was at log time [0-9-]* [0-9:]*' | tail -1 | awk '{print $(NF-1)" "$NF}')"
  if [ -n "${last}" ] && ts="$(date -u -d "${last}" +%s 2>/dev/null)"; then
    lag=$(( START - ts ))
    # Transactions committed while the test ran are fresher than its start.
    [ "${lag}" -lt 0 ] && lag=0
  else
    lag=""
  fi

  if [ -n "${missing// /}" ] || [ -n "${empty}" ] || [ "${amcheck}" != ok ] || [ -z "${lag}" ] || [ "${lag}" -gt "${PG_MAX_LAG}" ]; then
    record postgres fail "missing: ${missing:-none}; empty: ${empty:-none}; amcheck: ${amcheck}; last transaction: ${last:-not found} (${lag:-?}s before the run)"
  else
    record postgres ok "$(echo "${restored}" | wc -w) databases, amcheck clean, last transaction ${last} (${lag}s before the run), $(since "${t0}")s"
  fi
  cleanup_pg
}

# ----------------------------------------------------------------- velero --
pick_namespace() {
  # Shuffled rotation without repeats; the pool is the daily schedule's own
  # namespace list, so it cannot drift from what is backed up.
  local pool remaining next
  pool="$(kubectl -n velero get schedules.velero.io "${SCHEDULE}" -o json | jq -r '.spec.template.includedNamespaces[]')"
  remaining="$(kubectl -n velero get configmap "${STATE_CM}" -o jsonpath='{.data.remaining}' 2>/dev/null || true)"
  remaining="$(for n in ${remaining}; do echo "${pool}" | grep -qx "${n}" && echo "${n}"; done)"
  [ -n "${remaining}" ] || remaining="$(echo "${pool}" | shuf)"
  next="$(echo "${remaining}" | head -1)"
  remaining="$(echo "${remaining}" | tail -n +2 | tr '\n' ' ')"
  kubectl -n velero create configmap "${STATE_CM}" --from-literal=remaining="${remaining}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "${next}"
}

modifier_rules() {
  # $1: JSON list of {pod, volume, bytes} from the backup's PodVolumeBackups
  # $2: verifier image
  # Rules run in order on every restored object:
  #  1. every pod: no owner (the ReplicaSet is not restored), no token, and
  #     one container that does nothing
  #  2. every PVC: drop the binding to the original PV so a new one is made
  #  3. pods with backed-up volumes: keep only Velero's restore-wait init
  #     container (Velero puts it first) -- app init containers would run
  #     with restored secrets and fail without network
  #  4. the same pods: the verifier, with every backed-up volume read-only
  # DAC_OVERRIDE lets the verifier read files of any owner. DAC_READ_SEARCH
  # would be narrower, but PodSecurity "baseline" does not allow it; the
  # read-only mounts keep it from writing.
  jq -n --argjson pvbs "$1" --arg image "$2" --rawfile verify /config/verify.sh '
    def sc: {runAsUser: 0, runAsNonRoot: false, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true,
             capabilities: {drop: ["ALL"], add: ["DAC_OVERRIDE"]}, seccompProfile: {type: "RuntimeDefault"}};
    def ctr($mounts): {name: "verify", image: $image, command: ["sh", "-c", $verify],
      volumeMounts: [$mounts[] | {name: ., mountPath: ("/restore/" + .), readOnly: true}],
      resources: {requests: {cpu: "10m", memory: "16Mi"}, limits: {memory: "256Mi"}}, securityContext: sc};
    {version: "v1", resourceModifierRules: (
      [{conditions: {groupResource: "pods"}, mergePatches: [{patchData: ({metadata: {ownerReferences: null},
         spec: {automountServiceAccountToken: false, restartPolicy: "Never",
                containers: [ctr([]) | .command = ["true"]]}} | tojson)}]},
       {conditions: {groupResource: "persistentvolumeclaims"}, mergePatches: [{patchData: ({metadata: {annotations: {
         "pv.kubernetes.io/bind-completed": null, "pv.kubernetes.io/bound-by-controller": null}}, spec: {volumeName: null}} | tojson)}]}]
      + ($pvbs | group_by(.pod) | map(. as $v | ("^" + ($v[0].pod | gsub("\\."; "\\.")) + "$") as $re |
          {conditions: {groupResource: "pods", resourceNameRegex: $re}, patches: [
             {operation: "move", from: "/spec/initContainers/0", path: "/spec/restoreWait"},
             {operation: "replace", path: "/spec/initContainers", value: "[]"},
             {operation: "move", from: "/spec/restoreWait", path: "/spec/initContainers/0"}]},
          {conditions: {groupResource: "pods", resourceNameRegex: $re}, mergePatches: [{patchData:
             ({spec: {containers: [ctr([$v[].volume])]}} | tojson)}]}))
    )}'
}

test_velero() {
  local t0 ns backup pvbs image phase deadline pod claim pvrs bad msg stuck line vol bytes lbytes exp files links rerr werr ok_vols=0 checked=""
  t0="$(date -u +%s)"
  ns="${VELERO_NAMESPACE:-}"
  [ -n "${ns}" ] || ns="$(pick_namespace)"
  [ -n "${ns}" ] || { record velero fail "no namespace in schedule ${SCHEDULE}"; return; }
  SCRATCH="${ns}-restore-test"
  log "Velero: testing namespace ${ns}"

  if ! kubectl auth can-i delete "namespace/${SCRATCH}" >/dev/null 2>&1; then
    record "velero/${ns}" fail "the job may not delete namespace ${SCRATCH}; add it to the ClusterRole velero-restore-test"
    SCRATCH=""
    return
  fi

  backup="$(kubectl -n velero get backups.velero.io -o json | jq -r --arg ns "${ns}" '
    [.items[] | select(.status.phase == "Completed" and ((.spec.includedNamespaces // []) | index($ns)))]
    | sort_by(.status.startTimestamp) | last | .metadata.name // empty')"
  [ -n "${backup}" ] || { record "velero/${ns}" fail "no completed backup contains ${ns}"; SCRATCH=""; return; }
  pvbs="$(kubectl -n velero get podvolumebackups.velero.io -l "velero.io/backup-name=${backup}" -o json | jq -c --arg ns "${ns}" '
    [.items[] | select(.spec.pod.namespace == $ns and (.status.snapshotID // "") != "")
     | {pod: .spec.pod.name, volume: .spec.volume, bytes: (.status.progress.totalBytes // 0)}]')"
  log "Velero: backup ${backup}, $(jq length <<<"${pvbs}") volume(s), $(jq '[.[].bytes] | add // 0' <<<"${pvbs}") bytes"
  [ "$(jq length <<<"${pvbs}")" -gt 0 ] || { record "velero/${ns}" fail "backup ${backup} holds no volume data for ${ns}"; SCRATCH=""; return; }

  # Leftovers of an aborted run would make the restore skip existing objects.
  kubectl delete namespace "${SCRATCH}" --ignore-not-found --wait=true --timeout=15m >/dev/null
  # "baseline" like the namespaces it stands in for: without the label the
  # cluster default "restricted" would reject most of the restored pods.
  jq -n --arg n "${SCRATCH}" --arg l "${SCRATCH_LABEL}" '
    {apiVersion: "v1", kind: "Namespace",
     metadata: {name: $n, labels: {($l): "true", "pod-security.kubernetes.io/enforce": "baseline"}}}' \
    | kubectl create -f - >/dev/null

  # A PVC excluded from the backup on purpose (velero.io/exclude-from-backup,
  # e.g. a statically bound scanner inbox) is not restored, yet its pod still
  # mounts it. Velero looks the claim up the moment it creates the pod and
  # marks the restore PartiallyFailed if it is missing, so an empty stand-in
  # has to exist before the restore starts.
  for claim in $(kubectl -n "${ns}" get pvc -l velero.io/exclude-from-backup=true -o jsonpath='{.items[*].metadata.name}'); do
    log "  placeholder PVC ${claim} (excluded from the backup)"
    jq -n --arg n "${claim}" --arg sc "${PLACEHOLDER_STORAGE_CLASS}" '
      {apiVersion: "v1", kind: "PersistentVolumeClaim", metadata: {name: $n},
       spec: {accessModes: ["ReadWriteMany"], storageClassName: $sc, resources: {requests: {storage: "1Gi"}}}}' \
      | kubectl -n "${SCRATCH}" create -f - >/dev/null
  done

  image="$(kubectl -n velero get pod "${HOSTNAME}" -o jsonpath='{.spec.containers[0].image}')"
  modifier_rules "${pvbs}" "${image}" > /tmp/rules.json
  kubectl -n velero create configmap "${MOD_CM}" --from-file=rules.yaml=/tmp/rules.json --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  # persistentvolumes must be included, or Velero creates no PodVolumeRestores
  # at all: restore.go only restores pod volumes when both PVCs and PVs are in
  # the restore's resource list. Velero's default itemOperationTimeout of 4h
  # once cut off a slow restore of many small files (docs/apps/velero.md).
  RESTORE="restore-test-${ns}-${RUN}"
  jq -n --arg n "${RESTORE}" --arg b "${backup}" --arg ns "${ns}" --arg s "${SCRATCH}" --arg cm "${MOD_CM}" '
    {apiVersion: "velero.io/v1", kind: "Restore",
     metadata: {name: $n, namespace: "velero", labels: {"app.kubernetes.io/name": "velero-restore-test"}},
     spec: {backupName: $b, includedNamespaces: [$ns], namespaceMapping: {($ns): $s},
            includedResources: ["pods", "persistentvolumeclaims", "persistentvolumes", "configmaps", "secrets", "serviceaccounts"],
            itemOperationTimeout: "8h",
            resourceModifier: {kind: "ConfigMap", name: $cm}}}' | kubectl create -f - >/dev/null

  deadline=$(( $(date -u +%s) + RESTORE_TIMEOUT ))
  while :; do
    phase="$(kubectl -n velero get restores.velero.io "${RESTORE}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    case "${phase}" in Completed|PartiallyFailed|Failed|FailedValidation) break ;; esac
    if [ "$(date -u +%s)" -gt "${deadline}" ]; then
      record "velero/${ns}" fail "restore ${RESTORE} still ${phase:-new} after ${RESTORE_TIMEOUT}s"
      return
    fi
    sleep 30
  done
  log "Velero: restore ${phase} after $(since "${t0}")s"
  if [ "${phase}" != Completed ]; then
    record "velero/${ns}" fail "restore ${RESTORE} ended ${phase} ($(kubectl -n velero get restores.velero.io "${RESTORE}" -o jsonpath='{.status.errors} errors, {.status.failureReason}'))"
    return
  fi

  # Every backed-up volume needs a completed PodVolumeRestore. Its byte
  # counter leaves out symlink targets, which the backup's may count in, so the
  # size is compared on the verifier's figure below instead.
  pvrs="$(kubectl -n velero get podvolumerestores.velero.io -l "velero.io/restore-name=${RESTORE}" -o json | jq -c '
    [.items[] | {pod: .spec.pod.name, volume: .spec.volume, phase: .status.phase}]')"
  bad="$(jq -r -n --argjson want "${pvbs}" --argjson got "${pvrs}" '
    $want[] as $w | ([$got[] | select(.pod == $w.pod and .volume == $w.volume)] | first) as $g
    | if $g == null then "\($w.pod)/\($w.volume): no PodVolumeRestore"
      elif $g.phase != "Completed" then "\($w.pod)/\($w.volume): \($g.phase)"
      else empty end' | tr '\n' ';')"

  # Each verifier prints one line per volume and exits; its result is the
  # container's termination message.
  for pod in $(jq -r '[.[].pod] | unique[]' <<<"${pvbs}"); do
    deadline=$(( $(date -u +%s) + VERIFY_TIMEOUT ))
    stuck=$(( $(date -u +%s) + 600 ))
    msg=""
    while [ "$(date -u +%s)" -le "${deadline}" ]; do
      msg="$(kubectl -n "${SCRATCH}" get pod "${pod}" -o jsonpath='{.status.containerStatuses[?(@.name=="verify")].state.terminated.message}' 2>/dev/null || true)"
      [ -n "${msg}" ] && break
      # The restore is complete at this point, so restore-wait should exit
      # within seconds. Still running after ten minutes means it cannot see
      # the restore's done marker (it logs why; check its container log).
      if [ "$(date -u +%s)" -gt "${stuck}" ] && [ -n "$(kubectl -n "${SCRATCH}" get pod "${pod}" \
           -o jsonpath='{.status.initContainerStatuses[?(@.name=="restore-wait")].state.running}' 2>/dev/null)" ]; then
        msg="restore-wait still running 10 minutes after the restore completed"
        break
      fi
      sleep 20
    done
    if ! grep -q '^RT-DONE' <<<"${msg}"; then
      bad="${bad}${pod}: verifier gave no result (${msg:-timeout});"
      continue
    fi
    while read -r line; do
      vol="$(sed -n 's/.*name=\([^ ]*\).*/\1/p' <<<"${line}")"
      files="$(sed -n 's/.*files=\([0-9]*\).*/\1/p' <<<"${line}")"
      links="$(sed -n 's/.*links=\([0-9]*\).*/\1/p' <<<"${line}")"
      bytes="$(sed -n 's/.* bytes=\([0-9]*\).*/\1/p' <<<"${line}")"
      lbytes="$(sed -n 's/.* link_bytes=\([0-9]*\).*/\1/p' <<<"${line}")"
      rerr="$(sed -n 's/.*read_errors=\([0-9]*\).*/\1/p' <<<"${line}")"
      werr="$(sed -n 's/.*walk_errors=\([0-9]*\).*/\1/p' <<<"${line}")"
      exp="$(jq -r --arg p "${pod}" --arg v "${vol}" '[.[] | select(.pod == $p and .volume == $v) | .bytes] | first // empty' <<<"${pvbs}")"
      log "  ${pod}/${vol}: ${files} files, ${links} links, ${bytes} bytes + ${lbytes} in links (backup ${exp}), read errors ${rerr}, walk errors ${werr}"
      # The backup's total counts symlink targets in some runs and not in others.
      if { [ "${bytes}" != "${exp}" ] && [ "$(( bytes + lbytes ))" != "${exp}" ]; } || [ "${rerr}" != 0 ] || [ "${werr}" != 0 ]; then
        bad="${bad}${pod}/${vol}: ${bytes} (+${lbytes} in links) of ${exp} bytes, ${rerr} read and ${werr} walk errors;"
      else
        ok_vols=$(( ok_vols + 1 ))
        checked="${checked}${vol}(${files} files) "
      fi
    done < <(grep '^RT-VOLUME' <<<"${msg}")
  done

  if [ -n "${bad}" ]; then
    record "velero/${ns}" fail "backup ${backup}: ${bad}"
  else
    record "velero/${ns}" ok "backup ${backup}: ${ok_vols} volume(s) restored and read back: ${checked}in $(since "${t0}")s"
  fi
}

# ------------------------------------------------------------------- main --
log "Restore test ${RUN}"
# A previous run killed by activeDeadlineSeconds may have left scratch
# namespaces behind.
for leftover in $(kubectl get namespaces -l "${SCRATCH_LABEL}=true" -o name 2>/dev/null); do
  log "Removing leftover ${leftover}"
  kubectl delete "${leftover}" --wait=false >/dev/null 2>&1 || log "WARN: could not delete ${leftover}"
done

# Manual runs may pick parts or a namespace (the rotation is then left as
# it is): kubectl -n velero create job --from=cronjob/restore-test ... and set
# RUN_PARTS="velero" or VELERO_NAMESPACE=<ns> on the job's container.
for part in ${RUN_PARTS:-postgres velero}; do
  case "${part}" in
    postgres) test_postgres ;;
    velero) test_velero ;;
    *) record "${part}" fail "unknown part" ;;
  esac
done

kubectl -n velero create configmap "${STATE_CM}" \
  --from-literal=remaining="$(kubectl -n velero get configmap "${STATE_CM}" -o jsonpath='{.data.remaining}' 2>/dev/null)" \
  --from-literal=last-run="${RUN}" --from-literal=last-result="${SUMMARY}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

log "Summary: $(jq -r 'map("\(.component)=\(.status)") | join(" ")' <<<"${SUMMARY}")"
exit "${FAILED}"
