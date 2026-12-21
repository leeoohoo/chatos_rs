use super::{
    invalid_change, invalid_git_output, null_device_path, parser::*, process::run_git,
    repository_outside_workspace, GitProjectContext, GitRepositoryContext, ProjectGitChange,
    ProjectGitChangeKind, ProjectGitDiff, ProjectGitRemote, ProjectGitSnapshot, RepositorySnapshot,
    DEFAULT_GIT_TIMEOUT, MAXIMUM_BRANCH_BYTES, MAXIMUM_DIFF_BYTES, MAXIMUM_GIT_OUTPUT_BYTES,
    MAXIMUM_METADATA_FIELD_BYTES, MAXIMUM_REMOTE_NAME_BYTES, MAXIMUM_REMOTE_URL_BYTES,
};
use std::path::PathBuf;

pub(super) async fn load_git_diff(
    context: &GitProjectContext,
    path: String,
    staged: bool,
) -> Result<ProjectGitDiff, String> {
    let path = normalized_relative_path(&path)?;
    // Match the requested side as well as the path. A staged deletion
    // and an untracked replacement can appear as separate status records.
    let repository = required_repository(context).await?;
    let changes = load_changes(&repository).await?;
    let change = changes
        .iter()
        .find(|change| change.path == path && change.has_changes(staged))
        .ok_or_else(invalid_change)?;
    let arguments = if change.kind == ProjectGitChangeKind::Untracked && !staged {
        vec![
            "diff".to_owned(),
            "--no-index".to_owned(),
            "--no-color".to_owned(),
            "--no-ext-diff".to_owned(),
            "--no-textconv".to_owned(),
            "--".to_owned(),
            null_device_path().to_owned(),
            path.clone(),
        ]
    } else {
        let mut arguments = vec![
            "--literal-pathspecs".to_owned(),
            "diff".to_owned(),
            "--no-ext-diff".to_owned(),
            "--no-textconv".to_owned(),
            "--no-color".to_owned(),
        ];
        if staged {
            arguments.push("--cached".to_owned());
        }
        arguments.extend(["--".to_owned(), path.clone()]);
        if let Some(original) = change.rename_source(staged) {
            arguments.push(original.to_owned());
        }
        arguments
    };
    let output = run_git(
        &arguments,
        &repository.root,
        &[0, 1],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_DIFF_BYTES,
        "无法读取 Git 差异。",
    )
    .await?;
    Ok(ProjectGitDiff {
        project_id: context.project_id.clone(),
        path,
        is_staged: staged,
        content: output_text(output.stdout)?,
    })
}

pub(super) async fn load_snapshot(
    context: &GitProjectContext,
) -> Result<ProjectGitSnapshot, String> {
    let Some(root) = discovered_repository_root(context).await? else {
        return Ok(ProjectGitSnapshot::unavailable(&context.project_id));
    };
    // A project may live below another repository without owning one itself.
    // Do not read that ancestor's status, history or index outside its workspace.
    if !root.starts_with(&context.workspace_root) && context.workspace_root.starts_with(&root) {
        return Ok(ProjectGitSnapshot::unavailable(&context.project_id));
    }
    let repository = authorize_repository_root(context, root)?;
    load_repository_snapshot(context, &repository).await
}

pub(super) async fn required_repository(
    context: &GitProjectContext,
) -> Result<GitRepositoryContext, String> {
    repository_context(context)
        .await?
        .ok_or_else(|| "该项目还不是 Git 仓库。".to_owned())
}

pub(super) async fn required_snapshot(
    context: &GitProjectContext,
) -> Result<RepositorySnapshot, String> {
    let repository = required_repository(context).await?;
    let snapshot = load_repository_snapshot(context, &repository).await?;
    Ok(RepositorySnapshot {
        repository,
        snapshot,
    })
}

pub(super) async fn repository_context(
    context: &GitProjectContext,
) -> Result<Option<GitRepositoryContext>, String> {
    discovered_repository_root(context)
        .await?
        .map(|root| authorize_repository_root(context, root))
        .transpose()
}

async fn discovered_repository_root(
    context: &GitProjectContext,
) -> Result<Option<PathBuf>, String> {
    let output = run_git(
        &["rev-parse".into(), "--show-toplevel".into()],
        &context.project_root,
        &[0, 128],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法确认 Git 仓库边界。",
    )
    .await?;
    if output.exit_code != 0 {
        return Ok(None);
    }
    let value = output_text(output.stdout)?;
    let value = value.trim_end_matches(['\r', '\n']);
    if value.is_empty() || value.chars().any(char::is_control) {
        return Err(repository_outside_workspace());
    }
    let path = PathBuf::from(value);
    if !path.is_absolute() {
        return Err(repository_outside_workspace());
    }
    let canonical = std::fs::canonicalize(path).map_err(|_| repository_outside_workspace())?;
    if !canonical
        .metadata()
        .map(|metadata| metadata.is_dir())
        .unwrap_or(false)
    {
        return Err(repository_outside_workspace());
    }
    Ok(Some(canonical))
}

fn authorize_repository_root(
    context: &GitProjectContext,
    root: PathBuf,
) -> Result<GitRepositoryContext, String> {
    if !root.starts_with(&context.workspace_root) {
        return Err(repository_outside_workspace());
    }
    Ok(GitRepositoryContext { root })
}

async fn load_repository_snapshot(
    context: &GitProjectContext,
    repository: &GitRepositoryContext,
) -> Result<ProjectGitSnapshot, String> {
    let head_commit = load_head(repository).await?;
    let has_head = head_commit.is_some();
    let branch = run_git(
        &[
            "symbolic-ref".into(),
            "--quiet".into(),
            "--short".into(),
            "HEAD".into(),
        ],
        &repository.root,
        &[0, 1],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法读取当前 Git 分支。",
    )
    .await?;
    let current_branch = if branch.exit_code == 0 {
        optional_safe_line(branch.stdout, MAXIMUM_BRANCH_BYTES)?
    } else {
        None
    };
    let detached_commit = if current_branch.is_none() && has_head {
        optional_safe_line(
            run_git(
                &["rev-parse".into(), "--short".into(), "HEAD".into()],
                &repository.root,
                &[0],
                DEFAULT_GIT_TIMEOUT,
                MAXIMUM_GIT_OUTPUT_BYTES,
                "无法读取 Git HEAD。",
            )
            .await?
            .stdout,
            128,
        )?
    } else {
        None
    };

    let changes = load_changes(repository).await?;
    let branches = parse_branches(
        run_git(
            &[
                "for-each-ref".into(),
                "--sort=-committerdate".into(),
                "--format=%(refname:short)%00%(HEAD)%00%(upstream:short)".into(),
                "refs/heads".into(),
            ],
            &repository.root,
            &[0],
            DEFAULT_GIT_TIMEOUT,
            MAXIMUM_GIT_OUTPUT_BYTES,
            "无法读取 Git 分支列表。",
        )
        .await?
        .stdout,
    )?;
    let remotes = load_remotes(repository).await?;

    let mut upstream = None;
    let mut ahead_count = 0;
    let mut behind_count = 0;
    if current_branch.is_some() {
        let result = run_git(
            &[
                "rev-parse".into(),
                "--abbrev-ref".into(),
                "--symbolic-full-name".into(),
                "@{upstream}".into(),
            ],
            &repository.root,
            &[0, 128],
            DEFAULT_GIT_TIMEOUT,
            MAXIMUM_GIT_OUTPUT_BYTES,
            "无法读取 Git upstream。",
        )
        .await?;
        if result.exit_code == 0 {
            upstream = optional_safe_line(result.stdout, MAXIMUM_METADATA_FIELD_BYTES)?;
        }
        if upstream.is_some() {
            let counts = output_text(
                run_git(
                    &[
                        "rev-list".into(),
                        "--left-right".into(),
                        "--count".into(),
                        "HEAD...@{upstream}".into(),
                    ],
                    &repository.root,
                    &[0],
                    DEFAULT_GIT_TIMEOUT,
                    MAXIMUM_GIT_OUTPUT_BYTES,
                    "无法读取 Git ahead/behind 状态。",
                )
                .await?
                .stdout,
            )?;
            let values = counts
                .split_whitespace()
                .map(str::parse::<u64>)
                .collect::<Result<Vec<_>, _>>()
                .map_err(|_| invalid_git_output())?;
            if values.len() != 2 {
                return Err(invalid_git_output());
            }
            ahead_count = values[0];
            behind_count = values[1];
        }
    }

    let commits = if has_head {
        parse_commits(
            run_git(
                &[
                    "log".into(),
                    "--all".into(),
                    "-n".into(),
                    "80".into(),
                    "--date=iso-strict".into(),
                    "-z".into(),
                    "--pretty=format:%H%x00%h%x00%P%x00%an%x00%aI%x00%D%x00%s".into(),
                ],
                &repository.root,
                &[0],
                DEFAULT_GIT_TIMEOUT,
                MAXIMUM_GIT_OUTPUT_BYTES,
                "无法读取 Git 提交历史。",
            )
            .await?
            .stdout,
        )?
    } else {
        Vec::new()
    };

    Ok(ProjectGitSnapshot {
        project_id: context.project_id.clone(),
        is_repository: true,
        current_branch,
        detached_commit,
        upstream,
        ahead_count,
        behind_count,
        has_head,
        head_commit,
        changes,
        branches,
        commits,
        remotes,
    })
}

async fn load_remotes(repository: &GitRepositoryContext) -> Result<Vec<ProjectGitRemote>, String> {
    let names = output_text(
        run_git(
            &["remote".into()],
            &repository.root,
            &[0],
            DEFAULT_GIT_TIMEOUT,
            MAXIMUM_GIT_OUTPUT_BYTES,
            "无法读取 Git 远端列表。",
        )
        .await?
        .stdout,
    )?;
    let mut remotes = Vec::new();
    for name in names.lines() {
        validate_safe_field(name, MAXIMUM_REMOTE_NAME_BYTES)?;
        if name.is_empty() {
            continue;
        }
        let output = run_git(
            &["remote".into(), "get-url".into(), name.to_owned()],
            &repository.root,
            &[0, 2, 128],
            DEFAULT_GIT_TIMEOUT,
            MAXIMUM_GIT_OUTPUT_BYTES,
            "无法读取 Git 远端地址。",
        )
        .await?;
        let url = if output.exit_code == 0 {
            optional_safe_line(output.stdout, MAXIMUM_REMOTE_URL_BYTES)?.unwrap_or_default()
        } else {
            String::new()
        };
        let (url, url_is_redacted) = sanitize_remote_url(&url);
        remotes.push(ProjectGitRemote {
            name: name.to_owned(),
            url,
            url_is_redacted,
        });
    }
    Ok(remotes)
}

pub(super) async fn load_changes(
    repository: &GitRepositoryContext,
) -> Result<Vec<ProjectGitChange>, String> {
    parse_changes(
        run_git(
            &[
                "status".into(),
                "--porcelain=v1".into(),
                "-z".into(),
                "--untracked-files=all".into(),
            ],
            &repository.root,
            &[0],
            DEFAULT_GIT_TIMEOUT,
            MAXIMUM_GIT_OUTPUT_BYTES,
            "无法读取 Git 工作区状态。",
        )
        .await?
        .stdout,
    )
}

pub(super) async fn load_head(repository: &GitRepositoryContext) -> Result<Option<String>, String> {
    let head = run_git(
        &["rev-parse".into(), "--verify".into(), "HEAD".into()],
        &repository.root,
        &[0, 128],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法读取 Git HEAD。",
    )
    .await?;
    if head.exit_code != 0 {
        return Ok(None);
    }
    let id = optional_safe_line(head.stdout, 64)?.ok_or_else(invalid_git_output)?;
    if !matches!(id.len(), 40 | 64) || !valid_object_id(&id) {
        return Err(invalid_git_output());
    }
    Ok(Some(id))
}
