"""Export the measured spots of built-in benchmarks, excluding menus and settling."""
import argparse
import csv
import math
from pathlib import Path
import re
import sys


SPOTS = {"smoke": ["spawn"], "cruise": ["spawn_idle", "cruise_out", "cruise_back"]}
METRICS = ("frames", "avg_fps", "low1_fps", "low01_fps", "p50_ms", "p95_ms", "p99_ms",
           "max_ms", "hitches", "n50", "n100")
WAIT = ("wait_ms", "driver_ms", "translate_ms")
DISPATCH = re.compile(r"first upscaler dispatch.*?\brender=(\d+x\d+) upscale=(\d+x\d+)\b")


def number(line, name):
    match = re.search(rf"\b{name}=(\d+(?:\.\d+)?)(?=\s|$)", line)
    if not match or not math.isfinite(float(match[1])):
        raise ValueError(f"invalid or missing {name}")
    return float(match[1]) if "." in match[1] else int(match[1])


def parse(lines):
    """Keep the longest logged wait per spot. Two threads can wait on one pipeline."""
    spec = active = ended = wait = None
    dispatch = None
    complete = False
    rows = []
    for line in lines:
        if "BENCH_START:" in line:
            match = re.search(r"\bspec=builtin:(smoke|cruise)(?=\s|$)", line)
            if spec or not match:
                raise ValueError("expected one built-in benchmark")
            spec = match[1]
        elif "first upscaler dispatch" in line and dispatch is None:
            match = DISPATCH.search(line)
            if match:
                dispatch = match.groups()
        elif "BENCH_SPOT_START " in line:
            if not spec or complete or active or len(rows) >= len(SPOTS[spec]):
                raise ValueError("unexpected spot")
            active = SPOTS[spec][len(rows)]
            if f"spot={active} " not in line:
                raise ValueError("unexpected spot order")
            wait = ended = None
        elif active and not ended and "pipeline wait: where its time went " in line:
            ms = number(line, "ms")
            if wait is None or ms > wait[0]:
                wait = (ms, number(line, "driver"), number(line, "translate"))
        elif "BENCH_SPOT_END " in line:
            if not active or ended or f"spot={active} " not in line:
                raise ValueError("unmatched spot end")
            ended = True
        elif "BENCH_FRAMES:" in line or re.search(r"\bBENCH_\w*FAILED\b", line):
            raise ValueError("failed benchmark step or overflowed frame window")
        elif "BENCH_FRAMES " in line:
            if not ended or f"spot={active} " not in line:
                raise ValueError("unmatched frame summary")
            row = {name: number(line, name) for name in METRICS}
            if row["frames"] <= 0 or row["avg_fps"] <= 0:
                raise ValueError("empty frame window")
            render, output = dispatch or ("", "")
            rows.append(dict(spot=active, first_render=render, first_output=output,
                             **row, **dict(zip(WAIT, wait or ("", "", "")))))
            active = ended = None
        elif "BENCH_COMPLETE:" in line:
            if not spec or len(rows) != len(SPOTS[spec]) or complete:
                raise ValueError("incomplete or duplicated benchmark")
            complete = True
    if not complete:
        raise ValueError("missing benchmark completion")
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", nargs="+", type=Path)
    args = parser.parse_args()
    rows = []
    for i, path in enumerate(args.logs, 1):
        try:
            with path.open(encoding="utf-8-sig", errors="replace") as stream:
                rows.extend(dict(run=i, **row) for row in parse(stream))
        except OSError:
            parser.error(f"run {i} could not be read")
        except ValueError as exc:
            parser.error(f"run {i} has unusable measurements ({exc})")
    writer = csv.DictWriter(sys.stdout, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
