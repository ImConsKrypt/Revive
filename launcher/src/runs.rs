//! The runs the launcher started, read back from their logs (`logs\run-<UTC stamp>.log`, see
//! `session.rs`): when each started, when its log was last written, and how it ended (the
//! `exit code:` line `process.rs` writes at the end). For the Play page's figures (play time,
//! last played) and the Tools page's list of runs.

use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

const GPU_MARKER: &str = "ReVIve: host GPU failure:";
// Older launchers wrote to the same logs directory.
fn gpu_message(line: &str) -> Option<&str> {
    [GPU_MARKER, "VIctory: host GPU failure:", "VictoryX: host GPU failure:"]
        .into_iter()
        .find_map(|prefix| line.strip_prefix(prefix))
}

fn invalid_recording(message: &str) -> bool {
    let operation = message.split(';').next().unwrap_or_default();
    operation.contains("0x80070057")
        && (operation.contains("did not record (") || operation.contains("did not close ("))
}

const DEVICE_REMOVED: u32 = 0x887A_0005;
const FAST_FAIL: u32 = 0xC000_0409;

fn gpu_label(code: u32) -> Option<&'static str> {
    match code {
        DEVICE_REMOVED => Some("device removed"),
        0x887A_0006 => Some("device hung"),
        0x887A_0007 => Some("device reset"),
        0x887A_0020 => Some("driver internal error"),
        _ => None,
    }
}

/// How a run ended, as its log says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum End {
    /// Exit code 0.
    Clean,
    /// Another exit code: the game crashed or quit on an error.
    Crash(i32),
    /// A fatal GPU marker or a GPU exit with a recorded removal reason.
    /// The driver's HRESULT can differ from the launcher's exit code.
    HostGpu { exit: Option<i32>, reason: Option<u32>, invalid_recording: bool },
    /// Ended without a code (the process tree was ended).
    Stopped,
    /// No end in the log: still running, or started from a Desktop shortcut (not watched).
    Unknown,
}

impl End {
    pub fn crashed(self) -> bool {
        matches!(self, End::Crash(_) | End::HostGpu { .. })
    }

    /// ReVIve uses DEVICE_REMOVED for *every* host GPU failure (d3d12x.rs).
    /// The actual removal reason, if known, is in the log.
    pub fn gpu_failure(self) -> bool {
        matches!(self, End::HostGpu { .. }) || matches!(self, End::Crash(code) if gpu_label(code as u32).is_some())
    }

    pub fn guidance(self) -> Option<&'static str> {
        match self {
            End::Crash(code) if code as u32 == DEVICE_REMOVED => Some(
                "ReVIve uses this exit code for all host GPU failures. Save a report before retrying. If it repeats, record GPU diagnostics for one run.",
            ),
            End::HostGpu { reason: None, invalid_recording: true, .. } => Some(
                "D3D12 rejected a command while recording the frame. Save a report and include the scene. The log gives no device removal reason.",
            ),
            End::HostGpu { reason: None, .. } => Some(
                "The log shows a host GPU failure without a driver reason. Save a report and record GPU diagnostics for one run if it repeats.",
            ),
            end if end.gpu_failure() => Some(
                "The graphics operation failed. Look for “host GPU failure” in the log. If it repeats, record GPU diagnostics for one run and include the scene and time in your report.",
            ),
            End::Crash(code) if code as u32 == FAST_FAIL => Some(
                "Windows reported a fast fail. The code alone cannot identify the cause. Save a report before retrying. Mention the last loading step and whether this was your first launch.",
            ),
            End::Crash(_) => Some(
                "Save a report before retrying. Include how long you played and whether the same action or scene triggers the crash again.",
            ),
            _ => None,
        }
    }

    /// In a few plain words.
    pub fn text(self) -> String {
        match self {
            End::Clean => "Clean exit".into(),
            End::Crash(c) if c as u32 == FAST_FAIL => "Windows fast fail (code 0xC0000409)".into(),
            End::Crash(c) if c as u32 == DEVICE_REMOVED => "Host GPU failure · exit 0x887A0005".into(),
            End::Crash(c) => match gpu_label(c as u32) {
                Some(label) => format!("Host GPU failure · {label} 0x{:08X}", c as u32),
                None => format!("Crashed (code 0x{:08X})", c as u32),
            },
            End::HostGpu { exit, reason, invalid_recording } => {
                let mut text = String::from("Host GPU failure");
                if let Some(code) = exit {
                    text.push_str(&format!(" · exit 0x{:08X}", code as u32));
                }
                if invalid_recording {
                    text.push_str(" · command recording failed 0x80070057");
                }
                if let Some(reason) = reason {
                    let label = gpu_label(reason).unwrap_or("device reason");
                    text.push_str(&format!(" · {label} 0x{reason:08X}"));
                }
                text
            }
            End::Stopped => "Stopped".into(),
            End::Unknown => "End not recorded".into(),
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Run {
    pub path: PathBuf,
    /// When it started (seconds since 1970, UTC), from the log's name.
    pub started: u64,
    /// When its log was last written.
    pub last_write: Option<u64>,
    pub end: End,
}

impl Run {
    /// How long it ran (from the start to the log's last write), when known.
    pub fn duration(&self) -> Option<u64> {
        self.last_write.map(|w| w.saturating_sub(self.started))
    }

    pub fn file_name(&self) -> String {
        self.path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default()
    }
}

/// Days since 1970-01-01 of a civil date (Howard Hinnant's algorithm, as `state::stamp`'s inverse).
fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// `YYYYMMDD-HHMMSS` (as `state::stamp` writes it, UTC) as seconds since 1970.
pub fn parse_stamp(s: &str) -> Option<u64> {
    let b = s.as_bytes();
    if !s.is_ascii()
        || b.len() != 15
        || b[8] != b'-'
        || !s[..8].bytes().chain(s[9..].bytes()).all(|c| c.is_ascii_digit())
    {
        return None;
    }
    let n = |r: std::ops::Range<usize>| s[r].parse::<i64>().ok();
    let days = days_from_civil(n(0..4)?, n(4..6)?, n(6..8)?);
    let secs = days * 86_400 + n(9..11)? * 3600 + n(11..13)? * 60 + n(13..15)?;
    u64::try_from(secs).ok()
}

/// Only inspect the driver's field. DRED and debug-layer details can
/// contain unrelated HRESULTs, including an error fetching breadcrumbs.
fn removal_reason(message: &str) -> Option<u32> {
    let (_, detail) = message.rsplit_once("device removed:")?;
    reason_field(detail)
}

fn reason_field(detail: &str) -> Option<u32> {
    let field = detail.split(';').next()?.trim();
    let code = field
        .strip_suffix(')')
        .and_then(|s| s.rsplit_once('('))
        .map_or(field, |(_, code)| code);
    let hex = code.strip_prefix("0x").or_else(|| code.strip_prefix("0X"))?;
    if hex.len() != 8 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    u32::from_str_radix(hex, 16).ok()
}

// Some localized Windows messages wrap before the HRESULT. Only consume
// the immediate continuation of an open field and a known device code.
fn driver_reason(message: &str, following: &str) -> Option<u32> {
    removal_reason(message).or_else(|| {
        let (_, detail) = message.rsplit_once("device removed:")?;
        if detail.contains(';') || following.len() > 4096 {
            return None;
        }
        let first = following.split(';').next()?;
        if first.contains(':') {
            return None;
        }
        reason_field(first).filter(|&code| gpu_label(code).is_some())
    })
}

fn exit_line(line: &str) -> Option<End> {
    let value = line.strip_prefix("exit code: ")?;
    if value == "None" {
        return Some(End::Stopped);
    }
    // The launcher prints i32. Some logs use the unsigned Windows value.
    let number = value.strip_prefix("Some(")?.strip_suffix(')')?;
    let code = number
        .parse::<i32>()
        .or_else(|_| number.parse::<u32>().map(|n| n as i32))
        .ok()?;
    Some(if code == 0 { End::Clean } else { End::Crash(code) })
}

/// Prefer an explicit normal exit or stop. Only a fatal runtime marker
/// distinguishes an unwatched GPU failure from a run still in progress.
pub fn end_of(tail: &str) -> End {
    let mut exit = None;
    let mut marker = None;
    let mut traced_reason = None;
    let mut following = "";
    let mut marker_reason = None;
    for line in tail.lines().rev().map(str::trim) {
        if let Some(end) = exit_line(line) {
            if exit.is_some() {
                break; // An older run appended to the same file.
            }
            match end {
                End::Crash(code) => exit = Some(code),
                _ => return end,
            }
        } else if let Some(message) = gpu_message(line) {
            if marker.is_none() {
                marker = Some(message);
                marker_reason = driver_reason(message, following);
            }
        } else if exit == Some(DEVICE_REMOVED as i32) && traced_reason.is_none() {
            // host::fail traces the same detail before writing the fatal marker.
            // Its trace alone cannot establish that an unwatched game crashed.
            traced_reason = driver_reason(line, following);
        }
        following = line;
    }
    if marker.is_some() || traced_reason.is_some() {
        End::HostGpu {
            exit,
            reason: marker_reason.or(traced_reason),
            invalid_recording: marker.is_some_and(invalid_recording),
        }
    } else {
        exit.map_or(End::Unknown, End::Crash)
    }
}

const HISTORY_LIMIT: usize = 1024 * 1024;
const VIEWER_LIMIT: usize = 4 * 1024 * 1024;

/// Read backwards from a fixed EOF, so a growing log or a failed seek
/// cannot turn a tail read into a whole-file read. Grow geometrically and
/// fetch only the missing prefix. Never parse a cut line as a new record.
fn read_tail(file: &mut (impl Read + Seek), limit: usize, enough: impl Fn(&[u8]) -> bool) -> io::Result<Vec<u8>> {
    let len = file.seek(SeekFrom::End(0))?;
    let cap = len.min(limit as u64) as usize;
    let mut bytes = Vec::new();
    while bytes.len() < cap {
        let old = bytes.len();
        let size = cap.min(if old == 0 { 4096 } else { (old * 2).max(64 * 1024) });
        bytes.resize(size, 0);
        bytes.copy_within(..old, size - old);
        file.seek(SeekFrom::Start(len - size as u64))?;
        file.read_exact(&mut bytes[..size - old])?;
        if size as u64 == len {
            break;
        }
        if size == cap || enough(&bytes) {
            if let Some(i) = bytes.iter().position(|&b| b == b'\n').filter(|&i| i + 1 < size) {
                bytes.drain(..=i);
            } else {
                // A single oversized line. Keep its tail visibly truncated.
                bytes.splice(..size.min(3), "…".bytes());
            }
            break;
        }
    }
    Ok(bytes)
}

fn log_end(file: &mut (impl Read + Seek)) -> io::Result<End> {
    let bytes = read_tail(file, HISTORY_LIMIT, |bytes| {
        // Most runs have a final clean exit or stop. Only inspect a complete line.
        let last = bytes.strip_suffix(b"\n").unwrap_or(bytes);
        let last = last.strip_suffix(b"\r").unwrap_or(last);
        if last.ends_with(b"\nexit code: Some(0)") || last.ends_with(b"\nexit code: None") {
            return true;
        }
        // Keep at least 64 KiB for crashes. A single DRED line may be much longer,
        // followed by the title's last eight debug lines and the launcher exit.
        bytes.len() >= 64 * 1024 && bytes.rsplit(|&b| b == b'\n').nth(16).is_some()
    })?;
    Ok(end_of(&String::from_utf8_lossy(&bytes)))
}

/// The runs in a logs folder, newest first.
pub fn list(dir: &Path) -> Vec<Run> {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut out: Vec<Run> = rd
        .flatten()
        .filter_map(|e| {
            let path = e.path();
            let name = path.file_name()?.to_str()?;
            let stamp = name.strip_prefix("run-")?.strip_suffix(".log")?;
            let started = parse_stamp(stamp)?;
            let last_write = e
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs());
            let end = std::fs::File::open(&path)
                .and_then(|mut file| log_end(&mut file))
                .unwrap_or(End::Unknown);
            Some(Run {
                path,
                started,
                last_write,
                end,
            })
        })
        .collect();
    out.sort_by_key(|r| std::cmp::Reverse(r.started));
    out
}

/// The time played in all the runs the logs still hold (each counted up to a day).
pub fn play_time(runs: &[Run]) -> u64 {
    runs.iter().filter_map(Run::duration).map(|d| d.min(86_400)).sum()
}

/// A length of time in words: "1 h 12 min", "6 min", "40 s".
pub fn duration_text(secs: u64) -> String {
    let (h, m) = (secs / 3600, secs % 3600 / 60);
    if h > 0 {
        format!("{h} h {m:02} min")
    } else if m > 0 {
        format!("{m} min")
    } else {
        format!("{secs} s")
    }
}

/// How long ago a moment was, in words: "just now", "25 min ago", "3 h ago", "2 days ago".
pub fn ago(then: u64, now: u64) -> String {
    let d = now.saturating_sub(then);
    match d {
        0..60 => "just now".into(),
        60..3600 => format!("{} min ago", d / 60),
        3600..86_400 => format!("{} h ago", d / 3600),
        86_400..172_800 => "yesterday".into(),
        _ => format!("{} days ago", d / 86_400),
    }
}

/// The newest `max` lines within the viewer's byte budget.
pub fn read_lines(p: &Path, max: usize) -> Vec<String> {
    if max == 0 {
        return Vec::new();
    }
    let Ok(mut file) = std::fs::File::open(p) else {
        return Vec::new();
    };
    let Ok(bytes) = read_tail(&mut file, VIEWER_LIMIT, |bytes| {
        // Allow both a cut first line and a final newline.
        bytes.rsplit(|&b| b == b'\n').nth(max.saturating_add(1)).is_some()
    }) else {
        return Vec::new();
    };
    let mut lines: Vec<_> = String::from_utf8_lossy(&bytes)
        .lines()
        .rev()
        .take(max)
        .map(str::to_owned)
        .collect();
    lines.reverse();
    lines
}

/// Whether a log line reads as an error / a warning (the viewer's colours and filter).
pub fn is_error(line: &str) -> bool {
    let trimmed = line.trim();
    if gpu_message(trimmed).is_some() || matches!(exit_line(trimmed), Some(End::Crash(_))) {
        return true;
    }
    let l = line.to_ascii_lowercase();
    l.contains("error") || l.contains("panicked") || l.contains("failed")
}

pub fn is_warning(line: &str) -> bool {
    let l = line.to_ascii_lowercase();
    l.contains(" warn") || l.contains("warning")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stamp_reads_back() {
        assert_eq!(parse_stamp("19700101-000000"), Some(0));
        assert_eq!(parse_stamp("20000301-000001"), Some(951_868_801));
        assert_eq!(parse_stamp("2026120-1234567"), None);
        let now = crate::state::now();
        let back = parse_stamp(&crate::state::stamp()).unwrap();
        assert!(back.abs_diff(now) <= 2);
    }

    #[test]
    fn a_fatal_gpu_message_survives_a_missing_exit_and_keeps_the_driver_reason_separate() {
        let fatal = "ReVIve: host GPU failure: after 7 submissions; device removed: A GPU nem válaszol (0x887A0006)";
        let no_exit = end_of(fatal);
        assert!(no_exit.crashed() && no_exit.gpu_failure());
        assert_eq!(no_exit.text(), "Host GPU failure · device hung 0x887A0006");
        let complete = end_of(&format!("{fatal}\nexit code: Some(-2005270523)"));
        assert_eq!(
            complete.text(),
            "Host GPU failure · exit 0x887A0005 · device hung 0x887A0006"
        );
        assert_eq!(end_of(&format!("{fatal}\nexit code: Some(0)")), End::Clean);
        assert_eq!(end_of(&format!("{fatal}\nexit code: None")), End::Stopped);
        assert_eq!(end_of("INFO host GPU failure reporting enabled"), End::Unknown);
        assert_eq!(removal_reason("device removed: (0x123)"), None);
    }

    #[test]
    fn crash_guidance_distinguishes_gpu_failure_from_fast_fail() {
        let gpu = end_of("exit code: Some(-2005270523)");
        assert!(gpu.gpu_failure());
        assert_eq!(gpu.text(), "Host GPU failure · exit 0x887A0005");
        assert_eq!(end_of(&format!("exit code: Some({DEVICE_REMOVED})")), gpu);
        assert!(gpu.guidance().unwrap().contains("GPU diagnostics"));
        let first_run = end_of("exit code: Some(-1073740791)");
        assert!(!first_run.gpu_failure());
        assert_eq!(first_run.text(), "Windows fast fail (code 0xC0000409)");
        assert!(first_run.guidance().unwrap().contains("fast fail"));
        assert!(first_run.guidance().unwrap().contains("first launch"));
        assert_eq!(end_of("exit code: Some(4294967296)"), End::Unknown);
        assert!(!End::Crash(1).gpu_failure());
        for normal in [End::Stopped, End::Clean, End::Unknown] {
            assert!(normal.guidance().is_none());
            assert!(!normal.gpu_failure());
        }
    }

    #[test]
    fn driver_reasons_are_scoped_to_the_failure_and_not_later_diagnostics() {
        for (code, label) in [
            (DEVICE_REMOVED, "device removed"),
            (0x887A_0006, "device hung"),
            (0x887A_0007, "device reset"),
            (0x887A_0020, "driver internal error"),
            (0x8000_4005, "device reason"),
        ] {
            let log = format!("{GPU_MARKER} device removed: 0x{code:08x}; debug layer: (0x887A0004)");
            assert_eq!(end_of(&log).text(), format!("Host GPU failure · {label} 0x{code:08X}"));
            assert!(is_error(&log));
        }
        assert_eq!(
            removal_reason("device removed: unknown; no breadcrumbs (0x887A0004)"),
            None
        );
        assert_eq!(removal_reason("device removed: (0x+1234567)"), None);
        let old = format!("{GPU_MARKER} device removed: hung (0x887A0006)\nexit code: Some(-2005270523)");
        assert_eq!(
            end_of(&format!("{old}\nexit code: Some(-1073740791)")),
            End::Crash(FAST_FAIL as i32)
        );
        assert!(is_error("exit code: Some(-1073740791)"));
        assert!(!is_error("exit code: Some(0)"));
        assert!(!is_error("exit code: None"));
    }

    #[test]
    fn a_trace_can_supply_a_missing_reason_only_for_a_confirmed_gpu_exit() {
        let trace = "ERROR vx_gpu: queue failed (0x887A0005); device removed: reset (0x887A0007)";
        assert_eq!(end_of(trace), End::Unknown);
        assert_eq!(end_of(&format!("{trace}\nexit code: Some(3)")), End::Crash(3));
        let end = end_of(&format!("{trace}\nexit code: Some(-2005270523)"));
        assert_eq!(
            end.text(),
            "Host GPU failure · exit 0x887A0005 · device reset 0x887A0007"
        );
        let marker = format!("{GPU_MARKER} device removed: hung (0x887A0006)");
        let end = end_of(&format!("{trace}\n{marker}\nexit code: Some(-2005270523)"));
        assert!(end.text().contains("device hung"));
    }

    #[test]
    fn localized_device_reason_can_wrap_before_the_hresult() {
        let message = "VictoryX: host GPU failure: device removed: Hiba történt,\r\na művelet leállt. (0x887A0020); debug layer: (0x887A0004)";
        assert!(end_of(message).text().contains("driver internal error 0x887A0020"));
        let cut = "ReVIve: host GPU failure: device removed: unknown; no details\nother error (0x887A0006)";
        assert!(!end_of(cut).text().contains("device hung"));
        assert_eq!(driver_reason("device removed: unknown", "ERROR unrelated: (0x887A0006)"), None);
    }

    #[test]
    fn earlier_launchers_keep_recording_errors_separate_from_device_removal() {
        for name in ["VIctory", "VictoryX", "ReVIve"] {
            let log = format!("{name}: host GPU failure: a host state prelude did not record (error (0x80070057)); diagnostics: (0x887A0004)\nexit code: Some(-2005270523)");
            let end = end_of(&log);
            assert!(end.gpu_failure());
            assert!(end.text().contains("command recording failed 0x80070057"));
            assert!(!end.text().contains("device removed"));
            assert!(end.guidance().unwrap().contains("D3D12"));
        }
        let other = end_of("ReVIve: host GPU failure: a host list did not close (error); diagnostics (0x80070057)");
        assert!(!other.text().contains("command recording"));
    }

    #[test]
    fn long_gpu_diagnostics_keep_the_marker_and_removal_reason() {
        let report = format!(
            "{}\nReVIve: host GPU failure: {}; device removed: hung (0x887A0006)\n{}",
            "prior activity\n".repeat(6000),
            "breadcrumbs ".repeat(16384),
            "title output\n".repeat(8),
        );
        let unwatched = log_end(&mut io::Cursor::new(report.as_bytes())).unwrap();
        let watched = log_end(&mut io::Cursor::new(
            format!("{report}exit code: Some(-2005270523)\n").into_bytes(),
        ))
        .unwrap();
        assert_eq!(
            unwatched,
            End::HostGpu {
                exit: None,
                reason: Some(0x887A0006),
                invalid_recording: false,
            }
        );
        assert_eq!(
            watched,
            End::HostGpu {
                exit: Some(-2005270523),
                reason: Some(0x887A0006),
                invalid_recording: false,
            }
        );
    }

    #[test]
    fn normal_footers_stop_after_the_first_read() {
        for (footer, expected) in [
            ("exit code: Some(0)\r\n", End::Clean),
            ("exit code: None\n", End::Stopped),
        ] {
            let log = format!("{}{footer}", "earlier\n".repeat(10000));
            let mut reader = io::Cursor::new(log.as_bytes());
            assert_eq!(log_end(&mut reader).unwrap(), expected);
            // A second read would finish before the first block.
            assert_eq!(reader.position(), log.len() as u64);
        }
    }

    #[test]
    fn bounded_tail_never_interprets_a_cut_line_as_a_fatal_marker() {
        let text = format!("ordinary text {GPU_MARKER} {}\nexit code: Some(3)\n", "x".repeat(6000));
        let limit = text.len() - "ordinary text ".len();
        let tail = read_tail(&mut io::Cursor::new(text.as_bytes()), limit, |_| false).unwrap();
        assert_eq!(tail.as_slice(), b"exit code: Some(3)\n");
        let oversized = vec![b'x'; 10000];
        let truncated = read_tail(&mut io::Cursor::new(oversized), 4096, |_| false).unwrap();
        assert_eq!(truncated.len(), 4096);
        assert!(truncated.starts_with("…".as_bytes()));
    }

    #[test]
    fn viewer_preserves_newest_lines_across_read_boundaries() {
        let p = std::env::temp_dir().join(format!("revive-viewer-{}.log", std::process::id()));
        let long = "á".repeat(40000);
        let mut bytes = format!("{}{long}\r\n\r\nlast", "earlier\n".repeat(10000)).into_bytes();
        bytes.push(0xff);
        std::fs::write(&p, &bytes).unwrap();
        assert!(read_lines(&p, 0).is_empty());
        assert_eq!(read_lines(&p, 3), [long.as_str(), "", "last\u{FFFD}"]);
        bytes.push(b'\n');
        std::fs::write(&p, bytes).unwrap();
        assert_eq!(read_lines(&p, 2), ["", "last\u{FFFD}"]);
        std::fs::remove_file(p).unwrap();
    }

    #[test]
    fn the_end_is_read_from_the_last_exit_line() {
        assert_eq!(end_of("a\nexit code: Some(0)\n"), End::Clean);
        assert_eq!(end_of("exit code: Some(-1073741819)"), End::Crash(-1_073_741_819));
        assert_eq!(end_of("x\nexit code: None\n"), End::Stopped);
        assert_eq!(end_of("still going"), End::Unknown);
    }

    #[test]
    fn times_in_words() {
        assert_eq!(duration_text(4320), "1 h 12 min");
        assert_eq!(duration_text(360), "6 min");
        assert_eq!(ago(100, 130), "just now");
        assert_eq!(ago(0, 3 * 3600 + 5), "3 h ago");
        assert_eq!(ago(0, 5 * 86_400), "5 days ago");
    }

    #[test]
    fn runs_are_listed_newest_first() {
        let d = std::env::temp_dir().join(format!("vx-runs-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("run-20261210-100000.log"), "> x\nexit code: Some(0)\n").unwrap();
        std::fs::write(d.join("run-20261212-100000.log"), "> x\nexit code: Some(3)\n").unwrap();
        std::fs::write(d.join("revive-report-1.zip"), "z").unwrap();
        let runs = list(&d);
        assert_eq!(runs.len(), 2);
        assert_eq!(runs[0].end, End::Crash(3));
        assert_eq!(runs[1].end, End::Clean);
        let _ = std::fs::remove_dir_all(&d);
    }
}
