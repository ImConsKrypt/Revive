"""Measure packed shader records appended to a private copy of a reference cache."""
import argparse
from contextlib import ExitStack
import json
import mmap
import struct
from pathlib import Path
import zlib


def index(cache):
    raw = (cache / 'shaders.index').read_bytes()
    if raw[:16] != b'VXSH2INDX0000001' or (len(raw) - 16) % 32:
        raise ValueError('incompatible or truncated shader index')
    return raw


def audit(original, experiment):
    """Compare two closed, contiguous VXSH2 packs. Count only payloads already in the original."""
    old = index(original)
    new = index(experiment)
    if not new.startswith(old):
        raise ValueError('the index is not an extension of the reference')
    before = (original / 'shaders.data').stat().st_size
    if before < 16 or (experiment / 'shaders.data').stat().st_size < before:
        raise ValueError('incompatible or truncated data')
    with ExitStack() as stack:
        ref = stack.enter_context((original / 'shaders.data').open('rb'))
        stream = stack.enter_context((experiment / 'shaders.data').open('rb'))
        data = stack.enter_context(mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ))
        if data[:16] != b'VXSH2DATA0000001' or len(data) < before:
            raise ValueError('incompatible or truncated data')
        for i in range(0, before, 1048576):
            size = min(before - i, 1048576)
            if ref.read(size) != data[i:i + size]:
                raise ValueError('reference bytes changed')
        known = {}
        appended = repeats = reused = 0
        end = 16
        for i in range(16, len(new), 32):
            offset, length, crc = struct.unpack_from('<QII', new, i + 16)
            if (zlib.crc32(new[i:i + 28]) != crc or offset != end
                    or not 32 < length <= (64 << 20) + 96 or offset + length > len(data)):
                raise ValueError('inconsistent shader index or data range')
            end = offset + length
            header = data[offset:offset + 32]
            if header[:8] not in (b'VXSH2LZ4', b'VXSH2RAW'):
                raise ValueError('unexpected record encoding')
            # Only compare to the original records. Confirm the full encoded bytes on every match.
            if i < len(old):
                known.setdefault((length, header), []).append(offset)
                continue
            if i == len(old) and offset != before:
                raise ValueError('original data length differs from index')
            appended += 1
            candidates = known.get((length, header), ())
            if any(data[prev:prev + length] == data[offset:end] for prev in candidates):
                repeats += 1
                reused += length
        if end != len(data) or (not appended and end != before):
            raise ValueError('unindexed data')
        return dict(original_records=(len(old) - 16) // 32, original_data_bytes=before,
                    appended_records=appended, appended_data_bytes=len(data) - before,
                    identical_to_original=repeats, identical_data_bytes=reused,
                    other_records=appended - repeats, other_data_bytes=len(data) - before - reused)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('original', type=Path)
    parser.add_argument('experiment', type=Path)
    args = parser.parse_args()
    try:
        result = audit(args.original, args.experiment)
    except OSError:
        parser.error('could not read or map the cache files')
    except ValueError as exc:
        parser.error(str(exc))
    print(json.dumps(result, indent=2))
