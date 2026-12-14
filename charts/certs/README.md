# certs

The `*.frost.haus` wildcard, for devices outside the cluster. Ingresses in the cluster keep their
own per-host certificates from the `letsencrypt` ClusterIssuer.

- `certificate.yaml`: cert-manager issues `*.frost.haus` + `frost.haus` (Cloudflare DNS01) into
  Secret `frost-haus-wildcard-tls`, with `tls.crt`, `tls.key` and `keystore.p12` (PKCS#12, AES
  `Modern2023` profile). The password is in `frost-haus-wildcard-pkcs12`. cert-manager renews it
  30 days before expiry, and `CertificateRenewalFailing` alerts if it hasn't renewed 14 days out.
- `technitium/`: pushes the wildcard to the Technitium web console (`https://dns1|dns2.frost.haus:53443`).

This replaced the certbot timer on k8s-c1 (removed Dec 2026).

## Technitium delivery

Technitium has no certificate upload API (its settings take a file path on the server), so the
daily `technitium-cert-push` CronJob SSHes to each LXC and pipes the password and base64 PKCS#12
to `install-frost-cert`. That script refuses anything that is not a valid, unexpired `*.frost.haus`
certificate with its key. If the cert differs from the one being served, it writes
`/etc/dns/frost-haus.pfx` and re-applies `webServiceTlsCertificatePath` through the local API,
which reloads it. Then it checks that port 53443 serves the new cert. The nodes run one after the
other because dns1 and dns2 are a Technitium cluster. A failed run shows up as a failed Job
(`KubeJobFailed`).

The cluster holds only an SSH key that can run that one script. The Technitium API token stays on
the LXCs.

### LXC side (outside git; redo it if a DNS LXC is rebuilt)

On each Technitium LXC (dns1 = CT105 on pve2, dns2 = CT113 on pve3):

1. `technitium/install-frost-cert` → `/usr/local/sbin/install-frost-cert`, mode 755, root.
2. `/root/.ssh/authorized_keys` gets the public half of Secret `cert-push-ssh`, locked to the script:
   ```
   restrict,command="/usr/local/sbin/install-frost-cert",from="<the six k8s node IPs>" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICOGp3hN9Th8W9njKcZyaxODFa2ritTHdwjDHGrXw8WY cert-push@k8s-certs
   ```
   Pods reach the LAN from their node's IP (flannel masquerade), so `from=` lists the node IPs.
   Update it if a node's IP changes.
3. `/etc/dns/frost-cert-api.token`, mode 600: a non-expiring Technitium API token for a user with
   `Settings: Modify` (Administration → Sessions → Create Token).
4. If the LXC's SSH host key changes, update `cert-push-known-hosts` in `technitium/cronjob.yaml`.

To rotate the SSH key: generate a new ed25519 key, reseal it into
`technitium/ssh-key-sealedsecret.yaml` (namespace `certs`, strict scope), and replace the line in
both `authorized_keys` files.

To run the push by hand: `kubectl -n certs create job --from=cronjob/technitium-cert-push push-now`.
