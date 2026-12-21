use super::parser::{output_text, sanitize_remote_url};
use super::query::{load_git_diff, repository_context};
use super::*;
#[cfg(unix)]
use std::time::Instant;
use std::{fs, path::Path, process::Command as StdCommand};

fn context(root: &Path) -> GitProjectContext {
    let root = fs::canonicalize(root).unwrap();
    GitProjectContext {
        project_id: "project-1".into(),
        project_root: root.clone(),
        workspace_root: root,
    }
}

async fn initialize(root: &Path) {
    run_git(
        &["init".into(), "-b".into(), "main".into()],
        root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "init failed",
    )
    .await
    .unwrap();
    for arguments in [
        ["config", "user.name", "ChatOS Tests"],
        ["config", "user.email", "tests@chatos.local"],
    ] {
        let status = StdCommand::new("git")
            .args(arguments)
            .current_dir(root)
            .status()
            .unwrap();
        assert!(status.success());
    }
}

async fn mutate(root: &Path, arguments: &[&str]) {
    run_git(
        &arguments
            .iter()
            .map(|value| (*value).to_owned())
            .collect::<Vec<_>>(),
        root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "mutation failed",
    )
    .await
    .unwrap();
}

#[tokio::test]
async fn loads_changes_stages_commits_and_builds_diff() {
    let directory = tempfile::tempdir().unwrap();
    initialize(directory.path()).await;
    fs::write(directory.path().join("README.md"), "# First\n").unwrap();
    let project = context(directory.path());

    let mut snapshot = load_snapshot(&project).await.unwrap();
    assert!(snapshot.is_repository);
    assert_eq!(snapshot.current_branch.as_deref(), Some("main"));
    let change = snapshot
        .changes
        .iter()
        .find(|change| change.path == "README.md")
        .unwrap();
    assert_eq!(change.kind, ProjectGitChangeKind::Untracked);
    assert!(change.has_working_tree_changes);
    let untracked_diff = load_git_diff(&project, "README.md".into(), false)
        .await
        .unwrap();
    assert!(untracked_diff.content.contains("+# First"));
    assert!(untracked_diff.content.contains("+++ b/README.md"));
    assert!(!untracked_diff
        .content
        .contains(directory.path().to_string_lossy().as_ref()));

    index::update_paths(&project, &["README.md".into()], false)
        .await
        .unwrap();
    mutate(directory.path(), &["commit", "-m", "docs: add readme"]).await;

    snapshot = load_snapshot(&project).await.unwrap();
    assert!(snapshot.changes.is_empty());
    assert_eq!(snapshot.commits[0].subject, "docs: add readme");
    fs::write(
        directory.path().join("README.md"),
        "# First\n\nSecond line\n",
    )
    .unwrap();
    let current = required_snapshot(&project).await.unwrap();
    assert!(current.snapshot.changes[0].has_working_tree_changes);
    let output = run_git(
        &[
            "diff".into(),
            "--no-ext-diff".into(),
            "--no-color".into(),
            "--".into(),
            "README.md".into(),
        ],
        &current.repository.root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_DIFF_BYTES,
        "diff failed",
    )
    .await
    .unwrap();
    assert!(output_text(output.stdout).unwrap().contains("+Second line"));
}

#[tokio::test]
async fn task_read_tools_cover_staged_unstaged_untracked_and_redact_remote() {
    let directory = tempfile::tempdir().unwrap();
    initialize(directory.path()).await;
    fs::write(directory.path().join("tracked.txt"), "staged\n").unwrap();
    mutate(directory.path(), &["add", "--", "tracked.txt"]).await;
    fs::write(directory.path().join("tracked.txt"), "staged\nworking\n").unwrap();
    fs::write(directory.path().join("untracked.txt"), "untracked\n").unwrap();
    mutate(
        directory.path(),
        &[
            "remote",
            "add",
            "origin",
            "https://user:password@example.com/team/repo.git?token=secret#fragment",
        ],
    )
    .await;

    let snapshot = read_only_snapshot_for_task(directory.path()).await.unwrap();
    assert!(snapshot["head_commit"].is_null());
    assert_eq!(snapshot["recent_commits"], serde_json::json!([]));
    assert_eq!(snapshot["changes"][0]["has_staged_changes"], true);
    assert_eq!(snapshot["changes"][0]["has_working_tree_changes"], true);
    assert!(snapshot["changes"][0].get("hasStagedChanges").is_none());
    assert_eq!(snapshot["remotes"][0]["url_is_redacted"], true);
    let encoded = snapshot.to_string();
    assert!(encoded.contains("tracked.txt"));
    assert!(encoded.contains("untracked.txt"));
    assert!(encoded.contains("https://example.com/team/repo.git"));
    assert!(!encoded.contains("password"));
    assert!(!encoded.contains("token=secret"));
    assert!(!encoded.contains(directory.path().to_string_lossy().as_ref()));

    for (path, staged, expected) in [
        ("tracked.txt", true, "+staged"),
        ("tracked.txt", false, "+working"),
        ("untracked.txt", false, "+untracked"),
    ] {
        let diff = read_only_diff_for_task(directory.path(), path.into(), staged)
            .await
            .unwrap();
        assert!(diff["content"].as_str().unwrap().contains(expected));
        assert_eq!(diff["truncated"], false);
        assert!(!diff
            .to_string()
            .contains(directory.path().to_string_lossy().as_ref()));
    }
    assert!(
        read_only_diff_for_task(directory.path(), "../secret".into(), false)
            .await
            .is_err()
    );
}

#[tokio::test]
async fn creates_switches_merges_and_manages_remotes() {
    let directory = tempfile::tempdir().unwrap();
    initialize(directory.path()).await;
    fs::write(directory.path().join("value.txt"), "main\n").unwrap();
    mutate(directory.path(), &["add", "--", "value.txt"]).await;
    mutate(directory.path(), &["commit", "-m", "initial"]).await;
    mutate(directory.path(), &["switch", "-c", "feature/git-workbench"]).await;
    fs::write(directory.path().join("value.txt"), "feature\n").unwrap();
    mutate(directory.path(), &["add", "--", "value.txt"]).await;
    mutate(directory.path(), &["commit", "-m", "feature change"]).await;
    mutate(directory.path(), &["switch", "main"]).await;
    mutate(
        directory.path(),
        &["merge", "--no-edit", "feature/git-workbench"],
    )
    .await;
    mutate(
        directory.path(),
        &[
            "remote",
            "add",
            "origin",
            "https://token:secret@example.com/team/project.git?access=secret#fragment",
        ],
    )
    .await;

    let snapshot = load_snapshot(&context(directory.path())).await.unwrap();
    assert_eq!(snapshot.current_branch.as_deref(), Some("main"));
    assert_eq!(snapshot.commits[0].subject, "feature change");
    assert_eq!(
        snapshot.remotes[0].url,
        "https://example.com/team/project.git"
    );
    assert!(snapshot.remotes[0].url_is_redacted);
    assert!(!serde_json::to_string(&snapshot).unwrap().contains("secret"));
    let serialized = serde_json::to_string(&snapshot).unwrap();
    assert!(!serialized.contains(directory.path().to_string_lossy().as_ref()));
    assert!(!serialized.contains("repositoryRoot"));
    assert!(!serialized.contains("absolutePath"));
}

#[tokio::test]
async fn rejects_paths_not_present_in_the_fresh_snapshot() {
    let directory = tempfile::tempdir().unwrap();
    initialize(directory.path()).await;
    fs::write(directory.path().join("present.txt"), "value").unwrap();
    let snapshot = load_snapshot(&context(directory.path())).await.unwrap();
    for path in ["../outside", "/absolute", "missing.txt", "dir\\file"] {
        assert!(index::validate_requested_paths(&[path.into()], &snapshot.changes, false).is_err());
    }
}

#[tokio::test]
async fn rejects_a_repository_above_the_workspace_boundary() {
    let directory = tempfile::tempdir().unwrap();
    initialize(directory.path()).await;
    let workspace = directory.path().join("workspace");
    fs::create_dir(&workspace).unwrap();
    let workspace = fs::canonicalize(workspace).unwrap();
    let project = GitProjectContext {
        project_id: "project-1".into(),
        project_root: workspace.clone(),
        workspace_root: workspace,
    };
    assert_eq!(
        repository_context(&project).await.unwrap_err(),
        repository_outside_workspace()
    );
    let snapshot = load_snapshot(&project).await.unwrap();
    assert!(!snapshot.is_repository);
    assert!(snapshot.changes.is_empty() && snapshot.commits.is_empty());
    assert!(!project.project_root.join(".git").exists());
    assert_eq!(
        required_repository(&project).await.unwrap_err(),
        repository_outside_workspace()
    );
    // An explicit local initialization creates an independent repository inside the boundary.
    initialize(&project.project_root).await;
    assert!(load_snapshot(&project).await.unwrap().is_repository);
    assert_eq!(
        repository_context(&project).await.unwrap().unwrap().root,
        project.project_root
    );
}

#[tokio::test]
async fn loads_an_ancestor_repository_only_when_it_is_inside_the_authorized_workspace() {
    let directory = tempfile::tempdir().unwrap();
    initialize(directory.path()).await;
    let nested = directory.path().join("nested-project");
    fs::create_dir(&nested).unwrap();
    let project = GitProjectContext {
        project_id: "nested".into(),
        project_root: fs::canonicalize(nested).unwrap(),
        workspace_root: fs::canonicalize(directory.path()).unwrap(),
    };
    assert!(load_snapshot(&project).await.unwrap().is_repository);
    assert_eq!(
        repository_context(&project).await.unwrap().unwrap().root,
        project.workspace_root
    );
}

#[tokio::test]
async fn rejects_a_worktree_redirect_to_an_unrelated_repository_outside_the_workspace() {
    let directory = tempfile::tempdir().unwrap();
    let outside = directory.path().join("outside");
    let workspace = directory.path().join("workspace");
    fs::create_dir(&outside).unwrap();
    fs::create_dir(&workspace).unwrap();
    initialize(&outside).await;
    let outside_text = outside.to_string_lossy().replace('\\', "/");
    mutate(&outside, &["config", "core.worktree", &outside_text]).await;
    fs::write(
        workspace.join(".git"),
        format!("gitdir: {outside_text}/.git\n"),
    )
    .unwrap();
    let project = context(&workspace);
    assert_eq!(
        load_snapshot(&project).await.unwrap_err(),
        repository_outside_workspace()
    );
    assert_eq!(
        repository_context(&project).await.unwrap_err(),
        repository_outside_workspace()
    );
}

#[tokio::test]
async fn rejects_oversized_output_after_draining_the_process() {
    let directory = tempfile::tempdir().unwrap();
    initialize(directory.path()).await;
    fs::write(directory.path().join("large.txt"), vec![b'x'; 512 * 1_024]).unwrap();
    let result = run_git(
        &[
            "diff".into(),
            "--no-index".into(),
            "--no-color".into(),
            "--".into(),
            null_device_path().into(),
            directory
                .path()
                .join("large.txt")
                .to_string_lossy()
                .into_owned(),
        ],
        directory.path(),
        &[0, 1],
        DEFAULT_GIT_TIMEOUT,
        64 * 1_024,
        "diff failed",
    )
    .await;
    assert_eq!(result.err().as_deref(), Some("Git 输出超过安全上限。"));
}

#[cfg(unix)]
#[tokio::test]
async fn timeout_terminates_the_git_process_group() {
    let directory = tempfile::tempdir().unwrap();
    let started = Instant::now();
    let result = run_git(
        &[
            "-c".into(),
            "alias.chatos-wait=!sleep 60".into(),
            "chatos-wait".into(),
        ],
        directory.path(),
        &[0],
        Duration::from_millis(50),
        MAXIMUM_GIT_OUTPUT_BYTES,
        "wait failed",
    )
    .await;
    assert_eq!(
        result.err().as_deref(),
        Some("Git 操作超时，相关进程已终止。")
    );
    assert!(started.elapsed() < Duration::from_secs(3));
}

#[test]
fn redacts_remote_credentials_query_and_fragment() {
    assert_eq!(
        sanitize_remote_url("https://user:password@example.com/team/repo.git?token=x#part"),
        ("https://example.com/team/repo.git".into(), true)
    );
    assert_eq!(
        sanitize_remote_url("user:password@example.com:team/repo.git"),
        ("user@example.com:team/repo.git".into(), true)
    );
    assert_eq!(
        sanitize_remote_url("git@example.com:team/repo.git"),
        ("git@example.com:team/repo.git".into(), false)
    );
    assert_eq!(
        sanitize_remote_url("ssh://user:password@example.com/team/repo.git?token=x"),
        ("ssh://example.com/team/repo.git".into(), true)
    );
    assert_eq!(
        sanitize_remote_url("file:///Users/person/secret/repo.git"),
        ("[本地远端地址已隐藏]".into(), true)
    );
    assert_eq!(
        sanitize_remote_url("/Users/person/secret/repo.git"),
        ("[本地远端地址已隐藏]".into(), true)
    );
}

#[tokio::test]
async fn committed_without_refresh_is_explicit_and_does_not_expose_paths() {
    let directory = tempfile::tempdir().unwrap();
    let invalid = GitProjectContext {
        project_id: "project-1".into(),
        project_root: directory.path().join("missing"),
        workspace_root: directory.path().to_owned(),
    };
    let result = refresh_after_mutation(&invalid).await.unwrap();
    assert!(result.snapshot.is_none());
    assert!(result.committed_without_refresh);
    let serialized = serde_json::to_string(&result).unwrap();
    assert!(!serialized.contains(directory.path().to_string_lossy().as_ref()));
    assert!(!serialized.contains("repositoryRoot"));
    assert!(!serialized.contains("absolutePath"));
}

#[tokio::test]
async fn bracketed_paths_do_not_stage_diff_or_unstage_their_neighbors() {
    let directory = tempfile::tempdir().unwrap();
    initialize(directory.path()).await;
    let project = context(directory.path());
    let selected = "test[12].txt";
    let other = "test1.txt";
    fs::write(directory.path().join(selected), "selected\n").unwrap();
    fs::write(directory.path().join(other), "unrelated\n").unwrap();
    index::update_paths(&project, &[selected.into()], false)
        .await
        .unwrap();
    let staged = || async {
        load_snapshot(&project)
            .await
            .unwrap()
            .changes
            .into_iter()
            .filter(|change| change.has_staged_changes)
            .map(|change| change.path)
            .collect::<Vec<_>>()
    };
    assert_eq!(staged().await, [selected]);
    index::update_paths(&project, &[other.into()], false)
        .await
        .unwrap();
    let diff = load_git_diff(&project, selected.into(), true)
        .await
        .unwrap();
    assert!(diff.content.contains("+selected"));
    assert!(!diff.content.contains("+unrelated"));
    index::update_paths(&project, &[selected.into()], true)
        .await
        .unwrap();
    assert_eq!(staged().await, [other]);
}

#[tokio::test]
async fn renamed_files_include_the_deletion_in_diff_and_unstage() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    initialize(root).await;
    let project = context(root);
    mutate(root, &["config", "status.renames", "true"]).await;
    mutate(root, &["config", "diff.renames", "true"]).await;
    fs::write(root.join("old.txt"), "content\n").unwrap();
    mutate(root, &["add", "old.txt"]).await;
    mutate(root, &["commit", "-m", &format!("{}中", "a".repeat(511))]).await;
    mutate(root, &["mv", "old.txt", "new.txt"]).await;
    let diff = load_git_diff(&project, "new.txt".into(), true)
        .await
        .unwrap();
    assert!(diff.content.contains("rename from old.txt"));
    let snapshot = read_only_snapshot_for_task(root).await.unwrap();
    let recent = &snapshot["recent_commits"][0];
    assert!(snapshot["head_commit"].is_string());
    assert_eq!(recent["id"], snapshot["head_commit"]);
    assert_eq!(recent["subject"], "a".repeat(511));
    assert_eq!(recent["subject_truncated"], true);
    assert_eq!(snapshot["changes"][0]["original_path"], "old.txt");
    assert_eq!(snapshot["branches"][0]["is_current"], true);
    index::update_paths(&project, &["new.txt".into()], true)
        .await
        .unwrap();
    let after = load_snapshot(&project).await.unwrap();
    assert!(after
        .changes
        .iter()
        .all(|change| !change.has_staged_changes));
    assert!(after
        .changes
        .iter()
        .any(|c| c.path == "old.txt" && c.kind == ProjectGitChangeKind::Deleted));
    assert!(after
        .changes
        .iter()
        .any(|c| c.path == "new.txt" && c.kind == ProjectGitChangeKind::Untracked));
}

#[tokio::test]
async fn staged_deletion_and_untracked_replacement_have_separate_diffs() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    initialize(root).await;
    fs::write(root.join("same.txt"), "before\n").unwrap();
    mutate(root, &["add", "same.txt"]).await;
    mutate(root, &["commit", "-m", "initial"]).await;
    mutate(root, &["rm", "--cached", "same.txt"]).await;
    fs::write(root.join("same.txt"), "after\n").unwrap();
    for (staged, expected) in [(true, "-before"), (false, "+after")] {
        let diff = read_only_diff_for_task(root, "same.txt".into(), staged)
            .await
            .unwrap();
        assert!(diff["content"].as_str().unwrap().contains(expected));
    }
    index::update_paths(&context(root), &["same.txt".into()], false)
        .await
        .unwrap();
    let changes = load_snapshot(&context(root)).await.unwrap().changes;
    assert_eq!(changes.len(), 1);
    assert_eq!(changes[0].kind, ProjectGitChangeKind::Modified);
}
