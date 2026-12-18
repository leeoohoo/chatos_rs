mod index;
mod parser;
mod process;
mod query;
mod task;
#[cfg(test)]
mod tests;

use crate::{
    host_lifecycle::validate_owner,
    machine_resource_governor::{
        MachineResourceGovernor, MachineResourceKind, MachineResourcePriority,
    },
    platform_execution_context::resolve_project_root,
};
use process::run_git;
use query::{load_snapshot, required_repository, required_snapshot};
use serde::Serialize;
use std::{path::PathBuf, time::Duration};
pub(crate) use task::{read_only_diff_for_task, read_only_snapshot_for_task};
use tauri::{AppHandle, Manager, State};

const DEFAULT_GIT_TIMEOUT: Duration = Duration::from_secs(120);
const NETWORK_GIT_TIMEOUT: Duration = Duration::from_secs(15 * 60);
const MAXIMUM_GIT_OUTPUT_BYTES: usize = 16 * 1_024 * 1_024;
const MAXIMUM_DIFF_BYTES: usize = 4 * 1_024 * 1_024;
const MAXIMUM_PATHS_PER_MUTATION: usize = 1_000;
pub(crate) const MAXIMUM_PORTABLE_PATH_BYTES: usize = 16 * 1_024;
const MAXIMUM_BRANCH_BYTES: usize = 1_024;
const MAXIMUM_REMOTE_NAME_BYTES: usize = 1_024;
const MAXIMUM_REMOTE_URL_BYTES: usize = 16 * 1_024;
const MAXIMUM_COMMIT_MESSAGE_BYTES: usize = 64 * 1_024;
const MAXIMUM_METADATA_FIELD_BYTES: usize = 64 * 1_024;

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectGitChange {
    path: String,
    original_path: Option<String>,
    index_status: String,
    work_tree_status: String,
    kind: ProjectGitChangeKind,
    has_staged_changes: bool,
    has_working_tree_changes: bool,
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
enum ProjectGitChangeKind {
    Modified,
    Added,
    Deleted,
    Renamed,
    Copied,
    Untracked,
    Conflicted,
    TypeChanged,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectGitBranch {
    name: String,
    is_current: bool,
    upstream: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectGitCommit {
    id: String,
    short_id: String,
    parent_ids: Vec<String>,
    author: String,
    authored_at: Option<String>,
    decorations: Vec<String>,
    subject: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectGitRemote {
    name: String,
    url: String,
    url_is_redacted: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectGitSnapshot {
    project_id: String,
    is_repository: bool,
    current_branch: Option<String>,
    detached_commit: Option<String>,
    upstream: Option<String>,
    ahead_count: u64,
    behind_count: u64,
    has_head: bool,
    #[serde(skip)]
    head_commit: Option<String>,
    changes: Vec<ProjectGitChange>,
    branches: Vec<ProjectGitBranch>,
    commits: Vec<ProjectGitCommit>,
    remotes: Vec<ProjectGitRemote>,
}

impl ProjectGitSnapshot {
    fn unavailable(project_id: &str) -> Self {
        Self {
            project_id: project_id.to_owned(),
            is_repository: false,
            current_branch: None,
            detached_commit: None,
            upstream: None,
            ahead_count: 0,
            behind_count: 0,
            has_head: false,
            head_commit: None,
            changes: Vec::new(),
            branches: Vec::new(),
            commits: Vec::new(),
            remotes: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectGitDiff {
    project_id: String,
    path: String,
    is_staged: bool,
    content: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectGitMutationResult {
    project_id: String,
    snapshot: Option<ProjectGitSnapshot>,
    committed_without_refresh: bool,
}

#[derive(Clone)]
struct GitProjectContext {
    project_id: String,
    project_root: PathBuf,
    workspace_root: PathBuf,
}

#[derive(Debug, Clone)]
struct GitRepositoryContext {
    root: PathBuf,
}

struct RepositorySnapshot {
    repository: GitRepositoryContext,
    snapshot: ProjectGitSnapshot,
}

#[tauri::command]
pub async fn load_project_git_snapshot(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
) -> Result<ProjectGitSnapshot, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    load_snapshot(&context).await
}

#[tauri::command]
pub async fn load_project_git_diff(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    path: String,
    staged: bool,
) -> Result<ProjectGitDiff, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    query::load_git_diff(&context, path, staged).await
}

#[tauri::command]
pub async fn initialize_project_git_repository(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    run_git(
        &["init".into(), "-b".into(), "main".into()],
        &context.project_root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法初始化 Git 仓库。",
    )
    .await?;
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn stage_project_git_paths(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    paths: Vec<String>,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    index::update_paths(&context, &paths, false).await?;
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn unstage_project_git_paths(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    paths: Vec<String>,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    index::update_paths(&context, &paths, true).await?;
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn commit_project_git(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    message: String,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let message = normalized_commit_message(message)?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    let repository = required_repository(&context).await?;
    run_git(
        &["commit".into(), "-m".into(), message],
        &repository.root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法提交暂存的 Git 变更。",
    )
    .await?;
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn switch_project_git_branch(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    branch: String,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    let repository = required_repository(&context).await?;
    let branch = validated_branch(&repository, branch).await?;
    run_git(
        &["switch".into(), branch],
        &repository.root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法切换 Git 分支。",
    )
    .await?;
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn create_project_git_branch(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    name: String,
    switch_to_branch: bool,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    let repository = required_repository(&context).await?;
    let name = validated_branch(&repository, name).await?;
    let arguments = if switch_to_branch {
        vec!["switch".into(), "-c".into(), name]
    } else {
        vec!["branch".into(), name]
    };
    run_git(
        &arguments,
        &repository.root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法创建 Git 分支。",
    )
    .await?;
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn merge_project_git_branch(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    branch: String,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    let repository = required_repository(&context).await?;
    let branch = validated_branch(&repository, branch).await?;
    run_git(
        &["merge".into(), "--no-edit".into(), branch],
        &repository.root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法合并 Git 分支。",
    )
    .await?;
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn save_project_git_remote(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    original_name: Option<String>,
    name: String,
    url: Option<String>,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    let current = required_snapshot(&context).await?;
    let name = validated_remote_name(&current.repository, name).await?;
    let url = url.map(normalized_remote_url).transpose()?;
    if let Some(original_name) = original_name {
        let original_name = validated_remote_name(&current.repository, original_name).await?;
        if !current
            .snapshot
            .remotes
            .iter()
            .any(|remote| remote.name == original_name)
        {
            return Err(invalid_remote());
        }
        if original_name != name {
            run_git(
                &[
                    "remote".into(),
                    "rename".into(),
                    original_name,
                    name.clone(),
                ],
                &current.repository.root,
                &[0],
                DEFAULT_GIT_TIMEOUT,
                MAXIMUM_GIT_OUTPUT_BYTES,
                "无法重命名 Git 远端。",
            )
            .await?;
        }
        if let Some(url) = url {
            run_git(
                &["remote".into(), "set-url".into(), name, url],
                &current.repository.root,
                &[0],
                DEFAULT_GIT_TIMEOUT,
                MAXIMUM_GIT_OUTPUT_BYTES,
                "无法更新 Git 远端地址。",
            )
            .await?;
        }
    } else {
        let url = url.ok_or_else(invalid_remote)?;
        run_git(
            &["remote".into(), "add".into(), name, url],
            &current.repository.root,
            &[0],
            DEFAULT_GIT_TIMEOUT,
            MAXIMUM_GIT_OUTPUT_BYTES,
            "无法添加 Git 远端。",
        )
        .await?;
    }
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn remove_project_git_remote(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    name: String,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    let current = required_snapshot(&context).await?;
    let name = validated_remote_name(&current.repository, name).await?;
    if !current
        .snapshot
        .remotes
        .iter()
        .any(|remote| remote.name == name)
    {
        return Err(invalid_remote());
    }
    run_git(
        &["remote".into(), "remove".into(), name],
        &current.repository.root,
        &[0],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法移除 Git 远端。",
    )
    .await?;
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn pull_project_git(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    let repository = required_repository(&context).await?;
    run_git(
        &["pull".into(), "--ff-only".into()],
        &repository.root,
        &[0],
        NETWORK_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法快进拉取 Git 远端变更。",
    )
    .await?;
    refresh_after_mutation(&context).await
}

#[tauri::command]
pub async fn push_project_git(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
) -> Result<ProjectGitMutationResult, String> {
    let _permit = acquire_git_permit(&resources).await?;
    let context = resolve_git_project(&app, owner_user_id, project_id).await?;
    let current = required_snapshot(&context).await?;
    let arguments = if current.snapshot.upstream.is_some() {
        vec!["push".to_owned()]
    } else {
        let branch = current
            .snapshot
            .current_branch
            .clone()
            .ok_or_else(|| "当前 Git HEAD 没有可发布的分支。".to_owned())?;
        let remote = current
            .snapshot
            .remotes
            .first()
            .ok_or_else(|| "项目尚未配置 Git 远端。".to_owned())?;
        vec![
            "push".to_owned(),
            "--set-upstream".to_owned(),
            remote.name.clone(),
            branch,
        ]
    };
    run_git(
        &arguments,
        &current.repository.root,
        &[0],
        NETWORK_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法推送 Git 变更。",
    )
    .await?;
    refresh_after_mutation(&context).await
}

async fn acquire_git_permit(
    resources: &MachineResourceGovernor,
) -> Result<crate::machine_resource_governor::MachineResourcePermit, String> {
    resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await
}

async fn resolve_git_project(
    app: &AppHandle,
    owner_user_id: String,
    project_id: String,
) -> Result<GitProjectContext, String> {
    validate_owner(&owner_user_id)?;
    let project_id = required_identifier("project_id", project_id)?;
    let app_data_directory = app
        .path()
        .app_data_dir()
        .map_err(|_| project_unavailable())?;
    let resolved_project_id = project_id.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let resolved = resolve_project_root(
            &app_data_directory.join("NativeConnector"),
            &owner_user_id,
            &resolved_project_id,
        )?;
        Ok(GitProjectContext {
            project_id: resolved_project_id,
            project_root: resolved.root,
            workspace_root: resolved.workspace_root,
        })
    })
    .await
    .map_err(|_| project_unavailable())?
}

async fn refresh_after_mutation(
    context: &GitProjectContext,
) -> Result<ProjectGitMutationResult, String> {
    let snapshot = load_snapshot(context).await.ok();
    Ok(ProjectGitMutationResult {
        project_id: context.project_id.clone(),
        committed_without_refresh: snapshot.is_none(),
        snapshot,
    })
}

async fn validated_branch(
    repository: &GitRepositoryContext,
    branch: String,
) -> Result<String, String> {
    if branch.is_empty()
        || branch.trim() != branch
        || branch.len() > MAXIMUM_BRANCH_BYTES
        || branch.chars().any(char::is_control)
    {
        return Err(invalid_branch());
    }
    let output = run_git(
        &["check-ref-format".into(), "--branch".into(), branch.clone()],
        &repository.root,
        &[0, 1, 128],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法验证 Git 分支名称。",
    )
    .await?;
    if output.exit_code != 0 {
        return Err(invalid_branch());
    }
    Ok(branch)
}

async fn validated_remote_name(
    repository: &GitRepositoryContext,
    name: String,
) -> Result<String, String> {
    if name.is_empty()
        || name.trim() != name
        || name.starts_with('-')
        || name.len() > MAXIMUM_REMOTE_NAME_BYTES
        || name.chars().any(char::is_control)
    {
        return Err(invalid_remote());
    }
    let output = run_git(
        &["check-ref-format".into(), format!("refs/remotes/{name}")],
        &repository.root,
        &[0, 1, 128],
        DEFAULT_GIT_TIMEOUT,
        MAXIMUM_GIT_OUTPUT_BYTES,
        "无法验证 Git 远端名称。",
    )
    .await?;
    if output.exit_code != 0 {
        return Err(invalid_remote());
    }
    Ok(name)
}

fn normalized_remote_url(url: String) -> Result<String, String> {
    let value = url.trim();
    if value.is_empty()
        || value != url
        || value.starts_with('-')
        || value.len() > MAXIMUM_REMOTE_URL_BYTES
        || value.chars().any(char::is_control)
    {
        Err(invalid_remote())
    } else {
        Ok(url)
    }
}

fn normalized_commit_message(message: String) -> Result<String, String> {
    let value = message.trim();
    if value.is_empty()
        || value.len() > MAXIMUM_COMMIT_MESSAGE_BYTES
        || value.chars().any(|character| {
            character.is_control() && character != '\n' && character != '\r' && character != '\t'
        })
    {
        Err("请输入有效的 Git 提交说明。".into())
    } else {
        Ok(value.to_owned())
    }
}

fn required_identifier(field: &str, value: String) -> Result<String, String> {
    if value.is_empty()
        || value.trim() != value
        || value.len() > 1_024
        || value.chars().any(char::is_control)
    {
        Err(format!("项目 Git 字段无效：{field}。"))
    } else {
        Ok(value)
    }
}

#[cfg(windows)]
fn null_device_path() -> &'static str {
    "NUL"
}

#[cfg(not(windows))]
fn null_device_path() -> &'static str {
    "/dev/null"
}

fn project_unavailable() -> String {
    "当前账号无法访问这个项目。".into()
}

fn repository_outside_workspace() -> String {
    "Git 仓库超出了项目所属 Workspace 的授权边界。".into()
}

fn invalid_change() -> String {
    "所选 Git 变更已经失效，请刷新后重试。".into()
}

fn invalid_branch() -> String {
    "Git 分支名称无效。".into()
}

fn invalid_remote() -> String {
    "Git 远端配置无效。".into()
}

fn invalid_git_output() -> String {
    "Git 返回了无法安全解析的数据。".into()
}
