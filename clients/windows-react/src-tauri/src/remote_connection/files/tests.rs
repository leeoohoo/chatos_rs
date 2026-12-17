use super::*;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};

fn listing_bytes() -> Vec<u8> {
    [
        LISTING_MARKER,
        "/srv/app",
        "file",
        "app.log",
        "42",
        "10",
        "-rw-r--r--",
        "directory",
        "logs",
        "4096",
        "20",
        "drwxr-xr-x",
    ]
    .join("\0")
    .into_bytes()
}

fn outcome(stdout: Vec<u8>, exit_code: i32) -> ProcessOutcome {
    ProcessOutcome {
        exit_code,
        stdout_bytes: stdout.len() as u64,
        stdout,
        stderr: Vec::new(),
        prompts: String::new(),
        timed_out: false,
        output_truncated: false,
        output_file: None,
    }
}

#[test]
fn listing_projection_is_bounded_sorted_and_contains_no_local_paths() {
    let listing = parse_listing(&listing_bytes()).unwrap();
    assert_eq!(listing.path, "/srv/app");
    assert_eq!(listing.parent_path.as_deref(), Some("/srv"));
    assert_eq!(listing.entries[0].name, "logs");
    assert_eq!(listing.entries[0].kind, PresentedRemoteFileKind::Directory);
    assert_eq!(listing.entries[0].size, None);
    assert_eq!(listing.entries[1].path, "/srv/app/app.log");
    assert_eq!(listing.entries[1].size, Some(42));
}

#[test]
fn listing_rejects_control_names_invalid_kinds_and_malformed_tuples() {
    let invalid_name = [LISTING_MARKER, "/srv", "file", "bad\nname", "1", "1", "-"].join("\0");
    assert!(parse_listing(invalid_name.as_bytes()).is_err());
    let invalid_kind = [LISTING_MARKER, "/srv", "socket", "name", "1", "1", "-"].join("\0");
    assert!(parse_listing(invalid_kind.as_bytes()).is_err());
    assert!(parse_listing(format!("{LISTING_MARKER}\0/srv\0file").as_bytes()).is_err());
}

#[test]
fn listing_parser_ignores_bounded_login_banner_before_its_nul_marker() {
    let mut output = b"Authorized access only".to_vec();
    output.push(0);
    output.extend(listing_bytes());

    let listing = parse_listing(&output).unwrap();

    assert_eq!(listing.path, "/srv/app");
    assert_eq!(listing.entries.len(), 2);
}

#[test]
fn mutation_reports_committed_without_refresh_instead_of_false_failure() {
    let stdout = format!("{COMMITTED_MARKER}\0").into_bytes();
    let result = finish_mutation(outcome(stdout, 86)).unwrap();
    assert!(result.committed);
    assert!(result.refreshed_listing.is_none());
    assert!(result.message.is_some());
}

#[test]
fn mutation_returns_refreshed_listing_from_the_same_ssh_operation() {
    let mut stdout = format!("{COMMITTED_MARKER}\0").into_bytes();
    stdout.extend(listing_bytes());
    let result = finish_mutation(outcome(stdout, 0)).unwrap();
    assert!(result.committed);
    assert_eq!(result.refreshed_listing.unwrap().path, "/srv/app");
    assert!(result.message.is_none());
}

#[test]
fn remote_paths_and_names_reject_root_mutation_and_control_data() {
    assert!(validate_mutable_remote_path("/").is_err());
    assert!(validate_mutable_remote_path(".").is_err());
    assert!(validate_remote_name("../escape").is_err());
    assert!(validate_remote_name("bad\nname").is_err());
    assert_eq!(
        split_remote_path("/srv/app.log").unwrap(),
        ("/srv".into(), "app.log".into())
    );
}

#[test]
fn shell_scripts_quote_every_caller_controlled_value() {
    let path = "/srv/it's here";
    let listing = listing_script(path);
    assert!(listing.contains("'/srv/it'\\''s here'"));
    let mutation = mutation_and_listing_script(path, "mkdir -- 'child'");
    assert!(mutation.contains("'/srv/it'\\''s here'"));
    assert!(mutation.contains(COMMITTED_MARKER));
    assert!(mutation.contains(LISTING_MARKER));
}

#[test]
fn errors_are_classified_without_exposing_remote_stderr() {
    let message = remote_file_failure(b"Permission denied: secret /home/alice/private");
    assert_eq!(message, "没有权限执行远端文件操作。");
    assert!(!message.contains("secret"));
    assert!(!message.contains("/home"));
}

#[test]
fn local_selection_is_owner_presentation_and_kind_scoped() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("report.txt");
    fs::write(&path, b"report").unwrap();
    let store = RemoteFileSelectionStore::default();
    let selected = store
        .stage(
            "owner-a",
            "sheet-a",
            LocalSelectionKind::Upload,
            path.clone(),
            "report.txt".into(),
            Some(6),
        )
        .unwrap();

    assert!(store
        .resolve(
            "owner-b",
            "sheet-a",
            &selected.selection_id,
            LocalSelectionKind::Upload,
        )
        .is_err());
    assert!(store
        .resolve(
            "owner-a",
            "sheet-b",
            &selected.selection_id,
            LocalSelectionKind::Upload,
        )
        .is_err());
    assert!(store
        .resolve(
            "owner-a",
            "sheet-a",
            &selected.selection_id,
            LocalSelectionKind::Download,
        )
        .is_err());
    assert_eq!(
        store
            .resolve(
                "owner-a",
                "sheet-a",
                &selected.selection_id,
                LocalSelectionKind::Upload,
            )
            .unwrap()
            .path,
        path
    );
    store.reset();
    assert!(store
        .resolve(
            "owner-a",
            "sheet-a",
            &selected.selection_id,
            LocalSelectionKind::Upload,
        )
        .is_err());
}

#[test]
fn upload_script_uses_a_remote_temp_and_exact_size_before_commit() {
    let script = upload_script("it's-report.txt", 42, false);
    assert!(script.contains("target='it'\\''s-report.txt'"));
    assert!(script.contains(".chatos-upload.XXXXXX"));
    assert!(script.contains("[ \"$actual\" = '42' ]"));
    assert!(script.contains("ln -- \"$tmp\" \"$target\""));
    assert!(!script.contains("/Users/"));
    assert!(!script.contains("C:\\"));
}

#[test]
fn download_cleanup_removes_only_stale_canonical_owned_temporaries() {
    let directory = tempfile::tempdir().unwrap();
    let stale = directory
        .path()
        .join(".chatos-download-0123456789abcdef01234567.tmp");
    let fresh = directory
        .path()
        .join(".chatos-download-fedcba9876543210fedcba98.tmp");
    let malformed = directory.path().join(".chatos-download-not-owned.tmp");
    let unrelated = directory.path().join("notes.tmp");
    for path in [&stale, &fresh, &malformed, &unrelated] {
        fs::write(path, b"value").unwrap();
    }

    assert_eq!(
        cleanup_stale_download_temporaries(directory.path(), UNIX_EPOCH),
        0
    );
    assert_eq!(
        cleanup_stale_download_temporaries(
            directory.path(),
            SystemTime::now() + Duration::from_secs(1),
        ),
        2
    );
    assert!(!stale.exists());
    assert!(!fresh.exists());
    assert!(malformed.exists());
    assert!(unrelated.exists());
}

#[test]
fn download_commit_is_atomic_and_never_overwrites_without_confirmation() {
    let directory = tempfile::tempdir().unwrap();
    let destination = directory.path().join("download.txt");
    let temporary = directory.path().join("download.tmp");
    fs::write(&temporary, b"new content").unwrap();
    let created = Arc::new(AtomicBool::new(true));
    let mut outcome = ProcessOutcome {
        exit_code: 0,
        stdout: Vec::new(),
        stdout_bytes: 11,
        stderr: format!("ssh diagnostic\0{DOWNLOAD_SIZE_MARKER}\011\0").into_bytes(),
        prompts: String::new(),
        timed_out: false,
        output_truncated: false,
        output_file: Some(super::super::ssh::ProcessOutputFile::new(
            temporary.clone(),
            created.clone(),
        )),
    };

    assert_eq!(
        finish_download(&mut outcome, &destination, false).unwrap(),
        11
    );
    assert_eq!(fs::read(&destination).unwrap(), b"new content");
    assert!(!temporary.exists());
    assert!(created.load(Ordering::SeqCst));

    let second = directory.path().join("second.tmp");
    fs::write(&second, b"replacement").unwrap();
    let mut second_outcome = ProcessOutcome {
        exit_code: 0,
        stdout: Vec::new(),
        stdout_bytes: 11,
        stderr: format!("\0{DOWNLOAD_SIZE_MARKER}\011\0").into_bytes(),
        prompts: String::new(),
        timed_out: false,
        output_truncated: false,
        output_file: Some(super::super::ssh::ProcessOutputFile::new(
            second.clone(),
            Arc::new(AtomicBool::new(true)),
        )),
    };
    assert!(finish_download(&mut second_outcome, &destination, false).is_err());
    assert_eq!(fs::read(&destination).unwrap(), b"new content");
    assert!(!second.exists());
}

#[test]
fn download_commit_rejects_a_non_directory_parent_and_cleans_the_temporary() {
    let directory = tempfile::tempdir().unwrap();
    let parent_file = directory.path().join("parent");
    fs::write(&parent_file, b"not a directory").unwrap();
    let temporary = directory.path().join("download.tmp");
    fs::write(&temporary, b"new content").unwrap();
    let destination = parent_file.join("download.txt");
    let created = Arc::new(AtomicBool::new(true));
    let mut outcome = ProcessOutcome {
        exit_code: 0,
        stdout: Vec::new(),
        stdout_bytes: 11,
        stderr: format!("\0{DOWNLOAD_SIZE_MARKER}\011\0").into_bytes(),
        prompts: String::new(),
        timed_out: false,
        output_truncated: false,
        output_file: Some(super::super::ssh::ProcessOutputFile::new(
            temporary.clone(),
            created,
        )),
    };

    assert!(finish_download(&mut outcome, &destination, false).is_err());
    assert!(!temporary.exists());
    assert!(!destination.exists());
}

#[test]
fn download_commit_rejects_a_temporary_from_another_directory() {
    let directory = tempfile::tempdir().unwrap();
    let source_directory = tempfile::tempdir().unwrap();
    let source = source_directory.path().join("download.tmp");
    let destination = directory.path().join("download.txt");
    fs::write(&source, b"new content").unwrap();

    assert!(persist_download(&source, &destination, false).is_err());
    assert!(source.exists());
    assert!(!destination.exists());
}

#[cfg(unix)]
#[test]
fn upload_selection_rejects_symbolic_links() {
    use std::os::unix::fs::symlink;
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join("source.txt");
    let link = directory.path().join("link.txt");
    fs::write(&file, b"content").unwrap();
    symlink(&file, &link).unwrap();

    assert!(prepare_upload_file(&link).is_err());
}
