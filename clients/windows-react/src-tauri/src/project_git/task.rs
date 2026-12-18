use super::{
    project_unavailable,
    query::{load_git_diff, load_snapshot},
    GitProjectContext, ProjectGitSnapshot,
};
use serde_json::{json, Value};
use std::path::Path;

fn task_context(project_root: &Path) -> Result<GitProjectContext, String> {
    let root = std::fs::canonicalize(project_root).map_err(|_| project_unavailable())?;
    Ok(GitProjectContext {
        project_id: "task-bound-project".into(),
        project_root: root.clone(),
        workspace_root: root,
    })
}

fn bounded_utf8(value: &str, maximum: usize) -> (&str, bool) {
    let mut end = maximum.min(value.len());
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    (&value[..end], end < value.len())
}

/// Fixed read-only adapter used by CodeMaintainerRead. It is rooted at the Task's resolved
/// execution directory and never accepts Git arguments or refs from the model.
pub(crate) async fn read_only_snapshot_for_task(project_root: &Path) -> Result<Value, String> {
    let context = task_context(project_root)?;
    let snapshot = load_snapshot(&context).await?;
    Ok(snapshot_payload(&snapshot))
}

// Task tools share the macOS snake_case schema. Keep the UI's camelCase DTOs private to IPC.
fn snapshot_payload(snapshot: &ProjectGitSnapshot) -> Value {
    const MAXIMUM_RECENT_COMMITS: usize = 40;
    const MAXIMUM_MODEL_CHANGES: usize = 250;
    const MAXIMUM_MODEL_BRANCHES: usize = 100;
    const MAXIMUM_MODEL_REMOTES: usize = 100;
    let truncated = snapshot.changes.len() > MAXIMUM_MODEL_CHANGES
        || snapshot.branches.len() > MAXIMUM_MODEL_BRANCHES
        || snapshot.remotes.len() > MAXIMUM_MODEL_REMOTES
        || snapshot.commits.len() > MAXIMUM_RECENT_COMMITS;
    json!({
        "is_repository": snapshot.is_repository,
        "current_branch": snapshot.current_branch,
        "detached_commit": snapshot.detached_commit,
        "upstream": snapshot.upstream,
        "ahead_count": snapshot.ahead_count,
        "behind_count": snapshot.behind_count,
        "has_head": snapshot.has_head,
        "head_commit": snapshot.head_commit,
        "recent_commits": snapshot.commits.iter().take(MAXIMUM_RECENT_COMMITS).map(|commit| {
            let (subject,truncated) = bounded_utf8(&commit.subject,512);
            json!({"id":commit.id,"subject":subject,"subject_truncated":truncated})
        }).collect::<Vec<_>>(),
        "changes": snapshot.changes.iter().take(MAXIMUM_MODEL_CHANGES).map(|change| json!({
            "path":change.path, "original_path":change.original_path,
            "index_status":change.index_status, "work_tree_status":change.work_tree_status,
            "kind":change.kind, "has_staged_changes":change.has_staged_changes,
            "has_working_tree_changes":change.has_working_tree_changes
        })).collect::<Vec<_>>(),
        "branches": snapshot.branches.iter().take(MAXIMUM_MODEL_BRANCHES).map(|branch| json!({
            "name":branch.name, "is_current":branch.is_current, "upstream":branch.upstream
        })).collect::<Vec<_>>(),
        "remotes": snapshot.remotes.iter().take(MAXIMUM_MODEL_REMOTES).map(|remote| json!({
            "name":remote.name, "url":remote.url, "url_is_redacted":remote.url_is_redacted
        })).collect::<Vec<_>>(),
        "truncated": truncated,
    })
}

pub(crate) async fn read_only_diff_for_task(
    project_root: &Path,
    path: String,
    staged: bool,
) -> Result<Value, String> {
    const MAXIMUM_MODEL_DIFF_BYTES: usize = 256 * 1_024;
    let context = task_context(project_root)?;
    let diff = load_git_diff(&context, path, staged).await?;
    let content_bytes = diff.content.len();
    let (content, truncated) = bounded_utf8(&diff.content, MAXIMUM_MODEL_DIFF_BYTES);
    Ok(json!({
        "path": diff.path,
        "staged": diff.is_staged,
        "content": content,
        "truncated": truncated,
        "content_bytes": content_bytes,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::project_git::ProjectGitCommit;

    #[test]
    fn model_snapshot_limits_recent_commits_without_exposing_ui_metadata() {
        let mut snapshot = ProjectGitSnapshot::unavailable("private-project");
        snapshot.is_repository = true;
        snapshot.has_head = true;
        snapshot.head_commit = Some(format!("{:040x}", 99));
        snapshot.commits = (0..41)
            .map(|index| ProjectGitCommit {
                id: format!("{index:040x}"),
                short_id: format!("{index:07x}"),
                parent_ids: vec![],
                author: "private-author".into(),
                authored_at: None,
                decorations: vec![],
                subject: format!("revision {index}"),
            })
            .collect();
        let payload = snapshot_payload(&snapshot);
        assert_eq!(payload["truncated"], true);
        assert_eq!(payload["recent_commits"].as_array().unwrap().len(), 40);
        assert_eq!(payload["recent_commits"][39]["subject"], "revision 39");
        assert_eq!(payload["head_commit"], format!("{:040x}", 99));
        assert!(!payload.to_string().contains("private-"));
        let ui = serde_json::to_value(&snapshot).unwrap();
        assert!(ui.get("headCommit").is_none());
        assert_eq!(ui["commits"].as_array().unwrap().len(), 41);
    }
}
