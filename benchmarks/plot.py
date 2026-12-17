import argparse
import csv
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt

THEMES = {
    "light": {
        "colocated": "#257de0", "pd": "#f47230", "surface": "#ffffff",
        "text": "#191919", "text2": "#666666", "grid": "#e5e5e5", "spine": "#bdbdbd",
    },
    "dark": {
        "colocated": "#338ced", "pd": "#e76624", "surface": "#0d1117",
        "text": "#efefef", "text2": "#9c9c9c", "grid": "#2a2f36", "spine": "#4a4f57",
    },
}
SERIES = [
    ("colocated", "Colocated (2 replicas)", "Colocated", "o"),
    ("pd", "P/D (1 prefill + 1 decode)", "P/D", "s"),
]


def read(run_dir, column, scale=1.0):
    with open(Path(run_dir) / "analysis.csv") as f:
        rows = list(csv.DictReader(f))
    return [float(r["target_rps"]) for r in rows], [float(r[column]) * scale for r in rows]


def plot(panels, theme, out_path):
    t = THEMES[theme]
    fig, axes = plt.subplots(1, 2, figsize=(11, 4.2), facecolor=t["surface"])
    for ax, (title, ylabel, data, fmt) in zip(axes, panels):
        ax.set_facecolor(t["surface"])
        for (key, label, short, marker), (x, y) in zip(SERIES, data):
            ax.plot(x, y, color=t[key], lw=2, marker=marker, ms=7, label=label)
            ax.annotate(f"{short} {fmt(y[-1])}", (x[-1], y[-1]), xytext=(10, 0),
                        textcoords="offset points", va="center", fontsize=9, color=t["text2"])
        ax.set_title(title, color=t["text"], fontsize=11, loc="left")
        ax.set_xlabel("Target request rate (req/s)", color=t["text2"])
        ax.set_ylabel(ylabel, color=t["text2"])
        ax.set_ylim(bottom=0)
        # extra right margin so end labels stay inside the axes
        ax.set_xlim(0, max(data[0][0]) * 1.35)
        ax.grid(axis="y", color=t["grid"], lw=0.6)
        ax.set_axisbelow(True)
        ax.tick_params(colors=t["text2"])
        for side in ("top", "right"):
            ax.spines[side].set_visible(False)
        for side in ("left", "bottom"):
            ax.spines[side].set_color(t["spine"])
    handles, labels = axes[0].get_legend_handles_labels()
    fig.legend(handles, labels, loc="upper center", ncol=2, frameon=False,
               labelcolor=t["text"], bbox_to_anchor=(0.5, 1.06))
    fig.tight_layout()
    fig.savefig(out_path, dpi=200, facecolor=t["surface"], bbox_inches="tight", pad_inches=0.1)
    plt.close(fig)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("colocated_8k")
    parser.add_argument("pd_8k")
    parser.add_argument("colocated_1k")
    parser.add_argument("pd_1k")
    parser.add_argument("out_dir")
    args = parser.parse_args()

    panels = [
        ("Prefill-heavy (8192 in / 256 out): ITL p99", "ITL p99 (ms)",
         [read(args.colocated_8k, "itl_p99_s", 1000), read(args.pd_8k, "itl_p99_s", 1000)],
         lambda v: f"{v:.0f} ms"),
        ("Decode-heavy (1024 in / 1024 out): output throughput", "Output tokens/s",
         [read(args.colocated_1k, "output_tok_s"), read(args.pd_1k, "output_tok_s")],
         lambda v: f"{v / 1000:.1f}k"),
    ]
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    for theme in THEMES:
        plot(panels, theme, out_dir / f"pd-vs-colocated-{theme}.png")


if __name__ == "__main__":
    main()
