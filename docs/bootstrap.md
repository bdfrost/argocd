# Bootstrap: what's installed outside ArgoCD

Almost everything on the cluster comes from this repo through ArgoCD. Three things
can't, because they have to exist before ArgoCD can run or be reached. They are
installed by hand, once, when the cluster is built, and **nothing keeps them up to
date or reverts drift on them**: not ArgoCD, not Renovate. This page is the record
of what they are, how to reinstall them, and what to remember about them.

| Component | Installed with | Version (Dec 2026) | Why it's outside ArgoCD |
|---|---|---|---|
| MetalLB | `helm install` | chart `metallb-0.16.2` (app v0.16.2), native L2 mode | Traefik needs a LoadBalancer IP before ArgoCD's UI, or any `*.frost.haus` name, is reachable |
| MetalLB address pool | `kubectl apply` of [`bootstrap/metallb-config.yaml`](bootstrap/metallb-config.yaml) | n/a | Depends on MetalLB's CRDs, so it goes in with MetalLB |
| ArgoCD itself | `kubectl apply --server-side` of the upstream `install.yaml` | v3.6.6 | ArgoCD can't install itself |

The root `Application` (`apps/templates/app-of-apps.yaml`) is also applied by hand once.
From then on ArgoCD manages it, along with everything else.

## Rebuild order

```sh
# 1. MetalLB in native L2 mode (no FRR, no frr-k8s: nothing here uses BGP), then the pool
helm repo add metallb https://metallb.github.io/metallb
helm install metallb metallb/metallb --version 0.16.2 \
  --set frrk8s.enabled=false --set speaker.frr.enabled=false \
  --namespace metallb-system --create-namespace --wait
kubectl apply -f docs/bootstrap/metallb-config.yaml

# 2. ArgoCD, pinned to the version the cluster runs
kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.6/manifests/install.yaml

# 3. Sealed Secrets keys (see "Sealed Secrets keys" below): apply the exported key
#    Secrets BEFORE the sealed-secrets app syncs. Without them, every secret in
#    the repo has to be re-sealed.
kubectl apply -f sealed-secrets-keys.yaml

# 4. Hand the cluster to ArgoCD
kubectl apply -f apps/templates/app-of-apps.yaml
```

After step 4, the `argocd` app (`charts/argocd`) layers this repo's config over the
install: ConfigMaps, the ingress, ServiceMonitors, and memory requests for the
application-controller and repo-server (see below).

## MetalLB: what to remember

- **Upgrades are manual.** Renovate doesn't see a CLI Helm release. Read the release
  notes first (CRD changes), then run
  `helm upgrade metallb metallb/metallb --version <new> -n metallb-system --set frrk8s.enabled=false --set speaker.frr.enabled=false --set controller.resources.requests.memory=150Mi --set controller.resources.requests.cpu=10m`
  and update the version in this file. Upgraded 0.14.9 → 0.16.2 on Dec 15 2026 with no
  dropped requests (0.14.x's CRDs are invalid on k8s 1.36 for BGPPeers). From 0.16 the
  chart defaults to the frr-k8s BGP backend, hence the two frr flags: L2 needs neither.
  The controller requests (added Dec 16 2026, revision 3) come from KRR: it peaked at
  ~131Mi with no request, so the scheduler counted it as zero. Keep them on every upgrade;
  a plain `--set` without them drops them.
- **Edit the pool in [`bootstrap/metallb-config.yaml`](bootstrap/metallb-config.yaml),
  then apply it.** Don't use `kubectl edit`: `192.168.100.20` (NAS syslog) was added
  that way and existed only in the live object until Dec 14 2026. Check that the file
  still matches the cluster with `kubectl diff -f docs/bootstrap/metallb-config.yaml`
  (exit code 0 means no drift).
- **Pool:** `192.168.100.20`, `.50-.90` and `.210-.240`, announced over L2. A service
  pins its address with the annotation `metallb.universe.tf/loadBalancerIPs`. Pinned
  in Dec 2026: nas-syslog `.20`, mosquitto `.56`, frigate-streams `.57`, openwakeword
  `.58`, zwave-js-ui `.59`, home-assistant `.60`.
- **Traefik holds `.50`, pinned** in `charts/traefik` (it took it over from
  ingress-nginx at the Dec 2026 cutover). All `*.frost.haus` DNS records point
  there. metrics-server (`.54`) isn't pinned, but nothing depends on its address.
- **No resource requests.** The controller and speakers run with chart defaults,
  which set no requests. The weekly KRR report lists the controller (it needs about
  131Mi). Add requests with `--set` flags on the next `helm upgrade`, and record
  them here so a rebuild repeats them.
- **Speakers run on every node, control-plane nodes included,** so any node can
  answer ARP for a service address.

## Sealed Secrets keys

Every SealedSecret in this repo can only be decrypted by the controller's private
keys. They aren't in git, and they're the one thing a rebuild can't recreate.

- **Where they are:** Secrets in `kube-system` labelled
  `sealedsecrets.bitnami.com/sealed-secrets-key` (named `sealed-secrets-key*`).
- **There's one per month, and all of them are needed.** The controller makes a new
  key every 30 days and keeps the old ones. New seals use the newest key, but a
  secret sealed in March 2025 can only be opened with that month's key. There were
  24 in Dec 2026.
- **Export them all** (this file is a private key: keep it in a password manager or
  other encrypted, offline storage, never in this repo):

  ```sh
  kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-keys.yaml
  ```

  Re-export after each monthly rotation, or at least whenever a secret is re-sealed,
  so the export includes the key that sealed it.
- **Restore:** `kubectl apply -f sealed-secrets-keys.yaml` before the controller
  starts. If it's already running, restart it afterwards:
  `kubectl -n kube-system rollout restart deploy/sealed-secrets-controller`.
- **Daily copy on PBS:** `charts/etcd-backup` exports them every day as
  `sealed-secrets-keys.json` (see below), already stripped so `kubectl apply -f`
  accepts it on a new cluster. PBS is a single USB disk in the same house, so still
  keep an offline export in a password manager and refresh it now and then.
- **Last-resort fallback:** etcd doesn't encrypt Secrets at rest, so the keys are
  also inside the etcd snapshot in that backup, and inside every PBS backup of the
  control-plane VMs.

## Restoring etcd

`charts/etcd-backup` runs daily at 07:20 UTC and puts one archive on PBS
(`ExternalUSB`, group `host/k8s-etcd`; 14 daily, 8 weekly, 12 monthly) holding:

- `etcd-snapshot.db`: an `etcdctl snapshot save` of the whole cluster state, hash-checked
  with `etcdutl snapshot status` before upload;
- `pki/`: `/etc/kubernetes/pki` of the control-plane node it ran on (cluster CA,
  etcd CA, front-proxy CA, service-account keys);
- `sealed-secrets-keys.json`: every Sealed Secrets private key.

Get it from any machine with `proxmox-backup-client`:

```bash
export PBS_REPOSITORY=backups@pbs@pbs.frost.haus:ExternalUSB
proxmox-backup-client snapshot list host/k8s-etcd
proxmox-backup-client restore host/k8s-etcd/<timestamp> etcd.pxar ./etcd-restore
```

**Rebuilding the control plane from it** (all three members lost, or etcd corrupt):

1. On the first new control-plane node, copy `pki/` to `/etc/kubernetes/pki` before
   `kubeadm init`, so the cluster keeps its CA and every kubeconfig and node cert
   still verifies. Drop the per-node serving certs (`apiserver*.crt/key`,
   `etcd/server.*`, `etcd/peer.*`) so kubeadm makes new ones for this host.
2. Restore the data dir, then start etcd as a new single-member cluster:
   `etcdutl snapshot restore etcd-snapshot.db --data-dir /var/lib/etcd
   --name k8s-c1 --initial-cluster k8s-c1=https://<node-ip>:2380
   --initial-advertise-peer-urls https://<node-ip>:2380`.
3. `kubeadm init` with `--ignore-preflight-errors=DirAvailable--var-lib-etcd`
   (plus the usual `--control-plane-endpoint` for the VIP), then join c2 and c3 as
   new control-plane members.
4. The workers still trust the same CA; restart kubelet on each if it doesn't
   reconnect on its own.

The snapshot also restores the Sealed Secrets keys, so step 3 of the bootstrap above
is only needed when starting from an empty cluster rather than from this snapshot.

## ArgoCD: what to remember

- **Upgrades are manual too.** Re-apply the upstream `install.yaml` for the new
  version, then update the version in this file.
- **`charts/argocd/resources.yaml` gives the application-controller and repo-server
  memory requests** without the repo owning those objects. It holds partial
  manifests applied with server-side apply, which own only the `resources` field.
  They're marked `Delete=false`, so removing them never deletes ArgoCD.
- **`charts/argocd/patch/` does nothing today.** Those patches (a rollout-extension
  initContainer on argocd-server, a notifications label selector) and the `images:`
  override in `charts/argocd/kustomization.yaml` only apply to resources that
  kustomize renders. The install manifest isn't rendered from this repo, so none of
  them reach the cluster. If ArgoCD is ever managed fully from git, review them first:
  turning them on would change the running server.

## ArgoCD: what to remember

- **Upgrade one minor at a time** and read `docs/operator-manual/upgrading/<from>-<to>.md`
  for each step. Re-apply the install with
  `kubectl apply -n argocd --server-side --force-conflicts -f .../v<version>/manifests/install.yaml`.
- **Before a minor that changes the bundled Helm or kustomize**, render every app with the
  old and new binaries (versions are in `hack/tool-versions.sh` of each tag) and compare.
  Dec 2026, 3.4 → 3.6 (Helm 3.19 → 4.3): only seerr changed (`hostUsers: null` is kept as
  the subchart default under Helm 4), and immich stopped rendering because Helm 4.3 refuses
  remote schema `$ref`s; `skipSchemaValidation` on its Application fixes that.
- **Restart the ArgoCD components after the `argocd` app re-syncs** its ConfigMaps
  (`kubectl -n argocd rollout restart deploy sts`). In Dec 2026 the install apply briefly
  emptied `argocd-cmd-params-cm` (its data had been applied under the same `kubectl` field
  manager), argocd-server started without `server.insecure`, and the UI redirect-looped
  until a restart. The data is now owned by the `argocd` app, so this should not recur.
- **The `argocd` app needs server-side diff** (`compare-options: ServerSideDiff=true`):
  its partial manifests in `charts/argocd/resources.yaml` otherwise show as OutOfSync since
  3.6 removed the structured-merge diff.

