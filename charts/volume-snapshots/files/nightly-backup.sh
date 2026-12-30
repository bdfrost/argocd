#!/bin/bash
# Nightly backup of every PVC on a Synology iSCSI StorageClass to Proxmox
# Backup Server, from a btrfs snapshot taken inside the volume's own
# filesystem.
#
# Why not NAS (LUN) snapshots: the LUNs ignore SCSI SYNCHRONIZE CACHE, so a LUN
# snapshot of a busy volume is often not crash-consistent (Dec 2026: 4 of 10
# plain snapshots bad). Freezing the filesystem fixed that, but the DS1817+
# takes 2-3 minutes per snapshot, and apps whose liveness probes can't wait
# that long were killed every night. A btrfs snapshot is a point-in-time copy
# made by the filesystem itself in about a second, and the worker reads it back
# through the node's own mount, so what the NAS does with its write cache
# doesn't matter.
#
# For each PVC (PARALLEL at a time):
#   1. find the node it's staged on and its globalmount there. If it isn't
#      attached anywhere (an app that only runs as a CronJob), start a holder
#      pod in its namespace that mounts it read-only, then look again;
#   2. through that node's privileged synology-csi-node pod, delete any
#      leftover .backup-snapshot-* subvolumes and take a read-only snapshot at
#      <globalmount>/.backup-snapshot-<stamp>;
#   3. run backup-worker.sh in a pod on that node, which reads the snapshot
#      through a read-only hostPath of the kubelet's CSI plugin dir, backs it
#      up to PBS, then restores every SQLite database from that new backup and
#      quick_checks it;
#   4. delete the snapshot subvolume and the holder pod.
# skipCopy volumes (regenerable data) are skipped. ONLY, if set, is a regex on
# ns/pvc to run a subset. Exits non-zero (so KubeJobFailed fires) if any volume
# failed.
set -uo pipefail
log() { echo "[$(date -u +%T)] $*"; }
export -f log

: "${PREFIX:?}" "${CSI_NAMESPACE:?}" "${NS:?}" "${WORKER_IMAGE:?}" "${HOLDER_IMAGE:?}"
: "${PBS_REPOSITORY:?}" "${PBS_KEEP:?}" "${PBS_SECRET:?}"
export PREFIX CSI_NAMESPACE NS WORKER_IMAGE HOLDER_IMAGE PBS_REPOSITORY PBS_KEEP PBS_SECRET
export PER_VOLUME_TIMEOUT=${PER_VOLUME_TIMEOUT:-14400} START_TIMEOUT=${START_TIMEOUT:-600}
PARALLEL=${PARALLEL:-3}
export STAMP=$(date -u +%Y%m%d%H%M)
export RESULTS=$(mktemp -d) LOGS=$(mktemp -d)
export CSI_ROOT=/var/lib/kubelet/plugins/kubernetes.io/csi
export LABEL=app.kubernetes.io/name=nightly-backup

# Leftover workers and holders from an interrupted run. Leftover snapshot
# subvolumes are removed per volume in step 2.
kubectl delete pod -A -l "$LABEL" --wait=true --ignore-not-found >/dev/null

work=$(kubectl get pvc -A -o json | jq -r --arg p "$PREFIX" '
  .items[] | select((.spec.storageClassName // "") | startswith($p)) | select(.status.phase == "Bound")
  | [.metadata.namespace, .metadata.name, .spec.volumeName] | @tsv' |
  while IFS=$'\t' read -r ns pvc pv; do
    [[ -n ${ONLY:-} && ! "$ns/$pvc" =~ $ONLY ]] && continue
    printf '%s\t%s\t%s\n' "$ns" "$pvc" "$pv"
  done)

backup_one() {
  local ns=$1 pvc=$2 pv=$3
  local tag="$ns/$pvc" node="" pod="" mnt="" snap="" holder="" item rc=0
  item="nb-$(printf %s "$tag" | sha256sum | cut -c1-10)"

  if [[ $(jq -r --arg k "$tag" 'if (.skipCopy | index($k)) then "skip" else "" end' /config/backup.json) == skip ]]; then
    log "$tag: skipped (skipCopy)"
    echo ok >"$RESULTS/$ns.$pvc"
    return
  fi

  host() { kubectl -n "$CSI_NAMESPACE" exec "$pod" -c csi-plugin -- chroot /host sh -c "$1"; }
  locate() {
    node=$(kubectl get volumeattachment -o json | jq -r --arg v "$pv" '
      [.items[] | select(.status.attached == true and .spec.source.persistentVolumeName == $v)][0].spec.nodeName // ""')
    [[ -z $node ]] && return 1
    pod=$(kubectl -n "$CSI_NAMESPACE" get pod -l app=node --field-selector spec.nodeName="$node",status.phase=Running \
      -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    [[ -z $pod ]] && return 1
    mnt=$(host "d=\$(readlink -f /dev/disk/by-path/*-iscsi-iqn.*.$pv-lun-* 2>/dev/null | head -1);
               [ -n \"\$d\" ] && findmnt -rn -o TARGET --source \"\$d\" | grep '/globalmount\$' | head -1" 2>/dev/null)
    [[ -n $mnt ]]
  }
  finish() {
    [[ -n $snap ]] && { host "btrfs subvolume delete '$snap' >/dev/null" ||
      log "$tag: WARNING could not delete $snap on $node (next run removes it)"; }
    kubectl -n "$NS" delete pod "$item" --wait=false --ignore-not-found >/dev/null 2>&1
    [[ -n $holder ]] && kubectl -n "$ns" delete pod "$holder" --wait=false --ignore-not-found >/dev/null 2>&1
    echo "$1" >"$RESULTS/$ns.$pvc"
  }

  if ! locate; then
    # Not staged anywhere: nothing is writing to it. Mount it read-only in a
    # holder pod so the CSI driver stages it on some node, then snapshot it
    # like any other.
    holder=$item
    kubectl -n "$ns" apply -f - >/dev/null <<EOF || { log "FAIL $tag: could not create holder pod"; finish fail; return; }
apiVersion: v1
kind: Pod
metadata:
  name: $holder
  labels: {app.kubernetes.io/name: nightly-backup, nightly-backup/role: holder}
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  containers:
    - name: hold
      image: $HOLDER_IMAGE
      command: [sleep, "86400"]
      resources: {requests: {cpu: 1m, memory: 8Mi}, limits: {memory: 32Mi}}
      volumeMounts: [{name: data, mountPath: /data, readOnly: true}]
  volumes: [{name: data, persistentVolumeClaim: {claimName: $pvc, readOnly: true}}]
EOF
    if ! kubectl -n "$ns" wait --for=condition=Ready pod/"$holder" --timeout="${START_TIMEOUT}s" >/dev/null 2>&1 || ! locate; then
      log "FAIL $tag: not attached, and the holder pod couldn't stage it"
      finish fail; return
    fi
    log "$tag: was not attached, holding it on $node"
  fi
  if [[ $mnt != "$CSI_ROOT"/* ]]; then
    log "FAIL $tag: globalmount $mnt is outside $CSI_ROOT"
    finish fail; return
  fi

  # Leftovers from a run that died before step 4. They're nested subvolumes,
  # so they'd show up in the new snapshot as empty directories; delete them.
  host "for s in '$mnt'/.backup-snapshot-*; do [ -d \"\$s\" ] && btrfs subvolume delete \"\$s\" >/dev/null; done; true"
  local t0=$SECONDS
  if ! host "btrfs subvolume snapshot -r '$mnt' '$mnt/.backup-snapshot-$STAMP' >/dev/null"; then
    log "FAIL $tag: btrfs snapshot failed on $node"
    finish fail; return
  fi
  snap="$mnt/.backup-snapshot-$STAMP"
  log "$tag: snapshotted on $node in $((SECONDS - t0))s"

  # PBS puts the backup id in a task-log filename with each "-" escaped to
  # "\x2d", so long, dash-heavy ids hit ENAMETOOLONG. Shorten only those, so
  # ids that already have backups keep their group. (Same rule restore-test
  # used, so the groups continue.)
  local id="k8s-$ns-$pvc" dashes
  dashes=${id//[^-]/}
  if ((${#id} + 3 * ${#dashes} > 120)); then
    id="${id:0:40}-$(printf %s "$id" | sha256sum | cut -c1-8)"
  fi
  local excludes
  excludes=$(jq -r --arg k "$tag" '.exclude[$k] // [] | join("\n")' /config/backup.json)

  # The hostPath is the kubelet's whole CSI plugin dir, read-only, with
  # HostToContainer propagation: if the app moves off this node mid-backup,
  # kubelet's unmount of the globalmount propagates into the worker instead of
  # the worker pinning a filesystem on a LUN that's about to be logged out.
  jq -n --arg ns "$NS" --arg item "$item" --arg node "$node" --arg tag "$tag" \
    --arg src "/csi/${snap#"$CSI_ROOT"/}" --arg csiroot "$CSI_ROOT" --arg id "$id" \
    --arg excludes "$excludes" --arg image "$WORKER_IMAGE" --arg repo "$PBS_REPOSITORY" \
    --arg keep "$PBS_KEEP" --arg secret "$PBS_SECRET" '
    {apiVersion: "v1", kind: "Pod",
     metadata: {name: $item, namespace: $ns,
                labels: {"app.kubernetes.io/name": "nightly-backup", "nightly-backup/role": "worker"}},
     spec: {restartPolicy: "Never", nodeName: $node,
            containers: [{name: "worker", image: $image, imagePullPolicy: "IfNotPresent",
              command: ["/bin/bash", "/scripts/backup-worker.sh"],
              env: [{name: "SOURCE", value: $tag}, {name: "SRC", value: $src},
                    {name: "EXCLUDES", value: $excludes}, {name: "BACKUP_ID", value: $id},
                    {name: "PBS_REPOSITORY", value: $repo}, {name: "PBS_KEEP", value: $keep},
                    {name: "PBS_PASSWORD", valueFrom: {secretKeyRef: {name: $secret, key: "PBS_PASSWORD"}}}],
              resources: {requests: {cpu: "100m", memory: "256Mi"}, limits: {memory: "2Gi"}},
              volumeMounts: [
                {name: "csi", mountPath: "/csi", readOnly: true, mountPropagation: "HostToContainer"},
                # proxmox-backup-client uses O_TMPFILE, which the container
                # overlay rejects; without a real /tmp it cannot load the
                # previous index and re-reads every file. Also holds the
                # restored databases.
                {name: "tmp", mountPath: "/tmp"},
                {name: "files", mountPath: "/scripts/backup-worker.sh", subPath: "backup-worker.sh"},
                {name: "files", mountPath: "/keyring/proxmox-archive-keyring.pgp", subPath: "proxmox-archive-keyring.pgp"}]}],
            volumes: [{name: "csi", hostPath: {path: $csiroot, type: "Directory"}},
                      {name: "tmp", emptyDir: {}},
                      {name: "files", configMap: {name: "nightly-backup-files"}}]}}' |
    kubectl apply -f - >/dev/null || { log "FAIL $tag: could not create worker pod"; finish fail; return; }

  local deadline=$((SECONDS + PER_VOLUME_TIMEOUT)) start_deadline=$((SECONDS + START_TIMEOUT)) phase=""
  while ((SECONDS < deadline)); do
    phase=$(kubectl -n "$NS" get pod "$item" -o jsonpath='{.status.phase}' 2>/dev/null)
    [[ $phase == Succeeded || $phase == Failed ]] && break
    if [[ $phase != Running ]] && ((SECONDS > start_deadline)); then
      log "$tag: worker not running after $((START_TIMEOUT / 60)) min, giving up"
      break
    fi
    sleep 10
  done
  # One block per volume, so parallel volumes' logs don't interleave.
  { log "=== $tag (id $id, node $node)"
    kubectl -n "$NS" logs "$item" 2>/dev/null | sed 's/^/  | /'
    if [[ $phase != Succeeded ]]; then
      log "FAIL $tag: worker ended ${phase:-without starting}"
      kubectl -n "$NS" get events --field-selector involvedObject.name="$item" \
        -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers 2>/dev/null | tail -5 | sed 's/^/  ! /'
    fi; } >"$LOGS/$ns.$pvc" 2>&1
  cat "$LOGS/$ns.$pvc"
  [[ $phase == Succeeded ]] && finish ok || finish fail
}
export -f backup_one

total=$(grep -c . <<<"$work")
log "$total PVCs, $PARALLEL at a time, stamp $STAMP"
((total == 0)) && { log "nothing to do"; exit 0; }
# Three whitespace-free fields per PVC; -n 3 rather than -L 1 because the
# image's xargs is BusyBox.
tr '\t' ' ' <<<"$work" | xargs -P "$PARALLEL" -n 3 bash -c 'backup_one "$@"' _

ok=$(grep -lx ok "$RESULTS"/* 2>/dev/null | wc -l)
failed=$(grep -lx fail "$RESULTS"/* 2>/dev/null | xargs -r -n1 basename | tr '\n' ' ')
log "done: $ok of $total ok${failed:+, failed: $failed}"
# Also fails if some PVC never reported (e.g. backup_one didn't run).
((ok == total))
