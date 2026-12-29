use std::path::{Path, PathBuf};

/// Changes to the arguments or variant selection must invalidate the cache
/// even if every .hlsl file is unchanged. This is a local freshness key.
pub(crate) fn recipe_id(recipe: &str) -> u64 {
    use std::hash::{DefaultHasher, Hash, Hasher};
    let mut hash = DefaultHasher::new();
    recipe.hash(&mut hash);
    hash.finish()
}

/// All Cargo profiles write to the same replacement directory. A missing
/// stamp also covers a previous compile that failed partway through.
pub(crate) fn same_compiler(stamp: &Path, identity: &str) -> bool {
    !identity.is_empty() && std::fs::read_to_string(stamp).is_ok_and(|s| s == identity)
}

/// Lists replacement sources, returning an error instead of silently treating
/// a missing or unreadable source directory as an empty replacement set.
pub(crate) fn source_files(sources: &Path) -> Result<Vec<PathBuf>, String> {
    let entries = std::fs::read_dir(sources).map_err(|e| {
        format!(
            "{}: cannot read replacement shader sources: {e}",
            sources.display()
        )
    })?;
    collect_paths(sources, entries.map(|entry| entry.map(|e| e.path())))
}

/// Collects the listed paths, failing on the first entry the directory
/// could not be read past, so a listing cut short is not taken for a
/// smaller replacement set.
pub(crate) fn collect_paths(
    sources: &Path,
    entries: impl Iterator<Item = std::io::Result<PathBuf>>,
) -> Result<Vec<PathBuf>, String> {
    entries.collect::<std::io::Result<Vec<_>>>().map_err(|e| {
        format!(
            "{}: cannot enumerate replacement shader sources: {e}",
            sources.display()
        )
    })
}
