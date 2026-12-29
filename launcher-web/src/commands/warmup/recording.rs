//! Import just the runtime's replay inputs. Never merge partial catalogues or
//! install a different PC's compiled shaders, pipeline packs or manifest.
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::SystemTime;

use crate::gamedata::{self, CopyJob, Progress};
use crate::process::Wake;

const INPUTS: [&str; 4] = [
    "created-pipelines.bin",
    "created-shaders.bin",
    "drawn-pipelines.txt",
    "quad-pipelines.txt",
];

const OCCUPIED: &str = "Recording-only import needs an empty pipeline folder.";
const INCOMPLETE: &str = "No complete pipeline recording found in this install.";
const CHANGED: &str = "The recording changed. Close the earlier game and try again.";

fn plain(path: &Path) -> Result<Option<fs::Metadata>, &'static str> {
    let m = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err("Cannot read the recording folder or files."),
    };
    if m.file_type().is_symlink() {
        return Err("Recording-only import cannot use linked folders or files.");
    }
    Ok(Some(m))
}

const WRITER: &str = ".revive-writer.lock";
const LOCKED: &str = "The pipeline folder is in use. Close the other game or preparation first.";

enum Destination {
    Missing,
    Empty,
    IdleWriter,
}

fn empty_destination(dir: &Path) -> Result<Destination, &'static str> {
    let Some(m) = plain(dir)? else {
        return Ok(Destination::Missing);
    };
    if !m.is_dir() {
        return Err(OCCUPIED);
    }
    let mut entries = fs::read_dir(dir).map_err(|_| OCCUPIED)?;
    let Some(first) = entries.next() else {
        return Ok(Destination::Empty);
    };
    let first = first.map_err(|_| OCCUPIED)?;
    if first.file_name() != WRITER || entries.next().is_some() {
        return Err(OCCUPIED);
    }
    // A runtime can exit before it records anything. Its empty lock file
    // remains after shutdown. An active writer holds it with no sharing.
    let path = first.path();
    if !plain(&path)?.is_some_and(|m| m.is_file() && m.len() == 0) {
        return Err(OCCUPIED);
    }
    let mut opts = fs::OpenOptions::new();
    opts.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        opts.share_mode(0);
    }
    let _idle = opts.open(path).map_err(|_| LOCKED)?;
    Ok(Destination::IdleWriter)
}

// Short bounded retries for a scanner that still has a handle open on a
// just-closed file. Never repeat removal of the destination on a retry.
fn publish(stage: &Path, destination: &Path, cancel: &AtomicBool) -> Result<(), String> {
    for delay in [0, 40, 100, 200, 400] {
        if delay != 0 {
            std::thread::sleep(std::time::Duration::from_millis(delay));
        }
        if cancel.load(Ordering::Relaxed) {
            return Err("cancelled".into());
        }
        match fs::rename(stage, destination) {
            Ok(()) => return Ok(()),
            Err(e) if cfg!(windows) && delay < 400 && matches!(e.raw_os_error(), Some(5 | 32 | 33)) => {}
            Err(e) => {
                return Err(format!(
                    "Could not install the recording in {}. {e}",
                    destination.display()
                ));
            }
        }
    }
    unreachable!()
}

#[derive(Debug, PartialEq, Eq)]
pub(super) struct Plan {
    source: PathBuf,
    destination: PathBuf,
    files: Vec<(&'static str, u64, SystemTime)>,
}

impl Plan {
    /// Caller first applies install_root and cache_import, including the shared-tree check.
    pub(super) fn inspect(item: &gamedata::CopyItem) -> Result<Self, &'static str> {
        plain(&item.to)?;
        let destination = item.to.join("pipelines");
        empty_destination(&destination)?;
        let source = item.from.join("pipelines");
        plain(&item.from)?;
        if !plain(&source)?.is_some_and(|m| m.is_dir()) {
            return Err(INCOMPLETE);
        }
        let mut files = Vec::new();
        for name in INPUTS {
            let Some(m) = plain(&source.join(name))? else { continue };
            if !m.is_file() {
                return Err(INCOMPLETE);
            }
            files.push((name, m.len(), m.modified().map_err(|_| INCOMPLETE)?));
        }
        if !crate::preparation::has_catalogue(&source) {
            return Err(INCOMPLETE);
        }
        Ok(Self {
            source,
            destination,
            files,
        })
    }

    pub(super) fn summary(&self) -> (usize, u64) {
        (self.files.len(), self.files.iter().map(|f| f.1).sum())
    }

    pub(super) fn start(self, wake: Wake) -> CopyJob {
        CopyJob::with_worker("Pipeline recording", wake, move |p, cancel, wake| {
            self.copy(p, cancel, wake)
        })
    }

    fn copy(&self, p: &Mutex<Progress>, cancel: &AtomicBool, wake: &Wake) -> Result<String, String> {
        let source = self.source.parent().ok_or(INCOMPLETE)?;
        let cache = self.destination.parent().ok_or(OCCUPIED)?;
        let item = gamedata::CopyItem {
            from: source.into(),
            to: cache.into(),
        };
        // Hold every input open before copying any of them. On Windows deny
        // writers and replacement throughout the snapshot, including older runtimes.
        let mut held = Vec::new();
        for (name, ..) in &self.files {
            let mut opts = fs::OpenOptions::new();
            opts.read(true);
            #[cfg(windows)]
            {
                use std::os::windows::fs::OpenOptionsExt;
                opts.share_mode(1); // FILE_SHARE_READ
            }
            held.push(
                opts.open(self.source.join(name))
                    .map_err(|e| format!("{CHANGED} {e}"))?,
            );
        }
        if Self::inspect(&item)? != *self {
            return Err(CHANGED.into());
        }
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let stage = cache.join(format!(".revive-recording-{}-{id}", std::process::id()));
        fs::create_dir_all(cache)
            .and_then(|_| fs::create_dir(&stage))
            .map_err(|e| e.to_string())?;
        let files: Vec<_> = self
            .files
            .iter()
            .map(|(name, len, _)| (self.source.join(name), stage.join(name), *len))
            .collect();
        let result = (|| -> Result<String, String> {
            gamedata::copy_files(&files, p, cancel, wake)?;
            if files
                .iter()
                .any(|(_, path, len)| !fs::metadata(path).is_ok_and(|m| m.len() == *len))
                || !crate::preparation::has_catalogue(&stage)
                || Self::inspect(&item)? != *self
            {
                return Err(CHANGED.into());
            }
            let empty = empty_destination(&self.destination)?;
            if cancel.load(Ordering::Relaxed) {
                return Err("cancelled".into());
            }
            // remove_dir is nonrecursive. A racing writer makes removal or
            // publication fail. A partial set is never visible to preparation.
            if matches!(empty, Destination::IdleWriter) {
                fs::remove_file(self.destination.join(WRITER)).map_err(|_| LOCKED)?;
            }
            if !matches!(empty, Destination::Missing) {
                fs::remove_dir(&self.destination).map_err(|e| format!("Cannot open the empty pipeline folder. {e}"))?;
            }
            publish(&stage, &self.destination, cancel)?;
            let (count, bytes) = self.summary();
            Ok(format!("{count} files, {}", crate::saves::size_text(bytes)))
        })();
        if result.is_err() {
            for (_, path, _) in files {
                let _ = fs::remove_file(path);
            }
            let _ = fs::remove_dir(stage);
            if cancel.load(Ordering::Relaxed) {
                return Err("cancelled, no recording installed".into());
            }
        }
        result
    }
}

#[cfg(test)]
mod tests;
