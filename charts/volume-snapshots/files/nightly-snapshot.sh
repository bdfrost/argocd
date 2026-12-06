#!/bin/bash
# Nightly snapshot of every PVC on a Synology iSCSI StorageClass, with the
# filesystem frozen while the NAS takes it.
#
# Why freeze: the Synology LUNs ignore SCSI SYNCHRONIZE CACHE, and a plain LUN
# snapshot of a volume with writes in flight is often not crash-consistent.
# Dec 2026: 8 of 28 nightly snapshots of busy SQLite volumes had btrfs checksum
# failures or wouldn't mount at all. In a side-by-side test, 4 of 10 plain
# snapshots were bad and 0 of 10 frozen (fsfreeze, wait, snapshot, thaw).
#
# For each PVC (PARALLEL at a time):
#   1. find the node it's attached to and its staging mount there;
#   2. fsfreeze it through that node's synology-csi-node pod (privileged, with
#      the host at /host), leaving a watchdog that thaws it after WATCHDOG
#      seconds in case this job dies mid-freeze;
#   3. wait SETTLE seconds, create the VolumeSnapshot and wait until it's ready;
#   4. thaw, then delete this PVC's nightly snapshots beyond MAX_COUNT.
# PVCs that aren't attached anywhere have no writers and are snapshotted as is.
# NO_FREEZE lists ns/pvc whose writers mustn't pause (snapshotted unfrozen).
# ONLY, if set, is a regex on ns/pvc to run a subset.
# Exits non-zero (so KubeJobFailed fires) if any snapshot failed.
set -uo pipefail
log() { echo "[$(date -u +%T)] $*"; }
export -f log

: "${PREFIX:?}" "${SNAPSHOT_CLASS:?}" "${MAX_COUNT:?}" "${CSI_NAMESPACE:?}"
export SETTLE=${SETTLE:-30} WATCHDOG=${WATCHDOG:-600} SNAPSHOT_TIMEOUT=${SNAPSHOT_TIMEOUT:-480}
export SNAPSHOT_CLASS MAX_COUNT CSI_NAMESPACE NO_FREEZE=${NO_FREEZE:-}
PARALLEL=${PARALLEL:-3}
export STAMP=$(date -u +%Y%m%d%H%M)
export RESULTS=$(mktemp -d)

# ns, pvc, pv, node it's attached to (or "-"), that node's synology-csi-node pod (or "-")
attached=$(kubectl get volumeattachment -o json | jq -r '
  .items[] | select(.status.attached == true and .spec.source.persistentVolumeName != null)
  | [.spec.source.persistentVolumeName, .spec.nodeName] | @tsv')
csipods=$(kubectl -n "$CSI_NAMESPACE" get pod -l app=node -o json | jq -r '
  .items[] | select(.status.phase == "Running") | [.spec.nodeName, .metadata.name] | @tsv')
work=$(kubectl get pvc -A -o json | jq -r --arg p "$PREFIX" '
  .items[] | select((.spec.storageClassName // "") | startswith($p)) | select(.status.phase == "Bound")
  | [.metadata.namespace, .metadata.name, .spec.volumeName] | @tsv' |
  while IFS=$'\t' read -r ns pvc pv; do
    [[ -n ${ONLY:-} && ! "$ns/$pvc" =~ $ONLY ]] && continue
    node=$(awk -F'\t' -v v="$pv" '$1==v {print $2; exit}' <<<"$attached")
    pod=$(awk -F'\t' -v n="${node:--}" '$1==n {print $2; exit}' <<<"$csipods")
    printf '%s\t%s\t%s\t%s\t%s\n' "$ns" "$pvc" "$pv" "${node:--}" "${pod:--}"
  done)

snapshot_one() {
  local ns=$1 pvc=$2 pv=$3 node=$4 pod=$5
  local name="$pvc-nightly-$STAMP" mnt="" frozen=0 rc=0 t0
  local tag="$ns/$pvc"

  host() { kubectl -n "$CSI_NAMESPACE" exec "$pod" -c csi-plugin -- chroot /host sh -c "$1"; }
  thaw() {
    local i
    for i in 1 2 3; do host "fsfreeze -u '$mnt'" 2>/dev/null && return 0; sleep 2; done
    # Already thawed (e.g. by the watchdog) is fine; anything else is logged.
    host "! grep -qs ' $mnt ' /proc/mounts || ! fsfreeze -u '$mnt' 2>&1 | grep -qv 'Invalid argument'" ||
      log "$tag: WARNING could not confirm thaw of $mnt on $node (watchdog thaws it within ${WATCHDOG}s)"
  }

  if [[ " $NO_FREEZE " == *" $tag "* ]]; then
    log "$tag: in NO_FREEZE, snapshotting unfrozen"
  elif [[ $node == - ]]; then
    log "$tag: not attached to any node, snapshotting as is"
  elif [[ $pod == - ]]; then
    log "$tag: no running synology-csi-node pod on $node, snapshotting UNFROZEN"
  else
    mnt=$(host "d=\$(readlink -f /dev/disk/by-path/*-iscsi-iqn.*.$pv-lun-* 2>/dev/null | head -1);
               [ -n \"\$d\" ] && findmnt -rn -o TARGET --source \"\$d\" | grep '/globalmount\$' | head -1" 2>/dev/null)
    if [[ -z $mnt ]]; then
      log "$tag: attached to $node but no staging mount found, snapshotting UNFROZEN"
    elif host "fsfreeze -f '$mnt' && setsid sh -c 'sleep $WATCHDOG; fsfreeze -u \"$mnt\" 2>/dev/null' </dev/null >/dev/null 2>&1 &"; then
      frozen=1
      log "$tag: frozen on $node, settling ${SETTLE}s"
      sleep "$SETTLE"
    else
      log "$tag: fsfreeze failed on $node, snapshotting UNFROZEN"
    fi
  fi

  t0=$(date +%s)
  kubectl apply -f - >/dev/null <<EOF || rc=1
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: $name
  namespace: $ns
  labels:
    # Same labels snapscheduler used, so older snapshots prune alongside these.
    snapscheduler.backube/schedule: nightly
    snapscheduler.backube/when: "$STAMP"
    app.kubernetes.io/managed-by: volume-snapshots
spec:
  volumeSnapshotClassName: $SNAPSHOT_CLASS
  source:
    persistentVolumeClaimName: $pvc
EOF
  local ready=""
  while (( rc == 0 && $(date +%s) - t0 < SNAPSHOT_TIMEOUT )); do
    ready=$(kubectl -n "$ns" get volumesnapshot "$name" -o jsonpath='{.status.readyToUse}' 2>/dev/null)
    [[ $ready == true ]] && break
    sleep 3
  done
  (( frozen )) && thaw

  if [[ $ready == true ]]; then
    log "$tag: $name ready in $(( $(date +%s) - t0 ))s$( (( frozen )) && echo ' (frozen)')"
    echo ok >"$RESULTS/$ns.$pvc"
  else
    log "$tag: FAILED, $name not ready after $(( $(date +%s) - t0 ))s"
    kubectl -n "$ns" describe volumesnapshot "$name" 2>/dev/null | sed -n '/Events:/,$p' | tail -5
    echo fail >"$RESULTS/$ns.$pvc"
    return
  fi

  # Keep the newest MAX_COUNT ready nightly snapshots of this PVC.
  kubectl -n "$ns" get volumesnapshot -l snapscheduler.backube/schedule=nightly -o json | jq -r --arg p "$pvc" --argjson keep "$MAX_COUNT" '
    [.items[] | select(.spec.source.persistentVolumeClaimName == $p and .status.readyToUse == true)]
    | sort_by(.status.creationTime) | reverse | .[$keep:][] | .metadata.name' |
    while read -r old; do
      kubectl -n "$ns" delete volumesnapshot "$old" --wait=false >/dev/null && log "$tag: pruned $old"
    done
}
export -f snapshot_one

log "$(wc -l <<<"$work") PVCs, $PARALLEL at a time, stamp $STAMP"
[[ -z $work ]] && { log "nothing to do"; exit 0; }
# Five whitespace-free fields per PVC; -n 5 rather than -L 1 because the
# image's xargs is BusyBox.
tr '\t' ' ' <<<"$work" | xargs -P "$PARALLEL" -n 5 bash -c 'snapshot_one "$@"' _

total=$(wc -l <<<"$work")
ok=$(grep -l ok "$RESULTS"/* 2>/dev/null | wc -l)
failed=$(grep -l fail "$RESULTS"/* 2>/dev/null | xargs -r -n1 basename)
log "done: $ok of $total ok${failed:+, failed: $failed}"
# Also fails if some PVC never reported (e.g. snapshot_one didn't run).
(( ok == total ))
