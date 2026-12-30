#!/bin/bash
# Runs on the node a PVC is staged on, with $SRC = a read-only btrfs snapshot
# of that PVC (see nightly-backup.sh). Backs it up to PBS, then proves the
# backup restores: every SQLite database is restored from the new PBS snapshot
# into /tmp and must pass quick_check.
set -euo pipefail
log() { echo "[$(date -u +%T)] $*"; }

# The client isn't in Debian, so install it from Proxmox's repo, verified
# against the keyring shipped in the chart rather than one fetched at runtime.
# Retried: on Dec 30 a 4-minute LAN/DNS blip failed a volume at this step.
cp /keyring/proxmox-archive-keyring.pgp /usr/share/keyrings/
cat >/etc/apt/sources.list.d/pbs-client.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pbs-client
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.pgp
EOF
for i in 1 2 3 4 5; do
  apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends \
    proxmox-backup-client sqlite3 jq ca-certificates >/dev/null && break
  ((i == 5)) && { log "apt failed 5 times"; exit 1; }
  log "apt failed, retrying in $((i * 30))s"
  sleep $((i * 30))
done

[[ -d $SRC ]] || { log "snapshot $SRC is not there"; exit 1; }
log "$SOURCE: snapshot is $(du -sh -x "$SRC" | cut -f1)"

excludes=()
while IFS= read -r pattern; do
  [[ -n $pattern ]] && excludes+=(--exclude "$pattern")
done <<<"${EXCLUDES:-}"

# metadata mode reuses the previous snapshot's chunks for files whose size and
# mtime are unchanged, so later runs don't re-read everything over iSCSI.
log "backing up to $PBS_REPOSITORY as host/$BACKUP_ID (${#excludes[@]} exclude args)"
proxmox-backup-client backup "data.pxar:$SRC" \
  --backup-type host --backup-id "$BACKUP_ID" \
  --change-detection-mode metadata "${excludes[@]}"

# shellcheck disable=SC2086 # PBS_KEEP is a list of flags
proxmox-backup-client prune "host/$BACKUP_ID" $PBS_KEEP --quiet

# Restore test, from PBS rather than the source: pull every SQLite-looking file
# (with its -wal/-shm) out of the backup just made and check it.
t=$(proxmox-backup-client snapshot list "host/$BACKUP_ID" --output-format json | jq -r 'max_by(."backup-time")."backup-time"')
snapshot="host/$BACKUP_ID/$(date -u -d "@$t" +%Y-%m-%dT%H:%M:%SZ)"
mkdir -p /tmp/restore
# Patterns without a slash match the name at any depth.
printf 'restore /tmp/restore --pattern %s\n' '*.db' '*.db-wal' '*.db-shm' \
  '*.sqlite' '*.sqlite-wal' '*.sqlite-shm' '*.sqlite3' '*.sqlite3-wal' '*.sqlite3-shm' |
  proxmox-backup-client catalog shell "$snapshot" data.pxar >/dev/null
log "restored $(find /tmp/restore -type f | wc -l) database files ($(du -sh /tmp/restore | cut -f1)) from $snapshot"

fail=0 checked=0 skipped=0
while IFS= read -r -d '' f; do
  [[ $(head -c 15 "$f") == "SQLite format 3" ]] || continue
  checked=$((checked + 1))
  # Opening a database replays its WAL into the restored copy, which is
  # thrown away with the pod.
  result=$(sqlite3 "$f" 'PRAGMA quick_check;' 2>&1 | head -1) || true
  if [[ $result == ok ]]; then
    log "ok   ${f#/tmp/restore}"
  elif [[ $result == *"unknown tokenizer"* ]]; then
    # Plex's databases need its own FTS tokenizer, which stock sqlite3 lacks,
    # so the schema can't even be parsed. Not a corruption signal.
    log "SKIP ${f#/tmp/restore}: needs an app-specific SQLite build ($result)"
    skipped=$((skipped + 1))
  else
    log "FAIL ${f#/tmp/restore}: $result"
    fail=1
  fi
done < <(find /tmp/restore -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -size +0 -print0)
log "$checked SQLite databases checked, $skipped skipped"
log "done"
exit $fail
