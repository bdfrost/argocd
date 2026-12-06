#!/bin/bash
# For every snapshotted PVC, one at a time: restore its newest snapshot into a
# throwaway PVC in this namespace and run restore-worker.sh against it (mount,
# SQLite quick_check, copy to PBS). Fails if any volume fails, so
# KubeJobFailed fires.
set -uo pipefail
log() { echo "[$(date -u +%T)] $*"; }
LABEL=app.kubernetes.io/name=restore-test

cleanup() {
  local selector=${1:-$LABEL}
  kubectl -n "$NS" delete pod,pvc,volumesnapshot -l "$selector" --wait=true --ignore-not-found >/dev/null
  # The aliases are all deletionPolicy Retain, so this removes only the API
  # objects, never the source snapshot on the NAS.
  kubectl delete volumesnapshotcontent -l "$selector" --wait=true --ignore-not-found >/dev/null
}
cleanup # leftovers from an interrupted run
trap cleanup EXIT

pvcs=$(kubectl get pvc -A -o json | jq -r --arg p "$PREFIX" '
  .items[] | select((.spec.storageClassName // "") | startswith($p))
  | [.metadata.namespace, .metadata.name, .spec.volumeName] | @tsv')
# newest ready snapshot per PVC: namespace, pvc, snapshot, content
snaps=$(kubectl get volumesnapshot -A -o json | jq -r '
  [.items[] | select(.status.readyToUse == true)]
  | group_by(.metadata.namespace + "/" + .spec.source.persistentVolumeClaimName)[]
  | max_by(.status.creationTime)
  | [.metadata.namespace, .spec.source.persistentVolumeClaimName, .metadata.name, .status.boundVolumeSnapshotContentName] | @tsv')
contents=$(kubectl get volumesnapshotcontent -o json)
attached=$(kubectl get volumeattachment -o json | jq -r '
  .items[] | select(.status.attached == true) | [.spec.source.persistentVolumeName, .spec.nodeName] | @tsv')

total=0
failed=()
i=0
while IFS=$'\t' read -r -u 3 ns pvc pv; do
  key="$ns/$pvc"
  if [[ -n ${ONLY:-} && ! $key =~ $ONLY ]]; then continue; fi
  i=$((i + 1))
  total=$((total + 1))
  item="rt-$i"
  snap="" content=""
  read -r snap content < <(awk -F'\t' -v n="$ns" -v p="$pvc" '$1==n && $2==p {print $3, $4}' <<<"$snaps")
  if [[ -z $snap ]]; then
    log "FAIL $key: no ready snapshot"
    failed+=("$key")
    continue
  fi
  handle=$(jq -r --arg c "$content" '.items[] | select(.metadata.name==$c) | .status.snapshotHandle' <<<"$contents")
  size=$(jq -r --arg c "$content" '.items[] | select(.metadata.name==$c) | .status.restoreSize' <<<"$contents")
  node=$(awk -F'\t' -v v="$pv" '$1==v {print $2}' <<<"$attached" | head -1)
  copy=$(jq -r --arg k "$key" 'if (.skipCopy | index($k)) then "false" else "true" end' /config/restore-test.json)
  excludes=$(jq -r --arg k "$key" '.exclude[$k] // [] | join("\n")' /config/restore-test.json)
  # PBS puts the backup id in a task-log filename with each "-" escaped to
  # "\x2d", so long, dash-heavy ids hit ENAMETOOLONG. Shorten only those, so
  # ids that already have backups keep their group.
  id="k8s-$ns-$pvc"
  dashes=${id//[^-]/}
  if ((${#id} + 3 * ${#dashes} > 120)); then
    id="${id:0:40}-$(printf %s "$id" | sha256sum | cut -c1-8)"
  fi
  log "=== $key: $snap (${size} bytes, live on ${node:-no node}, copy=$copy, id=$id)"

  # A restored btrfs clone has the same fsid as its source; mounting both on
  # one node confuses btrfs, so keep the worker off the source's node.
  jq -n --arg ns "$NS" --arg item "$item" --arg handle "$handle" --arg size "$size" \
    --arg node "$node" --arg key "$key" --arg snap "$snap" --arg copy "$copy" \
    --arg excludes "$excludes" --arg id "$id" --arg image "$WORKER_IMAGE" \
    --arg sc "$CLONE_STORAGE_CLASS" --arg class "$SNAPSHOT_CLASS" \
    --arg repo "$PBS_REPOSITORY" --arg keep "$PBS_KEEP" --arg secret "$PBS_SECRET" '
    {app: "restore-test", item: $item} as $l
    | {"app.kubernetes.io/name": $l.app, "restore-test/item": $l.item} as $labels
    | {apiVersion: "v1", kind: "List", items: [
      {apiVersion: "snapshot.storage.k8s.io/v1", kind: "VolumeSnapshotContent",
       metadata: {name: "\($ns)-\($item)", labels: $labels},
       spec: {deletionPolicy: "Retain", driver: "csi.san.synology.com",
              volumeSnapshotClassName: $class, source: {snapshotHandle: $handle},
              volumeSnapshotRef: {namespace: $ns, name: $item}}},
      {apiVersion: "snapshot.storage.k8s.io/v1", kind: "VolumeSnapshot",
       metadata: {name: $item, namespace: $ns, labels: $labels},
       spec: {volumeSnapshotClassName: $class,
              source: {volumeSnapshotContentName: "\($ns)-\($item)"}}},
      {apiVersion: "v1", kind: "PersistentVolumeClaim",
       metadata: {name: $item, namespace: $ns, labels: $labels},
       spec: {storageClassName: $sc, accessModes: ["ReadWriteOnce"],
              resources: {requests: {storage: $size}},
              dataSource: {apiGroup: "snapshot.storage.k8s.io", kind: "VolumeSnapshot", name: $item}}},
      {apiVersion: "v1", kind: "Pod",
       metadata: {name: $item, namespace: $ns, labels: $labels},
       spec: ({restartPolicy: "Never",
              containers: [{name: "worker", image: $image, imagePullPolicy: "IfNotPresent",
                command: ["/bin/bash", "/scripts/restore-worker.sh"],
                env: [{name: "SOURCE", value: $key}, {name: "SNAPSHOT", value: $snap},
                      {name: "COPY", value: $copy}, {name: "EXCLUDES", value: $excludes},
                      {name: "BACKUP_ID", value: $id}, {name: "PBS_REPOSITORY", value: $repo},
                      {name: "PBS_KEEP", value: $keep},
                      {name: "PBS_PASSWORD", valueFrom: {secretKeyRef: {name: $secret, key: "PBS_PASSWORD"}}}],
                resources: {requests: {cpu: "100m", memory: "256Mi"}, limits: {memory: "2Gi"}},
                volumeMounts: [
                  {name: "restore", mountPath: "/restore"},
                  # proxmox-backup-client uses O_TMPFILE, which the container
                  # overlay rejects; without a real /tmp it cannot load the
                  # previous index and re-reads every file.
                  {name: "tmp", mountPath: "/tmp"},
                  {name: "files", mountPath: "/scripts/restore-worker.sh", subPath: "restore-worker.sh"},
                  {name: "files", mountPath: "/keyring/proxmox-archive-keyring.pgp", subPath: "proxmox-archive-keyring.pgp"}]}],
              volumes: [{name: "restore", persistentVolumeClaim: {claimName: $item}},
                        {name: "tmp", emptyDir: {}},
                        {name: "files", configMap: {name: "restore-test-files"}}]}
             + (if $node == "" then {} else {affinity: {nodeAffinity: {requiredDuringSchedulingIgnoredDuringExecution:
                 {nodeSelectorTerms: [{matchExpressions: [{key: "kubernetes.io/hostname", operator: "NotIn", values: [$node]}]}]}}}} end))}
    ]}' | kubectl apply -f - >/dev/null || { log "FAIL $key: could not create restore objects"; failed+=("$key"); cleanup "restore-test/item=$item"; continue; }

  deadline=$((SECONDS + PER_VOLUME_TIMEOUT))
  # A clone whose filesystem won't mount leaves the pod Pending (stuck in
  # ContainerCreating) until the deadline; give up on it much sooner.
  start_deadline=$((SECONDS + START_TIMEOUT))
  phase=""
  while ((SECONDS < deadline)); do
    phase=$(kubectl -n "$NS" get pod "$item" -o jsonpath='{.status.phase}' 2>/dev/null)
    [[ $phase == Succeeded || $phase == Failed ]] && break
    if [[ $phase != Running ]] && ((SECONDS > start_deadline)); then
      log "$key: worker not running after $((START_TIMEOUT / 60)) min, giving up (restored volume didn't mount?)"
      break
    fi
    sleep 10
  done
  kubectl -n "$NS" logs "$item" 2>/dev/null | sed 's/^/  | /'
  if [[ $phase != Succeeded ]]; then
    log "FAIL $key: worker ended ${phase:-without starting} after $((SECONDS - deadline + PER_VOLUME_TIMEOUT))s"
    kubectl -n "$NS" get events --field-selector involvedObject.name="$item" -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers 2>/dev/null | tail -5 | sed 's/^/  ! /'
    failed+=("$key")
  fi
  cleanup "restore-test/item=$item"
done 3<<<"$pvcs"

log "$total volumes, ${#failed[@]} failed${failed:+: ${failed[*]}}"
((${#failed[@]} == 0))
