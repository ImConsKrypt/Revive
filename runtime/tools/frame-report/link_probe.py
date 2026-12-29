"""Measure the input footprint of mesh-link keys in a legacy VSH2 cache.

Read-only. Never emits names, keys or code. Counts potential sharing of
pixel input signatures, independent of how often the game pairs them
with any particular mesh shader. This is not a cache hit-rate estimate.
"""
import argparse
from collections import Counter
import hashlib
from pathlib import Path
import struct
import sys


def pixel_signature(dxil):
    """Match the first ISG1 part consumed by link_mesh. Reject malformed files."""
    if len(dxil) < 32 or dxil[:4] != b"DXBC":
        raise ValueError("invalid container")
    size, count = struct.unpack_from("<II", dxil, 24)
    if size != len(dxil) or count > min(256, (size - 32) // 4):
        raise ValueError("invalid part table")
    signature = None
    pixel = False
    for i in range(count):
        start, = struct.unpack_from("<I", dxil, 32 + 4 * i)
        if start < 32 + count * 4 or start + 8 > size:
            raise ValueError("invalid part offset")
        tag, length = struct.unpack_from("<4sI", dxil, start)
        if start + 8 + length > size:
            raise ValueError("truncated part")
        if tag == b"ISG1" and signature is None:
            signature = dxil[start + 8:start + 8 + length]
        if tag == b"DXIL" and length >= 4:
            pixel = struct.unpack_from("<H", dxil, start + 10)[0] == 0
    if not pixel or signature is None:
        raise ValueError("expected pixel program with ISG1")
    if len(signature) < 8:
        raise ValueError("truncated ISG1 header")
    rows, base = struct.unpack_from("<II", signature)
    if rows and (base < 8 or base + 32 * rows > len(signature)):
        raise ValueError("invalid ISG1 row table")
    return signature


def read_pixel(src):
    # Old VSH2 stores a length-prefixed translator ID, stage index and bytecode.
    header = src.read(80)
    if header[:4] != b"VSH2" or (len(header) >= 8 and header[4:8] != b"\x40\0\0\0"):
        return None
    if len(header) < 80:
        raise ValueError("truncated VSH2 header")
    stage, size = struct.unpack_from("<II", header, 72)
    if stage != 5:
        return None
    if not 32 <= size <= 4 << 20:
        raise ValueError("invalid size")
    dxil = src.read(size)
    if len(dxil) != size:
        raise ValueError("short read")
    return dxil, pixel_signature(dxil)


def probe(directory, shards):
    programs, signatures = set(), Counter()
    counts = Counter(files=0, skipped=0, invalid=0, pixels=0, dxil_bytes=0, signature_bytes=0)
    # Spread the sample evenly across the 256 folders.
    for i in range(shards):
        folder = directory / f"{i * 256 // shards:02x}"
        for path in folder.glob("*"):
            if not path.is_file() or path.is_symlink():
                continue
            counts["files"] += 1
            try:
                with path.open("rb") as src:
                    row = read_pixel(src)
            except (OSError, ValueError):
                counts["invalid"] += 1
                continue
            if row is None:
                counts["skipped"] += 1
                continue
            dxil, signature = row
            identity = hashlib.sha256(dxil).digest()
            if identity not in programs:
                programs.add(identity)
                signatures[hashlib.sha256(signature).digest()] += 1
            counts.update(pixels=1, dxil_bytes=len(dxil), signature_bytes=len(signature))
    return dict(counts, programs=len(programs), signatures=len(signatures),
                shared_programs=sum(n for n in signatures.values() if n > 1),
                largest_group=max(signatures.values(), default=0))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="shaders directory with VSH2 subfolders")
    parser.add_argument("--shards", type=int, default=16, help="1-256 folders, default 16")
    args = parser.parse_args()
    if not 1 <= args.shards <= 256:
        parser.error("--shards must be between 1 and 256")
    stats = probe(args.directory, args.shards)
    for k, v in stats.items():
        print(f"{k}={v}")
    if not stats["pixels"]:
        sys.exit("No supported VSH2 pixel programs. Packed caches are not read.")


if __name__ == "__main__":
    main()
