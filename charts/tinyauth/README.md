# TinyAuth: the login gate

TinyAuth sits in front of apps that have no login of their own (or whose own login
we switched off) and signs people in through Pocket ID (`pocket-id.frost.haus`).
Only members of the Pocket ID `admins` group get through. One login sets a cookie on
`.frost.haus` that covers every gated app for 7 days.

## Gating an app

Traefik runs the **ingress-nginx provider**, so add these two annotations to the
app's Ingress (Traefik's own `router.middlewares` annotation is ignored there):

```yaml
nginx.ingress.kubernetes.io/auth-url: http://tinyauth.tinyauth.svc.cluster.local/api/auth/traefik
nginx.ingress.kubernetes.io/auth-signin: https://tinyauth.frost.haus/login?login_for=app&redirect_uri=$scheme://$best_http_host$escaped_request_uri
```

`auth-signin` is required: the nginx-style auth request doesn't pass the browser's
User-Agent, so TinyAuth answers 401 rather than redirecting, and Traefik turns that
401 into the redirect to the login page.

## Things that call the app without a browser

Everything else (nzb360, Homepage widgets, Kometa, Seerr, the arr apps calling each
other) would get a 401. If the app protects its API with a key, add its API paths to
`pathAllow` in `values.yaml`. Don't add paths the app serves without a key.

Uptime Kuma monitors for gated apps must hit an allowed path or the in-cluster
Service URL. The public `/` now answers 401.

## Turning off the app's own login (no double login)

- Sonarr / Radarr / Prowlarr / Chaptarr: `<AuthenticationMethod>External</AuthenticationMethod>`
  in `/config/config.xml`, then restart. The API still requires the API key.
- SABnzbd: blank `username` / `password` in `[misc]`. The API still requires the API key.
- Cleanuparr: Settings → General → "Disable auth for local addresses" (Traefik is local).
- ESPHome, Zigbee2MQTT: their login env vars were removed from the charts.
- Livrarr can't switch its login off, so it is deliberately **not** gated.
