# ingress-nginx → Traefik migration

> **Status: done (Dec 14 2026).** Traefik took over `.50` at the cutover (zero failed
> requests), owns the `nginx` IngressClass (`templates/ingressclass-nginx.yaml`), and
> ingress-nginx's app and chart are deleted. Monitoring: Grafana "Homelab / Ingress
> (Traefik)" plus the Traefik row on "Homelab / Delivery"; Traefik tile on homepage.
> Kept below as the record of how it was done.

ingress-nginx was retired in March 2026 and is not tested against Kubernetes
1.36/1.37. Traefik v3.8 replaces it through its **ingress-nginx provider**. That
provider reads the existing `Ingress` objects (class `nginx`) and their
`nginx.ingress.kubernetes.io/*` annotations, so no app chart has to change for
the cutover. Gateway API (HTTPRoute) can come later, one app at a time.

Nothing here is deployed until this branch is merged to `main`; the app of apps
tracks `HEAD` of `main`.

## What the annotations in use map to (checked against the v3.8.2 provider source)

| Annotation (apps) | Traefik behaviour |
|---|---|
| `proxy-body-size` 0 / 200m (dawarich, frigate, home-assistant, immich / ollama, sabnzbd) | supported; default 1 MiB, same as nginx |
| `proxy-read/send-timeout` 600 / 3600 (dawarich / esphome, frigate, HA, music-assistant, tracearr, uptime-kuma, z2m, zwave-js-ui) | supported; default 60 s, same as nginx |
| `proxy-http-version: 1.1` (tracearr) | supported (only 1.1 is) |
| `backend-protocol: HTTPS` (frigate, to port 8971) | supported; certificate NOT verified unless `proxy-ssl-verify: on`, same as nginx |
| `auth-type/auth-secret/auth-realm` basic (simplefin) | supported; reads the `auth` key, apr1 hashes are fine |
| `server-snippets` (uptime-kuma) | misspelt (`server-snippet` is the real name), so ingress-nginx ignores it today; it only sets WebSocket headers, which Traefik does natively. Delete it. |
| TLS on every Ingress | per-Ingress HTTP → HTTPS 308 redirect, as nginx does |
| port named `https` / 443 with plain HTTP behind it (argocd, uptime-kuma) | backend scheme comes from `backend-protocol` only (default HTTP), same as nginx |

## Cutover plan

0. **Before anything**: pin ingress-nginx's current address with a
   `metallb.io/loadBalancerIPs` annotation on its Service (it is dynamically
   allocated today, so a re-create could move it), and check that no client
   (router, hosts files, HA config) uses the address directly.
1. **Install side by side**: merge this chart with `publishService.enabled: false`.
   Traefik gets the second address and serves every `nginx` Ingress there, but
   does not touch Ingress status, so external-dns keeps pointing every host at
   ingress-nginx. Check that `kubectl get ing -A -o wide` still shows only the
   old address.
2. **Test each host against the new address** without changing DNS:
   `curl -sv --resolve <host>:443:<new-ip> https://<host>/` (TLS, status code,
   redirect from :80), then a browser with a hosts-file entry for UIs,
   WebSockets and uploads. Batches, lowest risk first:
   - A. static/simple UIs: dozzle, skooner, homepage, speedtest-tracker,
     changedetection, tautulli, maintainerr, agregarr, livrarr, chaptarr,
     cleanuparr, audible-watcher, govee2mqtt, kagent-ui, arr-mcp, birdnet-go
   - B. *arr + downloaders: prowlarr, radarr, sonarr, bazarr, seerr, sabnzbd
     (X-Forwarded-For: the pod range is already trusted), tracearr, plex
     (peppers), open-webui, ollama (200m body, 60 s timeout as today)
   - C. special annotations: simplefin (basic auth: 401 without, 200 with),
     dawarich (body size + 600 s), immich (large upload), uptime-kuma (delete
     the dead snippet), prometheus/alertmanager/grafana, argocd
   - D. home control, long-lived WebSockets: home-assistant, frigate (HTTPS
     backend, live view, clip download), esphome (logs/compile stream),
     zigbee2mqtt, zwave-js-ui, music-assistant
3. **Move real traffic per batch** (optional, gives per-app rollback): add
   `external-dns.alpha.kubernetes.io/target: <new-ip>` to a batch's Ingresses.
   external-dns (upsert-only) rewrites those records; removing the annotation
   sends them back. Cloudflared (argocd, seerr, dawarich) follows DNS. Watch
   Traefik's 5xx/latency on the Homelab / Delivery dashboard for a day per batch.
4. **Final switch of the address** (short window, ~1 min of 502/timeouts):
   1. scale ingress-nginx to 0 (pause its ArgoCD auto-sync first) and remove its
      Service's address (or delete the Service),
   2. change this chart's `metallb.io/loadBalancerIPs` to the old address and set
      `publishService.enabled: true`; sync,
   3. remove the per-app `external-dns.alpha.kubernetes.io/target` annotations,
   4. verify `kubectl get ing -A -o wide` shows the old address and DNS answers it.
5. **Rollback** at any point before step 6: revert step 4 (scale ingress-nginx
   back, give it its address back, set this Service back to the second
   address). Ingress objects never changed, so ingress-nginx picks them up as is.
6. **Remove ingress-nginx** after a week: the `nginx` IngressClass belongs to the
   ingress-nginx release. Move it here first (an IngressClass `nginx` with
   controller `k8s.io/ingress-nginx` in `templates/`) and delete the old one from
   ArgoCD with `Prune=false`, or Traefik stops seeing every Ingress. Then delete
   `apps/templates/ingress-nginx.yaml` and `charts/ingress-nginx`, the
   admission webhook goes with it.
7. **Monitoring**: replace the three `nginx_ingress_controller_*` panels in
   `kube-prometheus-stack/dashboards/homelab-delivery.json` with
   `traefik_router_requests_total` / `traefik_router_request_duration_seconds_bucket`
   (`router` label instead of `host`). No alert rule uses nginx metrics.
8. **Later, optional**: Gateway API. Enable `providers.kubernetesGateway`, add one
   Gateway with the `*.frost.haus` wildcard, add `gateway-httproute` to
   external-dns sources, and convert apps one by one (ingress2gateway can draft
   the HTTPRoutes). Not needed for the Kubernetes upgrades.
