use super::*;

fn scope(run_id: &str) -> EditScope {
    EditScope {
        owner_user_id: "owner-1".into(),
        workspace_scope_id: "workspace-1".into(),
        conversation_id: "conversation-1".into(),
        run_id: run_id.into(),
    }
}

fn object(value: Value) -> Map<String, Value> {
    value.as_object().unwrap().clone()
}

#[test]
fn stages_in_memory_and_commits_only_after_baseline_validation() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    fs::write(root.join("existing.txt"), "before\n").unwrap();
    let before = format!("{:x}", Sha256::digest(b"before\n"));
    let store = CodeWriteStore::default();
    let opened = store
        .call("open_edit_session", &Map::new(), scope("run-1"), root, &[])
        .unwrap();
    let session_id = opened["result"]["session_id"].as_str().unwrap();
    let staged = store
        .call(
            "stage_edit_batch",
            &object(json!({
                "session_id": session_id,
                "operations": [
                    {"kind": "replace_text", "path": "existing.txt", "old_text": "before", "new_text": "after", "expected_sha256": before},
                    {"kind": "write", "path": "nested/new.txt", "content": "new", "expected_sha256": null}
                ]
            })),
            scope("run-1"),
            root,
            &[],
        )
        .unwrap();
    assert_eq!(staged["changed_target_count"], 2);
    assert_eq!(
        fs::read_to_string(root.join("existing.txt")).unwrap(),
        "before\n"
    );
    assert!(!root.join("nested/new.txt").exists());
    let committed = store
        .call(
            "commit_edit_session",
            &object(json!({"session_id": session_id})),
            scope("run-1"),
            root,
            &[],
        )
        .unwrap();
    assert_eq!(committed["changed_target_count"], 2);
    assert_eq!(
        fs::read_to_string(root.join("existing.txt")).unwrap(),
        "after\n"
    );
    assert_eq!(
        fs::read_to_string(root.join("nested/new.txt")).unwrap(),
        "new"
    );
    assert!(!store.completion_verified("owner-1", "run-1"));
    store.record_project_read(&scope("run-1"));
    assert!(store.completion_verified("owner-1", "run-1"));
}

#[test]
fn rejects_stale_baselines_and_preserves_the_session_for_abort() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    fs::write(root.join("file.txt"), "one").unwrap();
    let sha = format!("{:x}", Sha256::digest(b"one"));
    let store = CodeWriteStore::default();
    let opened = store
        .call("open_edit_session", &Map::new(), scope("run-1"), root, &[])
        .unwrap();
    let id = opened["result"]["session_id"].as_str().unwrap().to_owned();
    store
        .call(
            "stage_edit_batch",
            &object(json!({"session_id": id, "operations": [{
                "kind": "write", "path": "file.txt", "content": "two", "expected_sha256": sha
            }]})),
            scope("run-1"),
            root,
            &[],
        )
        .unwrap();
    fs::write(root.join("file.txt"), "external").unwrap();
    let error = store
        .call(
            "commit_edit_session",
            &object(json!({"session_id": id})),
            scope("run-1"),
            root,
            &[],
        )
        .unwrap_err();
    assert!(error.known_pre_effect);
    store
        .call(
            "abort_edit_session",
            &object(json!({"session_id": id})),
            scope("run-1"),
            root,
            &[],
        )
        .unwrap();
    assert_eq!(
        fs::read_to_string(root.join("file.txt")).unwrap(),
        "external"
    );
}

#[test]
fn binds_sessions_to_scope_root_and_owned_paths() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    let store = CodeWriteStore::default();
    let owned = vec!["src".to_owned()];
    let opened = store
        .call(
            "open_edit_session",
            &Map::new(),
            scope("run-1"),
            root,
            &owned,
        )
        .unwrap();
    let id = opened["result"]["session_id"].as_str().unwrap();
    for (run, path) in [("run-2", "src/file.txt"), ("run-1", "README.md")] {
        assert!(store
            .call(
                "stage_edit_batch",
                &object(json!({"session_id": id, "operations": [{
                    "kind": "write", "path": path, "content": "x", "expected_sha256": null
                }]})),
                scope(run),
                root,
                &owned,
            )
            .is_err());
    }
    store.release_run("run-1");
    assert!(store
        .call(
            "abort_edit_session",
            &object(json!({"session_id": id})),
            scope("run-1"),
            root,
            &owned,
        )
        .is_err());
}

#[test]
fn stale_edit_artifact_cleanup_is_bounded_to_canonical_single_link_files() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    let edit = root.join(format!(".chatos-edit-{}", Uuid::new_v4()));
    let backup = root.join(format!(".chatos-backup-{}", Uuid::new_v4()));
    let malformed = root.join(".chatos-edit-not-a-uuid");
    let unrelated = root.join("notes.tmp");
    fs::write(&edit, b"edit").unwrap();
    fs::write(&backup, b"backup").unwrap();
    fs::write(&malformed, b"keep").unwrap();
    fs::write(&unrelated, b"keep").unwrap();

    assert_eq!(
        cleanup_stale_edit_artifacts(root, UNIX_EPOCH),
        0,
        "recent artifacts must remain untouched"
    );
    assert_eq!(
        cleanup_stale_edit_artifacts(
            root,
            SystemTime::now()
                .checked_add(Duration::from_secs(1))
                .unwrap()
        ),
        2
    );
    assert!(!edit.exists());
    assert!(!backup.exists());
    assert!(malformed.exists());
    assert!(unrelated.exists());
}

#[cfg(unix)]
#[test]
fn stale_edit_artifact_cleanup_keeps_hard_linked_files() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    let canonical = root.join(format!(".chatos-edit-{}", Uuid::new_v4()));
    let linked = root.join("linked.txt");
    fs::write(&canonical, b"linked").unwrap();
    fs::hard_link(&canonical, &linked).unwrap();

    assert_eq!(
        cleanup_stale_edit_artifacts(
            root,
            SystemTime::now()
                .checked_add(Duration::from_secs(1))
                .unwrap()
        ),
        0
    );
    assert!(canonical.exists());
    assert!(linked.exists());
}

#[cfg(unix)]
#[test]
fn rejects_symlink_escape_and_unsafe_relative_paths() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().join("project");
    let outside = directory.path().join("outside");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&outside).unwrap();
    std::os::unix::fs::symlink(&outside, root.join("escape")).unwrap();
    for path in ["../outside", "/absolute", "C:/drive", "escape/file.txt"] {
        assert!(resolve_path(&root, path).is_err(), "{path}");
    }
}
