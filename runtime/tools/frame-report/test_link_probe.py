import io
from pathlib import Path
import struct
import tempfile
import unittest

from link_probe import pixel_signature, probe, read_pixel


def signature(usage):
    # One ISG1 row with a four-component input. Only its usage mask varies.
    return struct.pack("<8I2B2xI", 1, 8, 0, 40, 0, 0, 3, 0, 15, usage, 0) + b"UV0\0"


def container(*parts):
    offset = 32 + 4 * len(parts)
    offsets = []
    bodies = []
    for tag, payload in parts:
        offsets.append(struct.pack("<I", offset))
        bodies.append(struct.pack("<4sI", tag, len(payload)) + payload)
        offset += len(bodies[-1])
    return struct.pack("<4s16xHHII", b"DXBC", 1, 0, offset, len(parts)) + b"".join(offsets + bodies)


def program(word, usage=15, kind=0):
    # A synthetic program header and one placeholder word, never executable code.
    body = struct.pack("<HHI4sIIII", 0x60, kind, 7, b"DXIL", 0x100, 16, 4, word)
    return container((b"ISG1", signature(usage)), (b"DXIL", body))


def record(dxil, stage=5):
    return struct.pack("<4sI64sII", b"VSH2", 64, b"a" * 64, stage, len(dxil)) + dxil


class LinkProbeTests(unittest.TestCase):
    def test_program_bytes_and_input_usage_are_distinct(self):
        first, second, changed = program(1), program(2), program(1, usage=3)
        self.assertNotEqual(first, second)
        for dxil in (first, second):
            self.assertEqual(read_pixel(io.BytesIO(record(dxil))), (dxil, signature(15)))
        self.assertEqual(pixel_signature(changed), signature(3))
        self.assertNotEqual(pixel_signature(changed), pixel_signature(first))

    def test_first_input_signature_is_used(self):
        dxil = container((b"ISG1", signature(1)), (b"ISG1", signature(2)),
                         (b"DXIL", struct.pack("<HH", 0x60, 0)))
        self.assertEqual(pixel_signature(dxil), signature(1))

    def test_unsupported_records_are_skipped_but_wrong_program_kind_is_invalid(self):
        other_format = struct.pack("<4sI", b"VSH2", 16) + bytes(16)
        for data in (b"other", bytes(80), other_format, record(program(1), stage=4)):
            self.assertIsNone(read_pixel(io.BytesIO(data)))
        with self.assertRaises(ValueError):
            read_pixel(io.BytesIO(record(program(1, kind=1))))

    def test_signature_rows_must_fit_but_zero_inputs_are_valid(self):
        def parse(part):
            return pixel_signature(container((b"ISG1", part), (b"DXIL", struct.pack("<HH", 0x60, 0))))

        empty = struct.pack("<II", 0, 8)
        self.assertEqual(parse(empty), empty)
        for part in (b"", empty[:-1], struct.pack("<II", 1, 0) + bytes(32),
                     struct.pack("<II", 1, 8) + bytes(31), struct.pack("<II", 2, 8) + bytes(32)):
            with self.subTest(part=part), self.assertRaises(ValueError):
                parse(part)

    def test_truncated_or_malformed_records_are_rejected(self):
        dxil = program(1)
        malformed = {
            "VSH2 magic only": b"VSH2",
            "short header": record(dxil)[:79],
            "short payload": record(dxil)[:-1],
            "too small": record(bytes(31)),
            "too large": record(dxil)[:76] + struct.pack("<I", (4 << 20) + 1),
            "bad magic": record(bytes(len(dxil))),
            "wrong total": record(dxil[:-1]),
            "part count": record(dxil[:28] + struct.pack("<I", 999) + dxil[32:]),
            "offset in table": record(dxil[:32] + struct.pack("<I", 32) + dxil[36:]),
            "short part": record(dxil[:44] + struct.pack("<I", len(dxil)) + dxil[48:]),
            "too many parts": record(container((b"ISG1", signature(15)), (b"DXIL", bytes(4)),
                                               *[(b"TEST", b"")] * 255)),
            "no signature": record(dxil.replace(b"ISG1", b"OSG1")),
            "no program": record(container((b"ISG1", signature(1)))),
        }
        for problem, data in malformed.items():
            with self.subTest(problem=problem), self.assertRaises(ValueError):
                read_pixel(io.BytesIO(data))

    def test_shards_are_sampled_evenly_and_only_aggregate_counts_are_returned(self):
        a, b, c = program(1), program(2), program(1, usage=3)
        fixtures = {
            "00/first": record(a),
            "00/second": record(b),
            "00/broken": record(b)[:-1],
            "00/incomplete": record(a)[:32],
            "00/unsupported": b"not a shader",
            "80/repeated": record(a),
            "80/changed": record(c),
            "80/another-stage": record(c, stage=4),
            "01/unsampled": record(program(4)),
        }
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name, data in fixtures.items():
                path = root / name
                path.parent.mkdir(exist_ok=True)
                path.write_bytes(data)
            (root / "00" / "empty").mkdir()

            def snapshot():
                return {p: (p.stat().st_mtime_ns, p.read_bytes() if p.is_file() else None)
                        for p in root.rglob("*")}

            before = snapshot()
            self.assertEqual(probe(root, 1), dict(
                files=5, pixels=2, skipped=1, invalid=2, programs=2, signatures=1,
                shared_programs=2, largest_group=2,
                dxil_bytes=len(a) + len(b), signature_bytes=2 * len(signature(15))))
            self.assertEqual(probe(root, 2), dict(
                files=8, pixels=4, skipped=2, invalid=2, programs=3, signatures=2,
                shared_programs=2, largest_group=2,
                dxil_bytes=2 * len(a) + len(b) + len(c),
                signature_bytes=3 * len(signature(15)) + len(signature(3))))
            self.assertEqual(snapshot(), before)
