#[path = "../build_support/shader_sources.rs"]
mod shader_sources;

#[test]
fn replacement_reuse_requires_the_same_known_compiler_and_validator() {
    let flags = shader_sources::recipe_id("-O3 -Gis");
    assert_eq!(flags, shader_sources::recipe_id("-O3 -Gis"));
    assert_ne!(flags, shader_sources::recipe_id("-O3"));
    let stamp = std::env::temp_dir().join(format!(
        "revive-dxc-{}-{}.txt",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let release = "release/dxc.exe\ncompiler 1.8, validator 1.8";
    assert!(!shader_sources::same_compiler(&stamp, release));
    std::fs::write(&stamp, release).unwrap();
    assert!(shader_sources::same_compiler(&stamp, release));
    assert!(!shader_sources::same_compiler(
        &stamp,
        "kit/dxc.exe\ncompiler 1.8, validator 1.8"
    ));
    assert!(!shader_sources::same_compiler(
        &stamp,
        "release/dxc.exe\ncompiler 1.8, validator 1.9"
    ));
    std::fs::write(&stamp, "").unwrap();
    assert!(!shader_sources::same_compiler(&stamp, ""));
    std::fs::remove_file(stamp).unwrap();
}

#[test]
fn missing_replacement_sources_are_an_error() {
    let root = std::env::temp_dir().join(format!(
        "vx-build-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("system clock after Unix epoch")
            .as_nanos()
    ));
    std::fs::create_dir_all(&root).expect("temporary test directory");
    let missing = root.join("missing-replacement-sources");
    let error = shader_sources::source_files(&missing).unwrap_err();
    let _ = std::fs::remove_dir_all(&root);
    assert!(error.contains("cannot read replacement shader sources"));
    assert!(error.contains(&*missing.to_string_lossy()));
}

#[test]
fn an_error_while_listing_is_an_error() {
    let sources = std::path::Path::new("shaders/replace");
    let entries = vec![
        Ok(sources.join("0123456789abcdef.compute.views")),
        Err(std::io::Error::other("injected read error")),
        Ok(sources.join("fedcba9876543210.pixel.hlsl")),
    ];
    let error = shader_sources::collect_paths(sources, entries.into_iter()).unwrap_err();
    assert!(error.contains("cannot enumerate replacement shader sources"));
    assert!(error.contains("injected read error"));
}

#[test]
fn a_full_listing_keeps_every_path() {
    let sources = std::path::Path::new("shaders/replace");
    let paths = vec![
        sources.join("0123456789abcdef.compute.views"),
        sources.join("fedcba9876543210.pixel.hlsl"),
    ];
    let listed = shader_sources::collect_paths(sources, paths.clone().into_iter().map(Ok)).unwrap();
    assert_eq!(listed, paths);
}
