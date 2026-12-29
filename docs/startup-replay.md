# Pipeline startup on December 15

Two successive launches on the same RX 9070 XT reached input release in
**305.65 s and 3.30 s** from the graphics pipeline residency message.
These are historical observations from December 15, 2026. Both launches
used Series X, a 2560 x 1440 output, a 60 FPS cap, ray tracing on and frame
generation initially off. Each listed 94,060 jobs, held input for 8,638 jobs
and used 12 workers during the hold.

| Measurement | First launch | Repeat |
| --- | ---: | ---: |
| Residency to worker start | 21.892 s | 1.541 s |
| Worker start to last recorded job queued | 95.941 s | 0.960 s |
| Last recorded job queued to input release | 187.813 s | 0.802 s |
| **Residency to input release** | **305.646 s** | **3.302 s** |
| Pretranslation within queue preparation | 94,961 ms | 242 ms |
| Shader cache hits / misses | 0 / 7,740 | 7,740 / 0 |
| Driver creations with / without a cached blob | 1,178 / 7,452 | 8,630 / 0 |
| Share of driver creations without a blob | 86.35% | 0% |

The first three rows split elapsed time at log markers. Rounding can affect
their sum. Workers can create pipelines while other jobs are still being
queued. The runtime's queue timer includes pretranslation and starts
independently of the worker message.

The first launch already reused 1,178 blobs. Time before workers started
also changed by more than 20 seconds. This pair cannot isolate the effect
of [offline preparation](performance-preview.md#prepare-before-playing).
Preparation can move translation and compilation of recorded pipelines
ahead of play. A warm launch still loads resident pipelines, and new
effects can require more work. The first log has presentation reports but
no first upscaler dispatch to confirm render size. Use
[matched scenes](../runtime/tools/frame-report/README.md#compare-measured-scenes)
to measure FPS and hitches separately.

## Replay the calculations

Run this PowerShell block from the repository root with Python 3.9 or newer.
It feeds the [startup reader](../runtime/tools/frame-report/startup.py)
synthetic events built from relative timestamps and selected counters.
It needs no private logs, game files or GPU. The output shows each elapsed
total in seconds, pretranslation in milliseconds and the uncached percentage.

```powershell
@'
from datetime import datetime, timedelta, timezone
import sys
sys.path.insert(0, "runtime/tools/frame-report")
import startup

def event(seconds, marker, fields=""):
    time = datetime(2000, 1, 1, tzinfo=timezone.utc) + timedelta(seconds=seconds)
    return f"{time.isoformat()} INFO {startup.PIPELINE}: {marker} {fields}"

def replay(workers, translated, queued, released, pre_ms, queue_ms, loaded, built, hits, misses):
    row = startup.profile([
        event(0, startup.START),
        event(workers, startup.WORKERS, "while_held=12"),
        event(translated, startup.OLD_PRETRANSLATE, f"unique_shaders=7748 threads=12 ms={pre_ms}"),
        event(queued, startup.QUEUED, f"listed=94060 queued=7825 hold_tier=8638 ms={queue_ms}"),
        event(released, startup.RELEASE, "made=8638 resident_graphics=5948 skipped_with_blob=0 "
              f"loaded_with_blob={loaded} created_without_blob={built} "
              f"shader_cache_hits={hits} shader_cache_misses={misses}"),
    ])
    print(row["residency_to_input_s"], row["pretranslate_ms"], row["uncached_driver_pct"])

replay(21.892264, 117.833030, 117.833361, 305.645895, 94961, 95951, 1178, 7452, 0, 7740)
replay(1.540557, 2.500211, 2.500512, 3.302354, 242, 960, 8630, 0, 7740, 0)
'@ | python -B -
```
