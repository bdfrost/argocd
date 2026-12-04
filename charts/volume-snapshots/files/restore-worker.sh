#!/bin/bash
# Runs in a throwaway pod with /restore = a PVC restored from the newest
# snapshot of one source PVC. Proves the snapshot restores (it mounted, and
# every SQLite database in it passes quick_check), then copies it to PBS.
set -euo pipefail
log() { echo "[$(date -u +%T)] $*"; }

# The client isn't in Debian, so install it from Proxmox's repo, verified
# against the keyring shipped in the chart rather than one fetched at runtime.
cp /keyring/proxmox-archive-keyring.pgp /usr/share/keyrings/
cat >/etc/apt/sources.list.d/pbs-client.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pbs-client
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.pgp
EOF
apt-get -qq update
DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends \
  proxmox-backup-client sqlite3 ca-certificates >/dev/null

log "restored $SOURCE from $SNAPSHOT: $(du -sh -x /restore | cut -f1) used"

fail=0
checked=0
skipped=0
# Opening a database replays its WAL into the clone, which is fine: the clone
# is thrown away afterwards.
while IFS= read -r -d '' f; do
  [[ $(head -c 15 "$f") == "SQLite format 3" ]] || continue
  checked=$((checked + 1))
  result=$(sqlite3 "$f" 'PRAGMA quick_check;' 2>&1 | head -1) || true
  if [[ $result == ok ]]; then
    log "ok   ${f#/restore}"
  elif [[ $result == *"unknown tokenizer"* ]]; then
    # Plex's databases need its own FTS tokenizer, which stock sqlite3 lacks,
    # so the schema can't even be parsed. Not a corruption signal.
    log "SKIP ${f#/restore}: needs an app-specific SQLite build ($result)"
    skipped=$((skipped + 1))
  else
    log "FAIL ${f#/restore}: $result"
    fail=1
  fi
done < <(find /restore -xdev -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -size +0 -print0)
log "$checked SQLite databases checked, $skipped skipped"

if [[ $COPY != true ]]; then
  log "copy skipped (restoreTest.skipCopy)"
  exit $fail
fi

excludes=()
while IFS= read -r pattern; do
  [[ -n $pattern ]] && excludes+=(--exclude "$pattern")
done <<<"${EXCLUDES:-}"

# metadata mode reuses the previous snapshot's chunks for files whose size and
# mtime are unchanged, so later runs don't re-read everything over iSCSI.
log "backing up to $PBS_REPOSITORY as host/$BACKUP_ID (${#excludes[@]} exclude args)"
proxmox-backup-client backup "data.pxar:/restore" \
  --backup-type host --backup-id "$BACKUP_ID" \
  --change-detection-mode metadata "${excludes[@]}"

# shellcheck disable=SC2086 # PBS_KEEP is a list of flags
proxmox-backup-client prune "host/$BACKUP_ID" $PBS_KEEP --quiet
log "done"
exit $fail
