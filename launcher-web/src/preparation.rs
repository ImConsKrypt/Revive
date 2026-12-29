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
/// Leave time for an AOT shader-pack process to notice cancel/EOF before terminating its job tree.
const PACK_CANCEL_GRACE: Duration = Duration::from_millis(1500);
/// A longer output line is skipped, never kept.
const MAX_LINE: usize = 8 * 1024;
/// Characters of the runtime's error message shown.
const MAX_MESSAGE: usize = 400;

pub const SHADER_PACK_FILE: &str = "shader-pack.bin";
const SHADER_PACK_MAGIC: &[u8; 8] = b"VICPACK1";
const SHADER_PACK_VERSION: u32 = 1;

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

/// Read one unsigned decimal integer within JavaScript's safe integer range.
fn safe_u64(word: &str) -> Option<u64> {
    const MAX_SAFE_INTEGER: u64 = (1 << 53) - 1;
    if word.is_empty() || !word.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let value = word.parse().ok()?;
    (value <= MAX_SAFE_INTEGER).then_some(value)
}

/// Read N unsigned decimal integers within JavaScript's safe integer range.
fn numbers<const N: usize>(tail: &str) -> Option<[u64; N]> {
    let mut words = tail.split_whitespace();
    let mut values = [0; N];
    for value in &mut values {
        *value = safe_u64(words.next()?)?;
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

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct PackStats {
    pub elapsed_ms: u64,
    pub packed: u64,
    pub skipped: u64,
    pub refused: u64,
    pub bytes: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum PackReport {
    Progress { done: u64, total: u64 },
    Stats(PackStats),
    Done { packed: u64, total: u64, output_path: String },
    Empty,
    Error(String),
}

/// Parses one `PACK ...` protocol line from `revive-runtime.exe compile-shader-pack`.
fn parse_pack(line: &str) -> Option<PackReport> {
    let line = crate::process::strip_ansi(line);
    let rest = line.trim().strip_prefix("PACK ")?.trim_start();
    let (word, tail) = rest.split_once(char::is_whitespace).unwrap_or((rest, ""));
    match word {
        "progress" => {
            let [done, total] = numbers::<2>(tail)?;
            Some(PackReport::Progress { done, total })
        }
        "stats" => {
            let [elapsed_ms, packed, skipped, refused, bytes] = numbers::<5>(tail)?;
            Some(PackReport::Stats(PackStats {
                elapsed_ms,
                packed,
                skipped,
                refused,
                bytes,
            }))
        }
        "done" => {
            let tail = tail.trim_start();
            let (packed_s, rest) = tail.split_once(char::is_whitespace)?;
            let packed = safe_u64(packed_s)?;
            let rest = rest.trim_start();
            let (total_s, path_rest) = rest.split_once(char::is_whitespace).unwrap_or((rest, ""));
            let total = safe_u64(total_s)?;
            let output_path = path_rest.trim().to_owned();
            (!output_path.is_empty()).then_some(PackReport::Done {
                packed,
                total,
                output_path,
            })
        }
        "empty" if tail.trim().is_empty() => Some(PackReport::Empty),
        "error" => Some(PackReport::Error(tail.trim().chars().take(MAX_MESSAGE).collect())),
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

fn wait_child(
    child: &mut Child,
    mut job: Option<crate::process::Job>,
    cancel_grace: Duration,
    is_cancelled: impl Fn() -> bool,
    take_dirty: impl Fn() -> bool,
    wake: &Wake,
) -> Option<ExitStatus> {
    let mut woken: Option<Instant> = None;
    let mut stopping = None;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return Some(status),
            Ok(None) => {}
            Err(_) => return child.wait().ok(),
        }
        if is_cancelled() && stopping.get_or_insert_with(Instant::now).elapsed() >= cancel_grace {
            drop(job.take());
            let _ = child.kill();
            return child.wait().ok();
        }
        if woken.is_none_or(|t| t.elapsed() >= WAKE_EVERY) && take_dirty() {
            wake();
            woken = Some(Instant::now());
        }
        std::thread::sleep(POLL);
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
    let job = crate::process::guard_child(&child, true);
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
    let exit = wait_child(
        &mut child,
        Some(job),
        CANCEL_GRACE,
        || lock(shared).cancelled,
        || std::mem::take(&mut lock(shared).dirty),
        wake,
    );
    // The last lines may still be in the pipe.
    let _ = output_closed.recv_timeout(OUTPUT_GRACE);
    lock(shared).finish(exit);
}

struct PackStatus {
    phase: Phase,
    message: String,
    done: u64,
    total: u64,
    stats: Option<PackStats>,
    output_path: Option<String>,
    result: Option<PackReport>,
    cancelled: bool,
    stdin: Option<ChildStdin>,
    dirty: bool,
}

impl PackStatus {
    fn new() -> Self {
        PackStatus {
            phase: Phase::Running,
            message: "Starting shader pack build…".into(),
            done: 0,
            total: 0,
            stats: None,
            output_path: None,
            result: None,
            cancelled: false,
            stdin: None,
            dirty: false,
        }
    }

    fn apply(&mut self, report: PackReport) {
        if self.phase != Phase::Running {
            return;
        }
        match report {
            PackReport::Stats(stats) => self.stats = Some(stats),
            PackReport::Progress { done, total } => {
                self.done = done;
                self.total = total;
                if !self.cancelled {
                    self.message = if total == 0 {
                        "Scanning recorded shaders…".into()
                    } else {
                        "Compiling shader pack with DXC…".into()
                    };
                }
                self.dirty = true;
            }
            r => {
                if let PackReport::Done { packed, total, .. } = &r {
                    self.done = (*total).max(*packed);
                    self.total = *total;
                    self.dirty = true;
                }
                if !matches!(self.result, Some(PackReport::Error(_) | PackReport::Empty)) {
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
        self.message = "Stopping shader pack compilation…".into();
        self.dirty = true;
        self.send_cancel();
    }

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

    fn finish(&mut self, exit: Option<ExitStatus>, stderr_tail: Option<String>) {
        let ok = exit.is_some_and(|s| s.success());
        let code = exit
            .and_then(|s| s.code())
            .map_or("no exit code".into(), |c| format!("exit code {c}"));
        let (phase, message) = match self.result.take() {
            _ if self.cancelled => (Phase::Cancelled, "Shader pack build stopped.".into()),
            Some(PackReport::Done {
                packed,
                output_path,
                ..
            }) if ok => {
                self.output_path = (!output_path.is_empty()).then_some(output_path);
                (
                    Phase::Done,
                    if packed == 0 {
                        "No shaders needed AOT packing.".into()
                    } else {
                        format!("{packed} shaders packed.")
                    },
                )
            }
            Some(PackReport::Error(m)) if !m.is_empty() => (Phase::Error, m),
            Some(PackReport::Error(_)) => (Phase::Error, format!("The shader pack build failed ({code}).")),
            Some(PackReport::Empty) => (Phase::Error, "No recorded shaders found to pack.".into()),
            Some(_) => (
                Phase::Error,
                format!("The runtime did not end normally after packing ({code})."),
            ),
            None => {
                if !ok
                    && let Some(err) = stderr_tail
                    && !err.is_empty()
                {
                    if err.contains("unrecognized subcommand") || err.contains("compile-shader-pack") {
                        (
                            Phase::Error,
                            "This runtime build does not support compile-shader-pack yet.".into(),
                        )
                    } else {
                        (Phase::Error, err)
                    }
                } else if ok {
                    (
                        Phase::Error,
                        "The runtime ended without a shader pack result.".into(),
                    )
                } else {
                    (
                        Phase::Error,
                        format!("The runtime ended before shader packing finished ({code})."),
                    )
                }
            }
        };
        self.end(phase, message);
    }
}

type SharedPack = Arc<Mutex<PackStatus>>;

fn lock_pack(s: &SharedPack) -> MutexGuard<'_, PackStatus> {
    s.lock().unwrap_or_else(|e| e.into_inner())
}

struct PackInvocation {
    program: PathBuf,
    cache_dir: PathBuf,
    dxc: Option<PathBuf>,
    workdir: Option<PathBuf>,
    env: BTreeMap<String, String>,
}

impl PackInvocation {
    fn new(
        program: Option<&Path>,
        workdir: Option<&Path>,
        env: &BTreeMap<String, String>,
        cache_dir: &Path,
        dxc: Option<&Path>,
    ) -> Result<Self, String> {
        let program = program.ok_or("The runtime was not found.")?;
        let cache_dir = std::path::absolute(cache_dir)
            .map_err(|e| format!("The cache folder path is not usable: {e}"))?;
        let dxc = match dxc {
            Some(p) => Some(
                std::path::absolute(p)
                    .map_err(|e| format!("The dxc.exe path is not usable: {e}"))?,
            ),
            None => None,
        };
        Ok(PackInvocation {
            program: program.to_path_buf(),
            cache_dir,
            dxc,
            workdir: workdir.map(Path::to_path_buf),
            env: env.clone(),
        })
    }

    fn command(&self) -> Command {
        let mut cmd = Command::new(&self.program);
        cmd.arg("compile-shader-pack")
            .arg("--cache-dir")
            .arg(&self.cache_dir);
        if let Some(dxc) = &self.dxc {
            cmd.arg("--dxc").arg(dxc);
        }
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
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

fn supervise_pack(inv: &PackInvocation, shared: &SharedPack, wake: &Wake) {
    if lock_pack(shared).cancelled {
        lock_pack(shared).finish(None, None);
        return;
    }
    let mut child = match inv.command().spawn() {
        Ok(c) => c,
        Err(e) => {
            let message = format!("Could not start {}: {e}", inv.program.display());
            lock_pack(shared).end(Phase::Error, message);
            return;
        }
    };
    let job = crate::process::guard_child(&child, true);
    {
        let mut s = lock_pack(shared);
        s.stdin = child.stdin.take();
        if s.cancelled {
            s.send_cancel();
        }
    }
    let (stdout_tx, stdout_rx) = channel::<()>();
    let out_reader = child.stdout.take().map(|out| {
        let shared = shared.clone();
        std::thread::Builder::new()
            .name("pack-output".into())
            .spawn(move || {
                read_lines(out, |line| {
                    if let Some(r) = parse_pack(line) {
                        lock_pack(&shared).apply(r);
                    }
                });
                drop(stdout_tx);
            })
    });
    if !matches!(out_reader, Some(Ok(_))) {
        let _ = child.kill();
        let _ = child.wait();
        lock_pack(shared).end(Phase::Error, "The runtime's output could not be read.");
        return;
    }
    let stderr_tail = Arc::new(Mutex::new(None::<String>));
    let (stderr_tx, stderr_rx) = channel::<()>();
    let err_reader = child.stderr.take().map(|err| {
        let tail = stderr_tail.clone();
        std::thread::Builder::new()
            .name("pack-stderr".into())
            .spawn(move || {
                read_lines(err, |line| {
                    let clean = crate::process::strip_ansi(line);
                    let trimmed = clean.trim();
                    if !trimmed.is_empty()
                        && let Ok(mut g) = tail.lock()
                    {
                        *g = Some(trimmed.chars().take(MAX_MESSAGE).collect());
                    }
                });
                drop(stderr_tx);
            })
    });
    let exit = wait_child(
        &mut child,
        Some(job),
        PACK_CANCEL_GRACE,
        || lock_pack(shared).cancelled,
        || std::mem::take(&mut lock_pack(shared).dirty),
        wake,
    );
    let _ = stdout_rx.recv_timeout(OUTPUT_GRACE);
    if matches!(err_reader, Some(Ok(_))) {
        let _ = stderr_rx.recv_timeout(OUTPUT_GRACE);
    }
    let tail = stderr_tail.lock().ok().and_then(|mut g| g.take());
    lock_pack(shared).finish(exit, tail);
}

/// IDs survive resetting the view to idle after a game, import or settings change.
static NEXT_JOB_ID: AtomicU64 = AtomicU64::new(1);

struct Job {
    id: u64,
    status: Shared,
    play_after: Option<PlayContext>,
}

struct PackJob {
    id: u64,
    status: SharedPack,
}

/// The preparation job: none yet, the running one, or the last one's outcome.
#[derive(Default)]
pub struct Preparation {
    job: Option<Job>,
    pack_job: Option<PackJob>,
}

fn valid_catalogue_file(path: &Path, tag: &[u8; 8]) -> bool {
    let Ok(mut f) = std::fs::File::open(path) else { return false };
    let mut first = [0; 12];
    if f.read_exact(&mut first).is_err() || !first.starts_with(tag) {
        return false;
    }
    let len = u32::from_le_bytes(first[8..].try_into().unwrap());
    len != 0 && f.metadata().is_ok_and(|m| m.len() >= 12 + u64::from(len))
}

/// A blob directory or a shader cache alone cannot be replayed. Read only the
/// two headers here. The runtime validates the records before compilation.
pub fn has_catalogue(dir: &Path) -> bool {
    valid_catalogue_file(&dir.join("created-pipelines.bin"), b"VICPSOS1")
        && valid_catalogue_file(&dir.join("created-shaders.bin"), b"VICPSHD1")
}

/// Whether `created-shaders.bin` exists with a valid non-empty catalogue header.
pub fn has_shader_catalogue(dir: &Path) -> bool {
    valid_catalogue_file(&dir.join("created-shaders.bin"), b"VICPSHD1")
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ShaderPackInfo {
    pub present: bool,
    pub valid: bool,
    pub bytes: u64,
    pub entries: Option<u32>,
}

/// Safely inspects `<cache_dir>\shader-pack.bin` for presence, size, `VICPACK1` magic,
/// version `1`, `128`-byte header + `88`-byte record sizes, `u32` entry count at offset `20`,
/// and exact `128 + count * 88 + payload_len == file_bytes` structural length.
pub fn inspect_shader_pack(cache_dir: &Path) -> ShaderPackInfo {
    const HEADER_BYTES: u32 = 128;
    const RECORD_BYTES: u32 = 88;
    const MAX_ENTRIES: u32 = 65_536;

    let path = cache_dir.join(SHADER_PACK_FILE);
    let Ok(mut f) = std::fs::File::open(&path) else {
        return ShaderPackInfo::default();
    };
    let bytes = f.metadata().map_or(0, |m| m.len());
    let mut hdr = [0u8; 32];
    if bytes < u64::from(HEADER_BYTES)
        || f.read_exact(&mut hdr).is_err()
        || &hdr[0..8] != SHADER_PACK_MAGIC
    {
        return ShaderPackInfo {
            present: true,
            valid: false,
            bytes,
            entries: None,
        };
    }
    let version = u32::from_le_bytes(hdr[8..12].try_into().unwrap());
    let header_len = u32::from_le_bytes(hdr[12..16].try_into().unwrap());
    let record_len = u32::from_le_bytes(hdr[16..20].try_into().unwrap());
    let entries = u32::from_le_bytes(hdr[20..24].try_into().unwrap());
    let payload_len = u64::from_le_bytes(hdr[24..32].try_into().unwrap());
    let expected_bytes = u64::from(HEADER_BYTES)
        .checked_add(u64::from(entries) * u64::from(RECORD_BYTES))
        .and_then(|n| n.checked_add(payload_len));
    if version != SHADER_PACK_VERSION
        || header_len != HEADER_BYTES
        || record_len != RECORD_BYTES
        || entries > MAX_ENTRIES
        || expected_bytes != Some(bytes)
    {
        return ShaderPackInfo {
            present: true,
            valid: false,
            bytes,
            entries: None,
        };
    }
    ShaderPackInfo {
        present: true,
        valid: true,
        bytes,
        entries: Some(entries),
    }
}

fn parse_kit_version(name: &str) -> Option<Vec<u64>> {
    if !name.starts_with("10.") {
        return None;
    }
    let mut parts = Vec::new();
    for seg in name.split('.') {
        if seg.is_empty() || !seg.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        parts.push(seg.parse::<u64>().ok()?);
    }
    (!parts.is_empty()).then_some(parts)
}

fn find_windows_kit_dxc(kits_bin_dir: &Path) -> Option<PathBuf> {
    let rd = std::fs::read_dir(kits_bin_dir).ok()?;
    let mut candidates: Vec<(Vec<u64>, PathBuf)> = Vec::new();
    for entry in rd.flatten() {
        if !entry.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        let Ok(name) = entry.file_name().into_string() else { continue };
        let Some(ver) = parse_kit_version(&name) else { continue };
        let dxc = entry.path().join("x64").join("dxc.exe");
        if dxc.is_file() {
            candidates.push((ver, dxc));
        }
    }
    candidates.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
    candidates.into_iter().next().map(|(_, p)| p)
}

fn clean_dxc_env(raw: &str) -> Option<PathBuf> {
    let trimmed = raw.trim().trim_matches('"').trim();
    if trimmed.is_empty() {
        return None;
    }
    let p = PathBuf::from(trimmed);
    if p.is_file() {
        return Some(p);
    }
    if p.is_dir() {
        let exe = p.join("dxc.exe");
        if exe.is_file() {
            return Some(exe);
        }
    }
    None
}

pub(crate) fn find_dxc_with(
    dxc_env: Option<&str>,
    runtime_dir: Option<&Path>,
    kits_bin_dir: Option<&Path>,
    path_env: Option<&std::ffi::OsStr>,
) -> Option<PathBuf> {
    if let Some(p) = dxc_env.and_then(clean_dxc_env) {
        return Some(p);
    }
    if let Some(dir) = runtime_dir {
        let beside = dir.join("dxc.exe");
        if beside.is_file() {
            return Some(beside);
        }
    }
    if let Some(kits) = kits_bin_dir
        && let Some(found) = find_windows_kit_dxc(kits)
    {
        return Some(found);
    }
    if let Some(paths) = path_env {
        for dir in std::env::split_paths(paths) {
            if dir.as_os_str().is_empty() {
                continue;
            }
            let exe = dir.join("dxc.exe");
            if exe.is_file() {
                return Some(exe);
            }
        }
    }
    None
}

/// Locates `dxc.exe` by checking `DXC` env, `<runtime_dir>\dxc.exe`, newest
/// `%ProgramFiles(x86)%\Windows Kits\10\bin\10.*\x64\dxc.exe`, and `dxc.exe` on `PATH`.
pub fn discover_dxc(runtime_dir: Option<&Path>, plan_env: &BTreeMap<String, String>) -> Option<PathBuf> {
    let env_override = plan_env
        .iter()
        .rev()
        .find(|(k, v)| k.eq_ignore_ascii_case("DXC") && !v.trim().is_empty())
        .map(|(_, v)| v.clone())
        .or_else(|| std::env::var("DXC").ok());
    let kits_bin = std::env::var_os("ProgramFiles(x86)").map(|pf| {
        PathBuf::from(pf)
            .join("Windows Kits")
            .join("10")
            .join("bin")
    });
    let path_env = std::env::var_os("PATH");
    find_dxc_with(
        env_override.as_deref(),
        runtime_dir,
        kits_bin.as_deref(),
        path_env.as_deref(),
    )
}

impl Preparation {
    /// Whether pipeline preparation is running (also after cancel until exit).
    pub fn pipelines_active(&self) -> bool {
        self.job.as_ref().is_some_and(|j| lock(&j.status).phase == Phase::Running)
    }

    /// Whether AOT shader pack compilation is running (also after cancel until exit).
    pub fn pack_active(&self) -> bool {
        self.pack_job
            .as_ref()
            .is_some_and(|j| lock_pack(&j.status).phase == Phase::Running)
    }

    /// Any warm-up child process is starting or has not ended yet (also after cancel).
    pub fn active(&self) -> bool {
        self.pipelines_active() || self.pack_active()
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
            return Err(if self.pack_active() {
                "A shader pack build is already running."
            } else {
                "The pipelines are already being prepared."
            }
            .into());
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

    /// Starts `compile-shader-pack --cache-dir <cache_dir> [--dxc <dxc>]` under the shared warm-up lock.
    pub fn start_shader_pack(
        &mut self,
        plan: &LaunchPlan,
        cache_dir: &Path,
        dxc: Option<&Path>,
        wake: Wake,
    ) -> Result<u64, String> {
        let inv = PackInvocation::new(
            plan.program.as_deref(),
            plan.workdir.as_deref(),
            &plan.env,
            cache_dir,
            dxc,
        )?;
        self.begin_pack(inv, wake)
    }

    fn begin_pack(&mut self, inv: PackInvocation, wake: Wake) -> Result<u64, String> {
        if self.active() {
            return Err(if self.pipelines_active() {
                "The pipelines are already being prepared."
            } else {
                "A shader pack build is already running."
            }
            .into());
        }
        let shared: SharedPack = Arc::new(Mutex::new(PackStatus::new()));
        let job = shared.clone();
        std::thread::Builder::new()
            .name("compile-shader-pack".into())
            .spawn(move || {
                supervise_pack(&inv, &job, &wake);
                wake();
            })
            .map_err(|e| format!("The shader pack build did not start: {e}"))?;
        let id = NEXT_JOB_ID.fetch_add(1, Ordering::Relaxed);
        self.pack_job = Some(PackJob { id, status: shared });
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

    /// Asks the active warm-up child (pipelines or shader pack) to stop.
    pub fn cancel(&mut self) {
        // The worker may have finished between the last poll and this click.
        self.disarm_play();
        if let Some(j) = &self.job {
            lock(&j.status).cancel();
        }
        if let Some(j) = &self.pack_job {
            lock_pack(&j.status).cancel();
        }
    }

    /// Asks the shader pack child to stop; it stays [`Preparation::pack_active`] until it has.
    pub fn cancel_shader_pack(&mut self) {
        if let Some(j) = &self.pack_job {
            lock_pack(&j.status).cancel();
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

    pub fn pack_view(&self) -> Value {
        let Some(j) = &self.pack_job else {
            return json!({
                "job_id": 0,
                "active": false,
                "phase": "idle",
                "message": "",
                "done": 0,
                "total": 0,
            });
        };
        let s = lock_pack(&j.status);
        let mut view = json!({
            "job_id": j.id,
            "active": s.phase == Phase::Running,
            "phase": s.phase.name(),
            "message": s.message,
            "done": s.done,
            "total": s.total,
        });
        if s.phase == Phase::Done {
            if let Some(stats) = &s.stats {
                view["stats"] = json!(stats);
            }
            if let Some(output_path) = &s.output_path {
                view["output_path"] = json!(output_path);
            }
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
            pack_job: None,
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

        #[test]
        fn shader_pack_child_parses_progress_stats_done_and_blocks_concurrent_prep() {
            let dir = std::env::temp_dir().join(format!("revive-pack-child-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            let cache_dir = dir.join("cache dir");
            let dxc_path = dir.join("dxc.exe");
            std::fs::create_dir_all(&cache_dir).unwrap();
            std::fs::write(&dxc_path, b"mz").unwrap();
            let program = dir.join("runtime.cmd");
            let out_bin = cache_dir.join("shader-pack.bin");
            std::fs::write(
                &program,
                format!(
                    "@echo off\r\n\
                     if not \"%1\"==\"compile-shader-pack\" exit /b 9\r\n\
                     if not \"%2\"==\"--cache-dir\" exit /b 8\r\n\
                     if not \"%4\"==\"--dxc\" exit /b 7\r\n\
                     echo PACK progress 0 10\r\n\
                     echo PACK progress 5 10\r\n\
                     echo PACK stats 456 8 2 0 12345\r\n\
                     echo PACK done 8 10 {}\r\n\
                     exit /b 0\r\n",
                    out_bin.display()
                ),
            )
            .unwrap();
            let mut p = Preparation::default();
            let inv = PackInvocation::new(
                Some(&program),
                Some(&dir),
                &BTreeMap::new(),
                &cache_dir,
                Some(&dxc_path),
            )
            .unwrap();
            let id = p.begin_pack(inv, crate::process::no_wake()).unwrap();
            assert!(id > 0);
            until("pack exit", || !p.active());
            let v = p.pack_view();
            assert_eq!(v["phase"], "done", "{v}");
            assert_eq!(v["done"], 10);
            assert_eq!(v["total"], 10);
            assert_eq!(v["message"], "8 shaders packed.");
            assert_eq!(
                v["stats"],
                json!({ "elapsed_ms": 456, "packed": 8, "skipped": 2, "refused": 0, "bytes": 12345 })
            );
            assert_eq!(v["output_path"], out_bin.display().to_string());
            let _ = std::fs::remove_dir_all(dir);
        }

        #[test]
        fn shader_pack_and_pipeline_prep_are_mutually_exclusive_and_cancelable() {
            let dir = std::env::temp_dir().join(format!("revive-pack-mutex-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            let program = dir.join("runtime.cmd");
            std::fs::write(
                &program,
                "@echo off\r\necho PACK progress 2 10\r\nset /p line=\r\n>got.txt echo %line%\r\nexit /b 3\r\n",
            )
            .unwrap();
            let mut p = Preparation::default();
            let inv = PackInvocation::new(
                Some(&program),
                Some(&dir),
                &BTreeMap::new(),
                &dir,
                None,
            )
            .unwrap();
            p.begin_pack(inv, crate::process::no_wake()).unwrap();
            until("pack progress", || p.pack_view()["done"] == 2);
            assert!(p.active() && p.pack_active() && !p.pipelines_active());

            let prep_inv = Invocation::new(Some(&program), Some(&dir), &BTreeMap::new(), Path::new("g.exe"), false).unwrap();
            assert!(p.begin(prep_inv, crate::process::no_wake(), None).is_err());

            p.cancel_shader_pack();
            until("pack cancelled", || !p.active());
            assert_eq!(p.pack_view()["phase"], "cancelled");
            assert_eq!(got(&dir).trim(), "cancel");
            let _ = std::fs::remove_dir_all(dir);
        }

        #[test]
        fn shader_pack_reports_stderr_when_runtime_lacks_subcommand() {
            let dir = std::env::temp_dir().join(format!("revive-pack-err-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            let program = dir.join("runtime.cmd");
            std::fs::write(
                &program,
                "@echo off\r\n1>&2 echo error: unrecognized subcommand 'compile-shader-pack'\r\nexit /b 2\r\n",
            )
            .unwrap();
            let mut p = Preparation::default();
            let inv = PackInvocation::new(Some(&program), Some(&dir), &BTreeMap::new(), &dir, None).unwrap();
            p.begin_pack(inv, crate::process::no_wake()).unwrap();
            until("pack err", || !p.active());
            let v = p.pack_view();
            assert_eq!(v["phase"], "error");
            assert_eq!(v["message"], "This runtime build does not support compile-shader-pack yet.");
            let _ = std::fs::remove_dir_all(dir);
        }

        #[test]
        fn shader_pack_cancel_terminates_unresponsive_child() {
            let dir = std::env::temp_dir().join(format!("revive-pack-kill-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            let program = dir.join("runtime.cmd");
            std::fs::write(
                &program,
                "@echo off\r\necho PACK progress 1 5\r\nping -n 30 127.0.0.1 >nul\r\nexit /b 0\r\n",
            )
            .unwrap();
            let mut p = Preparation::default();
            let inv = PackInvocation::new(Some(&program), Some(&dir), &BTreeMap::new(), &dir, None).unwrap();
            p.begin_pack(inv, crate::process::no_wake()).unwrap();
            until("pack progress", || p.pack_view()["done"] == 1);
            let t = Instant::now();
            p.cancel_shader_pack();
            until("pack force-killed", || !p.active());
            assert!(t.elapsed() < Duration::from_secs(10));
            assert_eq!(p.pack_view()["phase"], "cancelled");
            let _ = std::fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn shader_catalogue_check_requires_valid_vicpshd1_record() {
        let dir = std::env::temp_dir().join(format!("revive-shaders-cat-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        assert!(!has_shader_catalogue(&dir));
        let sh = dir.join("created-shaders.bin");
        std::fs::write(&sh, b"VICPSHD1\x01\0\0\0").unwrap();
        assert!(!has_shader_catalogue(&dir));
        std::fs::write(&sh, b"VICPSHD1\x01\0\0\0s").unwrap();
        assert!(has_shader_catalogue(&dir));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn inspects_shader_pack_header_magic_version_and_entry_count() {
        let dir = std::env::temp_dir().join(format!("revive-pack-inspect-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        assert_eq!(inspect_shader_pack(&dir), ShaderPackInfo::default());

        let file = dir.join(SHADER_PACK_FILE);
        std::fs::write(&file, b"VICPACK1").unwrap();
        assert_eq!(
            inspect_shader_pack(&dir),
            ShaderPackInfo { present: true, valid: false, bytes: 8, entries: None }
        );

        std::fs::write(&file, b"BADMAGIC\x01\0\0\0\x05\0\0\0").unwrap();
        assert!(!inspect_shader_pack(&dir).valid);

        std::fs::write(&file, b"VICPACK1\x02\0\0\0\x05\0\0\0").unwrap();
        assert!(!inspect_shader_pack(&dir).valid);

        let mut payload = Vec::new();
        payload.extend_from_slice(b"VICPACK1");
        payload.extend_from_slice(&1u32.to_le_bytes());
        payload.extend_from_slice(&128u32.to_le_bytes());
        payload.extend_from_slice(&88u32.to_le_bytes());
        payload.extend_from_slice(&3u32.to_le_bytes());
        payload.extend_from_slice(&48u64.to_le_bytes());
        payload.resize(128 + 3 * 88 + 48, 0xAA);
        std::fs::write(&file, &payload).unwrap();
        assert_eq!(
            inspect_shader_pack(&dir),
            ShaderPackInfo {
                present: true,
                valid: true,
                bytes: (128 + 3 * 88 + 48) as u64,
                entries: Some(3),
            }
        );
        // Truncated pack -> rejected as invalid.
        std::fs::write(&file, &payload[..payload.len() - 1]).unwrap();
        assert!(!inspect_shader_pack(&dir).valid);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn discovers_dxc_in_priority_order_with_numeric_kit_versions() {
        let dir = std::env::temp_dir().join(format!("revive-dxc-find-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let runtime_dir = dir.join("runtime");
        let kits_bin = dir.join("kits");
        let path_dir = dir.join("path_dir");
        let env_dxc = dir.join("custom").join("dxc.exe");
        for d in [
            runtime_dir.clone(),
            kits_bin.join("10.0.9999.0").join("x64"),
            kits_bin.join("10.0.19041.0").join("x64"),
            kits_bin.join("10.0.26100.0").join("x64"),
            path_dir.clone(),
            env_dxc.parent().unwrap().to_path_buf(),
        ] {
            std::fs::create_dir_all(d).unwrap();
        }
        let kit_old = kits_bin.join("10.0.9999.0").join("x64").join("dxc.exe");
        let kit_mid = kits_bin.join("10.0.19041.0").join("x64").join("dxc.exe");
        let kit_new = kits_bin.join("10.0.26100.0").join("x64").join("dxc.exe");
        let rt_dxc = runtime_dir.join("dxc.exe");
        let path_dxc = path_dir.join("dxc.exe");
        for f in [&kit_old, &kit_mid, &kit_new, &rt_dxc, &path_dxc, &env_dxc] {
            std::fs::write(f, b"mz").unwrap();
        }
        let joined_path = std::env::join_paths([&path_dir]).unwrap();

        assert_eq!(
            find_dxc_with(Some(&env_dxc.display().to_string()), Some(&runtime_dir), Some(&kits_bin), Some(&joined_path)),
            Some(env_dxc.clone())
        );
        assert_eq!(
            find_dxc_with(None, Some(&runtime_dir), Some(&kits_bin), Some(&joined_path)),
            Some(rt_dxc)
        );
        assert_eq!(
            find_dxc_with(None, Some(&dir.join("missing")), Some(&kits_bin), Some(&joined_path)),
            Some(kit_new)
        );
        assert_eq!(
            find_dxc_with(None, None, Some(&dir.join("no-kits")), Some(&joined_path)),
            Some(path_dxc)
        );
        assert_eq!(find_dxc_with(None, None, None, None), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn parses_pack_protocol_lines_and_rejects_malformed() {
        assert_eq!(
            parse_pack("PACK progress 12 100"),
            Some(PackReport::Progress { done: 12, total: 100 })
        );
        assert_eq!(
            parse_pack("\u{1b}[36mPACK stats 900 45 10 2 8192\u{1b}[0m"),
            Some(PackReport::Stats(PackStats {
                elapsed_ms: 900,
                packed: 45,
                skipped: 10,
                refused: 2,
                bytes: 8192,
            }))
        );
        assert_eq!(
            parse_pack("PACK done 45 57 D:\\My Cache\\shader-pack.bin"),
            Some(PackReport::Done {
                packed: 45,
                total: 57,
                output_path: "D:\\My Cache\\shader-pack.bin".into(),
            })
        );
        assert_eq!(parse_pack("PACK empty"), Some(PackReport::Empty));
        assert_eq!(
            parse_pack("PACK error dxc failed"),
            Some(PackReport::Error("dxc failed".into()))
        );
        for bad in [
            "",
            "PACK",
            "PACK progress 1",
            "PACK progress -1 10",
            "PACK stats 1 2 3 4",
            "PACK stats 1 2 3 4 5 6",
            "PACK done 1 2",
            "PACK done x 2 D:\\a.bin",
            "log: PACK done 1 2 D:\\a.bin",
        ] {
            assert_eq!(parse_pack(bad), None, "{bad}");
        }
    }
}
