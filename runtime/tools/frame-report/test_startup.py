import contextlib
import csv
import io
import json
from pathlib import Path
import unittest
from unittest.mock import patch

from startup import main, profile


def pipeline(clock, message):
    return f"2026-12-15T{clock}  INFO vx_gpu::pipeline::make: {message}"


START = pipeline("06:27:38.100Z", "pipelines: graphics pipeline residency keep_graphics_pipelines=false")
WORKERS = pipeline("06:27:40Z", "host pipeline workers: started workers=8 while_held=12 logical=32 ram_gib=Some(31)")
PRE = pipeline("06:29:16Z", "pipelines: pre-translated unique shaders for held pipelines "
               "unique_shaders=7748 held_total=8638 threads=12 chunk_size=256 ms=94961")
QUEUED = pipeline("06:29:16.5Z", "pipelines: those of the title's creations in earlier runs are queued "
                  "listed=94060 queued=7825 fast_skipped=0 hold_tier=8638 background_tier=0 "
                  "background_deferred=86235 quad_mask_variants=813 without_a_stored_shader=0 ms=96200")
RELEASE = pipeline("07:32:43.745895+01:00", "pipelines: every queued one is made, the title gets its input "
                   "made=8638 resident_graphics=5948 loaded_with_blob=1178 skipped_with_blob=0 created_without_blob=7452")
COUNTERS = (" manifest_skipped=0 translating_s=1031.4 waiting_for_translations_s=8.9 workers_making_s=3384.8"
            " pipeline_queue_peak=6923 blob_writer_queue_peak=5 shader_cache_hits=0 shader_cache_misses=7740"
            " worker_priority_boosts=0")
BENCH = ("2026-12-15T06:32:43.8Z  INFO vx_hle::bench::title: "
         "BENCH_WAIT_PIPELINES: done, input released waited_s=2.4")


class StartupTests(unittest.TestCase):
    def test_wall_time_uses_only_startup_markers(self):
        row = profile([
            "\ufeff\x1b[32m" + START + "\x1b[0m", WORKERS, PRE, QUEUED,
            BENCH.replace("done, input released waited_s=2.4", "still making pipelines waited_s=30.0"),
            RELEASE + COUNTERS, BENCH,
            pipeline("06:34:12Z", "pipeline wait: where its time went ms=99.9 driver=82.3"),
            pipeline("06:34:13Z", "host pipelines: all made made=8650 loaded=1200 workers_making_s=3400"),
        ])
        self.assertEqual(row["residency_to_input_s"], 305.645895)
        self.assertEqual(row["residency_to_workers_s"], 1.9)
        self.assertEqual(row["queue_done_to_input_s"], 207.245895)
        self.assertEqual(row["bench_wait_s"], 2.4)
        self.assertEqual(row["workers_making_thread_s"], 3384.8)
        self.assertEqual(row["translating_thread_s"], 1031.4)
        self.assertEqual(row["made"], 8638)
        self.assertEqual(row["driver_creations"], 8630)
        self.assertEqual(row["uncached_driver_pct"], 86.3499)
        self.assertEqual(row["shader_hit_pct"], 0.0)
        self.assertEqual(row["workers_while_held"], 12)
        self.assertEqual(row["unique_shaders"], 7748)
        self.assertEqual(row["pretranslate_ms"], 94961)
        self.assertEqual(row["queue_ms"], 96200)
        self.assertEqual(row["background_deferred"], 86235)

    def test_skipped_blobs_are_not_driver_creations(self):
        warm = RELEASE.replace("skipped_with_blob=0", "skipped_with_blob=7452")
        warm = warm.replace("created_without_blob=7452", "created_without_blob=0")
        row = profile([START, warm + " shader_cache_hits=19274 shader_cache_misses=3 "
                       "link_hits=10 link_misses=4 link_shared=1"])
        self.assertEqual(row["driver_creations"], 1178)
        self.assertEqual(row["uncached_driver_pct"], 0.0)
        self.assertEqual(row["shader_hit_pct"], 99.9844)
        self.assertEqual(row["link_hits"], 10)
        self.assertIsNone(row["bench_wait_s"])
        self.assertIsNone(row["queue_done_to_input_s"])
        self.assertIsNone(row["residency_to_workers_s"])
        self.assertIsNone(row["queue_ms"])

    def test_old_formats_and_unknown_measurements(self):
        row = profile([START, PRE.replace("held pipelines", "hold-tier pipelines").replace(" held_total=8638", ""),
                       RELEASE])
        self.assertEqual(row["pretranslate_threads"], 12)
        for key in ("shader_cache_hits", "link_hits", "workers_making_thread_s", "shader_hit_pct", "listed"):
            self.assertIsNone(row[key])
        no_driver = RELEASE.replace("1178", "0").replace("7452", "0")
        for extra in (" shader_cache_hits=0 shader_cache_misses=0", " shader_cache_misses=3"):
            row = profile([START, no_driver + extra])
            self.assertIsNone(row["uncached_driver_pct"])
            self.assertIsNone(row["shader_hit_pct"])

    def test_missing_repeated_or_misordered_markers(self):
        for lines in ([], [START], [RELEASE], [START, BENCH], [RELEASE, START],
                      [START, START, RELEASE], [START, RELEASE, RELEASE],
                      [START, RELEASE, START, RELEASE], [START, RELEASE.rsplit(" ", 1)[0]],
                      [START, RELEASE.replace("07:32", "06:32")],
                      [START, RELEASE.replace("+01:00", "")],
                      [START, QUEUED.replace("06:29", "06:58"), RELEASE]):
            with self.subTest(lines=lines), self.assertRaises(ValueError):
                profile(lines)

    def test_invalid_or_partial_fields(self):
        for extra in (" made=1", " translating_s=NaN", " translating_s=-1", " translating_s=1e400",
                      " shader_cache_hits=18446744073709551616", " shader_cache_hits=1.5",
                      " link_misses=" + "8" * 5000, " translating_s=", " worker_priority_"):
            with self.subTest(extra=extra[:50]), self.assertRaises(ValueError):
                profile([START, RELEASE + extra])
        with self.assertRaises(ValueError):
            profile([START, RELEASE, BENCH.replace("2.4", "inf")])

    def test_cli_numbered_csv_and_json_without_private_fields(self):
        for flags in ([], ["--json"]):
            output = io.StringIO()
            streams = [io.StringIO(START + "\n" + RELEASE + extra) for extra in (" secret=private", COUNTERS)]
            with patch.object(Path, "open", side_effect=streams), contextlib.redirect_stdout(output):
                main([*flags, "private-first.log", "private-second.log"])
            data = output.getvalue()
            self.assertNotIn("private", data)
            self.assertNotIn("pipelines:", data)
            if flags:
                first, second = json.loads(data)
                self.assertIsNone(first["shader_hit_pct"])
                self.assertEqual(second["shader_hit_pct"], 0.0)
            else:
                first, second = csv.DictReader(io.StringIO(data))
                self.assertEqual(first["shader_hit_pct"], "")
                self.assertEqual(second["shader_hit_pct"], "0.0")
            self.assertEqual((int(first["run"]), int(second["run"])), (1, 2))

    def test_bad_second_run_never_prints_a_partial_result_or_private_data(self):
        for problem in (OSError("private"), io.StringIO(START.replace("2026", "private") + "\n" + RELEASE)):
            output, errors = io.StringIO(), io.StringIO()
            with patch.object(Path, "open", side_effect=[io.StringIO(START + "\n" + RELEASE), problem]):
                with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
                    with self.assertRaises(SystemExit) as exc:
                        main(["--json", "first.log", "private.log"])
            self.assertEqual(exc.exception.code, 2)
            self.assertEqual(output.getvalue(), "")
            self.assertIn("run 2", errors.getvalue())
            self.assertNotIn("private", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
