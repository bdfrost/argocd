"""Kubernetes release data as Prometheus metrics, for the KubernetesVersion* alerts.

Prometheus can't read a date or a version string, so this turns two public sources into
numbers every REFRESH_SECONDS and serves them on :9101/metrics:

  dl.k8s.io/release/stable.txt     newest stable release (official), e.g. v1.37.4
  endoflife.date/api/kubernetes.json  each minor's end-of-life date (from kubernetes.io)

The last good values are kept when a fetch fails, so a flaky internet connection doesn't
make the alerts flap; k8s_release_last_success_timestamp_seconds tells the stale-data
alert when that has gone on too long. Standard library only, so there's nothing to install.
"""
import datetime
import json
import os
import re
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STABLE_URL = os.environ.get("STABLE_URL", "https://dl.k8s.io/release/stable.txt")
EOL_URL = os.environ.get("EOL_URL", "https://endoflife.date/api/kubernetes.json")
REFRESH_SECONDS = int(os.environ.get("REFRESH_SECONDS", "21600"))
RETRY_SECONDS = int(os.environ.get("RETRY_SECONDS", "900"))
PORT = int(os.environ.get("PORT", "9101"))

state = {"latest": None, "cycles": {}, "last_success": 0.0, "errors": 0}
lock = threading.Lock()


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "k8s-release-exporter"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read().decode()


def parse_stable(text):
    """'v1.37.4' -> ('v1.37.4', 37)."""
    version = text.strip()
    m = re.fullmatch(r"v1\.(\d+)\.\d+", version)
    if not m:
        raise ValueError(f"unexpected stable.txt content: {version!r}")
    return version, int(m.group(1))


def parse_eol(text):
    """endoflife.date cycles -> {'1.36': (36, eol_epoch_seconds)}. Cycles with no date are skipped."""
    cycles = {}
    for c in json.loads(text):
        m = re.fullmatch(r"1\.(\d+)", str(c.get("cycle", "")))
        eol = c.get("eol")
        if not m or not isinstance(eol, str):
            continue
        day = datetime.date.fromisoformat(eol)
        epoch = datetime.datetime(day.year, day.month, day.day, tzinfo=datetime.timezone.utc).timestamp()
        cycles[c["cycle"]] = (int(m.group(1)), epoch)
    if not cycles:
        raise ValueError("no cycles with an eol date in endoflife.date response")
    return cycles


def refresh():
    try:
        latest = parse_stable(fetch(STABLE_URL))
        cycles = parse_eol(fetch(EOL_URL))
    except Exception as exc:  # keep the last good data; the stale alert covers long outages
        print(f"refresh failed: {exc}", flush=True)
        with lock:
            state["errors"] += 1
        return False
    with lock:
        state.update(latest=latest, cycles=cycles, last_success=time.time())
    print(f"refreshed: latest {latest[0]}, {len(cycles)} cycles", flush=True)
    return True


def render():
    with lock:
        s = dict(state)
    out = [
        "# HELP k8s_release_latest_minor Minor version of the newest stable Kubernetes release.",
        "# TYPE k8s_release_latest_minor gauge",
    ]
    if s["latest"]:
        out.append(f'k8s_release_latest_minor{{version="{s["latest"][0]}"}} {s["latest"][1]}')
    out += [
        "# HELP k8s_release_cycle_minor The minor number of each release cycle (for joining on the cycle label).",
        "# TYPE k8s_release_cycle_minor gauge",
    ]
    out += [f'k8s_release_cycle_minor{{cycle="{c}"}} {m}' for c, (m, _) in sorted(s["cycles"].items())]
    out += [
        "# HELP k8s_release_cycle_eol_timestamp_seconds End of life of each release cycle, midnight UTC.",
        "# TYPE k8s_release_cycle_eol_timestamp_seconds gauge",
    ]
    out += [f'k8s_release_cycle_eol_timestamp_seconds{{cycle="{c}"}} {e:.0f}' for c, (_, e) in sorted(s["cycles"].items())]
    out += [
        "# HELP k8s_release_last_success_timestamp_seconds When both sources were last fetched successfully.",
        "# TYPE k8s_release_last_success_timestamp_seconds gauge",
        f'k8s_release_last_success_timestamp_seconds {s["last_success"]:.0f}',
        "# HELP k8s_release_refresh_errors_total Failed refreshes since start.",
        "# TYPE k8s_release_refresh_errors_total counter",
        f'k8s_release_refresh_errors_total {s["errors"]}',
    ]
    return "\n".join(out) + "\n"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path not in ("/metrics", "/healthz"):
            self.send_error(404)
            return
        body = render().encode() if self.path == "/metrics" else b"ok\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):  # no access log for every scrape
        pass


def loop():
    while True:
        # A failed fetch retries after 15 minutes instead of waiting the full 6 hours.
        time.sleep(REFRESH_SECONDS if refresh() else RETRY_SECONDS)


if __name__ == "__main__":
    threading.Thread(target=loop, daemon=True).start()
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()
