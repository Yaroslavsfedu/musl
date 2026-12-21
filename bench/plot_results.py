#!/usr/bin/env python3
"""Render bench/results/bench_results.json into PNG plots + summary.md.

Usage: plot_results.py <bench_results.json> <output-dir>

Outputs in <output-dir>:
  memory_memcpy.png, memory_memset.png, memory_memmove.png,
  memory_memcmp.png   GB/s (median) vs size, log2 x-axis, aligned and
                      unaligned(+3) side by side, one line per config
  string_strlen.png, string_strcmp.png
                      same layout over string lengths 16..4096
  math.png            grouped bars, cycles/op (median) per math func
  summary.md          Markdown tables with speedup factors
                      (speedup > 1 means the fork is faster)

Requires: matplotlib (apt: python3-matplotlib, pip: matplotlib).
"""

import json
import math
import sys
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

CONFIG_ORDER = ["stock-Os", "stock-O3v3", "fork-Os", "fork-O3v3"]
CONFIG_STYLE = {
    "stock-Os": {"color": "#7f7f7f", "marker": "o", "linestyle": "--"},
    "stock-O3v3": {"color": "#1f77b4", "marker": "s", "linestyle": "-"},
    "fork-Os": {"color": "#ff7f0e", "marker": "^", "linestyle": "--"},
    "fork-O3v3": {"color": "#d62728", "marker": "D", "linestyle": "-"},
}
MEM_FUNCS = ["memcpy", "memset", "memmove", "memcmp"]
STR_FUNCS = ["strlen", "strcmp"]
MATH_FUNCS = ["expf", "tanhf", "logf", "sqrtf", "sinf", "cosf"]
SIZES = [16, 64, 256, 1024, 4096, 65536, 1048576]
STR_SIZES = [16, 64, 256, 4096]


def load_configs(path):
    with open(path) as f:
        data = json.load(f)
    if isinstance(data, dict) and "configs" in data:
        configs = data["configs"]
    elif isinstance(data, list):
        configs = data
    elif isinstance(data, dict) and "results" in data:
        configs = [data]
    else:
        raise ValueError(f"unrecognized bench JSON format in {path}")
    labels = {c.get("config", "?") for c in configs}
    ordered = [c for lab in CONFIG_ORDER for c in configs
               if c.get("config") == lab]
    ordered += [c for c in configs if c.get("config") not in CONFIG_ORDER]
    return ordered, labels


def index(results, category):
    out = {}
    for r in results:
        if r.get("category") != category:
            continue
        if category in ("memory", "string"):
            key = (r["func"], r["size"], r["align"])
        else:
            key = r["func"]
        out[key] = r
    return out


def style_for(label):
    return CONFIG_STYLE.get(
        label, {"color": "#9467bd", "marker": "x", "linestyle": ":"})


def plot_sized(configs, outdir, category, funcs, sizes, prefix, title):
    indexed = {c["config"]: index(c["results"], category) for c in configs}
    present = [f for f in funcs
               if any(f == key[0]
                      for c in configs
                      for key in indexed.get(c["config"], {}))]
    if not present:
        print(f"no {category} results, skipping {prefix} plots")
        return
    for func in present:
        fig, axes = plt.subplots(1, 2, figsize=(11, 4.2), sharey=True)
        for ax, align in zip(axes, ["aligned", "unaligned+3"]):
            for cfg in configs:
                label = cfg["config"]
                xs, ys = [], []
                for size in sizes:
                    r = indexed.get(label, {}).get((func, size, align))
                    if r is not None:
                        xs.append(math.log2(size))
                        ys.append(r["gbps"])
                if xs:
                    st = style_for(label)
                    ax.plot(xs, ys, label=label, linewidth=2, markersize=6,
                            color=st["color"], marker=st["marker"],
                            linestyle=st["linestyle"])
            ax.set_xscale("linear")
            ax.set_xticks([math.log2(s) for s in sizes])
            ax.set_xticklabels([str(s) for s in sizes], rotation=45)
            ax.set_xlabel("size (bytes, log2 axis)")
            ax.set_title(f"{func} ({align})")
            ax.grid(True, alpha=0.3)
        axes[0].set_ylabel("GB/s (median, rdtscp)")
        fig.suptitle(f"{title}: {func}")
        fig.tight_layout()
        handles, labels = axes[0].get_legend_handles_labels()
        if handles:
            fig.legend(handles, labels, loc="upper center", ncol=4,
                       bbox_to_anchor=(0.5, -0.02))
        path = outdir / f"{prefix}_{func}.png"
        fig.savefig(path, dpi=150, bbox_inches="tight")
        plt.close(fig)
        print(f"wrote {path}")


def plot_memory(configs, outdir):
    plot_sized(configs, outdir, "memory", MEM_FUNCS, SIZES,
               "memory", "musl memory benchmarks")


def plot_string(configs, outdir):
    plot_sized(configs, outdir, "string", STR_FUNCS, STR_SIZES,
               "string", "musl string benchmarks")


def plot_math(configs, outdir):
    indexed = {c["config"]: index(c["results"], "math") for c in configs}
    funcs = [f for f in MATH_FUNCS
             if any(f in indexed.get(c["config"], {}) for c in configs)]
    if not funcs:
        print("no math results, skipping math.png")
        return
    fig, ax = plt.subplots(figsize=(10, 4.6))
    width = 0.8 / max(len(configs), 1)
    x0 = range(len(funcs))
    for i, cfg in enumerate(configs):
        label = cfg["config"]
        vals = []
        for f in funcs:
            r = indexed.get(label, {}).get(f)
            vals.append(r["cycles_op_median"] if r else 0.0)
        positions = [x + (i - (len(configs) - 1) / 2) * width for x in x0]
        st = style_for(label)
        ax.bar(positions, vals, width=width * 0.9, label=label,
               color=st["color"])
    ax.set_xticks(list(x0))
    ax.set_xticklabels(funcs)
    ax.set_ylabel("cycles/op (median, rdtscp)")
    ax.set_title("musl math benchmarks (lower is better)")
    ax.grid(True, axis="y", alpha=0.3)
    ax.legend()
    fig.tight_layout()
    path = outdir / "math.png"
    fig.savefig(path, dpi=150, bbox_inches="tight")
    plt.close(fig)
    print(f"wrote {path}")


def fmt(v, nd=2):
    return "-" if v is None else f"{v:.{nd}f}"


def speedup_gbps(num, den):
    """fork GB/s over stock GB/s; >1 means fork faster."""
    if not num or not den:
        return None
    return num / den


def speedup_cycles(stock_cyc, fork_cyc):
    """stock cycles / fork cycles; >1 means fork faster."""
    if not stock_cyc or not fork_cyc:
        return None
    return stock_cyc / fork_cyc


def build_summary(configs):
    labels = [c["config"] for c in configs]
    mem = {c["config"]: index(c["results"], "memory") for c in configs}
    str_idx = {c["config"]: index(c["results"], "string") for c in configs}
    math_idx = {c["config"]: index(c["results"], "math") for c in configs}
    first = configs[0] if configs else {}

    lines = []
    lines.append("# musl 4-way benchmark summary")
    lines.append("")
    cpu = first.get("cpu", {})
    lines.append(f"- CPU: `{cpu.get('model', 'unknown')}` "
                 f"(avx2={cpu.get('avx2')}, fma={cpu.get('fma')}, "
                 f"bmi2={cpu.get('bmi2')})")
    lines.append(f"- TSC calibration: {first.get('tsc_hz', 0):.0f} Hz")
    lines.append(f"- Configs: {', '.join(labels)}")
    lines.append("- Runner: static musl-linked `bench_runner` "
                 "(musl self-check: "
                 f"{first.get('musl_selfcheck', 'n/a')}), "
                 "serialized rdtscp, median of 7 reps after warmup.")
    lines.append("- Speedup > 1.00x means the fork is faster than stock "
                 "in the same flag class (memory: GB/s ratio; "
                 "math: stock cycles / fork cycles).")
    lines.append("")

    # Memory table
    lines.append("## Memory (GB/s, median)")
    lines.append("")
    hdr = ["func", "size", "align"] + labels + ["speedup-Os", "speedup-O3v3"]
    lines.append("| " + " | ".join(hdr) + " |")
    lines.append("| " + " | ".join("---" for _ in hdr) + " |")
    for func in MEM_FUNCS:
        for size in SIZES:
            for align in ["aligned", "unaligned+3"]:
                vals = {}
                for lab in labels:
                    r = mem.get(lab, {}).get((func, size, align))
                    vals[lab] = r["gbps"] if r else None
                if all(v is None for v in vals.values()):
                    continue
                sp_os = speedup_gbps(vals.get("fork-Os"), vals.get("stock-Os"))
                sp_o3 = speedup_gbps(vals.get("fork-O3v3"),
                                     vals.get("stock-O3v3"))
                row = [func, str(size), align]
                row += [fmt(vals.get(lab)) for lab in labels]
                row += [fmt(sp_os) + ("x" if sp_os else ""),
                        fmt(sp_o3) + ("x" if sp_o3 else "")]
                lines.append("| " + " | ".join(row) + " |")
    lines.append("")

    # String table
    lines.append("## String (GB/s, median)")
    lines.append("")
    hdr = ["func", "size", "align"] + labels + ["speedup-Os", "speedup-O3v3"]
    lines.append("| " + " | ".join(hdr) + " |")
    lines.append("| " + " | ".join("---" for _ in hdr) + " |")
    for func in STR_FUNCS:
        for size in STR_SIZES:
            for align in ["aligned", "unaligned+3"]:
                vals = {}
                for lab in labels:
                    r = str_idx.get(lab, {}).get((func, size, align))
                    vals[lab] = r["gbps"] if r else None
                if all(v is None for v in vals.values()):
                    continue
                sp_os = speedup_gbps(vals.get("fork-Os"), vals.get("stock-Os"))
                sp_o3 = speedup_gbps(vals.get("fork-O3v3"),
                                     vals.get("stock-O3v3"))
                row = [func, str(size), align]
                row += [fmt(vals.get(lab)) for lab in labels]
                row += [fmt(sp_os) + ("x" if sp_os else ""),
                        fmt(sp_o3) + ("x" if sp_o3 else "")]
                lines.append("| " + " | ".join(row) + " |")
    lines.append("")

    # Math table
    lines.append("## Math (cycles/op, median; lower is better)")
    lines.append("")
    hdr = ["func"] + labels + ["speedup-Os", "speedup-O3v3"]
    lines.append("| " + " | ".join(hdr) + " |")
    lines.append("| " + " | ".join("---" for _ in hdr) + " |")
    for func in MATH_FUNCS:
        vals = {}
        for lab in labels:
            r = math_idx.get(lab, {}).get(func)
            vals[lab] = r["cycles_op_median"] if r else None
        if all(v is None for v in vals.values()):
            continue
        sp_os = speedup_cycles(vals.get("stock-Os"), vals.get("fork-Os"))
        sp_o3 = speedup_cycles(vals.get("stock-O3v3"), vals.get("fork-O3v3"))
        row = [func]
        row += [fmt(vals.get(lab)) for lab in labels]
        row += [fmt(sp_os) + ("x" if sp_os else ""),
                fmt(sp_o3) + ("x" if sp_o3 else "")]
        lines.append("| " + " | ".join(row) + " |")
    lines.append("")
    return "\n".join(lines)


def main(argv):
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    in_path = Path(argv[1])
    outdir = Path(argv[2])
    outdir.mkdir(parents=True, exist_ok=True)

    configs, _ = load_configs(in_path)
    if not configs:
        print(f"error: no configs in {in_path}", file=sys.stderr)
        return 1

    plot_memory(configs, outdir)
    plot_string(configs, outdir)
    plot_math(configs, outdir)

    summary = build_summary(configs)
    summary_path = outdir / "summary.md"
    summary_path.write_text(summary)
    print(f"wrote {summary_path}")
    print()
    print(summary)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
