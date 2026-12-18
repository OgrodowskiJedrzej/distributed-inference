# Inference server

An infrastructure project for distributed LLM serving on Kubernetes. I built this project to learn how distributed inference work.

## Architecture

The stack is built from standard components: Envoy AI Gateway at the edge,
the llm-d endpoint picker for prefill/decode-aware routing through the Gateway API
Inference Extension, and vLLM workers that move KV cache over NIXL.

```mermaid
flowchart TB
    client["Client: OpenAI-compatible API"]

    subgraph cluster ["Target architecture: one Kubernetes cluster"]
        gateway["Envoy AI Gateway: routing by model, token and request rate limits"]
        redis["Redis: rate limit counters"]
        epp["llm-d endpoint picker (ext_proc): selects prefill and decode Pods"]
        cache["LMCache: optional shared KV cache"]
        observability["Observability: Prometheus, Grafana, Alloy, Loki"]

        subgraph pool ["InferencePool: one node, 4 GPUs"]
            subgraph prefillWorkers ["Prefill Pod"]
                prefill["vLLM + GPT-OSS-120B: 2 GPUs, TP=2"]
            end
            subgraph decodeWorkers ["Decode Pod"]
                sidecar["Routing sidecar"]
                decode["vLLM + GPT-OSS-120B: 2 GPUs, TP=2"]
            end
        end

        gateway <-->|Pick endpoints| epp
        gateway --- redis
        gateway -->|Request to decode Pod| sidecar
        sidecar -->|Prefill request| prefill
        sidecar -->|Generate response| decode
        prefill -->|NIXL KV transfer| decode
        prefill -.->|Optional KV offload| cache
        epp -.-> observability
    end

    client --> gateway
```

The project explores how to design, deploy, and benchmark distributed LLM
inference systems. Envoy AI Gateway routes requests by model name and enforces
global request and token rate limits. For each request, the llm-d endpoint picker
selects a prefill Pod and a decode Pod. The routing sidecar in the decode Pod
runs prefill remotely, then decodes from the transferred KV cache.

The repository also contains an LMCache setup for an external KV cache and a
KEDA autoscaling component. Both target the CPU-only kind setup.

Prometheus and Grafana expose service and worker metrics. Alloy collects Pod
logs and forwards them to Loki.

AWS infrastructure for Amazon EKS is defined with Terraform: networking, CPU and
GPU node groups, and an S3 bucket for model weights. The diagram shows the
planned GPT-OSS-120B deployment on one four-GPU node: separate prefill and decode
workers, each holding a complete model replica sharded across two GPUs.

The measured runs used a smaller setup: one 2x H100 VM, one GPU per vLLM
instance (TP=1). Those runs sent traffic straight to the llm-d endpoint picker
in standalone mode, not through Envoy AI Gateway. See the experiment below.

## Experiment: colocated vs prefill/decode serving

Question: on the same two GPUs, does running prefill and decode on separate vLLM
instances improve latency for GPT-OSS-120B?

### Setup

- **Hardware.** One rented VM with 2x H100 80 GB SXM, connected by NVLink, running
  single-node k3s.
- **Model.** `openai/gpt-oss-120b` (MXFP4) on vLLM.
  - Settings: TP=1, `--max-model-len 16384`, `--max-num-seqs 64`,
    `--gpu-memory-utilization 0.95`.
  - Each GPU holds a full replica: 61.8 GiB of weights plus 11.6 GiB of KV cache
    (168,557 tokens).
- **Colocated.** Two replicas, routed by the llm-d EPP with queue and
  KV-cache-utilization scorers.
- **Prefill/decode (P/D).** One prefill and one decode instance.
  - The llm-d disaggregates every
    request.
  - The decode pod runs the llm-d routing sidecar.
  - KV moves over NIXL.
- **Load.** inference-perf sends open-loop Poisson arrivals in 5 stages of
  90 s each. Prompts are random, with fixed input and output lengths, streaming,
  and `ignore_eos`. Two workloads:
  - prefill-heavy: 8192 input / 256 output tokens;
  - decode-heavy: 1024 / 1024.
- **Goodput.** Requests per second with TTFT ≤ 500 ms and TPOT ≤ 40 ms.

### Results

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="benchmarks/figures/pd-vs-colocated-dark.png">
  <img alt="Two panels. Left: on the prefill-heavy workload, colocated ITL p99 rises to 172 ms at 4 req/s, while P/D stays near 20 ms. Right: on the decode-heavy workload, colocated output reaches 5.0k tokens/s at 6 req/s, while P/D levels off at about 2.8k." src="benchmarks/figures/pd-vs-colocated-light.png">
</picture>

P/D removes the ITL spikes that long prefills cause in the colocated setup
(left). With a 1:1 split, it delivers about half the colocated decode
throughput (right). The tables below have the exact values.

Prefill-heavy, 8192 input / 256 output tokens:

| Rate (req/s) | TTFT p50 colocated | TTFT p50 P/D | ITL p99 colocated | ITL p99 P/D | Goodput colocated | Goodput P/D |
|---|---|---|---|---|---|---|
| 0.5 | 242 ms | 1.05 s | 7.9 ms | 8.5 ms | 0.66 | 0 |
| 1 | 244 ms | 1.84 s | 10.9 ms | 13.4 ms | 0.99 | 0 |
| 2 | 255 ms | 40.5 s | 19.6 ms | 24.5 ms | 1.84 | 0 |
| 3 | 325 ms | 75.0 s | **154 ms** | 21.1 ms | 2.57 | 0 |
| 4 | 350 ms | 113 s | **172 ms** | 18.2 ms | 2.67 | 0 |

Decode-heavy, 1024 input / 1024 output tokens:

| Rate (req/s) | TTFT p50 colocated | TTFT p50 P/D | TPOT p50 colocated | TPOT p50 P/D | Output tok/s colocated | Output tok/s P/D | Goodput colocated | Goodput P/D |
|---|---|---|---|---|---|---|---|---|
| 0.5 | 71 ms | 217 ms | 5.6 ms | 8.4 ms | 521 | 551 | 0.45 | 0.54 |
| 1 | 76 ms | 237 ms | 8.0 ms | 12.0 ms | 924 | 1071 | 0.90 | 0.98 |
| 2 | 83 ms | 260 ms | 13.1 ms | 15.9 ms | 2184 | 1768 | 1.97 | 1.73 |
| 4 | 105 ms | 6.6 s | 20.5 ms | 19.6 ms | 3511 | 2941 | 2.54 | 0.49 |
| 6 | 136 ms | 35.7 s | 21.8 ms | 19.7 ms | **5010** | 2762 | **3.60** | 0.14 |

**KV transfer.**

- Per-token size: 37.4 KB, measured from the NIXL metrics. The sum: 18
  full-attention layers × K and V × 8 KV heads × 64 dims × 2 bytes. The
  sliding-window layers add little.
- An 8192-token prompt therefore moves 306 MB of KV.

### Findings

1. **Disaggregation removes prefill-decode interference.** On 8k prompts at
   3-4 req/s, colocated ITL p99 rises to 154-172 ms because long prefills stall
   the decode batch. P/D decode stays at 18-21 ms.
2. **The KV transfer path decides whether P/D pays off.**
   - Over TCP, each 8k request spent about 0.8 s in transfer.
   - Above about 1.3 req/s, transfers queued and TTFT grew to 40-113 s.
   - Over NVLink, the same 306 MB should take a few milliseconds. This is an
     estimate; I did not measure it.
3. **The prefill:decode ratio must match the workload.**
   - At 1:1 on decode-heavy traffic, the prefill GPU sits mostly idle and decode
     has half the colocated capacity.
   - P/D saturated at about 4 req/s and peaked at 2.9k tok/s, against 5.0k tok/s
     for colocated.
   - This traffic needs more decode instances (for example 1P:3D) or colocated
     serving.

### Limitations

- With 2 GPUs I could only test the 1:1 ratio, with no xPyD sweep.
- Random prompts mean no prefix-cache reuse, and LMCache was not used.
- In colocated 1k/1k at 0.5 req/s, TTFT p90 and p99 (1.4 s and 5.4 s) include the
  first requests after startup.

### Next steps

- Sweep xPyD ratios on 8 GPUs.
