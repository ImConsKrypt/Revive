from pathlib import Path
import struct
import tempfile
import unittest
import zlib

from cache_growth import audit


def pack(folder, records):
    folder.mkdir(exist_ok=True)
    data = bytearray(b'VXSH2DATA0000001')
    index = bytearray(b'VXSH2INDX0000001')
    for key, raw in enumerate(records):
        # Same synthetic tag for different payloads tests the full comparison.
        entry = b'VXSH2RAW' + struct.pack('<Q', len(raw)) + bytes(16) + raw
        row = struct.pack('<16sQI', bytes([key]) * 16, len(data), len(entry))
        index.extend(row + struct.pack('<I', zlib.crc32(row)))
        data.extend(entry)
    (folder / 'shaders.data').write_bytes(data)
    (folder / 'shaders.index').write_bytes(index)


class GrowthTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.old = Path(tmp.name) / 'old'
        self.new = Path(tmp.name) / 'new'
        pack(self.old, [b'abc'])
        pack(self.new, [b'abc', b'abc', b'xyz', b'xyz'])

    def test_only_exact_copies_of_original_records_count(self):
        self.assertEqual(audit(self.old, self.new), {
            'original_records': 1, 'original_data_bytes': 51,
            'appended_records': 3, 'appended_data_bytes': 105,
            'identical_to_original': 1, 'identical_data_bytes': 35,
            'other_records': 2, 'other_data_bytes': 70,
        })

    def test_no_growth(self):
        self.assertEqual(audit(self.old, self.old)['appended_records'], 0)
        pack(self.old, [])
        self.assertEqual(audit(self.old, self.new)['identical_to_original'], 0)

    def test_checks_all_originals_with_the_same_header(self):
        pack(self.old, [b'abc', b'xyz'])
        pack(self.new, [b'abc', b'xyz', b'xyz'])
        self.assertEqual(audit(self.old, self.new)['identical_to_original'], 1)

    def test_rejects_empty_payload(self):
        pack(self.new, [b'abc', b''])
        with self.assertRaisesRegex(ValueError, 'inconsistent'):
            audit(self.old, self.new)

    def test_rejects_modified_prefix(self):
        pack(self.old, [b'ABC'])
        with self.assertRaisesRegex(ValueError, 'reference bytes'):
            audit(self.old, self.new)
        pack(self.old, [b'x'])
        with self.assertRaisesRegex(ValueError, 'extension'):
            audit(self.old, self.new)

    def test_rejects_corruption_or_partial_write(self):
        for file in ('shaders.data', 'shaders.index'):
            path = self.new / file
            clean = path.read_bytes()
            for bad in (clean[:-1], clean + b'x', b''):
                with self.subTest(file=file, size=len(bad)), self.assertRaises(ValueError):
                    path.write_bytes(bad)
                    audit(self.old, self.new)
            path.write_bytes(clean)
        path.write_bytes(clean[:-1] + bytes([clean[-1] ^ 1]))
        with self.assertRaisesRegex(ValueError, 'inconsistent'):
            audit(self.old, self.new)
