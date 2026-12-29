"""Group run logs in local ReVIve report ZIPs without extracting their contents."""
import argparse
from collections import Counter
from pathlib import Path
import re
import sys
import zipfile
import zlib


EXIT = re.compile(rb"^exit code: Some\((-?\d{1,10})\)$")
REASON = re.compile(rb"device removed:[^;\r\n]*?\b0x([0-9a-f]{8})\b", re.I)
CONTINUED = re.compile(rb"^[^:;\r\n]*\(0x(887a00(?:05|06|07|20))\)\s*(?:;|$)", re.I)
GPU = (b"ReVIve: host GPU failure:", b"VIctory: host GPU failure:", b"VictoryX: host GPU failure:")
LIMIT = 512 * 1024 * 1024
NAMES = {
    0: "clean exit",
    0x887A0005: "host GPU failure",
    0x887A0006: "device hung",
    0x887A0007: "device reset",
    0x887A0020: "driver internal error",
    0xC0000409: "fast fail",
    0xC0000005: "access violation",
}


def describe(code):
    return f"0x{code:08X} ({NAMES.get(code, 'unclassified')})"


def classify(stream):
    """Distinguish the launcher's exit code from GetDeviceRemovedReason."""
    code = reason = None
    gpu = stopped = recording = continued = False
    limit = 1024 * 1024
    for raw in iter(lambda: stream.readline(limit), b""):
        # Never interpret a diagnostics continuation as a new record.
        if len(raw) == limit and not raw.endswith(b"\n"):
            rest = raw
            while len(rest) == limit and not rest.endswith(b"\n"):
                rest = stream.readline(limit)
        line = raw.strip()
        if match := EXIT.fullmatch(line):
            number = int(match[1])
            if -(2**31) <= number < 2**32:
                code, stopped = number & 0xFFFFFFFF, False
        elif line == b"exit code: None":
            code, stopped = None, True
        marker = line.startswith(GPU)
        if marker:
            gpu = True
            op = line.split(b";", 1)[0]
            recording = b"0x80070057" in op and (b"did not record (" in op or b"did not close (" in op)
        # A localized Windows description can continue on a second line.
        if continued and (match := CONTINUED.match(line[:4096])):
            reason = int(match[1], 16)
        continued = False
        if marker or reason is None:
            if match := REASON.search(line):
                reason = int(match[1], 16)
            elif b"device removed:" in line:
                continued = b";" not in line.rsplit(b"device removed:", 1)[1]
    if code == 0:
        return describe(code)
    if stopped:
        return "stopped"
    if code is None:
        result = "host GPU failure without exit line" if gpu else "no exit recorded"
    else:
        result = describe(code)
    if recording:
        result += " / command recording failed 0x80070057"
    if reason is not None and (gpu or code == 0x887A0005):
        result += " / recorded reason " + describe(reason)
    return result


def reports(path):
    """One result per run. A combined crashes.log can cover several sessions."""
    if path.suffix.lower() == ".log":
        if path.name.lower() != "crashes.log":
            with path.open("rb") as stream:
                yield classify(stream)
        return
    if path.suffix.lower() != ".zip":
        return
    with zipfile.ZipFile(path) as archive:
        remaining = LIMIT
        for info in archive.infolist():
            name = info.filename.replace("\\", "/").rsplit("/", 1)[-1].lower()
            if not (name.startswith("run-") and name.endswith(".log")):
                continue
            if info.file_size > remaining:
                raise ValueError("report exceeds scan limit")
            remaining -= info.file_size
            with archive.open(info) as stream:
                yield classify(stream)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", type=Path, nargs="+", help="Run logs, report ZIPs or a folder of reports")
    args = parser.parse_args()
    counts = Counter()
    failures = 0
    for source in args.paths:
        files = source.rglob("*") if source.is_dir() else [source]
        for path in files:
            if path.is_dir() or path.is_symlink():
                continue
            try:
                counts.update(list(reports(path)))
            except (OSError, EOFError, RuntimeError, ValueError, zipfile.BadZipFile, zlib.error):
                failures += 1
    for result, count in counts.most_common():
        print(f"{count:5}  {result}")
    if failures:
        print(f"Skipped {failures} unreadable, unsupported or oversized reports.", file=sys.stderr)
    if not counts:
        print("No run logs found.", file=sys.stderr)
    return int(bool(failures) or not counts)


if __name__ == "__main__":
    raise SystemExit(main())
