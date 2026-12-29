import io
from pathlib import Path
import tempfile
import unittest
import zipfile

import triage


class ReportTests(unittest.TestCase):
    def test_device_removal_is_distinct_from_its_cause(self):
        log = io.BytesIO(b"ReVIve: host GPU failure: device removed: Hung (0x887A0006)\r\n"
                         b"exit code: Some(-2005270523)\r\n")
        self.assertEqual(triage.classify(log), "0x887A0005 (host GPU failure) / recorded reason 0x887A0006 (device hung)")

    def test_old_recording_failure_has_no_device_reason(self):
        for name in (b"VIctory", b"VictoryX", b"ReVIve"):
            log = name + b": host GPU failure: a host state prelude did not record (error (0x80070057)); diagnostics (0x887A0004)\nexit code: Some(-2005270523)"
            self.assertEqual(triage.classify(io.BytesIO(log)),
                             "0x887A0005 (host GPU failure) / command recording failed 0x80070057")

    def test_localized_message_can_span_two_lines(self):
        for hr, label in ((b"887A0020", "driver internal error"), (b"887A0007", "device reset")):
            log = b"VIctory: host GPU failure: device removed: driver failed,\r\noperation stopped (0x" + hr + b"); details"
            self.assertIn(label, triage.classify(io.BytesIO(log)))
        closed = b"ReVIve: host GPU failure: device removed: unknown; details\nother (0x887A0006)"
        self.assertNotIn("device hung", triage.classify(io.BytesIO(closed)))

    def test_long_lines_and_unrelated_diagnostics(self):
        log = b"x" * (1024 * 1024) + b"exit code: Some(1)\n"
        self.assertEqual(triage.classify(io.BytesIO(log)), "no exit recorded")
        log = b"VictoryX: host GPU failure: " + b"x" * 240000 + b"; device removed: Hung (0x887A0006)"
        self.assertIn("device hung", triage.classify(io.BytesIO(log)))
        log = b"ReVIve: host GPU failure: device removed: unknown; no breadcrumbs (0x887A0004)"
        self.assertEqual(triage.classify(io.BytesIO(log)), "host GPU failure without exit line")

    def test_first_start_and_unknown_end(self):
        self.assertEqual(triage.classify(io.BytesIO(b"exit code: Some(-1073740791)")), "0xC0000409 (fast fail)")
        self.assertEqual(triage.classify(io.BytesIO(b"private\\path\\0x887a0005")), "no exit recorded")
        self.assertEqual(triage.classify(io.BytesIO(b"exit code: None")), "stopped")

    def test_only_run_logs_in_a_report(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "report.zip"
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("logs/run-123.log", "private text\nexit code: Some(0)")
                archive.writestr("logs\\run-456.LOG", "ReVIve: host GPU failure: graphics queue")
                archive.writestr("data/crashes.log", "exit code: Some(1)")
                archive.writestr("settings.ini", "exit code: Some(1)")
            self.assertEqual(list(triage.reports(path)), ["0x00000000 (clean exit)", "host GPU failure without exit line"])
            self.assertEqual(list(Path(folder).iterdir()), [path])
