use super::*;

#[test]
fn lists_direct_children_in_macos_order_without_absolute_paths() {
    let root = tempfile::tempdir().unwrap();
    fs::create_dir(root.path().join("Sources")).unwrap();
    fs::write(root.path().join("README.md"), "hello").unwrap();
    fs::write(root.path().join("alpha.txt"), "a").unwrap();
    let listing = list_directory(root.path(), "project-1", "").unwrap();
    assert_eq!(
        listing
            .entries
            .iter()
            .map(|entry| entry.path.as_str())
            .collect::<Vec<_>>(),
        vec!["Sources", "alpha.txt", "README.md"]
    );
    assert!(listing
        .entries
        .iter()
        .all(|entry| !entry.path.starts_with('/')));
}

#[test]
fn reads_text_lossily_and_binary_as_base64_with_macos_limits() {
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("lossy.txt"), [b'h', 0xff, b'i']).unwrap();
    fs::write(root.path().join("binary.bin"), [1, 0, 2]).unwrap();
    let text = read_file(root.path(), "project-1", "lossy.txt").unwrap();
    assert_eq!(text.content, "h\u{fffd}i");
    let binary = read_file(root.path(), "project-1", "binary.bin").unwrap();
    assert!(binary.is_binary);
    assert_eq!(BASE64.decode(binary.content).unwrap(), [1, 0, 2]);
    fs::write(
        root.path().join("too-large.txt"),
        vec![b'a'; MAXIMUM_TEXT_PREVIEW_BYTES as usize + 1],
    )
    .unwrap();
    assert!(read_file(root.path(), "project-1", "too-large.txt").is_err());
    fs::write(
        root.path().join("large.png"),
        vec![0; MAXIMUM_TEXT_PREVIEW_BYTES as usize + 1],
    )
    .unwrap();
    assert!(read_file(root.path(), "project-1", "large.png").is_ok());
}

#[test]
fn searches_names_and_content_case_and_diacritic_insensitively() {
    let root = tempfile::tempdir().unwrap();
    fs::create_dir(root.path().join("Sources")).unwrap();
    fs::write(
        root.path().join("Sources/Résumé.txt"),
        "first\nCAFÉ needle\nlast",
    )
    .unwrap();
    let names = search_entries(root.path(), "project-1", "", "resume", 100).unwrap();
    assert_eq!(names.matches[0].path, "Sources/Résumé.txt");
    let content = search_content(root.path(), "project-1", "", "cafe", 200).unwrap();
    assert_eq!(
        (
            content.matches[0].path.as_str(),
            content.matches[0].line,
            content.matches[0].column
        ),
        ("Sources/Résumé.txt", 2, 1)
    );
}

#[test]
fn search_skips_binary_large_generated_and_symlinked_files() {
    let root = tempfile::tempdir().unwrap();
    fs::create_dir_all(root.path().join("node_modules/package")).unwrap();
    fs::write(
        root.path().join("node_modules/package/index.js"),
        "secret needle",
    )
    .unwrap();
    fs::write(root.path().join("binary.bin"), b"needle\0hidden").unwrap();
    fs::write(
        root.path().join("large.txt"),
        vec![b'a'; MAXIMUM_SEARCH_FILE_BYTES as usize + 1],
    )
    .unwrap();
    fs::write(root.path().join("local.txt"), "local needle").unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(root.path().join("local.txt"), root.path().join("link.txt"))
        .unwrap();
    let result = search_content(root.path(), "project-1", "", "needle", 200).unwrap();
    assert_eq!(result.matches.len(), 1);
    assert_eq!(result.matches[0].path, "local.txt");
}

#[test]
fn bounds_results_and_rejects_nonportable_paths() {
    let root = tempfile::tempdir().unwrap();
    for index in 0..4 {
        fs::write(root.path().join(format!("needle-{index}.txt")), "needle").unwrap();
    }
    assert!(
        search_entries(root.path(), "project-1", "", "needle", 2)
            .unwrap()
            .is_truncated
    );
    assert!(
        search_content(root.path(), "project-1", "", "needle", 2)
            .unwrap()
            .is_truncated
    );
    for path in [
        "/tmp",
        "../secret",
        "folder/../secret",
        "C:/secret",
        "bad\\path",
    ] {
        assert!(
            normalized_relative_path(path, true).is_err(),
            "accepted {path}"
        );
    }
    assert_eq!(normalized_relative_path("", true).unwrap(), "");
    assert!(normalized_relative_path("", false).is_err());
}

#[test]
fn large_directories_are_bounded_for_listing_and_name_search() {
    let root = tempfile::tempdir().unwrap();
    for index in 0..(MAXIMUM_DIRECTORY_ENTRIES * 2 + 1_000) {
        fs::write(
            root.path().join(format!("entry-{index:05}-needle.txt")),
            "needle",
        )
        .unwrap();
    }

    let listing = list_directory(root.path(), "project-large", "").unwrap();
    assert_eq!(listing.entries.len(), MAXIMUM_DIRECTORY_ENTRIES);
    assert!(listing.is_truncated);

    let search = search_entries(root.path(), "project-large", "", "needle", 2_000).unwrap();
    assert_eq!(search.matches.len(), MAXIMUM_SEARCH_RESULTS);
    assert!(search.is_truncated);

    let content = search_content(root.path(), "project-large", "", "needle", 2_000).unwrap();
    assert_eq!(content.matches.len(), MAXIMUM_SEARCH_RESULTS);
    assert!(content.is_truncated);
}

#[test]
fn mutations_require_revisions_and_never_overwrite_create_targets() {
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("note.txt"), "first").unwrap();
    let initial = read_file(root.path(), "project-1", "note.txt").unwrap();
    let saved = write_file(
        root.path(),
        "project-1",
        "note.txt",
        &initial.revision,
        "second",
    )
    .unwrap();
    let saved_file = saved.file.unwrap();
    assert_eq!(saved_file.content, "second");
    assert_ne!(saved_file.revision, initial.revision);

    fs::write(root.path().join("note.txt"), "external").unwrap();
    assert!(write_file(
        root.path(),
        "project-1",
        "note.txt",
        &saved_file.revision,
        "stale",
    )
    .is_err());
    assert_eq!(
        fs::read_to_string(root.path().join("note.txt")).unwrap(),
        "external"
    );

    create_entry(root.path(), "project-1", "", "new.txt", MutationKind::File).unwrap();
    assert!(create_entry(root.path(), "project-1", "", "new.txt", MutationKind::File).is_err());
    create_entry(
        root.path(),
        "project-1",
        "",
        "Folder",
        MutationKind::Directory,
    )
    .unwrap();

    let external = read_file(root.path(), "project-1", "note.txt").unwrap();
    assert!(delete_entry(
        root.path(),
        "project-1",
        "note.txt",
        MutationKind::File,
        Some(&saved_file.revision),
    )
    .is_err());
    delete_entry(
        root.path(),
        "project-1",
        "note.txt",
        MutationKind::File,
        Some(&external.revision),
    )
    .unwrap();
    delete_entry(
        root.path(),
        "project-1",
        "Folder",
        MutationKind::Directory,
        None,
    )
    .unwrap();
    assert!(!root.path().join("note.txt").exists());
    assert!(!root.path().join("Folder").exists());
}
