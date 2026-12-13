"""Turn KRR's JSON output into a short Slack summary of the changes worth making.

KRR rates almost every container as off, because its recommendation is the 7-day
peak plus a buffer and nothing is ever exactly that. This keeps only the gaps that
matter in this cluster: memory the scheduler can't see (no request, or a request
well under real use), memory limits that the peak already reaches, and requests
that reserve far more than is used.

KRR sizes memory from the working set, which includes page cache the kernel drops
long before an OOM kill (bazarr, grafana and Plex look 2-5x bigger than they are).
So any "needs more memory" finding is re-checked against the 7-day RSS peak from
Prometheus, and the RSS figure + 15% is what gets reported.

Usage: python report.py <krr.json>   (posts to $SLACK_WEBHOOK_URL; prints if unset)
"""
import fnmatch
import json
import os
import sys
import urllib.parse
import urllib.request

MI = 1024**2
# Lines per section before "+N more"; Slack truncates long messages.
MAX_LINES = 12


def mem(v):
    return f"{v / 1024**3:.1f}Gi" if v >= 1024**3 else f"{v / MI:.0f}Mi"


def cpu(v):
    return f"{v:.1f}" if v >= 1 else f"{v * 1000:.0f}m"


def num(v):
    # KRR uses None for "not set" and "?" for "not enough data"
    return v if isinstance(v, (int, float)) else None


def rss_peak(prom, ns, pods, container):
    """7-day max RSS for this workload's pods, or None if Prometheus can't say."""
    if not prom or not pods:
        return None
    pod_re = "|".join(sorted({p["name"] for p in pods}))
    q = (f'max(max_over_time(container_memory_rss{{namespace="{ns}",'
         f'pod=~"{pod_re}",container="{container}"}}[7d]))')
    try:
        res = json.load(urllib.request.urlopen(
            f"{prom}/api/v1/query?" + urllib.parse.urlencode({"query": q}), timeout=60))
        return float(res["data"]["result"][0]["value"][1])
    except (OSError, ValueError, KeyError, IndexError):
        return None


def ignored(rules, ns, container, resource):
    # IGNORE entries look like "plex/*:memory" (namespace/container:resource)
    for rule in rules:
        target, _, res = rule.partition(":")
        if res in ("", resource) and fnmatch.fnmatch(f"{ns}/{container}", target):
            return True
    return False


def main(path):
    result = json.load(open(path))
    prom = os.environ.get("PROMETHEUS_URL")
    rules = [r.strip() for r in os.environ.get("IGNORE", "").split(",") if r.strip()]
    sections = {
        "No memory request (the scheduler counts these as zero)": [],
        "Memory request too low (RSS peak is well above it)": [],
        "Memory limit too tight (peak is within 15% of it, OOM risk)": [],
        "Memory over-requested": [],
        "CPU over-requested": [],
    }
    reclaim_mem = reclaim_cpu = 0.0

    for scan in result["scans"]:
        obj = scan["object"]
        ns, container = obj["namespace"], obj["container"]
        name = f"{ns}/{obj['name']}" + ("" if container == obj["name"] else f" ({container})")
        cur_req, cur_lim = obj["allocations"]["requests"], obj["allocations"]["limits"]
        rec = scan["recommended"]["requests"]

        rec_mem = num((rec.get("memory") or {}).get("value"))
        req_mem, lim_mem = num(cur_req.get("memory")), num(cur_lim.get("memory"))
        if rec_mem is not None and not ignored(rules, ns, container, "memory"):
            # What it really needs: RSS peak + 15%, when that's below KRR's working-set figure
            need = rec_mem
            rss = rss_peak(prom, ns, obj.get("pods"), container)
            if rss is not None:
                need = min(rec_mem, rss * 1.15)
            if req_mem is None:
                if need >= 128 * MI:
                    sections["No memory request (the scheduler counts these as zero)"].append(
                        (need, f"{name}: peak needs ~{mem(need)}"))
            elif need > req_mem * 1.3 and need - req_mem > 128 * MI:
                sections["Memory request too low (RSS peak is well above it)"].append(
                    (need - req_mem, f"{name}: {mem(req_mem)} → {mem(need)}"))
            elif req_mem > rec_mem * 2 and req_mem - rec_mem > 256 * MI:
                reclaim_mem += req_mem - rec_mem
                sections["Memory over-requested"].append(
                    (req_mem - rec_mem, f"{name}: {mem(req_mem)} → {mem(rec_mem)}"))
            # need is already peak + 15%, so above the limit = within 15% of it
            if lim_mem is not None and need > lim_mem:
                sections["Memory limit too tight (peak is within 15% of it, OOM risk)"].append(
                    (need - lim_mem, f"{name}: limit {mem(lim_mem)}, needs ~{mem(need)}"))

        rec_cpu = num((rec.get("cpu") or {}).get("value"))
        req_cpu = num(cur_req.get("cpu"))
        if (rec_cpu is not None and req_cpu is not None and not ignored(rules, ns, container, "cpu")
                and req_cpu > rec_cpu * 3 and req_cpu - rec_cpu > 0.2):
            reclaim_cpu += req_cpu - rec_cpu
            sections["CPU over-requested"].append(
                (req_cpu - rec_cpu, f"{name}: {cpu(req_cpu)} → {cpu(rec_cpu)} (p95)"))

    out = []
    for title, rows in sections.items():
        if not rows:
            continue
        rows.sort(reverse=True)
        out.append(f"*{title}*")
        out += [f"• {line}" for _, line in rows[:MAX_LINES]]
        if len(rows) > MAX_LINES:
            out.append(f"• …and {len(rows) - MAX_LINES} more")
        out.append("")

    header = ":straight_ruler: *Weekly resource right-sizing (KRR, last 7 days)*"
    if out:
        summary = (f"{sum(len(r) for r in sections.values())} findings; "
                   f"{mem(reclaim_mem)} memory and {cpu(reclaim_cpu)} CPU could be un-reserved. "
                   "Fix in charts/<app> in the argocd repo.")
        text = "\n".join([header, summary, ""] + out)
    else:
        text = f"{header}\nNothing to change: requests and limits match the last 7 days."
    if result.get("errors"):
        text += f"\n_KRR reported {len(result['errors'])} errors; see the job log._"

    url = os.environ.get("SLACK_WEBHOOK_URL")
    if not url:
        print(text)
        return
    req = urllib.request.Request(url, data=json.dumps({"text": text}).encode(),
                                 headers={"Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=30).read()
    print(text)


if __name__ == "__main__":
    main(sys.argv[1])
