"""Print a Markdown comparison of two ReVIve run logs, without their paths."""
import argparse
import math
from pathlib import Path
from statistics import median

from frame_report import summarize, windows

# The log prints milliseconds to one decimal, so 60 FPS (16.667 ms) reads 16.7.
LOG_ROUNDING_MS = 0.05


def target_fps(text):
    value = float(text)
    if not (math.isfinite(value) and value > 0 and math.isfinite(1000 / value)):
        raise argparse.ArgumentTypeError("must be a positive, finite number")
    return value


def budget(rows, fps):
    """Compare logged title-frame times with 1000 / fps. Window P99s are not pooled."""
    limit = 1000 / fps
    p99 = [r["p99"] for r in rows if r.get("p99") is not None]
    partial = "" if len(p99) == len(rows) else f" [{len(p99)}/{len(rows)} windows]"

    def within(ms):
        return ms - limit <= LOG_ROUNDING_MS + 1e-9

    def verdict(ms):
        return f"{ms:.2f} " + ("(within)" if within(ms) else f"(over by {ms - limit:.2f})")

    def share(values):
        return f"{sum(map(within, values))}/{len(values)}"

    summary = summarize(rows)
    return {
        "Average (ms/frame)": verdict(summary["ms"]),
        "Median window p95 (ms)": verdict(summary["median_window_p95"]),
        "Median window p99 (ms)": verdict(median(p99)) + partial if p99 else "n/a",
        "Worst window p99 (ms)": verdict(max(p99)) + partial if p99 else "n/a",
        "Windows with average within budget": share([r["ms"] for r in rows]),
        "Windows with p99 within budget": share(p99) + partial if p99 else "n/a",
    }


def column(lines):
    return overview(list(windows(lines, details=True)))


def overview(rows):
    summary = summarize(rows)
    heavy = [r for r in rows if (r.get("draws") or 0) >= 8000]
    jitter = [r["d95"] for r in rows if r.get("d95") is not None]
    memory = [r["local_mib"] for r in rows if r.get("local_mib") is not None]

    def covered(value, count):
        return value if count == len(rows) else f"{value} ({count}/{len(rows)})"

    def timing(key):
        value = summary[key]
        return "n/a" if value is None else covered(f"{value:.2f}", summary["coverage"][key])

    return {
        "Complete windows": str(len(rows)),
        "FPS": f"{summary['fps']:.2f}",
        "FPS (>=8000 draws/frame)": (
            f"{summarize(heavy)['fps']:.2f} ({len(heavy)}/{len(rows)})" if heavy else "n/a"
        ),
        "Median window d95 (ms)": covered(f"{median(jitter):.2f}", len(jitter)) if jitter else "n/a",
        "CPU preparation (ms/frame)": timing("prep"),
        "GPU graphics queue (ms/frame)": timing("gpu"),
        "Peak reported local memory (MiB)": covered(f"{max(memory):.0f}", len(memory)) if memory else "n/a",
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--target-fps", type=target_fps, metavar="FPS",
                        help="also compare title-frame times with the budget of 1000/FPS ms")
    args = parser.parse_args()

    def read(path):
        try:
            with path.open(encoding="utf-8-sig", errors="replace") as src:
                rows = list(windows(src, details=True))
                return overview(rows), budget(rows, args.target_fps) if args.target_fps else {}
        except (ValueError, OSError) as exc:
            parser.error(f"{path.name}: {exc}")

    def table(heading, before, after):
        print(f"| {heading} | Before | After |")
        print("| :--- | ---: | ---: |")
        for key in before:
            print(f"| {key} | {before[key]} | {after[key]} |")

    (before, before_budget), (after, after_budget) = read(args.before), read(args.after)
    table("Metric", before, after)
    if args.target_fps:
        print(f"\nFrame-time budget: {args.target_fps:g} FPS = {1000 / args.target_fps:.2f} ms per title frame\n")
        table("Budget metric", before_budget, after_budget)
        print("\nTitle (native) frames only; generated frames are not counted. An average within budget")
        print("does not mean every frame is. Each p99 covers one log window, not the whole run.")
