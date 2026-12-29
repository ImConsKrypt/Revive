use super::*;
use std::sync::Arc;

// Each synthetic catalogue contains a tag and one length-prefixed byte.
const PIPELINES: &[u8] = b"VICPSOS1\x01\0\0\0p";
const SHADERS: &[u8] = b"VICPSHD1\x01\0\0\0s";

struct Fixture {
    root: PathBuf,
    item: gamedata::CopyItem,
}

impl Fixture {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!("revive-import-test-{}-{id}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let item = gamedata::CopyItem {
            from: root.join("old-cache"),
            to: root.join("new-cache"),
        };
        let fixture = Self { root, item };
        let source = fixture.item.from.join("pipelines");
        fs::create_dir_all(&source).unwrap();
        fs::write(source.join("created-pipelines.bin"), PIPELINES).unwrap();
        fs::write(source.join("created-shaders.bin"), SHADERS).unwrap();
        fixture
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn copy(plan: &Plan, cancelled: bool) -> Result<(), String> {
    let wake: Wake = Arc::new(|| {});
    let progress = Mutex::new(Progress::default());
    plan.copy(&progress, &AtomicBool::new(cancelled), &wake)?;
    let p = progress.into_inner().unwrap();
    assert_eq!((p.files_done as usize, p.bytes_done), plan.summary());
    Ok(())
}

#[test]
fn imports_the_required_pair_without_optional_history_into_a_new_cache() {
    let fixture = Fixture::new();
    let plan = Plan::inspect(&fixture.item).unwrap();
    assert_eq!(plan.summary(), (2, 26));
    copy(&plan, false).unwrap();
    assert!(crate::preparation::has_catalogue(&plan.destination));
    assert_eq!(fs::read_dir(&plan.destination).unwrap().count(), 2);
}

#[test]
fn publishes_only_replay_inputs_to_an_existing_empty_pipeline_folder() {
    let fixture = Fixture::new();
    let source = fixture.item.from.join("pipelines");
    let destination = fixture.item.to.join("pipelines");
    fs::create_dir_all(&destination).unwrap();
    let packs = source.join("blobs-windows-v1-test");
    fs::create_dir(&packs).unwrap();
    for name in ["pack.data", "pack.index", "warm-manifest-v1.bin"] {
        fs::write(packs.join(name), b"driver specific").unwrap();
    }
    fs::write(source.join("unrelated.txt"), b"ignore").unwrap();
    fs::write(source.join("drawn-pipelines.txt"), b"drawn").unwrap();
    fs::write(source.join("quad-pipelines.txt"), b"quad").unwrap();
    let plan = Plan::inspect(&fixture.item).unwrap();
    assert_eq!(plan.summary(), (4, 35));
    copy(&plan, false).unwrap();
    assert_eq!(fs::read_dir(&fixture.item.to).unwrap().count(), 1);
    assert_eq!(fs::read_dir(&destination).unwrap().count(), 4);
    for name in [
        "created-pipelines.bin",
        "created-shaders.bin",
        "drawn-pipelines.txt",
        "quad-pipelines.txt",
    ] {
        assert_eq!(
            fs::read(destination.join(name)).unwrap(),
            fs::read(source.join(name)).unwrap()
        );
    }
}

#[test]
fn rejects_a_missing_or_truncated_first_shader_record_before_staging() {
    let fixture = Fixture::new();
    let shaders = fixture.item.from.join("pipelines/created-shaders.bin");
    fs::remove_file(&shaders).unwrap();
    assert_eq!(Plan::inspect(&fixture.item), Err(INCOMPLETE));
    fs::write(&shaders, b"VICPSHD1\x02\0\0\0s").unwrap();
    assert_eq!(Plan::inspect(&fixture.item), Err(INCOMPLETE));
    assert!(!fixture.item.to.exists());
}

#[test]
fn cancellation_leaves_no_staging_files_or_partial_catalogue() {
    let fixture = Fixture::new();
    let plan = Plan::inspect(&fixture.item).unwrap();
    fs::create_dir(&fixture.item.to).unwrap();
    assert!(copy(&plan, true).unwrap_err().starts_with("cancelled"));
    assert_eq!(fs::read_dir(&fixture.item.to).unwrap().count(), 0);
    assert!(crate::preparation::has_catalogue(&plan.source));
}

#[test]
fn rejects_source_changes_since_inspection_even_when_the_catalogue_is_still_valid() {
    let fixture = Fixture::new();
    let plan = Plan::inspect(&fixture.item).unwrap();
    // Change the length, so the test also works with coarse filesystem timestamps.
    fs::write(plan.source.join("created-pipelines.bin"), b"VICPSOS1\x02\0\0\0pp").unwrap();
    assert!(crate::preparation::has_catalogue(&plan.source));
    assert_eq!(copy(&plan, false).unwrap_err(), CHANGED);
    assert!(!plan.destination.exists());
}

#[test]
fn an_occupied_destination_blocks_both_a_new_inspection_and_a_previously_approved_copy() {
    let fixture = Fixture::new();
    let plan = Plan::inspect(&fixture.item).unwrap();
    fs::create_dir_all(&plan.destination).unwrap();
    let existing = plan.destination.join("created-shaders.bin");
    fs::write(&existing, b"keep").unwrap();
    assert_eq!(Plan::inspect(&fixture.item), Err(OCCUPIED));
    assert_eq!(copy(&plan, false).unwrap_err(), OCCUPIED);
    assert_eq!(fs::read(existing).unwrap(), b"keep");
    assert_eq!(fs::read_dir(&plan.destination).unwrap().count(), 1);
}

#[test]
fn an_empty_writer_marker_may_be_left_after_a_failed_first_start() {
    let fixture = Fixture::new();
    let dir = fixture.item.to.join("pipelines");
    fs::create_dir_all(&dir).unwrap();
    let marker = dir.join(WRITER);
    fs::write(&marker, b"keep").unwrap();
    assert_eq!(Plan::inspect(&fixture.item), Err(OCCUPIED));
    fs::write(&marker, b"").unwrap();
    let plan = Plan::inspect(&fixture.item).unwrap();
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        let _active = fs::OpenOptions::new().write(true).share_mode(0).open(&marker).unwrap();
        assert_eq!(Plan::inspect(&fixture.item), Err(LOCKED));
        assert_eq!(copy(&plan, false).unwrap_err(), LOCKED);
    }
    assert!(marker.exists());
    copy(&plan, false).unwrap();
    assert!(!marker.exists());
    assert!(crate::preparation::has_catalogue(&dir));
}
