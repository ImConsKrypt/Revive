"""Compare pipeline startup in one runtime log per launch. Print CSV in argument order."""
import argparse
import csv
import json
from pathlib import Path
import re
import sys

from frame_report import timestamp


START = "pipelines: graphics pipeline residency"
WORKERS = "host pipeline workers: started"
PRETRANSLATE = "pipelines: pre-translated unique shaders for held pipelines"
OLD_PRETRANSLATE = "pipelines: pre-translated unique shaders for hold-tier pipelines"
QUEUED = "pipelines: those of the title's creations in earlier runs are queued"
RELEASE = "pipelines: every queued one is made, the title gets its input"
BENCH = "BENCH_WAIT_PIPELINES: done, input released"
PIPELINE = "vx_gpu::pipeline::make"
PIPELINE_MARKERS = (START, WORKERS, PRETRANSLATE, OLD_PRETRANSLATE, QUEUED, RELEASE)
EVENT = re.compile(r"(\S+)\s+INFO\s+(vx_gpu::pipeline::make|vx_hle::bench::title):\s+(.+)")

# The earliest release reports stop after these five counts.
CORE = ("made", "resident_graphics", "loaded_with_blob", "skipped_with_blob", "created_without_blob")
OPTIONAL = ("manifest_skipped", "shader_cache_hits", "shader_cache_misses",
            "link_hits", "link_misses", "link_shared", "pipeline_queue_peak",
            "blob_writer_queue_peak", "worker_priority_boosts")
THREAD_TIMES = ("translating_s", "waiting_for_translations_s", "workers_making_s")


def events(lines):
    """Keep only one launch's markers. Never pair two concatenated runs."""
    records = {}
    for raw in lines:
        if PIPELINE not in raw and "BENCH_WAIT_PIPELINES" not in raw:
            continue
        line = re.sub(r"\x1b\[[0-9;]*m", "", raw).lstrip("\ufeff").strip()
        if not (match := EVENT.fullmatch(line)):
            continue
        instant, target, message = match.groups()
        markers = PIPELINE_MARKERS if target == PIPELINE else (BENCH,)
        for marker in markers:
            if message != marker and not message.startswith(marker + " "):
                continue
            key = PRETRANSLATE if marker == OLD_PRETRANSLATE else marker
            if key in records:
                raise ValueError("duplicate marker, expected one launch")
            if key != START and START not in records:
                raise ValueError("expected pipeline residency first")
            try:
                when = timestamp(instant)
            except ValueError:
                raise ValueError("invalid pipeline timestamp") from None
            fields = {}
            for token in message[len(marker):].split():
                name, _, value = token.partition("=")
                if not name or not value or name in fields:
                    raise ValueError("incomplete or duplicate pipeline field")
                fields[name] = value
            records[key] = when, fields
            break
    if START not in records or RELEASE not in records:
        raise ValueError("missing pipeline residency or input release")
    return records


def number(fields, key, *, required=False):
    if key not in fields:
        if required:
            raise ValueError(f"missing {key}")
        return None
    value = fields[key]
    if key.endswith("_s"):
        if re.fullmatch(r"[0-9]{1,20}(?:\.[0-9]{1,9})?", value):
            return float(value)
    elif re.fullmatch(r"[0-9]{1,20}", value) and int(value) < 2**64:
        return int(value)
    raise ValueError(f"invalid {key}")


def percent(part, other):
    if part is not None and other is not None and part + other:
        return round(100 * part / (part + other), 4)
    return None


def profile(lines):
    records = events(lines)
    start = records[START][0]
    release, summary = records[RELEASE]
    if release <= start:
        raise ValueError("input release must follow pipeline residency")
    times = [records[key][0] for key in (START, WORKERS, PRETRANSLATE, QUEUED, RELEASE) if key in records]
    if times != sorted(times) or (BENCH in records and records[BENCH][0] < start):
        raise ValueError("pipeline timestamps out of order")

    def elapsed(first, last):
        if first in records and last in records:
            return (records[last][0] - records[first][0]).total_seconds()
        return None

    def field(marker, name, required=True):
        if marker in records:
            return number(records[marker][1], name, required=required)
        return None

    counts = {key: number(summary, key, required=True) for key in CORE}
    counts.update((key, number(summary, key)) for key in OPTIONAL)
    loaded, compiled = counts["loaded_with_blob"], counts["created_without_blob"]
    # A skipped blob never reaches the driver. The batch's "made" counter
    # also includes other outcomes, so it is not the denominator here.
    return dict(
        residency_to_input_s=elapsed(START, RELEASE),
        residency_to_workers_s=elapsed(START, WORKERS),
        queue_done_to_input_s=elapsed(QUEUED, RELEASE),
        bench_wait_s=field(BENCH, "waited_s"),
        driver_creations=loaded + compiled,
        uncached_driver_pct=percent(compiled, loaded),
        shader_hit_pct=percent(counts["shader_cache_hits"], counts["shader_cache_misses"]),
        **counts,
        workers_while_held=field(WORKERS, "while_held"),
        pretranslate_threads=field(PRETRANSLATE, "threads"),
        unique_shaders=field(PRETRANSLATE, "unique_shaders"),
        pretranslate_ms=field(PRETRANSLATE, "ms"),
        queue_ms=field(QUEUED, "ms"),
        listed=field(QUEUED, "listed"),
        queued=field(QUEUED, "queued"),
        hold_tier=field(QUEUED, "hold_tier", required=False),
        background_tier=field(QUEUED, "background_tier", required=False),
        background_deferred=field(QUEUED, "background_deferred", required=False),
        **{key.removesuffix("_s") + "_thread_s": number(summary, key) for key in THREAD_TIMES},
    )


def main(argv=None):
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Residency to input is elapsed wall time. The benchmark measures its own wait. "
               "Queue time includes pretranslation. Queue done marks the end of enqueueing. "
               "Thread-seconds overlap. Driver percentages exclude skipped blobs. "
               "Missing measurements and undefined percentages are blank or null.")
    parser.add_argument("logs", nargs="+", type=Path)
    parser.add_argument("--json", action="store_true", help="print a JSON array instead of CSV")
    args = parser.parse_args(argv)
    rows = []
    for i, path in enumerate(args.logs, 1):
        try:
            with path.open(encoding="utf-8-sig", errors="replace") as stream:
                rows.append(dict(run=i, **profile(stream)))
        except OSError:
            parser.error(f"could not read run {i}")
        except ValueError as exc:
            parser.error(f"cannot use run {i} ({exc})")
    if args.json:
        print(json.dumps(rows, indent=2, allow_nan=False))
    else:
        writer = csv.DictWriter(sys.stdout, fieldnames=list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


if __name__ == "__main__":
    main()
