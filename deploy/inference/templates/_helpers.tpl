{{- define "gptoss.validate" -}}
{{- $v := .Values -}}
{{- if not (has $v.mode (list "colocated" "pd")) }}{{ fail (printf "mode must be colocated or pd, got %q" $v.mode) }}{{ end }}
{{- if not (has $v.backend (list "vllm" "sim")) }}{{ fail (printf "backend must be vllm or sim, got %q" $v.backend) }}{{ end }}
{{- $router := index $v "llm-d-router-gateway" "router" -}}
{{- $app := ternary "gptoss-colocated" "gptoss-pd" (eq $v.mode "colocated") -}}
{{- $config := ternary "routing.yaml" "pd-config.yaml" (eq $v.mode "colocated") -}}
{{- if or (ne $router.modelServers.matchLabels.app $app) (ne $router.epp.pluginsConfigFile $config) }}
{{- fail (printf "mode %s needs router matchLabels app=%s and pluginsConfigFile=%s" $v.mode $app $config) }}
{{- end }}
{{- if eq $v.backend "vllm" }}
{{- $need := 0 -}}
{{- if eq $v.mode "colocated" }}
{{- $need = mul $v.colocated.replicas $v.colocated.tp -}}
{{- else }}
{{- $need = add (mul $v.prefill.replicas $v.prefill.tp) (mul $v.decode.replicas $v.decode.tp) -}}
{{- end }}
{{- if gt (int $need) (int $v.gpus) }}
{{- fail (printf "topology needs %d GPUs (sum of replicas*tp) but env has gpus=%d" (int $need) (int $v.gpus)) }}
{{- end }}
{{- end }}
{{- end -}}

{{/* Model server container. Args: root, port, kvRole ("", kv_producer, kv_consumer), tp. */}}
{{- define "gptoss.container" -}}
{{- $v := .root.Values -}}
{{- if eq $v.backend "sim" }}
- name: sim
  image: {{ $v.simImage }}
  args:
    - --model={{ $v.servedModelName }}
    - --port={{ .port }}
    - --latency-calculator=constant
    - --time-to-first-token=200ms
    {{- if eq .kvRole "kv_consumer" }}
    # Replaces time-to-first-token when the prompt KV comes from the prefill pod.
    - --kv-cache-transfer-latency=50ms
    {{- end }}
    - --inter-token-latency=20ms
    - --max-num-seqs=64
    - --max-model-len=16384
    - --time-factor-under-load=2.0
  ports:
    - name: http
      containerPort: {{ .port }}
  readinessProbe:
    httpGet:
      path: /health
      port: http
  resources:
    requests:
      cpu: 500m
      memory: 256Mi
    limits:
      cpu: "2"
      memory: 1Gi
{{- else }}
- name: vllm
  image: {{ $v.vllmImage }}
  args:
    - /models/gpt-oss-120b
    - --served-model-name={{ $v.servedModelName }}
    - --tensor-parallel-size={{ .tp }}
    - --max-model-len=16384
    - --max-num-seqs=64
    # ~61 GB MXFP4 weights fit one 80 GB H100; the vLLM recipe suggests 0.95 at TP=1 to avoid OOM.
    - --gpu-memory-utilization=0.95
    - --disable-access-log-for-endpoints=/health,/metrics,/v1/models
    - --block-size=128
    - --no-disable-hybrid-kv-cache-manager
    - --shutdown-timeout=45
    - --host=0.0.0.0
    - --port={{ .port }}
    {{- if .kvRole }}
    - '--kv-transfer-config={"kv_connector":"NixlConnector","kv_role":"{{ .kvRole }}","kv_buffer_device":"cuda","kv_connector_extra_config":{"backends":["UCX"]}}'
    {{- end }}
  env:
    - name: HF_HUB_OFFLINE
      value: "1"
    {{- if .kvRole }}
    - name: VLLM_NIXL_SIDE_CHANNEL_HOST
      valueFrom:
        fieldRef:
          fieldPath: status.podIP
    {{- end }}
  ports:
    - name: http
      containerPort: {{ .port }}
    {{- if .kvRole }}
    - name: nixl
      containerPort: 5600
    {{- end }}
  startupProbe:
    httpGet:
      path: /v1/models
      port: http
    periodSeconds: 30
    timeoutSeconds: 5
    failureThreshold: 80
  readinessProbe:
    httpGet:
      path: /v1/models
      port: http
    periodSeconds: 10
    timeoutSeconds: 5
    failureThreshold: 3
  livenessProbe:
    httpGet:
      path: /health
      port: http
    periodSeconds: 30
    timeoutSeconds: 5
    failureThreshold: 5
  resources:
    requests:
      cpu: "8"
      memory: 64Gi
      nvidia.com/gpu: {{ .tp }}
    limits:
      cpu: "16"
      memory: 160Gi
      nvidia.com/gpu: {{ .tp }}
  volumeMounts:
    - name: models
      mountPath: /models/gpt-oss-120b
      readOnly: true
    - name: shared-memory
      mountPath: /dev/shm
{{- end }}
{{- end -}}

{{- define "gptoss.volumes" -}}
{{- if eq .Values.backend "vllm" }}
volumes:
  - name: models
    hostPath:
      path: {{ .Values.model.hostPath }}
      type: Directory
  - name: shared-memory
    emptyDir:
      medium: Memory
      sizeLimit: 8Gi
{{- end }}
{{- end -}}
