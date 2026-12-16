#!/usr/bin/env bash
# Renders charts/kube-prometheus-stack/templates/homelab-rules.yaml (just its {{` `}}
# escapes, no helm needed) and runs the unit tests in tests/rules-test.yaml.
# Needs python3 with PyYAML and promtool (from any Prometheus release tarball).
set -euo pipefail
cd "$(dirname "$0")"
python3 - ../kube-prometheus-stack/templates/homelab-rules.yaml /tmp/homelab-rules.yaml <<'PY'
import re, sys, yaml
src = open(sys.argv[1]).read()
src = re.sub(r"\{\{`(.*?)`\}\}", lambda m: m.group(1), src, flags=re.S)
src = src.replace("{{ .Release.Namespace }}", "kube-prometheus-stack")
yaml.safe_dump({"groups": yaml.safe_load(src)["spec"]["groups"]}, open(sys.argv[2], "w"), sort_keys=False, width=1000)
PY
promtool check rules /tmp/homelab-rules.yaml
promtool test rules tests/rules-test.yaml
