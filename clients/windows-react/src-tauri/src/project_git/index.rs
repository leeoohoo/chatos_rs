use super::{
    invalid_change,
    parser::normalized_relative_path,
    process::run_git,
    query::{load_changes, load_head, required_repository},
    GitProjectContext, ProjectGitChange, DEFAULT_GIT_TIMEOUT, MAXIMUM_GIT_OUTPUT_BYTES,
    MAXIMUM_PATHS_PER_MUTATION,
};
use std::collections::{HashMap, HashSet};

impl ProjectGitChange {
    pub(super) fn has_changes(&self, staged: bool) -> bool {
        if staged {
            self.has_staged_changes
        } else {
            self.has_working_tree_changes
        }
    }

    pub(super) fn rename_source(&self, staged: bool) -> Option<&str> {
        let status = if staged {
            &self.index_status
        } else {
            &self.work_tree_status
        };
        if status == "R" {
            self.original_path.as_deref()
        } else {
            None
        }
    }
}

pub(super) async fn update_paths(
    context: &GitProjectContext,
    requested: &[String],
    unstage: bool,
) -> Result<(), String> {
    if requested.is_empty() {
        return Ok(());
    }
    let repository = required_repository(context).await?;
    let changes = load_changes(&repository).await?;
    let paths = validate_requested_paths(requested, &changes, unstage)?;
    // Git still interprets wildcards after "--". Paths from status are literal file names.
    let mut args = vec!["--literal-pathspecs".to_owned()];
    let failure = if !unstage {
        args.push("add".into());
        "无法暂存所选变更。"
    } else {
        if load_head(&repository).await?.is_some() {
            args.extend(["restore".into(), "--staged".into()]);
        } else {
            args.extend(["rm".into(), "--cached".into()]);
        }
        "无法取消暂存所选变更。"
    };
    args.push("--".into());
    args.extend(paths);
    run_git(
        &args,
        &repository.root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        failure,
    )
    .await?;
    Ok(())
}

pub(super) fn validate_requested_paths(
    requested: &[String],
    changes: &[ProjectGitChange],
    staged: bool,
) -> Result<Vec<String>, String> {
    if requested.len() > MAXIMUM_PATHS_PER_MUTATION {
        return Err(invalid_change());
    }
    let eligible: HashMap<_, _> = changes
        .iter()
        .filter(|change| change.has_changes(staged))
        .map(|change| (change.path.as_str(), change))
        .collect();
    let mut seen = HashSet::new();
    let mut result = Vec::with_capacity(requested.len());
    for value in requested {
        let path = normalized_relative_path(value)?;
        if !seen.insert(value) {
            return Err(invalid_change());
        }
        let change = eligible.get(path.as_str()).ok_or_else(invalid_change)?;
        result.push(path);
        // Unstaging just the destination would leave the original deletion staged.
        if let Some(source) = change.rename_source(staged) {
            result.push(normalized_relative_path(source)?);
        }
    }
    Ok(result)
}
