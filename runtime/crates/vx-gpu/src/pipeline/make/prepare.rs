//! Standalone preparation uses the same scoped blob store, guarded D3D12
//! workers and shader translator as a run. It never needs a title thread.
use super::{
    Arc, AtomicBool, DONE, DONE_WAITERS, Duration, FxHashSet, HOLD, Instant, Ordering, Pending,
    WAITING, queue,
};
use crate::pipeline::{blobs, created, manifest};

// Several jobs per worker absorb short compiles. Cancellation withdraws
// the unclaimed part of the window before draining the workers.
const WINDOW: usize = 64;
const PROGRESS_EVERY: Duration = Duration::from_millis(150);
const CHECKPOINT_EVERY_BLOBS: u64 = 512;
const CHECKPOINT_EVERY_TIME: Duration = Duration::from_secs(10);
/// Bound queued blob writes in RAM so 16 D3D12 compiler workers cannot outrun
/// disk persistence by thousands of PSOs before a window close or driver reset.
const MAX_INFLIGHT_WRITES: u64 = 512;
const ABORT_FLUSH_LIMIT: Duration = Duration::from_secs(3);

#[derive(Clone, Debug)]
struct CheckpointCadence {
    last_written: u64,
    last_at: Instant,
    every_blobs: u64,
    every_time: Duration,
}

impl CheckpointCadence {
    fn new(written: u64, now: Instant) -> Self {
        Self {
            last_written: written,
            last_at: now,
            every_blobs: CHECKPOINT_EVERY_BLOBS,
            every_time: CHECKPOINT_EVERY_TIME,
        }
    }

    fn should_flush(&self, written: u64, manifest_dirty: bool, now: Instant) -> bool {
        let delta = written.saturating_sub(self.last_written);
        if delta >= self.every_blobs {
            return true;
        }
        (delta > 0 || manifest_dirty) && now.saturating_duration_since(self.last_at) >= self.every_time
    }

    fn note_flushed(&mut self, written: u64, now: Instant) {
        self.last_written = written;
        self.last_at = now;
    }
}

/// Best-effort bounded flush on cancellation or stall so partial compilation
/// progress is durably checkpointed before `prepare_known` returns an error.
fn flush_partial_progress() {
    crate::shader_cache::flush();
    let began = Instant::now();
    while blobs::queued_writes() != 0 && began.elapsed() < ABORT_FLUSH_LIMIT {
        std::thread::sleep(Duration::from_millis(20));
    }
    let _ = blobs::checkpoint_sync(Duration::from_secs(2));
    let _ = manifest::flush();
}

enum Submission {
    Cached,
    Skipped,
    Queued,
}

fn submit(job: &Arc<Pending>, fast: bool) -> Submission {
    // queue() silently declines these. They will never notify a waiter.
    if job.shaders.is_empty() || crate::pipeline::skipped_shader(&job.shaders).is_some() {
        return Submission::Skipped;
    }
    // Only fresh, unshared, undrawn graphics reach this shortcut. Leave
    // exclusions to make() so its diagnostics and failure counts still apply.
    if fast
        && manifest::expected_bytes(job.key()).is_some_and(|name| blobs::on_disk_bytes(&name))
        && !super::is_bad_key(job.key())
        && super::left_out(&job.shaders).is_none()
    {
        blobs::PASSED_OVER.fetch_add(1, Ordering::Relaxed);
        manifest::SKIPPED.fetch_add(1, Ordering::Relaxed);
        return Submission::Cached;
    }
    queue(job);
    Submission::Queued
}

// Bound each pass even when every entry is a hit, so progress and active
// workers are serviced throughout a large catalogue.
fn advance(
    active: &mut Vec<Arc<Pending>>,
    mut next: impl FnMut() -> Option<(Arc<Pending>, Submission)>,
) -> (u64, u64) {
    let (mut processed, mut skipped) = (0, 0);
    for _ in 0..WINDOW {
        if active.len() == WINDOW {
            break;
        }
        let Some((job, result)) = next() else { break };
        match result {
            Submission::Queued => {
                active.push(job);
                continue;
            }
            Submission::Skipped => skipped += 1,
            Submission::Cached => {}
        }
        processed += 1;
    }
    active.retain(|job| {
        if !job.warmed.load(Ordering::Acquire) {
            let Some(made) = job.made.get() else {
                return true;
            };
            if made.is_none() {
                skipped += 1;
            }
        }
        processed += 1;
        false
    });
    (processed, skipped)
}

// Only standalone, unshared jobs are in this window. Queue::pop claims a
// job under the same lock and skips stale entries in all three queued lanes.
// Leave claimed jobs in active and account for withdrawals outside the lock.
fn withdraw_queued(active: &mut Vec<Arc<Pending>>) -> Vec<Arc<Pending>> {
    let _queue = super::QUEUE.lock();
    active
        .extract_if(.., |job| {
            if job.queue_state.load(Ordering::Relaxed) != super::QUEUED {
                return false;
            }
            job.queue_state.store(super::NOT_QUEUED, Ordering::Relaxed);
            true
        })
        .collect()
}

fn wait_for_completion(active: &[Arc<Pending>]) {
    // Register before rechecking under the notifier's lock. A worker
    // notifies before decrementing WAITING, so bound the final drain too.
    DONE_WAITERS.fetch_add(1, Ordering::SeqCst);
    let (lock, done) = &DONE;
    let mut held = lock.lock();
    if WAITING.load(Ordering::Acquire) != 0
        && !active
            .iter()
            .any(|p| p.warmed.load(Ordering::Acquire) || p.made.get().is_some())
    {
        let ms = if active.is_empty() { 1 } else { 25 };
        let _ = done.wait_for(&mut held, Duration::from_millis(ms));
    }
    DONE_WAITERS.fetch_sub(1, Ordering::SeqCst);
}

fn stalled(last: &mut Instant, now: Instant, progressed: bool, limit: Duration) -> bool {
    if progressed {
        *last = now;
    }
    now.duration_since(*last) >= limit
}

/// For a separate, single-use process. Returns (processed, skipped), or
/// (0, 0) when there is no usable local catalogue. The optional drawn-only
/// mode is for a short preparation of a previously played route.
pub fn prepare_known(
    drawn_only: bool,
    cancel: &AtomicBool,
    mut progress: impl FnMut(u64, u64),
) -> Result<(u64, u64), String> {
    if cancel.load(Ordering::Acquire) {
        return Err("Preparation cancelled.".into());
    }
    let dir = blobs::dir().ok_or("No pipeline cache folder was configured.")?;
    let drawn = super::drawn_set();
    let quads = created::quads();
    let mut keys = FxHashSet::default();
    // Preserve catalogue order within each priority without sorting and
    // repeatedly hashing keys. Only the last group can bypass the workers.
    let (mut compute, mut seen, mut other) = (Vec::new(), Vec::new(), Vec::new());
    let without_shader = created::read_for_preparation(dir, |p| {
        let p = Arc::new(p);
        if cancel.load(Ordering::Acquire) {
            return p;
        }
        let quad = p.graphics.as_deref().is_some_and(|g| {
            quads.contains(p.key()) || (super::quad_prewarm() && g.takes_quad_mask())
        });
        let computes = p.computes();
        let drawn = !computes && drawn.contains(p.key());
        if (!drawn_only || computes || drawn || quad) && keys.insert(p.packed_key()) {
            if computes {
                compute.push(Arc::clone(&p));
            } else if drawn {
                seen.push(Arc::clone(&p));
            } else {
                other.push(Arc::clone(&p));
            }
            if quad {
                seen.push(Arc::new(Pending::quad_of(&p)));
            }
        }
        p
    })
    .map_err(|e| format!("Could not read the pipeline catalogue ({e})."))?;
    if cancel.load(Ordering::Acquire) {
        return Err("Preparation cancelled.".into());
    }
    let count = compute.len() + seen.len() + other.len();
    if count == 0 {
        return Ok((0, 0));
    }
    drop((keys, quads));
    let missing = if drawn_only { 0 } else { without_shader };
    crate::host::host().ok_or("Could not initialize the D3D12 device.")?;
    blobs::entries_dir().ok_or("No persistent pipeline store for this adapter and driver. Check the pipeline cache settings.")?;
    manifest::load();
    let fast = manifest::mode() == manifest::Mode::On
        && !blobs::warm_from_blobs()
        && !super::keep_graphics_pipelines();
    let total = count as u64 + missing;
    let mut processed = missing;
    let mut skipped = missing;
    progress(processed, total);
    // A sliding window keeps workers busy behind a slow compilation. Retire
    // finished objects even if an earlier job is still inside the driver.
    HOLD.store(true, Ordering::Relaxed);
    let jobs = compute
        .into_iter()
        .chain(seen)
        .map(|p| (p, false))
        .chain(other.into_iter().map(|p| (p, fast)));
    let mut jobs = Some(jobs);
    let stopping = || {
        cancel.load(Ordering::Acquire)
            || blobs::write_failures() != 0
            || crate::shader_cache::write_failed()
    };
    let mut active = Vec::with_capacity(WINDOW);
    let mut last_update = Instant::now();
    let mut last_completion = last_update;
    let mut checkpoint = CheckpointCadence::new(blobs::written_count(), last_update);
    let mut resumed_reported = false;
    loop {
        if !stopping() && blobs::queued_writes() > MAX_INFLIGHT_WRITES {
            std::thread::sleep(Duration::from_millis(10));
        }
        let (done, failed) = advance(&mut active, || {
            if stopping() {
                return None;
            }
            let (job, fast) = jobs.as_mut()?.next()?;
            let result = submit(&job, fast);
            Some((job, result))
        });
        processed += done;
        skipped += failed;
        if jobs.is_some() && stopping() {
            for job in withdraw_queued(&mut active) {
                super::finished(&job);
            }
            // Release the rest of the catalogue while in-flight jobs drain.
            jobs = None;
        }
        let now = Instant::now();
        if !resumed_reported && processed > missing && (active.len() == WINDOW || jobs.is_none()) {
            resumed_reported = true;
            if processed < total {
                progress(processed, total);
                last_update = now;
            }
        }
        if !stopping() && checkpoint.should_flush(blobs::written_count(), manifest::unsaved(), now) {
            crate::shader_cache::flush();
            blobs::request_checkpoint();
            let written = blobs::written_count();
            let stamped = Instant::now();
            checkpoint.note_flushed(written, stamped);
            tracing::debug!(
                processed,
                total,
                written,
                checkpoints = blobs::checkpoints(),
                "pipelines: incremental preparation checkpoint"
            );
        }
        if stalled(
            &mut last_completion,
            now,
            done != 0,
            Duration::from_secs(180),
        ) {
            HOLD.store(false, Ordering::Relaxed);
            flush_partial_progress();
            if cancel.load(Ordering::Acquire) {
                return Err("Preparation cancelled.".into());
            }
            return Err("Pipeline compilation stopped making progress.".into());
        }
        if active.is_empty()
            && WAITING.load(Ordering::Acquire) == 0
            && (processed == total || jobs.is_none())
        {
            break;
        }
        if processed < total && now.duration_since(last_update) >= PROGRESS_EVERY {
            progress(processed, total);
            last_update = Instant::now();
        }
        if done == 0 {
            wait_for_completion(&active);
        }
    }
    HOLD.store(false, Ordering::Relaxed);
    // Report work completed during the drain even between progress ticks.
    // Suppress a final 100% on cancellation or a known cache write failure.
    if processed < total || !stopping() {
        progress(processed, total);
    }
    let (link_hits, link_misses, link_shared) = super::super::host::link_counts();
    tracing::info!(
        link_hits,
        link_misses,
        link_shared,
        checkpoints = blobs::checkpoints(),
        "pipelines: preparation shader links"
    );
    crate::shader_cache::flush();
    let mut remaining = blobs::queued_writes();
    let mut last_write = Instant::now();
    while remaining != 0 {
        std::thread::sleep(Duration::from_millis(40));
        let queued = blobs::queued_writes();
        if stalled(
            &mut last_write,
            Instant::now(),
            queued < remaining,
            Duration::from_secs(120),
        ) {
            let _ = blobs::checkpoint_sync(Duration::from_secs(2));
            let _ = manifest::flush();
            return Err("Timed out saving the prepared pipelines.".into());
        }
        remaining = queued;
    }
    let _ = blobs::checkpoint_sync(Duration::from_secs(30));
    if let Some(Err(e)) = manifest::flush() {
        return Err(format!("Could not save the pipeline manifest ({e})."));
    }
    if blobs::write_failures() != 0 || crate::shader_cache::write_failed() {
        return Err(
            "Some pipelines could not be cached. Check disk space and driver support.".into(),
        );
    }
    if cancel.load(Ordering::Acquire) {
        return Err("Preparation cancelled.".into());
    }
    if skipped == processed {
        return Err("None of the recorded pipelines could be prepared.".into());
    }
    Ok((processed, skipped))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pending() -> Arc<Pending> {
        Arc::new(Pending::new(Vec::new(), None))
    }

    #[test]
    fn a_pre_cancelled_run_never_opens_the_cache() {
        for drawn in [false, true] {
            let result = prepare_known(drawn, &AtomicBool::new(true), |_, _| panic!("unexpected progress"));
            assert_eq!(result.unwrap_err(), "Preparation cancelled.");
        }
    }

    #[test]
    fn packed_keys_keep_the_full_identity_of_base_and_quad_pipelines() {
        let base = pending();
        let quad = Pending::quad_of(&base);
        let mut keys = FxHashSet::default();
        for job in [&*base, &quad] {
            let text: String = job.packed_key().iter().map(|b| format!("{b:02x}")).collect();
            assert_eq!(text, job.key());
            assert!(keys.insert(job.packed_key()));
        }
        assert!(!keys.insert(pending().packed_key()));
        assert!(!keys.insert(Pending::quad_of(&base).packed_key()));
    }

    #[test]
    fn declined_jobs_do_not_block_refills_behind_a_slow_worker() {
        let slow = pending();
        let mut active = vec![slow.clone()];
        let declined = pending();
        let mut jobs = (0..WINDOW - 1)
            .map(|_| (declined.clone(), submit(&declined, true)))
            .chain([(pending(), Submission::Queued)]);
        let counts = advance(&mut active, || jobs.next());
        assert_eq!(counts, ((WINDOW - 1) as u64, (WINDOW - 1) as u64));
        assert_eq!(active.len(), 2);
        assert!(Arc::ptr_eq(&active[0], &slow));
    }

    #[test]
    fn cached_catalogue_advances_in_bounded_passes_without_skips() {
        let hit = pending();
        let mut active = Vec::new();
        let mut jobs = (0..50_001).map(|_| (hit.clone(), Submission::Cached));
        let mut processed = 0;
        while jobs.len() != 0 {
            let expected = jobs.len().min(WINDOW);
            let counts = advance(&mut active, || jobs.next());
            assert_eq!(counts, (expected as u64, 0));
            assert!(active.is_empty());
            processed += counts.0;
        }
        assert_eq!(processed, 50_001);
    }

    #[test]
    fn cancelling_a_full_window_only_drains_claimed_jobs() {
        use super::super::{MAKING, QUEUED, Queue};

        for lookahead in [0, 256] {
            let mut queue = Queue::new();
            queue.lookahead = Some(lookahead);
            let mut active: Vec<_> = (0..WINDOW).map(|_| pending()).collect();
            for (i, job) in active.iter().enumerate() {
                assert_eq!(queue.push_in_lane(job, QUEUED, i % 2 != 0), Some(true));
            }
            let claimed = queue.pop(0).unwrap();
            assert_eq!(withdraw_queued(&mut active).len(), WINDOW - 1);
            assert!(withdraw_queued(&mut active).is_empty());
            assert!(queue.pop(1).is_none());
            assert_eq!(active.len(), 1);
            assert!(Arc::ptr_eq(&active[0], &claimed));
            assert_eq!(claimed.queue_state.load(Ordering::Relaxed), MAKING);
            assert_eq!(advance(&mut active, || None), (0, 0));
            claimed.warmed.store(true, Ordering::Release);
            assert_eq!(advance(&mut active, || None), (1, 0));
            assert!(active.is_empty());
        }
    }

    #[test]
    fn stopping_drains_out_of_order_completions_once() {
        let slow = pending();
        let mut active = vec![slow.clone(), pending(), pending()];
        active[1].warmed.store(true, Ordering::Relaxed);
        assert!(active[2].made.set(None).is_ok());
        assert_eq!(advance(&mut active, || None), (2, 1));
        assert_eq!(advance(&mut active, || None), (0, 0));
        slow.warmed.store(true, Ordering::Relaxed);
        assert_eq!(advance(&mut active, || None), (1, 0));
        assert!(active.is_empty());
    }

    #[test]
    fn long_flush_times_out_only_after_an_idle_interval() {
        let start = Instant::now();
        let mut last = start;
        let limit = Duration::from_secs(120);
        let mut at = |seconds, progress| {
            stalled(
                &mut last,
                start + Duration::from_secs(seconds),
                progress,
                limit,
            )
        };
        assert!(!at(110, true));
        assert!(!at(220, true));
        assert!(!at(339, false));
        assert!(at(340, false));
    }

    #[test]
    fn incremental_checkpoint_triggers_on_blob_batch_or_elapsed_dirty_window() {
        let t0 = Instant::now();
        let mut cadence = CheckpointCadence::new(100, t0);
        assert!(!cadence.should_flush(100, false, t0 + Duration::from_secs(30)));
        assert!(!cadence.should_flush(200, false, t0 + Duration::from_secs(9)));
        // Time threshold reached with new blobs written.
        assert!(cadence.should_flush(200, false, t0 + CHECKPOINT_EVERY_TIME));
        // Time threshold reached with only manifest dirty (existing blobs verified).
        assert!(cadence.should_flush(100, true, t0 + CHECKPOINT_EVERY_TIME));
        // Blob stride reached before the time window.
        assert!(cadence.should_flush(100 + CHECKPOINT_EVERY_BLOBS, false, t0 + Duration::from_secs(2)));
        let t1 = t0 + Duration::from_secs(12);
        cadence.note_flushed(612, t1);
        assert!(!cadence.should_flush(612, false, t1 + Duration::from_secs(60)));
        assert!(cadence.should_flush(612 + CHECKPOINT_EVERY_BLOBS, false, t1 + Duration::from_secs(1)));
    }
}
