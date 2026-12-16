# k8s-release-exporter

Feeds the Kubernetes version alerts. Prometheus can't compare a version string or a date,
so `exporter.py` (Python standard library only, mounted from a ConfigMap) fetches two
public sources every 6 hours and serves them as numbers on `:9101/metrics`:

| Metric | Source |
|---|---|
| `k8s_release_latest_minor{version="v1.37.4"}` | `https://dl.k8s.io/release/stable.txt` (official) |
| `k8s_release_cycle_eol_timestamp_seconds{cycle="1.36"}` | `https://endoflife.date/api/kubernetes.json` (copies kubernetes.io/releases) |
| `k8s_release_cycle_minor{cycle="1.36"}` | same; lets PromQL join on the cycle label |
| `k8s_release_last_success_timestamp_seconds` | when both fetches last worked |

A failed fetch keeps the last good data and retries in 15 minutes.

## The alerts

In `charts/kube-prometheus-stack/templates/homelab-rules.yaml`, group `homelab.kubernetes`.
The running version comes from the apiserver's own `kubernetes_build_info` (every control
plane; mid-upgrade each cycle is checked).

| Alert | When | Meaning |
|---|---|---|
| `KubernetesVersionBehind` | newest minor − running minor ≥ 2, for 1h | Still supported, but plan the upgrade (e.g. on 1.35 once 1.37 is out). |
| `KubernetesVersionEOL` | running minor is past its end-of-life date, for 1h | No more patches. Inhibits `KubernetesVersionBehind` for the same cycle. |
| `KubernetesVersionDataMissing` | no fresh release data for 2 days, or the running cycle isn't in the data | The two above can't fire. |

All three are `severity: warning`, so they post to #homelab and re-post daily
(`alertManager.yaml`). In Grafana they're under Alerting → Alert rules, Data source-managed.
Grafana's own "Pending" there only means a rule is waiting out its 1h `for:`.

## Testing the rules

`./test-rules.sh` (needs `promtool` and python3 with PyYAML) lints the rules and runs
`tests/rules-test.yaml`: two behind, one behind, past EOL, mixed versions mid-upgrade,
exporter missing and stale data. Check the live metrics with
`kubectl -n k8s-release-exporter port-forward svc/k8s-release-exporter 9101` and
`curl -s localhost:9101/metrics`.
