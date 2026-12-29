import unittest

from spots import parse


def spot(name, *waits):
    return [
        "BENCH_SPOT_START spot=" + name + " seconds=10",
        *waits,
        "BENCH_SPOT_END spot=" + name + " elapsed_s=10.00",
        f"BENCH_FRAMES spot={name} frames=510 avg_fps=51.0 low1_fps=40.0 low01_fps=30.1 "
        "p50_ms=19.5 p95_ms=21.0 p99_ms=23.0 max_ms=33.2 hitches=0 n50=0 n100=0",
    ]


START = "BENCH_START: starting automated benchmark runner spec=builtin:smoke steps=3"
DONE = "BENCH_COMPLETE: flushing caches and exiting cleanly"
WAIT = "pipeline wait: where its time went ms=827.2 making=827.1 translate=66.7 driver=760.2"


class SpotTests(unittest.TestCase):
    def test_only_the_longest_wait_inside_the_measured_window(self):
        run = [
            START.replace("smoke", "cruise"),
            'FSR: first upscaler dispatch inputs audited upscaler="FSR" render=1920x1088 upscale=3840x2160 exposure=false',
            WAIT, *spot("spawn_idle"), WAIT, *spot("cruise_out"),
            *spot("cruise_back", WAIT, WAIT.replace("ms=827.2", "ms=827.0")), DONE,
        ]
        rows = parse(run)
        self.assertEqual([r["wait_ms"] for r in rows], ["", "", 827.2])
        self.assertEqual(rows[2]["driver_ms"], 760.2)
        self.assertEqual(rows[2]["translate_ms"], 66.7)
        self.assertEqual(rows[0]["first_render"], "1920x1088")
        self.assertEqual(rows[0]["first_output"], "3840x2160")

    def test_absent_dispatch_stays_unknown(self):
        row, = parse([START, *spot("spawn"), DONE])
        self.assertEqual((row["first_render"], row["first_output"]), ("", ""))
        self.assertEqual(row["frames"], 510)

    def test_failed_mixed_and_empty_runs_never_look_complete(self):
        good = [START, *spot("spawn"), DONE]
        for invalid in [good[:-1], good + good, [START, DONE],
                        [START, *spot("private"), DONE],
                        [START, "BENCH_ENV_FAILED", *spot("spawn"), DONE],
                        [START, "BENCH_FRAMES: window buffer full", *spot("spawn"), DONE],
                        [s.replace("frames=510", "frames=0") for s in good],
                        [s.replace("p99_ms=23.0", "p99_ms=nan") for s in good]]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                parse(invalid)
