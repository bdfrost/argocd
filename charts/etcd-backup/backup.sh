#!/bin/bash
# Copies what a control-plane rebuild needs, beyond git, to Proxmox Backup Server:
#   etcd-snapshot.db   taken and hash-checked by the init containers
#   pki/               this node's /etc/kubernetes/pki (cluster CA, etcd CA, SA keys)
#   sealed-secrets-keys.yaml
#                      every Sealed Secrets private key, ready to `kubectl apply`
# How to restore from it: docs/bootstrap.md, "Restoring etcd".
set -euo pipefail
log() { echo "[$(date -u +%T)] $*"; }

# The client isn't in Debian; install it from Proxmox's repo, verified against
# the keyring shipped in this chart rather than one fetched at runtime.
cp /files/proxmox-archive-keyring.pgp /usr/share/keyrings/
cat >/etc/apt/sources.list.d/pbs-client.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pbs-client
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.pgp
EOF
apt-get -qq update
DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends \
  proxmox-backup-client curl jq ca-certificates >/dev/null

# Sealed Secrets keys, stripped to what a fresh cluster accepts (no uid,
# resourceVersion or managedFields, which would make `kubectl apply` refuse them).
sa=/var/run/secrets/kubernetes.io/serviceaccount
curl -sSf --cacert "$sa/ca.crt" -H "Authorization: Bearer $(cat "$sa/token")" \
  "https://${KUBERNETES_SERVICE_HOST}:${KUBERNETES_SERVICE_PORT}/api/v1/namespaces/kube-system/secrets?labelSelector=sealedsecrets.bitnami.com%2Fsealed-secrets-key" |
  jq '{apiVersion: "v1", kind: "List",
       items: [.items[] | {apiVersion: "v1", kind: "Secret", type, data,
               metadata: (.metadata | {name, namespace, labels})}]}' \
  >/backup/sealed-secrets-keys.json
keys=$(jq '.items | length' /backup/sealed-secrets-keys.json)
[ "$keys" -gt 0 ] || { log "no Sealed Secrets keys found"; exit 1; }

cp -a /host-pki /backup/pki
log "snapshot $(du -h /backup/etcd-snapshot.db | cut -f1), $keys sealed-secrets keys, pki from $NODE_NAME"

proxmox-backup-client backup "etcd.pxar:/backup" \
  --backup-type host --backup-id "$BACKUP_ID"
# shellcheck disable=SC2086 # PBS_KEEP is a list of flags
proxmox-backup-client prune "host/$BACKUP_ID" $PBS_KEEP --quiet
log "done"
