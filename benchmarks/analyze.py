import csv
import json
import sys
from pathlib import Path

# Goodput tiers: a request is good if it succeeded and met both TTFT and TPOT thresholds (seconds).
SLO_TIERS = {
    "relaxed": {"ttft": 2.0, "tpot": 0.100},
    "interactive": {"ttft": 0.5, "tpot": 0.040},
}
PERCENTILES = (50, 90, 99)
LATENCIES = ("ttft", "tpot", "itl", "e2e")
# inference-perf marks requests still in flight at stage end with this error type.
CANCELLED = "StageTeardownCancelled"


def percentile(values, p):
    # Linear interpolation between closest ranks (numpy's default "linear" method).
    if not values:
        return None
    xs = sorted(values)
    k = (len(xs) - 1) * p / 100
    lo = int(k)
    hi = min(lo + 1, len(xs) - 1)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def find_one(run_dir, name):
    matches = sorted(Path(run_dir).rglob(name))
    if not matches:
        sys.exit(f"{run_dir}: no {name} found")
    return matches[0]


def target_rates(reports_dir):
    rates = {}
    for path in reports_dir.glob("stage_*_lifecycle_metrics.json"):
        stage = int(path.name.split("_")[1])
        rates[stage] = json.loads(path.read_text()).get("load_summary", {}).get("requested_rate")
    return rates


def analyze_stage(stage, reqs, target_rps):
    ok = [r for r in reqs if r["error"] is None]
    if any("computed_metrics" not in r for r in ok):
        sys.exit("per-request entries lack computed_metrics; run with "
                 "--report.request_lifecycle.per_request_fields.computed_metrics true")
    m = [r["computed_metrics"] for r in ok]

    # Same windows as inference-perf: send rate is (n - 1) gaps over the send span; throughput uses
    # the span of answered requests (cancelled ones would stretch it by the teardown grace period).
    starts = [r["start_time"] for r in reqs]
    send_span = max(starts) - min(starts)
    achieved = (len(reqs) - 1) / send_span if send_span > 0 else None
    answered = [r for r in reqs if not (r["error"] and r["error"].get("error_type") == CANCELLED)] or reqs
    window = max(r["end_time"] for r in answered) - min(r["start_time"] for r in answered)
    per_s = lambda x: x / window if window > 0 else None

    values = {
        "ttft": [x["time_to_first_token"] for x in m if x["time_to_first_token"] is not None],
        "tpot": [x["time_per_output_token"] for x in m if x["time_per_output_token"] is not None],
        "itl": [d for x in m for d in x["inter_token_latencies"]],
        "e2e": [x["request_latency"] for x in m],
    }
    row = {
        "stage": stage,
        "target_rps": target_rps,
        "achieved_rps": achieved,
        "requests": len(reqs),
        "errors": len(reqs) - len(ok),
        "error_rate": (len(reqs) - len(ok)) / len(reqs),
    }
    for name in LATENCIES:
        for p in PERCENTILES:
            row[f"{name}_p{p}_s"] = percentile(values[name], p)
    row["output_tok_s"] = per_s(sum(x["output_tokens"] or 0 for x in m))
    for tier, slo in SLO_TIERS.items():
        good = sum(1 for x in m
                   if x["time_to_first_token"] is not None and x["time_to_first_token"] <= slo["ttft"]
                   and x["time_per_output_token"] is not None and x["time_per_output_token"] <= slo["tpot"])
        row[f"goodput_{tier}_rps"] = per_s(good)
    return row


def analyze_run(run_dir):
    per_request = find_one(run_dir, "per_request_lifecycle_metrics.json")
    rates = target_rates(per_request.parent)
    by_stage = {}
    for r in json.loads(per_request.read_text()):
        by_stage.setdefault(r["stage_id"], []).append(r)
    return [analyze_stage(s, by_stage[s], rates.get(s)) for s in sorted(by_stage)]


def fmt(v, scale=1.0, digits=2):
    return "-" if v is None else f"{v * scale:.{digits}f}"


def print_table(rows):
    header = ["stage", "target", "achieved", "n", "err%"]
    header += [f"{n}_p{p}" for n in LATENCIES for p in PERCENTILES]
    header += ["out_tok/s"] + [f"gp_{t}" for t in SLO_TIERS]
    lines = [header]
    for r in rows:
        line = [str(r["stage"]), fmt(r["target_rps"]), fmt(r["achieved_rps"]), str(r["requests"]),
                fmt(r["error_rate"], 100, 1)]
        line += [fmt(r[f"{n}_p{p}_s"], 1000, 1) for n in LATENCIES for p in PERCENTILES]
        line += [fmt(r["output_tok_s"], digits=1)] + [fmt(r[f"goodput_{t}_rps"]) for t in SLO_TIERS]
        lines.append(line)
    widths = [max(len(l[i]) for l in lines) for i in range(len(header))]
    for line in lines:
        print("  ".join(c.rjust(w) for c, w in zip(line, widths)))


def describe(run_dir):
    path = Path(run_dir) / "metadata.json"
    if not path.exists():
        return ""
    meta = json.loads(path.read_text())
    dirty = "+dirty" if meta.get("git_dirty") else ""
    return (f"  git={meta.get('git_sha', '?')[:12]}{dirty} target={meta.get('target_url')} "
            f"exit={meta.get('inference_perf_exit_code')}")


def main(run_dirs):
    if not run_dirs:
        sys.exit("usage: analyze.py <run-dir> [<run-dir> ...]")
    for run_dir in run_dirs:
        rows = analyze_run(run_dir)
        print(f"\n{run_dir}{describe(run_dir)}")
        print("rates in req/s, latencies in ms, goodput in good req/s "
              + ", ".join(f"{t}: TTFT<={s['ttft']}s TPOT<={s['tpot']}s" for t, s in SLO_TIERS.items()))
        print_table(rows)
        with open(Path(run_dir) / "analysis.csv", "w", newline="") as f:
            writer = csv.DictWriter(f, fieldnames=list(rows[0]))
            writer.writeheader()
            writer.writerows([{k: "" if v is None else v for k, v in r.items()} for r in rows])


if __name__ == "__main__":
    main(sys.argv[1:])
