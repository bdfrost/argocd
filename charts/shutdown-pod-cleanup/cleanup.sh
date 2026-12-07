#!/bin/bash
# Delete the dead pods kubelet graceful node shutdown leaves behind. It marks
# each pod it stops Failed ("terminated in response to imminent node
# shutdown"), or Succeeded when its containers exit cleanly; the ReplicaSet
# replaces it but never deletes finished pods, and the controller-manager's
# pod GC only starts past 12500 of them. Only Deployment (ReplicaSet) pods are
# touched: Job, StatefulSet and DaemonSet pods are left alone.
set -euo pipefail

ready_nodes=$(kubectl get nodes -o json | jq -c '[.items[]
  | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))
  | .metadata.name]')

kubectl get pods -A -o json | jq -r --argjson ready "$ready_nodes" '
  .items[]
  | select((.metadata.ownerReferences // []) | any(.kind == "ReplicaSet"))
  | select(
      (.status.phase == "Failed"
        and ((.status.reason // "") == "Terminated" or (.status.reason // "") == "NodeShutdown")
        and ((.status.message // "") | test("node shutdown")))
      # A Deployment pod restarts its containers forever, so Succeeded only
      # happens when kubelet stops it for a shutdown.
      or .status.phase == "Succeeded"
      # Unknown only once its node is back: kubelet would have updated a live pod.
      or (.status.phase == "Unknown" and ((.spec.nodeName // "") as $n | $ready | index($n)))
    )
  | [.metadata.namespace, .metadata.name, .status.phase, (.spec.nodeName // "-")] | @tsv' |
  while IFS=$'\t' read -r ns pod phase node; do
    if [[ ${DRY_RUN:-} == true ]]; then
      echo "would delete $ns/$pod ($phase on $node)"
    else
      kubectl -n "$ns" delete pod "$pod" --wait=false && echo "  ($phase on $node)"
    fi
  done
echo "done"
