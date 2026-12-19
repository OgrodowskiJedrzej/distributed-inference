#!/usr/bin/env bash
# Usage: benchmarks/run.sh <scenario.yaml> <run-name>
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 <scenario.yaml> <run-name>" >&2
  exit 2
fi
SCENARIO=$1
RUN_NAME=$2
[ -f "$SCENARIO" ] || { echo "scenario not found: $SCENARIO" >&2; exit 2; }

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CTX=${KUBE_CONTEXT:-$(kubectl config current-context)}
NAMESPACE=${NAMESPACE:-inference}
TARGET_URL=${TARGET_URL:-http://llm-d-inference-gateway.envoy-gateway-system:80}
PROMETHEUS_URL=${PROMETHEUS_URL:-http://monitoring-kube-prometheus-prometheus.monitoring:9090}
WORKER_SELECTOR=${WORKER_SELECTOR:-app in (gptoss-colocated,gptoss-pd)}
POD_TEMPLATE="$ROOT/benchmarks/k8s/inference-perf-pod.yaml"
# Sum of stage durations plus margin for image pull, tokenizer download and data generation.
TIMEOUT_SECONDS=${TIMEOUT_SECONDS:-$(awk '/^ *duration:/ {s += $2} END {print s + 900}' "$SCENARIO")}

k() { kubectl --context "$CTX" -n "$NAMESPACE" "$@"; }

echo "kube context: $CTX"
echo "namespace:    $NAMESPACE"
echo "target:       $TARGET_URL"

DAY=$(date -u +%Y%m%d)
mkdir -p "$ROOT/artifacts/runs"
OUT=
for i in $(seq 1 99); do
  candidate="$ROOT/artifacts/runs/$RUN_NAME-$DAY-$(printf %02d "$i")"
  if [ ! -e "$candidate" ]; then OUT=$candidate; break; fi
done
[ -n "$OUT" ] || { echo "no free run index for $RUN_NAME-$DAY" >&2; exit 1; }
mkdir "$OUT"  # no -p: fails instead of reusing an existing dir
echo "output:       $OUT"

NAME=$(echo "inference-perf-$(basename "$OUT")" | tr 'A-Z_.' 'a-z--' | cut -c1-63)
TMP=$(mktemp -d)
cleanup() {
  k delete pod "$NAME" --ignore-not-found --wait=false >/dev/null || true
  k delete configmap "$NAME" --ignore-not-found >/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

cp "$SCENARIO" "$OUT/scenario.yaml"
RUN_START=$(date -u +%Y-%m-%dT%H:%M:%SZ)

k create configmap "$NAME" --from-file=config.yml="$SCENARIO" >/dev/null
sed -e "s|__NAME__|$NAME|g" -e "s|__NAMESPACE__|$NAMESPACE|g" \
  -e "s|__TARGET_URL__|$TARGET_URL|g" -e "s|__PROMETHEUS_URL__|$PROMETHEUS_URL|g" \
  "$POD_TEMPLATE" | kubectl --context "$CTX" apply -f - >/dev/null
echo "pod $NAME created; waiting up to ${TIMEOUT_SECONDS}s for results"

DEADLINE=$(( $(date +%s) + TIMEOUT_SECONDS ))
until k exec "$NAME" -- test -f /results/done >/dev/null 2>&1; do
  PHASE=$(k get pod "$NAME" -o jsonpath='{.status.phase}')
  if [ "$PHASE" = Failed ] || [ "$PHASE" = Succeeded ] || [ "$(date +%s)" -ge "$DEADLINE" ]; then
    echo "no results: pod phase $PHASE (e.g. OOMKilled or image pull failure), or timed out" >&2
    k get pod "$NAME" -o jsonpath='{.status.containerStatuses[0].state}' >&2 || true
    echo >&2
    k logs "$NAME" > "$OUT/inference-perf.log" 2>&1 || true
    exit 1
  fi
  sleep 10
done
RUN_END=$(date -u +%Y-%m-%dT%H:%M:%SZ)

k cp "$NAME:/results" "$OUT/results" >/dev/null
k logs "$NAME" > "$OUT/inference-perf.log"
EXIT_CODE=$(cat "$OUT/results/exit_code")

k get pod "$NAME" -o json > "$TMP/perf-pod.json"
k get pods -l "$WORKER_SELECTOR" -o json > "$TMP/workers.json"
kubectl --context "$CTX" get nodes -o json > "$TMP/nodes.json"

GIT_SHA=$(git -C "$ROOT" rev-parse HEAD)
GIT_DIRTY=$([ -n "$(git -C "$ROOT" status --porcelain)" ] && echo true || echo false)

export CTX NAMESPACE TARGET_URL PROMETHEUS_URL WORKER_SELECTOR RUN_START RUN_END EXIT_CODE GIT_SHA GIT_DIRTY TMP
python3 - > "$OUT/metadata.json" <<'EOF'
import json, os

e = os.environ
load = lambda name: json.load(open(os.path.join(e["TMP"], name)))
perf = load("perf-pod.json")
workers = load("workers.json")["items"]
nodes = {n["metadata"]["name"]: n["metadata"]["labels"] for n in load("nodes.json")["items"]}

def containers(pod):
    statuses = {s["name"]: s for s in pod["status"].get("containerStatuses", [])}
    return [{
        "name": c["name"],
        "image": c["image"],
        "image_id": statuses.get(c["name"], {}).get("imageID"),
        "command": c.get("command"),
        "args": c.get("args"),
    } for c in pod["spec"]["containers"]]

used_nodes = sorted({p["spec"].get("nodeName") for p in workers + [perf]} - {None})
print(json.dumps({
    "git_sha": e["GIT_SHA"],
    "git_dirty": e["GIT_DIRTY"] == "true",
    "kube_context": e["CTX"],
    "namespace": e["NAMESPACE"],
    "target_url": e["TARGET_URL"],
    "prometheus_url": e["PROMETHEUS_URL"],
    "inference_perf": {"pod": perf["metadata"]["name"], "node": perf["spec"].get("nodeName"),
                       "containers": containers(perf)},
    "worker_selector": e["WORKER_SELECTOR"],
    "workers": [{"pod": p["metadata"]["name"], "node": p["spec"].get("nodeName"), "containers": containers(p)}
                for p in workers],
    "nodes": [{"name": n, "instance_type": nodes.get(n, {}).get("node.kubernetes.io/instance-type")}
              for n in used_nodes],
    "run_start_utc": e["RUN_START"],
    "run_end_utc": e["RUN_END"],
    "inference_perf_exit_code": int(e["EXIT_CODE"]),
}, indent=2))
EOF

echo "results in $OUT (inference-perf exit code $EXIT_CODE)"
[ "$EXIT_CODE" -eq 0 ] || exit 1
