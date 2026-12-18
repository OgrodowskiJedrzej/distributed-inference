#!/usr/bin/env bash
# Prepares a Lambda multi-GPU VM, e.g. 2x H100 or 8x A100 (Ubuntu 22.04, NVIDIA driver + Container Toolkit preinstalled)
# as a single-node k3s cluster for the GPT-OSS-120B experiment. Run from the repo root.
set -euo pipefail

# Envoy Gateway v1.8.1 CRDs are rejected by Kubernetes 1.37; see deploy/platform/gateway/install.sh.
K3S_VERSION=v1.34.13+k3s1
DEVICE_PLUGIN_VERSION=0.20.2
MONITORING_CHART_VERSION=92.16.1
MODEL_REVISION=b5c939de8f754692c1647ca79fbf85e8c1e70f8a
MODEL_DIR=/data/models/gpt-oss-120b
VLLM_IMAGE=docker.io/vllm/vllm-openai:v0.31.0
SIDECAR_IMAGE=ghcr.io/llm-d/llm-d-router-disagg-sidecar:v1.0.0

echo "== k3s $K3S_VERSION"
if ! command -v k3s >/dev/null; then
  # Traefik's ServiceLB would hold node ports 80/443 and block the Envoy Gateway LoadBalancer.
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=$K3S_VERSION \
    INSTALL_K3S_EXEC="--default-runtime nvidia --disable traefik --write-kubeconfig-mode 644" sh -
fi
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
until kubectl get nodes >/dev/null 2>&1; do sleep 2; done
kubectl wait --for=condition=Ready node --all --timeout=180s

echo "== helm"
if ! command -v helm >/dev/null; then
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
fi

echo "== model download (background) -> $MODEL_DIR"
if ! command -v hf >/dev/null; then
  python3 -m pip install --user -U huggingface_hub
  export PATH=$HOME/.local/bin:$PATH
fi
sudo mkdir -p "$MODEL_DIR"
sudo chown "$USER" "$MODEL_DIR"
DOWNLOAD_LOG=$HOME/model-download.log
# original/ and metal/ are alternative checkpoint formats vLLM does not load.
hf download openai/gpt-oss-120b --revision "$MODEL_REVISION" --local-dir "$MODEL_DIR" \
  --exclude 'original/*' --exclude 'metal/*' >"$DOWNLOAD_LOG" 2>&1 &
DOWNLOAD_PID=$!
sleep 5
if ! kill -0 "$DOWNLOAD_PID" 2>/dev/null; then
  echo "model download exited early:" >&2
  tail -n 20 "$DOWNLOAD_LOG" >&2
  exit 1
fi

echo "== nvidia device plugin $DEVICE_PLUGIN_VERSION"
# The DaemonSet's node affinity expects labels normally set by NFD/GFD, which plain k3s lacks.
kubectl label node --all nvidia.com/gpu.present=true --overwrite
helm upgrade --install nvdp nvidia-device-plugin \
  --repo https://nvidia.github.io/k8s-device-plugin --version "$DEVICE_PLUGIN_VERSION" \
  --namespace nvidia-device-plugin --create-namespace --wait
EXPECTED_GPUS=${EXPECTED_GPUS:-$(nvidia-smi -L | wc -l)}
echo "expected nvidia.com/gpu: $EXPECTED_GPUS"
GPUS=
for _ in $(seq 1 60); do
  GPUS=$(kubectl get nodes -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}')
  [ "$GPUS" = "$EXPECTED_GPUS" ] && break
  sleep 5
done
echo "allocatable nvidia.com/gpu: ${GPUS:-none}"
[ "$GPUS" = "$EXPECTED_GPUS" ] || { echo "expected $EXPECTED_GPUS GPUs" >&2; exit 1; }

echo "== kube-prometheus-stack $MONITORING_CHART_VERSION"
# values-local.yaml caps Prometheus at 512Mi, too small for a day of vLLM histograms.
helm upgrade --install monitoring oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack \
  --version "$MONITORING_CHART_VERSION" --namespace monitoring --create-namespace \
  --values deploy/observability/prometheus/values-local.yaml \
  --set prometheus.prometheusSpec.resources.limits.memory=8Gi \
  --set prometheus.prometheusSpec.resources.requests.memory=2Gi \
  --wait --timeout 10m

echo "== namespace inference, InferencePool CRDs"
kubectl create namespace inference --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.6.2/v1-manifests.yaml

echo "== pre-pull images"
sudo k3s ctr -n k8s.io images pull "$VLLM_IMAGE"
sudo k3s ctr -n k8s.io images pull "$SIDECAR_IMAGE"

echo "== waiting for model download (log: $DOWNLOAD_LOG)"
wait "$DOWNLOAD_PID"
du -sh "$MODEL_DIR"

cat <<'EOF'

Setup done. Next steps (from repo root):
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
  kubectl apply -f deploy/lambda/colocated.yaml -f deploy/lambda/pd.yaml -f deploy/lambda/podmonitor.yaml
  CHART=oci://ghcr.io/llm-d/charts/llm-d-router-standalone@sha256:c1d1af55382ef1097188d188070385c6de02b771f34681678e658a59e975024c
  helm upgrade --install llmd "$CHART" -n inference -f deploy/llm-d/values.yaml -f deploy/llm-d/values-lambda-colocated.yaml
  helm upgrade --install llmd-pd "$CHART" -n inference -f deploy/llm-d/values.yaml -f deploy/llm-d/values-pd.yaml
  kubectl -n inference get pods -w   # model load takes several minutes
  KUBE_CONTEXT=default TARGET_URL=http://llmd-epp.inference:8081 WORKER_SELECTOR=app=gptoss-colocated \
    benchmarks/run.sh benchmarks/scenarios/gpu-isl8k-osl256.yaml colocated-isl8k
  KUBE_CONTEXT=default TARGET_URL=http://llmd-pd-epp.inference:8081 WORKER_SELECTOR=app=gptoss-pd \
    benchmarks/run.sh benchmarks/scenarios/gpu-isl8k-osl256.yaml pd-isl8k
EOF
