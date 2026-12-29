//! Preparing pipelines without the game: `<runtime> prepare-pipelines <game exe> [--drawn-only]` as a hidden
//! child process with the game's own environment, its progress read from its standard output.
//!
//! Everything that can wait (starting the process, reading, waking the page) is on threads of its
//! own: the callers hold the launcher's lock. The runtime writes these lines, among its log's:
//!
//! - `PREPARE progress <done> <total>` (`total` is 0 while it still reads the list)
//! - Optional `PREPARE stats <elapsed_ms> <loaded> <made> <passed> <link_hits> <link_misses> <link_shared>`
//! - `PREPARE done <done> <total> <skipped>` requires all records processed,
//!   at least one prepared pipeline and exit code 0.
//! - `PREPARE empty` and `PREPARE error <message>`
//!
//! A `cancel` line on its standard input makes it finish the writes under way and exit.

use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::core::PlayContext;
use crate::process::Wake;
use crate::profile::LaunchPlan;

/// How often the child is looked at.
const POLL: Duration = Duration::from_millis(50);
/// The page is woken for progress at most this often (the end wakes it at once).
const WAKE_EVERY: Duration = Duration::from_millis(200);
/// How long the output may stay open after the exit (a process the child left behind holds it).
const OUTPUT_GRACE: Duration = Duration::from_secs(2);
/// Leave time for pending writes. A stuck driver must not hold the cache forever.
const CANCEL_GRACE: Duration = Duration::from_secs(30);
/// A longer output line is skipped, never kept.
const MAX_LINE: usize = 8 * 1024;
/// Characters of the runtime's error message shown.
const MAX_MESSAGE: usize = 400;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    Running,
    Done,
    Error,
    Cancelled,
}

impl Phase {
    fn name(self) -> &'static str {
        match self {
            Phase::Running => "running",
            Phase::Done => "done",
            Phase::Error => "error",
            Phase::Cancelled => "cancelled",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
struct Stats {
    elapsed_ms: u64,
    loaded: u64,
    made: u64,
    passed: u64,
    link_hits: u64,
    link_misses: u64,
    link_shared: u64,
}

/// One line of the protocol.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Report {
    Progress { done: u64, total: u64 },
    Stats(Stats),
    Done { done: u64, total: u64, skipped: u64 },
    Empty,
    Error(String),
}

/// Read N unsigned decimal integers within JavaScript's safe integer range.
fn numbers<const N: usize>(tail: &str) -> Option<[u64; N]> {
    const MAX_SAFE_INTEGER: u64 = (1 << 53) - 1;
    let mut words = tail.split_whitespace();
    let mut values = [0; N];
    for value in &mut values {
        let word = words.next()?;
        if !word.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        *value = word.parse().ok()?;
        if *value > MAX_SAFE_INTEGER {
            return None;
        }
    }
    words.next().is_none().then_some(values)
}

/// The protocol line in `line`, if it is a well-formed one.
fn parse(line: &str) -> Option<Report> {
    let line = crate::process::strip_ansi(line);
    let rest = line.trim().strip_prefix("PREPARE ")?.trim_start();
    let (word, tail) = rest.split_once(char::is_whitespace).unwrap_or((rest, ""));
    match word {
        "progress" => {
            let [done, total] = numbers::<2>(tail)?;
            Some(Report::Progress { done, total })
        }
        "stats" => {
            let [elapsed_ms, loaded, made, passed, link_hits, link_misses, link_shared] = numbers::<7>(tail)?;
            Some(Report::Stats(Stats {
                elapsed_ms, loaded, made, passed, link_hits, link_misses, link_shared,
            }))
        }
        "done" => {
            let [done, total, skipped] = numbers::<3>(tail)?;
            (done > 0 && done == total && skipped < done).then_some(Report::Done { done, total, skipped })
        }
        "empty" if tail.trim().is_empty() => Some(Report::Empty),
        "error" => Some(Report::Error(tail.trim().chars().take(MAX_MESSAGE).collect())),
        _ => None,
    }
}

/// Gives every line to `each`, keeping at most [`MAX_LINE`] bytes; longer lines are skipped whole
/// (a cut number would read as another one).
fn read_lines(pipe: impl Read, mut each: impl FnMut(&str)) {
    let mut r = BufReader::new(pipe);
    let mut line: Vec<u8> = Vec::new();
    let mut too_long = false;
    loop {
        let chunk = match r.fill_buf() {
            Ok(c) => c,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        };
        if chunk.is_empty() {
            break;
        }
        let end = chunk.iter().position(|b| matches!(b, b'\n' | b'\r'));
        let part = &chunk[..end.unwrap_or(chunk.len())];
        if too_long || line.len() + part.len() > MAX_LINE {
            too_long = true;
            line.clear();
        } else {
            line.extend_from_slice(part);
        }
        let used = end.map_or(chunk.len(), |e| e + 1);
        r.consume(used);
        if end.is_some() {
            if !too_long && !line.is_empty() {
                each(&String::from_utf8_lossy(&line));
            }
            line.clear();
            too_long = false;
        }
    }
    if !too_long && !line.is_empty() {
        each(&String::from_utf8_lossy(&line));
    }
}

struct Status {
    drawn_only: bool,
    phase: Phase,
    message: String,
    done: u64,
    total: u64,
    stats: Option<Stats>,
    /// The last `done`, `empty` or `error` line (an error is kept over a later `done`).
    result: Option<Report>,
    cancelled: bool,
    /// The child's input, open until the cancel or the end.
    stdin: Option<ChildStdin>,
    /// Changed since the page was last woken.
    dirty: bool,
}

impl Status {
    fn new(drawn_only: bool) -> Self {
        Status {
            drawn_only,
            phase: Phase::Running,
            message: "Starting the runtime…".into(),
            done: 0,
            total: 0,
            stats: None,
            result: None,
            cancelled: false,
            stdin: None,
            dirty: false,
        }
    }

    fn apply(&mut self, report: Report) {
        if self.phase != Phase::Running {
            return;
        }
        match report {
            Report::Stats(stats) => self.stats = Some(stats),
            Report::Progress { done, total } => {
                self.done = done;
                self.total = total;
                if !self.cancelled {
                    self.message = if total == 0 {
                        "Reading the pipeline list…".into()
                    } else {
                        "Preparing pipelines…".into()
                    };
                }
                self.dirty = true;
            }
            r => {
                if let Report::Done { done, total, .. } = r {
                    self.done = done;
                    self.total = total;
                    self.dirty = true;
                }
                if !matches!(self.result, Some(Report::Error(_) | Report::Empty)) {
                    self.result = Some(r);
                }
            }
        }
    }

    fn cancel(&mut self) {
        if self.phase != Phase::Running || self.cancelled {
            return;
        }
        self.cancelled = true;
        self.message = "Stopping: finishing the pipelines under way…".into();
        self.dirty = true;
        self.send_cancel();
    }

    /// One short line into an empty pipe, which does not wait for the child to read it. The pipe
    /// closes after it.
    fn send_cancel(&mut self) {
        if let Some(mut stdin) = self.stdin.take() {
            let _ = stdin.write_all(b"cancel\n");
            let _ = stdin.flush();
        }
    }

    fn end(&mut self, phase: Phase, message: impl Into<String>) {
        self.phase = phase;
        self.message = message.into();
        self.stdin = None;
        self.dirty = false;
    }

    /// The outcome once the child has ended and its output was read.
    fn finish(&mut self, exit: Option<ExitStatus>) {
        let ok = exit.is_some_and(|s| s.success());
        let code = exit
            .and_then(|s| s.code())
            .map_or("no exit code".into(), |c| format!("exit code {c}"));
        let (phase, message) = match self.result.take() {
            _ if self.cancelled => (Phase::Cancelled, "Preparation stopped.".into()),
            Some(Report::Done { done, skipped, .. }) if ok => (
                Phase::Done,
                if skipped == 0 {
                    format!("{done} pipelines prepared.")
                } else {
                    format!("{} pipelines prepared, {skipped} skipped.", done.saturating_sub(skipped))
                },
            ),
            Some(Report::Error(m)) if !m.is_empty() => (Phase::Error, m),
            Some(Report::Error(_)) => (Phase::Error, format!("The preparation failed ({code}).")),
            Some(Report::Empty) => (Phase::Error, "The runtime found no pipelines to prepare.".into()),
            Some(_) => (
                Phase::Error,
                format!("The runtime did not end normally after preparing ({code})."),
            ),
            None if exit.and_then(|s| s.code()) == Some(78) => (
                Phase::Error,
                "This adapter lacks the DirectX ray query support required by the runtime.".into(),
            ),
            None if ok => (
                Phase::Error,
                "The runtime ended without a result: it may be too old to prepare pipelines.".into(),
            ),
            None => (
                Phase::Error,
                format!(
                    "The runtime ended before it was done ({code}): it crashed or is too old to prepare pipelines."
                ),
            ),
        };
        self.end(phase, message);
    }
}

type Shared = Arc<Mutex<Status>>;

/// Held for a few assignments only, never while waiting or waking.
fn lock(s: &Shared) -> MutexGuard<'_, Status> {
    s.lock().unwrap_or_else(|e| e.into_inner())
}

/// What to start.
struct Invocation {
    program: PathBuf,
    game: PathBuf,
    drawn_only: bool,
    workdir: Option<PathBuf>,
    env: BTreeMap<String, String>,
}

impl Invocation {
    fn new(
        program: Option<&Path>,
        workdir: Option<&Path>,
        env: &BTreeMap<String, String>,
        game: &Path,
        drawn_only: bool,
    ) -> Result<Self, String> {
        let program = program.ok_or("The runtime was not found.")?;
        // The child runs in the runtime's folder: a relative path would mean another file there.
        let game = std::path::absolute(game).map_err(|e| format!("The game's path is not usable: {e}"))?;
        let mut env = env.clone();
        // The default is to prime the driver's cache too. An explicit
        // opt-out permits verified disk hits to bypass driver creation.
        let disk_only = env.iter().any(|(k, v)| {
            k.eq_ignore_ascii_case("VICTORYX_WARM_FROM_BLOBS") && matches!(v.trim(), "0" | "off")
        });
        for (name, value) in [("VICTORYX_PRELOAD", "1"), ("VICTORYX_WARM_FROM_BLOBS", if disk_only { "0" } else { "1" })] {
            env.retain(|k, _| !k.eq_ignore_ascii_case(name));
            env.insert(name.into(), value.into());
        }
        Ok(Invocation {
            program: program.to_path_buf(),
            game,
            drawn_only,
            workdir: workdir.map(Path::to_path_buf),
            env,
        })
    }

    fn command(&self) -> Command {
        let mut cmd = Command::new(&self.program);
        cmd.arg("prepare-pipelines").arg(&self.game);
        if self.drawn_only {
            cmd.arg("--drawn-only");
        }
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        if let Some(w) = &self.workdir {
            cmd.current_dir(w);
        }
        for k in crate::process::inherited_to_clear() {
            cmd.env_remove(k);
        }
        cmd.envs(&self.env);
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            const BELOW_NORMAL_PRIORITY_CLASS: u32 = 0x0000_4000;
            cmd.creation_flags(CREATE_NO_WINDOW | BELOW_NORMAL_PRIORITY_CLASS);
        }
        cmd
    }
}

/// The job's thread: starts the child, wakes the page as it goes, and waits for its end.
fn supervise(inv: &Invocation, shared: &Shared, wake: &Wake) {
    if lock(shared).cancelled {
        lock(shared).finish(None);
        return;
    }
    let mut child = match inv.command().spawn() {
        Ok(c) => c,
        Err(e) => {
            let message = format!("Could not start {}: {e}", inv.program.display());
            lock(shared).end(Phase::Error, message);
            return;
        }
    };
    let _job = crate::process::guard_child(&child, true);
    {
        let mut s = lock(shared);
        s.stdin = child.stdin.take();
        // Cancelled while the process was starting.
        if s.cancelled {
            s.send_cancel();
        }
    }
    let (closed, output_closed) = channel::<()>();
    let reader = child.stdout.take().map(|out| {
        let shared = shared.clone();
        std::thread::Builder::new()
            .name("prepare-output".into())
            .spawn(move || {
                read_lines(out, |line| {
                    if let Some(r) = parse(line) {
                        lock(&shared).apply(r);
                    }
                });
                drop(closed);
            })
    });
    if !matches!(reader, Some(Ok(_))) {
        let _ = child.kill();
        let _ = child.wait();
        lock(shared).end(Phase::Error, "The runtime's output could not be read.");
        return;
    }
    let exit = wait(&mut child, shared, wake);
    // The last lines may still be in the pipe.
    let _ = output_closed.recv_timeout(OUTPUT_GRACE);
    lock(shared).finish(exit);
}

fn wait(child: &mut Child, shared: &Shared, wake: &Wake) -> Option<ExitStatus> {
    let mut woken: Option<Instant> = None;
    let mut stopping = None;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return Some(status),
            Ok(None) => {}
            Err(_) => return child.wait().ok(),
        }
        if lock(shared).cancelled && stopping.get_or_insert_with(Instant::now).elapsed() >= CANCEL_GRACE {
            let _ = child.kill();
            return child.wait().ok();
        }
        if woken.is_none_or(|t| t.elapsed() >= WAKE_EVERY) {
            let dirty = std::mem::take(&mut lock(shared).dirty);
            if dirty {
                wake();
                woken = Some(Instant::now());
            }
        }
        std::thread::sleep(POLL);
    }
}

/// IDs survive resetting the view to idle after a game, import or settings change.
static NEXT_JOB_ID: AtomicU64 = AtomicU64::new(1);

struct Job {
    id: u64,
    status: Shared,
    play_after: Option<PlayContext>,
}

/// The preparation job: none yet, the running one, or the last one's outcome.
#[derive(Default)]
pub struct Preparation {
    job: Option<Job>,
}

/// A blob directory or a shader cache alone cannot be replayed. Read only the
/// two headers here. The runtime validates the records before compilation.
pub fn has_catalogue(dir: &Path) -> bool {
    [("created-pipelines.bin", b"VICPSOS1"), ("created-shaders.bin", b"VICPSHD1")]
        .iter().all(|(name, tag)| {
            let Ok(mut f) = std::fs::File::open(dir.join(name)) else { return false };
            let mut first = [0; 12];
            if f.read_exact(&mut first).is_err() || !first.starts_with(*tag) {
                return false;
            }
            let len = u32::from_le_bytes(first[8..].try_into().unwrap());
            len != 0 && f.metadata().is_ok_and(|m| m.len() >= 12 + u64::from(len))
        })
}

impl Preparation {
    /// The child is starting or has not ended yet (also after [`Preparation::cancel`]).
    pub fn active(&self) -> bool {
        self.job.as_ref().is_some_and(|j| lock(&j.status).phase == Phase::Running)
    }

    /// Starts the job and returns at once; a process that cannot be started shows in
    /// [`Preparation::view`].
    pub fn start(
        &mut self,
        plan: &LaunchPlan,
        game: &Path,
        wake: Wake,
        drawn_only: bool,
        play_after: Option<PlayContext>,
    ) -> Result<u64, String> {
        let inv = Invocation::new(plan.program.as_deref(), plan.workdir.as_deref(), &plan.env, game, drawn_only)?;
        self.begin(inv, wake, play_after)
    }

    fn begin(&mut self, inv: Invocation, wake: Wake, play_after: Option<PlayContext>) -> Result<u64, String> {
        if self.active() {
            return Err("The pipelines are already being prepared.".into());
        }
        let shared: Shared = Arc::new(Mutex::new(Status::new(inv.drawn_only)));
        let job = shared.clone();
        std::thread::Builder::new()
            .name("prepare-pipelines".into())
            .spawn(move || {
                supervise(&inv, &job, &wake);
                wake();
            })
            .map_err(|e| format!("The preparation did not start: {e}"))?;
        let id = NEXT_JOB_ID.fetch_add(1, Ordering::Relaxed);
        self.job = Some(Job { id, status: shared, play_after });
        Ok(id)
    }

    /// Only the request that started this job may use it. Consume its launch
    /// before checking the current settings, so a failed handoff cannot be retried.
    pub fn take_play(&mut self, id: u64) -> Result<PlayContext, String> {
        let job = self.job.as_mut().filter(|j| j.id == id).ok_or("This preparation is no longer current.")?;
        let status = lock(&job.status);
        if status.phase != Phase::Done || status.cancelled {
            return Err("Preparation has not finished successfully.".into());
        }
        job.play_after.take().ok_or_else(|| "Play is no longer pending for this preparation.".into())
    }

    pub fn disarm_play(&mut self) {
        if let Some(job) = &mut self.job {
            job.play_after = None;
        }
    }

    /// Asks the child to stop; it stays [`Preparation::active`] until it has.
    pub fn cancel(&mut self) {
        // The worker may have finished between the last poll and this click.
        self.disarm_play();
        if let Some(j) = &self.job {
            lock(&j.status).cancel();
        }
    }

    pub fn view(&self) -> Value {
        let Some(j) = &self.job else {
            return json!({
                "job_id": 0,
                "active": false, "drawn_only": false, "phase": "idle", "message": "", "done": 0, "total": 0,
            });
        };
        let s = lock(&j.status);
        let mut view = json!({
            "job_id": j.id,
            "active": s.phase == Phase::Running,
            "drawn_only": s.drawn_only,
            "phase": s.phase.name(),
            "message": s.message,
            "done": s.done,
            "total": s.total,
        });
        if s.phase == Phase::Done && let Some(stats) = &s.stats {
            view["stats"] = json!(stats);
        }
        view
    }
}

impl Drop for Preparation {
    fn drop(&mut self) {
        self.cancel();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requires_both_catalogue_files_with_records() {
        let dir = std::env::temp_dir().join(format!("revive-test-catalogue-{}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        let ps = dir.join("created-pipelines.bin");
        let sh = dir.join("created-shaders.bin");
        std::fs::write(&ps, b"VICPSOS1\x01\0\0\0p").unwrap();
        assert!(!has_catalogue(&dir));
        for empty in [b"VICPSHD1".as_slice(), b"NOTATAG1xxxxx", b"VICPSHD1\x02\0\0\0s", b"VICPSHD1\0\0\0\0s"] {
            std::fs::write(&sh, empty).unwrap();
            assert!(!has_catalogue(&dir));
        }
        std::fs::write(&sh, b"VICPSHD1\x01\0\0\0s").unwrap();
        assert!(has_catalogue(&dir));
        std::fs::remove_file(ps).unwrap();
        std::fs::remove_file(sh).unwrap();
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn parses_only_well_formed_protocol_lines() {
        assert_eq!(
            parse("PREPARE progress 3 0"),
            Some(Report::Progress { done: 3, total: 0 })
        );
        assert_eq!(
            parse("\u{1b}[32mPREPARE done 10 10 2\u{1b}[0m\r"),
            Some(Report::Done {
                done: 10,
                total: 10,
                skipped: 2
            })
        );
        assert_eq!(parse("PREPARE empty"), Some(Report::Empty));
        assert_eq!(
            parse("PREPARE error no cache here"),
            Some(Report::Error("no cache here".into()))
        );
        for bad in [
            "",
            "PREPARE",
            "PREPARE done 8 10",
            "PREPARE done 0 0 0",
            "PREPARE done 8 10 2",
            "PREPARE done 11 10 0",
            "PREPARE done 10 10 10",
            "PREPARE done 10 10 11",
            "PREPARE done 9007199254740992 9007199254740992 0",
            "PREPARE progress x 10",
            "PREPARE progress -1 10",
            "PREPARE progress 1 2 3",
            "log: PREPARE done 1 1 0",
        ] {
            assert_eq!(parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn stats_require_seven_safe_unsigned_counts() {
        assert!(parse("PREPARE stats 0 1 2 3 4 5 9007199254740991").is_some());
        for bad in [
            "PREPARE stats 1 2 3 4 5 6",
            "PREPARE stats 1 2 3 4 5 6 7 8",
            "PREPARE stats 1 2 -3 4 5 6 7",
            "PREPARE stats 1 2 3 +4 5 6 7",
            "PREPARE stats 1 2 3 4 5.0 6 7",
            "PREPARE stats 1 2 3 4 5 6 9007199254740992",
            "PREPARE stats 18446744073709551616 2 3 4 5 6 7",
        ] {
            assert_eq!(parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn skips_overlong_lines_and_keeps_the_next() {
        let text = format!("one\r\nPREPARE done 1 1 {}\ntwo\n\nlast", "0".repeat(MAX_LINE * 4));
        let mut got = Vec::new();
        read_lines(text.as_bytes(), |l| got.push(l.to_owned()));
        assert_eq!(got, ["one", "two", "last"]);
    }

    #[test]
    fn an_error_is_kept_over_a_later_done() {
        let mut s = Status::new(false);
        s.apply(Report::Error("disk full".into()));
        s.apply(Report::Done {
            done: 1,
            total: 1,
            skipped: 0,
        });
        assert_eq!(s.result, Some(Report::Error("disk full".into())));
    }

    #[test]
    fn disk_only_is_explicit_and_handles_windows_variable_casing() {
        let env = BTreeMap::from([("victoryx_warm_from_blobs".to_owned(), "0".to_owned())]);
        let inv = Invocation::new(Some(Path::new("runtime.exe")), None, &env, Path::new("game.exe"), false).unwrap();
        assert_eq!(inv.env["VICTORYX_WARM_FROM_BLOBS"], "0");
        assert_eq!(inv.env["VICTORYX_PRELOAD"], "1");
        assert_eq!(inv.env.len(), 2);
    }

    #[test]
    fn forces_the_two_switches_and_an_absolute_game_path() {
        let env = BTreeMap::from([
            ("victoryx_preload".to_owned(), "0".to_owned()),
            ("VICTORYX_OTHER".to_owned(), "x".to_owned()),
        ]);
        let inv = Invocation::new(Some(Path::new("runtime.exe")), None, &env, Path::new("game.exe"), false).unwrap();
        assert_eq!(
            inv.env,
            BTreeMap::from([
                ("VICTORYX_OTHER".to_owned(), "x".to_owned()),
                ("VICTORYX_PRELOAD".to_owned(), "1".to_owned()),
                ("VICTORYX_WARM_FROM_BLOBS".to_owned(), "1".to_owned()),
            ])
        );
        assert!(inv.game.is_absolute());
        assert!(Invocation::new(None, None, &env, Path::new("game.exe"), false).is_err());
    }

    #[test]
    fn drawn_only_is_opt_in_and_follows_the_game_path() {
        use std::ffi::OsStr;

        let game = Path::new("game folder/game.exe");
        let command = |drawn_only| {
            Invocation::new(Some(Path::new("runtime.exe")), None, &BTreeMap::new(), game, drawn_only)
                .unwrap()
                .command()
        };
        let absolute = std::path::absolute(game).unwrap();
        let prepare = OsStr::new("prepare-pipelines");
        let path = absolute.as_os_str();
        assert!(command(false).get_args().eq([prepare, path]));
        assert!(command(true).get_args().eq([prepare, path, OsStr::new("--drawn-only")]));
    }

    #[test]
    fn idle_view() {
        let mut p = Preparation::default();
        p.cancel();
        assert!(!p.active());
        assert_eq!(p.view()["job_id"], 0);
        assert!(p.take_play(0).is_err());
        assert_eq!(p.view()["phase"], "idle");
        assert_eq!(p.view()["drawn_only"], false);
        assert!(p.view().get("stats").is_none());
    }

    fn pending_play() -> Preparation {
        Preparation {
            job: Some(Job {
                id: 17,
                status: Arc::new(Mutex::new(Status::new(false))),
                play_after: Some(PlayContext::default()),
            }),
        }
    }

    #[test]
    fn stats_stay_private_until_success_and_never_grant_play() {
        let mut p = pending_play();
        let shared = p.job.as_ref().unwrap().status.clone();
        lock(&shared).apply(parse("PREPARE stats 100 2 3 4 5 6 7").unwrap());
        assert!(lock(&shared).result.is_none());
        assert!(p.view().get("stats").is_none());
        assert!(p.take_play(17).is_err());
        lock(&shared).apply(parse("PREPARE done 10 10 1").unwrap());
        assert!(p.view().get("stats").is_none());
        p.cancel();
        lock(&shared).finish(None);
        assert_eq!(p.view()["phase"], "cancelled");
        assert!(p.view().get("stats").is_none());
        assert!(p.take_play(17).is_err());
    }

    #[test]
    fn only_the_matching_completed_play_request_can_be_taken_once() {
        let mut p = pending_play();
        assert_eq!(p.view()["job_id"], 17);
        assert!(p.take_play(17).is_err());
        lock(&p.job.as_ref().unwrap().status).end(Phase::Done, "done");
        assert!(p.take_play(0).is_err());
        assert!(p.take_play(16).is_err());
        assert!(p.take_play(17).is_ok());
        assert!(p.take_play(17).is_err());
        assert_eq!(p.view()["job_id"], 17);
        assert_eq!(p.view()["phase"], "done");
    }

    #[test]
    fn failed_cancelled_and_disarmed_jobs_never_grant_play() {
        for phase in [Phase::Error, Phase::Cancelled] {
            let mut p = pending_play();
            lock(&p.job.as_ref().unwrap().status).end(phase, "stopped");
            assert!(p.take_play(17).is_err());
        }
        let mut p = pending_play();
        p.cancel();
        lock(&p.job.as_ref().unwrap().status).end(Phase::Done, "late success");
        assert!(p.take_play(17).is_err());

        let mut p = pending_play();
        lock(&p.job.as_ref().unwrap().status).end(Phase::Done, "done");
        p.cancel();
        assert!(p.take_play(17).is_err());

        let mut p = pending_play();
        p.disarm_play();
        lock(&p.job.as_ref().unwrap().status).end(Phase::Done, "done");
        assert!(p.take_play(17).is_err());
    }

    #[test]
    fn a_missing_runtime_is_an_error_and_wakes() {
        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        let wake: Wake = Arc::new(move || {
            let _ = tx.lock().unwrap().send(());
        });
        let program = std::env::temp_dir().join("revive-no-such-runtime.exe");
        let inv = Invocation::new(Some(&program), None, &BTreeMap::new(), Path::new("game.exe"), true).unwrap();
        let mut p = Preparation::default();
        let id = p.begin(inv, wake, Some(PlayContext::default())).unwrap();
        assert!(id > 0);
        rx.recv_timeout(Duration::from_secs(20)).expect("not woken");
        assert!(!p.active());
        assert_eq!(p.view()["phase"], "error");
        assert_eq!(p.view()["job_id"], id);
        assert!(p.take_play(id).is_err());
        assert_eq!(p.view()["drawn_only"], true);
    }

    #[cfg(windows)]
    mod child {
        use super::*;

        /// A batch file in a folder of its own, standing in for the runtime.
        fn begin(name: &str, body: &str, drawn_only: bool) -> (Preparation, PathBuf) {
            let dir = std::env::temp_dir().join(format!("revive-prepare-{}-{name}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let program = dir.join("runtime.cmd");
            std::fs::write(&program, format!("@echo off\r\n{}\r\n", body.replace('\n', "\r\n"))).unwrap();
            let inv = Invocation::new(Some(&program), Some(&dir), &BTreeMap::new(), Path::new("game.exe"), drawn_only)
                .unwrap();
            let mut p = Preparation::default();
            p.begin(inv, crate::process::no_wake(), None).unwrap();
            (p, dir)
        }

        fn until(what: &str, mut ready: impl FnMut() -> bool) {
            let end = Instant::now() + Duration::from_secs(20);
            while !ready() {
                assert!(Instant::now() < end, "timed out: {what}");
                std::thread::sleep(Duration::from_millis(20));
            }
        }

        fn outcome(name: &str, body: &str) -> Value {
            let (p, dir) = begin(name, body, false);
            until(name, || !p.active());
            let _ = std::fs::remove_dir_all(dir);
            p.view()
        }

        #[test]
        fn full_retry_does_not_inherit_drawn_only() {
            let (mut p, dir) = begin(
                "retry",
                "if \"%~3\"==\"--drawn-only\" (echo PREPARE done 2 2 0) else (echo PREPARE done 5 5 0)\nexit /b 0",
                true,
            );
            until("drawn only", || !p.active());
            assert_eq!(p.view()["phase"], "done");
            assert_eq!(p.view()["drawn_only"], true);
            assert_eq!(p.view()["total"], 2);
            assert!(p.view().get("stats").is_none());

            let program = dir.join("runtime.cmd");
            let inv = Invocation::new(Some(&program), Some(&dir), &BTreeMap::new(), Path::new("game.exe"), false)
                .unwrap();
            let old = p.view()["job_id"].as_u64().unwrap();
            let id = p.begin(inv, crate::process::no_wake(), None).unwrap();
            assert!(id > old);
            until("full retry", || !p.active());
            assert_eq!(p.view()["phase"], "done");
            assert!(p.take_play(id).is_err(), "ordinary preparation must never arm play");
            assert_eq!(p.view()["drawn_only"], false);
            assert_eq!(p.view()["total"], 5);
            let _ = std::fs::remove_dir_all(dir);
        }

        #[test]
        fn success_needs_the_done_line_and_exit_code_0() {
            let v = outcome(
                "done",
                "if not \"%1\"==\"prepare-pipelines\" exit /b 9\n\
                 if not \"%VICTORYX_PRELOAD%%VICTORYX_WARM_FROM_BLOBS%\"==\"11\" exit /b 8\n\
                 echo log line\necho PREPARE progress 0 0\necho PREPARE stats 123 2 3 4 5 6 7\n\
                 echo PREPARE done 10 10 1\nexit /b 0",
            );
            assert_eq!(v["phase"], "done", "{v}");
            assert_eq!(v["drawn_only"], false);
            assert_eq!((v["done"].as_u64(), v["total"].as_u64()), (Some(10), Some(10)));
            assert_eq!(v["message"], "9 pipelines prepared, 1 skipped.");
            assert_eq!(v["stats"], json!({
                "elapsed_ms": 123, "loaded": 2, "made": 3, "passed": 4,
                "link_hits": 5, "link_misses": 6, "link_shared": 7,
            }));

            let stats = outcome("stats-only", "echo PREPARE stats 123 2 3 4 5 6 7\nexit /b 0");
            assert_eq!(stats["phase"], "error");
            assert!(stats.get("stats").is_none());
            let old = outcome("bad-stats", "echo PREPARE stats 1 2 x\necho PREPARE done 1 1 0\nexit /b 0");
            assert_eq!(old["phase"], "done");
            assert!(old.get("stats").is_none());

            let crash = outcome("crash", "echo PREPARE stats 123 2 3 4 5 6 7\necho PREPARE done 10 10 0\nexit /b 5");
            assert_eq!(crash["phase"], "error");
            assert!(crash.get("stats").is_none());
            assert_eq!(outcome("silent", "echo hello\nexit /b 0")["phase"], "error");
            assert_eq!(outcome("old", "exit /b 2")["phase"], "error");
            assert_eq!(outcome("empty", "echo PREPARE empty\nexit /b 0")["phase"], "error");
            let v = outcome("error", "echo PREPARE error no cache here\nexit /b 1");
            assert_eq!(
                (v["phase"].as_str(), v["message"].as_str()),
                (Some("error"), Some("no cache here"))
            );
        }

        const WAITS: &str = "echo PREPARE progress 1 10\nset /p line=\n>got.txt echo %line%\nexit /b 3";

        fn got(dir: &Path) -> String {
            std::fs::read_to_string(dir.join("got.txt")).unwrap_or_default()
        }

        #[test]
        fn cancel_sends_the_line_and_stays_active_until_the_exit() {
            let (mut p, dir) = begin("cancel", WAITS, true);
            until("progress", || p.view()["done"] == 1);
            assert_eq!(p.view()["drawn_only"], true);
            p.cancel();
            p.cancel();
            until("exit", || !p.active());
            assert_eq!(p.view()["phase"], "cancelled");
            assert_eq!(p.view()["drawn_only"], true);
            assert_eq!(got(&dir).trim(), "cancel");
            let _ = std::fs::remove_dir_all(dir);
        }

        #[test]
        fn only_one_job_at_a_time_and_drop_cancels() {
            let (mut p, dir) = begin("drop", WAITS, true);
            until("progress", || p.view()["done"] == 1);
            let inv = Invocation::new(Some(Path::new("x.exe")), None, &BTreeMap::new(), Path::new("g"), false).unwrap();
            let id = p.view()["job_id"].as_u64().unwrap();
            assert!(p.begin(inv, crate::process::no_wake(), Some(PlayContext::default())).is_err());
            assert_eq!(p.view()["job_id"], id);
            assert!(p.job.as_ref().unwrap().play_after.is_none());
            assert_eq!(p.view()["drawn_only"], true);
            drop(p);
            until("cancel line", || got(&dir).trim() == "cancel");
            let _ = std::fs::remove_dir_all(dir);
        }
    }
}
