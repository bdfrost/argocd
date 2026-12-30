# volume-snapshots

Nightly backups of the Synology iSCSI PVCs to Proxmox Backup Server
(`pbs.frost.haus`, datastore `ExternalUSB`, a separate machine with its own
USB disk), with a restore test of every backup.

## nightly-backup (current)

`nightly-backup` (CronJob, 08:30 UTC, `files/nightly-backup.sh`) covers every
PVC on a `synology-csi-iscsi-*` StorageClass, cluster-wide, so new apps need no
edits. For each one, 3 at a time:

1. find the node it's staged on and its `globalmount` there. A PVC nothing has
   mounted (CronJob apps such as kometa and configarr) gets a read-only holder
   pod in its own namespace first, so the CSI driver stages it somewhere;
2. through that node's privileged `synology-csi-node` pod, take a read-only
   btrfs snapshot: `<globalmount>/.backup-snapshot-<stamp>`. This takes about
   a second, and the app keeps running;
3. a worker pod on that node (`files/backup-worker.sh`) reads the snapshot
   through a read-only hostPath of the kubelet's CSI dir and backs it up with
   `proxmox-backup-client` as `host/k8s-<namespace>-<pvc>` (long ids are
   shortened with a hash). It prunes to `backup.pbs.keep`, then restores every
   SQLite database (with its `-wal`/`-shm`) from that new PBS snapshot into
   `/tmp` and runs `PRAGMA quick_check` on it;
4. delete the snapshot subvolume and the holder pod.

`backup.skipCopy` volumes (regenerable data) are skipped, and `backup.exclude`
drops regenerable paths (Plex's cache and thumbnails). Later runs only read
changed files (PBS metadata change detection). The job fails, and
`KubeJobFailed` fires, if any volume fails to snapshot, back up or restore, or
has a bad database. `NightlyBackupMissing` fires if no run has succeeded for
36 h. The log has one block per volume.

**Why btrfs snapshots, not NAS snapshots:** the LUNs ignore SCSI Sync Cache,
so a LUN snapshot of a busy volume is often not crash-consistent (Dec 2026: 4
of 10 plain snapshots bad, 0 of 10 with the filesystem frozen). Turning on Sync
Cache (`enableFuaSyncCache`) fixes that, but makes every fsync take 1.8 s.
Freezing worked, but the DS1817+ takes 2-3 minutes to make each snapshot, and
apps with tighter liveness probes (uptime-kuma, birdnet-go, frigate,
tracearr-redis) were killed every night. A btrfs snapshot is made by the
filesystem itself and read back through the node's own mount, so the NAS's
cache never comes into it.

**Notes:**

- While a volume's backup runs, its app sees a `.backup-snapshot-<stamp>`
  directory in its volume root. It is read-only and removed afterwards; a
  leftover from a crashed run is removed on the next one.
- The hostPath uses HostToContainer propagation. If the app moves to another
  node mid-backup, kubelet's unmount reaches the worker, so the volume isn't
  pinned on a LUN that's being logged out (that backup fails; the next run
  retries).

Run it now, or for some volumes only (`ONLY` is a regex on `<ns>/<pvc>`):

```sh
kubectl -n volume-snapshots create job --from=cronjob/nightly-backup backup-manual
kubectl -n volume-snapshots create job --from=cronjob/nightly-backup backup-radarr --dry-run=client -o json \
  | jq '.spec.template.spec.containers[0].env += [{"name":"ONLY","value":"^radarr/"}]' \
  | kubectl create -f -
```

## Restore from PBS

Browse backups in the PBS UI (Datastore > ExternalUSB > Content, group
`host/k8s-<ns>-<pvc>`), or restore from any host with `proxmox-backup-client`:

```sh
export PBS_REPOSITORY='backups@pbs@pbs.frost.haus:ExternalUSB'
proxmox-backup-client snapshot list host/k8s-<ns>-<pvc>
proxmox-backup-client restore host/k8s-<ns>-<pvc>/<time> data.pxar <target-dir>
# or only some files:
echo 'restore <target-dir> --pattern *.db' | proxmox-backup-client catalog shell host/k8s-<ns>-<pvc>/<time> data.pxar
```

To put a whole volume back:

1. Scale the app to 0.
2. Start a throwaway pod in the app's namespace that mounts the PVC, run the
   restore inside it into a scratch directory on the volume, and swap it in.
   Alternatively, restore into a new PVC and change `claimName` in the chart.
3. Scale the app back up.

## Old pipeline (suspended Dec 30 2026, kept for a rollback)

Everything below is still in the chart, switched off with `nightly.enabled:
false` and `restoreTest.enabled: false`. Delete it once nightly-backup has run
cleanly for a few weeks.

- `nightly-snapshot` (`files/nightly-snapshot.sh`) froze each filesystem
  (`fsfreeze`), took a LUN VolumeSnapshot through the CSI snapshotter, thawed,
  and kept the newest `maxCount`.
- `volume-snapshots-sync` (hourly) failed if a PVC's newest snapshot was older
  than `maxSnapshotAgeHours`.
- `restore-test` (`files/restore-test.sh`, `files/restore-worker.sh`) restored
  each newest snapshot into a clone PVC, quick_checked its databases and backed
  it up to PBS under the same ids nightly-backup uses.

The last NAS snapshots (`kubectl get volumesnapshot -A`) are still on the NAS.
They are no longer pruned, so they grow as data changes. To roll back to one
in place, scale the workload to 0 and use DSM: Snapshot Replication >
Snapshots > LUN > Snapshot List > Restore. Or restore one into a new PVC with
`dataSource: {apiGroup: snapshot.storage.k8s.io, kind: VolumeSnapshot, name:
<snapshot>}`.
