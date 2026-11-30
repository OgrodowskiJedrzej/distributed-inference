# Inference server

An infrastructure project for distributed LLM serving on Kubernetes. I built this project to learn how distributed inference work.

## Architecture

The current stack combines a Go API gateway, llm-d routing, vLLM workers,
Redis admission control, and optional external KV caching through LMCache.

```mermaid
flowchart TB
    client["Client"]

    subgraph eks ["Target architecture: Kubernetes on EKS"]
        gateway["Go Gateway"]
        router["llm-d Router: prefill and decode selection"]
        redis["Redis: rate limiting"]
        cache["LMCache: optional prefix reuse"]
        observability["Observability: Prometheus, Grafana, Alloy, Loki"]

        subgraph gpuNode ["One node: 4 GPUs"]
            subgraph prefillWorkers ["Prefill workers: 1 Pod"]
                prefill["vLLM + GPT-OSS-120B: 2 GPUs, TP=2"]
            end
            subgraph decodeWorkers ["Decode workers: 1 Pod"]
                sidecar["Decode routing sidecar"]
                decode["vLLM + GPT-OSS-120B: 2 GPUs, TP=2"]
            end
        end

        gateway --> router
        router --> sidecar
        sidecar -->|Prefill request| prefill
        sidecar -->|Generate response| decode
        prefill -->|NIXL KV transfer| decode
        gateway --- redis
        prefill -.->|Optional prefix cache| cache
        router -.-> observability
    end

    client --> gateway
```

The project explores how to design, deploy, and benchmark distributed LLM
inference systems. A Go gateway handles model policies and rate
limiting, while llm-d routes requests to vLLM workers. Experiments cover external
KV-cache reuse with LMCache, worker replacement, and metrics-driven autoscaling
with KEDA.

Prometheus and Grafana expose service and worker metrics. Alloy collects Pod
logs and forwards them to Loki.

AWS infrastructure is defined with Terraform for Amazon EKS, including networking,
CPU/GPU node groups, and an ECR repository. The diagram shows the planned
GPT-OSS-120B deployment on one four-GPU node: separate prefill and decode workers,
each holding a complete model replica sharded across two GPUs. This GPU/P/D
configuration still requires implementation and validation; current serving
profiles use mock workers or ARM64 CPU vLLM.

## Experiments

Experiments will be redesigned once the GPU deployment runs: colocated versus
prefill/decode serving of GPT-OSS-120B, and LMCache on GPU workers.
