#!/bin/sh
# Defragment every etcd member, strictly one at a time.
#
# Why not `etcdctl defrag --cluster`: it walks the members back to back, in
# member-list order, with no health check in between. It would defragment the
# leader whenever it happened to come up, and carry on to the next member even
# if the previous one came back unhealthy. Defrag blocks all reads and writes
# on the member while it runs, so this script instead, before EVERY member:
#   1. re-reads the member list and requires exactly EXPECTED_MEMBERS started,
#      non-learner members (a missing or unstarted member aborts the run),
#   2. requires every member to pass `endpoint health`, report no errors or
#      alarms, and agree on the same leader,
# and fails the Job if that doesn't hold within GATE_TRIES attempts.
# Followers are defragmented first. When only the leader is left, leadership is
# handed to an already-defragmented member with `move-leader` (a graceful
# transfer, no election timeout) and the checks run again, so the member being
# defragmented is never the leader and only one member is ever blocked.
set -eu

: "${EXPECTED_MEMBERS:?}"
LOCAL=https://127.0.0.1:2379
SETTLE=${SETTLE_SECONDS:-15}
GATE_TRIES=${GATE_TRIES:-6}

log() { echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }
die() { log "ABORT: $*"; exit 1; }
mb() { awk -v b="$1" 'BEGIN { printf "%.1f MB", b / 1000000 }'; }

# One endpoint's status as "memberid leaderid dbsize-bytes errors" (decimal IDs).
# Uses -w fields because it's keyed, so it survives column changes between
# etcdctl versions.
status() {
  etcdctl --endpoints="$1" endpoint status -w fields | awk -F' : ' '
    $1 == "\"MemberID\"" { id = $2 }
    $1 == "\"Leader\""   { l = $2 }
    $1 == "\"DBSize\""   { s = $2 }
    $1 == "\"Errors\""   { e = $2 }
    END { if (id == "" || l == "" || s == "") exit 1
          print id, l, s, (e == "[]" ? "none" : e) }'
}

# Sets MEMBERS ("hexid name clienturl" per line), URLS (comma-separated),
# LEADER (client URL of the leader). Returns 1 with REASON set on any problem.
check() {
  # member list -w simple: ID, STATUS, NAME, PEER ADDRS, CLIENT ADDRS, IS LEARNER
  if ! out=$(etcdctl --endpoints="$LOCAL" member list -w simple); then
    REASON="member list failed"; return 1
  fi
  if ! MEMBERS=$(echo "$out" | awk -F', ' -v want="$EXPECTED_MEMBERS" '
      { n++
        if ($2 != "started" || $3 == "" || $6 != "false") bad = bad " " $1 "(" $2 ",name=" $3 ",learner=" $6 ")"
        split($5, u, ","); print $1, $3, u[1] }
      END { if (bad != "") { print "not started/voting:" bad > "/dev/stderr"; exit 1 }
            if (n != want) { print "found " n " members, expected " want > "/dev/stderr"; exit 1 } }'); then
    REASON="membership is not $EXPECTED_MEMBERS started voting members"; return 1
  fi
  URLS=$(echo "$MEMBERS" | awk '{ print $3 }' | paste -sd, -)
  if ! etcdctl --endpoints="$URLS" endpoint health; then
    REASON="endpoint health failed"; return 1
  fi
  LEADER=""; leaders=""
  for u in $(echo "$MEMBERS" | awk '{ print $3 }'); do
    if ! s=$(status "$u"); then REASON="endpoint status failed for $u"; return 1; fi
    set -- $s
    id=$1; lead=$2; shift 3
    if [ "$*" != none ]; then REASON="$u reports errors: $*"; return 1; fi
    [ "$id" = "$lead" ] && LEADER=$u
    leaders="$leaders $lead"
  done
  if [ "$(echo $leaders | tr ' ' '\n' | sort -u | wc -l)" -ne 1 ] || [ -z "$LEADER" ]; then
    REASON="members do not agree on a leader:$leaders"; return 1
  fi
}

gate() {
  try=1
  until check; do
    log "check $try/$GATE_TRIES failed: $REASON"
    [ "$try" -lt "$GATE_TRIES" ] || die "cluster not healthy, stopping before touching another member"
    try=$((try + 1)); sleep 10
  done
  log "all $EXPECTED_MEMBERS members healthy, leader $LEADER"
}

etcdctl version
gate
log "status before:"
etcdctl --endpoints="$URLS" endpoint status -w table

DONE=" "        # client URLs already defragmented
SUMMARY=""
MOVED_FROM=""   # leader we already tried to move away from
while :; do
  gate
  remaining=$(echo "$MEMBERS" | awk -v done="$DONE" 'index(done, " " $3 " ") == 0 { print $3 }')
  [ -n "$remaining" ] || break
  target=$(echo "$remaining" | grep -vxF "$LEADER" | head -n 1 || true)
  if [ -z "$target" ]; then
    # Only the leader is left: hand leadership to a member that's already done.
    [ "$MOVED_FROM" != "$LEADER" ] || die "leadership did not move off $LEADER"
    new=$(echo "$MEMBERS" | awk -v done="$DONE" 'index(done, " " $3 " ") > 0 { print $1, $2; exit }')
    log "moving leadership from $LEADER to ${new#* } (${new%% *})"
    etcdctl --endpoints="$URLS" move-leader "${new%% *}" || die "move-leader failed"
    MOVED_FROM=$LEADER
    sleep "$SETTLE"
    continue   # re-gate, then the old leader is a follower and gets picked
  fi
  name=$(echo "$MEMBERS" | awk -v u="$target" '$3 == u { print $2 }')
  before=$(status "$target" | awk '{ print $3 }')
  log "defragmenting $name ($target), DB $(mb "$before")"
  etcdctl --endpoints="$target" --command-timeout=120s defrag || die "defrag of $name failed"
  after=$(status "$target" | awk '{ print $3 }')
  log "defragmented $name: $(mb "$before") -> $(mb "$after")"
  SUMMARY="$SUMMARY
  $name: $(mb "$before") -> $(mb "$after")"
  DONE="$DONE$target "
  sleep "$SETTLE"
done

log "status after:"
etcdctl --endpoints="$URLS" endpoint status -w table
etcdctl --endpoints="$LOCAL" endpoint health --cluster -w table
log "all $EXPECTED_MEMBERS members defragmented:$SUMMARY"
