#!/usr/bin/env bash
# Usage: KUBE_CONTEXT=<ctx> deploy/install.sh <env> <topology>
#   env:      basename in deploy/inference/envs/       (kind, lambda)
#   topology: basename in deploy/inference/topologies/ (colocated-2x-tp1, pd-1p1d-tp1, ...)
set -euo pipefail

# Supported Kubernetes <= 1.34: Envoy Gateway v1.8.1 CRD is rejected by 1.37. For kind: kind create cluster --image kindest/node:v1.34.0
GATEWAY_API_VERSION=v1.7.0
GAIE_VERSION=v1.6.2
ENVOY_GATEWAY_VERSION=v1.8.1
ENVOY_AI_GATEWAY_VERSION=v0.7.0

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/deploy/inference"
usage() {
  echo "usage: KUBE_CONTEXT=<ctx> $0 <env> <topology>" >&2
  echo "  envs:       $(cd "$CHART/envs" && ls | sed 's/\.yaml$//' | tr '\n' ' ')" >&2
  echo "  topologies: $(cd "$CHART/topologies" && ls | sed 's/\.yaml$//' | tr '\n' ' ')" >&2
  exit 2
}
[ $# -eq 2 ] && [ -n "${KUBE_CONTEXT:-}" ] || usage
ENV=$1
TOPOLOGY=$2
[ -f "$CHART/envs/$ENV.yaml" ] && [ -f "$CHART/topologies/$TOPOLOGY.yaml" ] || usage

CTX=$KUBE_CONTEXT
GW_DIR="$ROOT/deploy/platform/gateway"
PROXY_SELECTOR=gateway.envoyproxy.io/owning-gateway-name=llm-d-inference-gateway

k() { kubectl --context "$CTX" "$@"; }
h() { helm --kube-context "$CTX" "$@"; }

echo "kube context: $CTX"
echo "env:          $ENV"
echo "topology:     $TOPOLOGY"

echo "==> Gateway API CRDs $GATEWAY_API_VERSION"
k apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"

echo "==> Inference Extension CRDs $GAIE_VERSION"
k apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/${GAIE_VERSION}/manifests.yaml"

echo "==> Rate-limit Redis"
k apply -f "https://raw.githubusercontent.com/envoyproxy/ai-gateway/${ENVOY_AI_GATEWAY_VERSION}/examples/token_ratelimit/redis.yaml"

echo "==> Envoy Gateway CRDs $ENVOY_GATEWAY_VERSION"
helm template eg-crds oci://docker.io/envoyproxy/gateway-crds-helm --version "$ENVOY_GATEWAY_VERSION" \
  --set crds.gatewayAPI.enabled=false --set crds.envoyGateway.enabled=true \
  | grep -v '^Pulled:' | grep -v '^Digest:' | k apply --server-side -f -

echo "==> Envoy Gateway $ENVOY_GATEWAY_VERSION"
h upgrade -i eg oci://docker.io/envoyproxy/gateway-helm --version "$ENVOY_GATEWAY_VERSION" \
  -n envoy-gateway-system --create-namespace --skip-crds -f "$GW_DIR/envoy-gateway-values.yaml"
k apply -f "$GW_DIR/rbac.yaml"
k wait --for=condition=Available deployment/envoy-gateway -n envoy-gateway-system --timeout=5m

echo "==> Envoy AI Gateway $ENVOY_AI_GATEWAY_VERSION"
h upgrade -i envoy-ai-gateway-crd oci://docker.io/envoyproxy/ai-gateway-crds-helm --version "$ENVOY_AI_GATEWAY_VERSION" \
  -n envoy-ai-gateway-system --create-namespace
h upgrade -i envoy-ai-gateway oci://docker.io/envoyproxy/ai-gateway-helm --version "$ENVOY_AI_GATEWAY_VERSION" \
  -n envoy-ai-gateway-system --create-namespace
k wait --for=condition=Available deployment/ai-gateway-controller -n envoy-ai-gateway-system --timeout=5m

echo "==> Namespace inference"
k create namespace inference --dry-run=client -o yaml | k apply -f -

echo "==> Gateway"
k apply -f "$GW_DIR/gateway.yaml"
if [ "$ENV" = kind ]; then
  echo "==> Rate limit"
  k apply -f "$GW_DIR/rate-limit.yaml"
fi

echo "==> gpt-oss ($ENV, $TOPOLOGY)"
helm dependency build "$CHART"
# Rerunning with another topology replaces it; Deployments of the previous mode are removed.
h upgrade -i gpt-oss "$CHART" -n inference \
  -f "$CHART/envs/$ENV.yaml" -f "$CHART/topologies/$TOPOLOGY.yaml"

echo "==> Waiting for Envoy proxy pods"
for _ in $(seq 1 60); do
  [ -n "$(k get pod -n envoy-gateway-system -l "$PROXY_SELECTOR" -o name)" ] && break
  sleep 5
done
k wait --for=condition=Ready pod -n envoy-gateway-system -l "$PROXY_SELECTOR" --timeout=5m

cat <<EOF

Gateway ready (model servers may still be loading: kubectl --context $CTX -n inference get pods -w). To reach it:
  kubectl --context $CTX port-forward -n envoy-gateway-system svc/llm-d-inference-gateway 8080:80
  curl http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \\
    -d '{"model":"gpt-oss-120b","messages":[{"role":"user","content":"Hello"}]}'
EOF
