#!/usr/bin/env bash
# Usage: KUBE_CONTEXT=<ctx> deploy/platform/gateway/install.sh <colocated|pd>
set -euo pipefail

# Supported Kubernetes <= 1.34: Envoy Gateway v1.8.1 CRD is rejected by 1.37. For kind: kind create cluster --image kindest/node:v1.34.0
GATEWAY_API_VERSION=v1.7.0
GAIE_VERSION=v1.6.2
ENVOY_GATEWAY_VERSION=v1.8.1
ENVOY_AI_GATEWAY_VERSION=v0.7.0
ROUTER_CHART_VERSION=v1.1.0

usage() { echo "usage: KUBE_CONTEXT=<ctx> $0 <colocated|pd>" >&2; exit 2; }
[ $# -eq 1 ] && [ -n "${KUBE_CONTEXT:-}" ] || usage
TOPOLOGY=$1
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
VALUES=(-f "$ROOT/deploy/llm-d/values-gateway.yaml")
case "$TOPOLOGY" in
  colocated) DEFAULT_LABEL=inference-sim ;;
  pd) DEFAULT_LABEL=sim-pd; VALUES+=(-f "$ROOT/deploy/llm-d/values-pd.yaml") ;;
  *) usage ;;
esac

CTX=$KUBE_CONTEXT
MODEL_LABEL=${MODEL_LABEL:-$DEFAULT_LABEL}
GW_DIR="$ROOT/deploy/platform/gateway"
PROXY_SELECTOR=gateway.envoyproxy.io/owning-gateway-name=llm-d-inference-gateway

k() { kubectl --context "$CTX" "$@"; }
h() { helm --kube-context "$CTX" "$@"; }

echo "kube context: $CTX"
echo "topology:     $TOPOLOGY (model label app=$MODEL_LABEL)"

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

echo "==> llm-d router $ROUTER_CHART_VERSION"
h upgrade -i llmd oci://ghcr.io/llm-d/charts/llm-d-router-gateway --version "$ROUTER_CHART_VERSION" -n inference \
  "${VALUES[@]}" \
  --set router.modelServers.matchLabels.app="$MODEL_LABEL"

echo "==> Gateway and rate limit"
k apply -f "$GW_DIR/gateway.yaml" -f "$GW_DIR/rate-limit.yaml"

echo "==> Waiting for Envoy proxy pods"
for _ in $(seq 1 60); do
  [ -n "$(k get pod -n envoy-gateway-system -l "$PROXY_SELECTOR" -o name)" ] && break
  sleep 5
done
k wait --for=condition=Ready pod -n envoy-gateway-system -l "$PROXY_SELECTOR" --timeout=5m

SVC=$(k get svc -n envoy-gateway-system -l "$PROXY_SELECTOR" -o jsonpath='{.items[0].metadata.name}')
cat <<EOF

Gateway ready. To reach it:
  kubectl --context $CTX port-forward -n envoy-gateway-system svc/$SVC 8080:80
  curl http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \\
    -d '{"model":"openai/gpt-oss-120b","messages":[{"role":"user","content":"Hello"}]}'
EOF
