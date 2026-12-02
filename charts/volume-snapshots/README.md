# volume-snapshots

Nightly CSI snapshots of the Synology iSCSI PVCs.

- `snapshot-controller` (piraeus chart) owns the VolumeSnapshot CRDs and binds
  VolumeSnapshots to the Synology CSI snapshotter sidecar in `synology-csi`.
- `snapscheduler` (backube) creates a VolumeSnapshot per PVC on each schedule and
  expires the oldest past `maxCount`.
- This chart runs `volume-snapshots-sync`, an hourly CronJob that:
  1. finds every PVC on a `synology-csi-iscsi-*` StorageClass, cluster-wide;
  2. applies the `nightly` SnapshotSchedule (from the `snapshotschedule`
     ConfigMap) into each of those namespaces, so new apps are covered with no
     edits and schedule changes in `values.yaml` roll out within the hour;
  3. audits that each PVC has a ready snapshot younger than
     `maxSnapshotAgeHours`. If not, the job fails and `KubeJobFailed` fires to
     Slack; its logs list the stale PVCs.

  The `nightly` schedules are created by the job, not by Argo, so they don't
  show in the Argo app. Each snapshot is a LUN snapshot on the NAS (visible in
  DSM under Snapshot Replication > LUN).

Snapshots are crash-consistent and live on the same NAS volume as the data: they
cover bad upgrades and deletions, not NAS loss. The nightly restore test below
covers NAS loss by copying them off the NAS.

## Restore test and off-NAS copy

`restore-test` (CronJob, 03:45 America/Chicago) proves every snapshot restores
and copies it to Proxmox Backup Server (`pbs.frost.haus`, datastore
`ExternalUSB`, a separate machine with its own USB disk). For each snapshotted
PVC, one at a time, `files/restore-test.sh`:

1. aliases the PVC's newest snapshot into this namespace (a
   `VolumeSnapshotContent` with `deletionPolicy: Retain` pointing at the same
   NAS snapshot, so deleting it never touches the original);
2. restores it into a throwaway PVC and starts a worker pod on a node other
   than the one the live volume is mounted on (a restored btrfs clone has the
   same fsid as its source);
3. the worker (`files/restore-worker.sh`) runs `PRAGMA quick_check` on every
   SQLite database in the volume, then backs it up with `proxmox-backup-client`
   as `host/k8s-<namespace>-<pvc>` and prunes to `restoreTest.pbs.keep`;
4. deletes the clone and alias.

Volumes in `restoreTest.skipCopy` are restore-tested but not copied, and
`restoreTest.exclude` drops regenerable paths (Plex's cache and thumbnails).
Later runs only read changed files (PBS metadata change detection). The job
fails, and `KubeJobFailed` fires, if any volume fails to restore, has a bad
database, or fails to copy. Its log has a section per volume.

Run it now, or for some volumes only (`ONLY` is a regex on `<ns>/<pvc>`):

```sh
kubectl -n volume-snapshots create job --from=cronjob/restore-test restore-test-manual
kubectl -n volume-snapshots create job --from=cronjob/restore-test rt-sonarr --dry-run=client -o json \
  | jq '.spec.template.spec.containers[0].env += [{"name":"ONLY","value":"^sonarr/"}]' \
  | kubectl create -f -
```

### Restore from PBS

PBS has every copy even if the NAS is gone. Browse them in the PBS UI
(Datastore > ExternalUSB > Content, group `host/k8s-<ns>-<pvc>`), or restore
from any host with `proxmox-backup-client`:

```sh
export PBS_REPOSITORY='backups@pbs@pbs.frost.haus:ExternalUSB'
proxmox-backup-client snapshot list host/k8s-<ns>-<pvc>
proxmox-backup-client restore host/k8s-<ns>-<pvc>/<time> data.mpxar <target-dir>
```

Then copy `<target-dir>` into a fresh PVC (a throwaway pod mounting it) and
point the workload at that PVC.

## Check

```sh
kubectl get snapshotschedule -A
kubectl get volumesnapshot -A    # READYTOUSE should be true
kubectl -n volume-snapshots logs job/$(kubectl -n volume-snapshots get job -o name | tail -1 | cut -d/ -f2)
```

## Restore a PVC

Restoring creates a new PVC from the snapshot; the original is left untouched
until you delete it.

1. Pick a snapshot: `kubectl -n <ns> get volumesnapshot`.
2. Create the restored PVC (same size or larger than the source):

   ```yaml
   apiVersion: v1
   kind: PersistentVolumeClaim
   metadata:
     name: <pvc>-restore
     namespace: <ns>
   spec:
     storageClassName: synology-csi-iscsi-delete
     accessModes: [ReadWriteOnce]
     resources:
       requests:
         storage: <size>
     dataSource:
       apiGroup: snapshot.storage.k8s.io
       kind: VolumeSnapshot
       name: <snapshot>
   ```

3. Point the workload at it: change `claimName` in the chart to `<pvc>-restore`
   and commit. For a one-off file recovery instead, mount it in a throwaway pod
   and copy what you need.
4. Once the app is healthy on the restored PVC, remove the old PVC from the chart.

For an in-place rollback without changing the chart, scale the workload to 0
and use DSM: Snapshot Replication > Snapshots > LUN > Snapshot List > Restore.
