mod mutation;
use mutation::*;
mod search;
use search::*;
#[cfg(test)]
mod tests;

use base64::{engine::general_purpose::STANDARD as BASE64, Engine};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io::Read,
    path::{Path, PathBuf},
    time::{Duration, Instant, UNIX_EPOCH},
};
use tauri::{AppHandle, Manager, State};
use unicode_normalization::{char::is_combining_mark, UnicodeNormalization};

use crate::{
    app_owned_export::replace_bytes_preserving_permissions,
    host_lifecycle::validate_owner,
    machine_resource_governor::{
        MachineResourceGovernor, MachineResourceKind, MachineResourcePriority,
    },
    platform_execution_context::resolve_project_root,
};

const MAXIMUM_DIRECTORY_ENTRIES: usize = 5_000;
const MAXIMUM_TEXT_PREVIEW_BYTES: u64 = 2 * 1_024 * 1_024;
const MAXIMUM_IMAGE_PREVIEW_BYTES: u64 = 25 * 1_024 * 1_024;
const MAXIMUM_SEARCH_FILE_BYTES: u64 = 2 * 1_024 * 1_024;
const MAXIMUM_SEARCH_VISITS: usize = 20_000;
const MAXIMUM_SEARCH_RESULTS: usize = 500;
const SEARCH_DURATION: Duration = Duration::from_secs(3);
const BINARY_SAMPLE_BYTES: usize = 8_000;
const MAXIMUM_LINE_PREVIEW_CHARACTERS: usize = 2_000;

const IGNORED_SEARCH_DIRECTORIES: &[&str] = &[
    ".git",
    ".build",
    ".cache",
    ".next",
    ".idea",
    ".vscode",
    "node_modules",
    "DerivedData",
    "Pods",
    "target",
    "dist",
    "build",
    "vendor",
];
const PREVIEWABLE_IMAGE_EXTENSIONS: &[&str] = &[
    "avif", "bmp", "gif", "heic", "heif", "ico", "jpeg", "jpg", "png", "svg", "tif", "tiff", "webp",
];

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectFileEntry {
    name: String,
    path: String,
    is_directory: bool,
    is_writable: bool,
    size: Option<u64>,
    modified_at_unix_ms: Option<i64>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectDirectoryListing {
    project_id: String,
    path: String,
    parent_path: Option<String>,
    is_writable: bool,
    entries: Vec<ProjectFileEntry>,
    is_truncated: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectFileContent {
    project_id: String,
    path: String,
    name: String,
    content_type: String,
    content_encoding: &'static str,
    is_binary: bool,
    is_image: bool,
    is_writable: bool,
    size: u64,
    modified_at_unix_ms: Option<i64>,
    revision: String,
    content: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectEntrySearchResult {
    project_id: String,
    query: String,
    matches: Vec<ProjectFileEntry>,
    visited_directories: usize,
    visited_entries: usize,
    is_truncated: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectContentMatch {
    path: String,
    line: usize,
    column: usize,
    text: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectContentSearchResult {
    project_id: String,
    query: String,
    matches: Vec<ProjectContentMatch>,
    scanned_files: usize,
    visited_entries: usize,
    is_truncated: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectEntryMutationResult {
    project_id: String,
    path: String,
    parent_path: String,
    listing: Option<ProjectDirectoryListing>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectFileWriteResult {
    project_id: String,
    path: String,
    file: Option<ProjectFileContent>,
}

#[tauri::command]
pub async fn load_project_directory(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    path: String,
    _force_refresh: bool,
) -> Result<ProjectDirectoryListing, String> {
    validate_owner(&owner_user_id)?;
    let project_id = required("project_id", project_id)?;
    let relative_path = normalized_relative_path(&path, true)?;
    let app_data_directory = app.path().app_data_dir().map_err(|_| directory_error())?;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    tauri::async_runtime::spawn_blocking(move || {
        let root = resolved_project_root(&app_data_directory, &owner_user_id, &project_id)?;
        list_directory(&root, &project_id, &relative_path)
    })
    .await
    .map_err(|_| "项目目录读取任务异常退出。".to_owned())?
}

#[tauri::command]
pub async fn read_project_file(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    path: String,
) -> Result<ProjectFileContent, String> {
    validate_owner(&owner_user_id)?;
    let project_id = required("project_id", project_id)?;
    let relative_path = normalized_relative_path(&path, false)?;
    let app_data_directory = app.path().app_data_dir().map_err(|_| file_error())?;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    tauri::async_runtime::spawn_blocking(move || {
        let root = resolved_project_root(&app_data_directory, &owner_user_id, &project_id)?;
        read_file(&root, &project_id, &relative_path)
    })
    .await
    .map_err(|_| "项目文件读取任务异常退出。".to_owned())?
}

#[tauri::command]
pub async fn search_project_entries(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    path: String,
    query: String,
    limit: usize,
) -> Result<ProjectEntrySearchResult, String> {
    validate_owner(&owner_user_id)?;
    let project_id = required("project_id", project_id)?;
    let relative_path = normalized_relative_path(&path, true)?;
    let query = normalized_query(query)?;
    let limit = limit.clamp(1, MAXIMUM_SEARCH_RESULTS);
    let app_data_directory = app.path().app_data_dir().map_err(|_| search_error())?;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    tauri::async_runtime::spawn_blocking(move || {
        let root = resolved_project_root(&app_data_directory, &owner_user_id, &project_id)?;
        search_entries(&root, &project_id, &relative_path, &query, limit)
    })
    .await
    .map_err(|_| "项目文件名搜索任务异常退出。".to_owned())?
}

#[tauri::command]
pub async fn search_project_content(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    path: String,
    query: String,
    limit: usize,
) -> Result<ProjectContentSearchResult, String> {
    validate_owner(&owner_user_id)?;
    let project_id = required("project_id", project_id)?;
    let relative_path = normalized_relative_path(&path, true)?;
    let query = normalized_query(query)?;
    let limit = limit.clamp(1, MAXIMUM_SEARCH_RESULTS);
    let app_data_directory = app.path().app_data_dir().map_err(|_| search_error())?;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    tauri::async_runtime::spawn_blocking(move || {
        let root = resolved_project_root(&app_data_directory, &owner_user_id, &project_id)?;
        search_content(&root, &project_id, &relative_path, &query, limit)
    })
    .await
    .map_err(|_| "项目文件内容搜索任务异常退出。".to_owned())?
}

#[tauri::command]
pub async fn write_project_file(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    path: String,
    expected_revision: String,
    content: String,
) -> Result<ProjectFileWriteResult, String> {
    validate_owner(&owner_user_id)?;
    let project_id = required("project_id", project_id)?;
    let relative_path = normalized_relative_path(&path, false)?;
    let expected_revision = normalized_revision(&expected_revision)?;
    if content.len() > MAXIMUM_TEXT_PREVIEW_BYTES as usize {
        return Err("文件内容超过 2 MiB 写入上限。".into());
    }
    let app_data_directory = app.path().app_data_dir().map_err(|_| file_error())?;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    tauri::async_runtime::spawn_blocking(move || {
        let root = resolved_project_root(&app_data_directory, &owner_user_id, &project_id)?;
        write_file(
            &root,
            &project_id,
            &relative_path,
            &expected_revision,
            &content,
        )
    })
    .await
    .map_err(|_| "项目文件写入任务异常退出。".to_owned())?
}

#[tauri::command]
pub async fn create_project_entry(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    parent_path: String,
    name: String,
    kind: String,
) -> Result<ProjectEntryMutationResult, String> {
    validate_owner(&owner_user_id)?;
    let project_id = required("project_id", project_id)?;
    let parent_path = normalized_relative_path(&parent_path, true)?;
    let name = normalized_entry_name(name)?;
    let kind = mutation_kind(&kind)?;
    let app_data_directory = app.path().app_data_dir().map_err(|_| file_error())?;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    tauri::async_runtime::spawn_blocking(move || {
        let root = resolved_project_root(&app_data_directory, &owner_user_id, &project_id)?;
        create_entry(&root, &project_id, &parent_path, &name, kind)
    })
    .await
    .map_err(|_| "项目文件创建任务异常退出。".to_owned())?
}

#[tauri::command]
pub async fn delete_project_entry(
    app: AppHandle,
    resources: State<'_, MachineResourceGovernor>,
    owner_user_id: String,
    project_id: String,
    path: String,
    kind: String,
    expected_revision: Option<String>,
) -> Result<ProjectEntryMutationResult, String> {
    validate_owner(&owner_user_id)?;
    let project_id = required("project_id", project_id)?;
    let relative_path = normalized_relative_path(&path, false)?;
    let kind = mutation_kind(&kind)?;
    let expected_revision = expected_revision
        .as_deref()
        .map(normalized_revision)
        .transpose()?;
    let app_data_directory = app.path().app_data_dir().map_err(|_| file_error())?;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    tauri::async_runtime::spawn_blocking(move || {
        let root = resolved_project_root(&app_data_directory, &owner_user_id, &project_id)?;
        delete_entry(
            &root,
            &project_id,
            &relative_path,
            kind,
            expected_revision.as_deref(),
        )
    })
    .await
    .map_err(|_| "项目文件删除任务异常退出。".to_owned())?
}

fn resolved_project_root(
    app_data_directory: &Path,
    owner_user_id: &str,
    project_id: &str,
) -> Result<PathBuf, String> {
    resolve_project_root(
        &app_data_directory.join("NativeConnector"),
        owner_user_id,
        project_id,
    )
    .map(|resolved| resolved.root)
}

fn list_directory(
    project_root: &Path,
    project_id: &str,
    relative_path: &str,
) -> Result<ProjectDirectoryListing, String> {
    let directory = resolve_existing_path(project_root, relative_path, true)?;
    let mut entries = Vec::new();
    let mut is_truncated = false;
    let children = fs::read_dir(&directory).map_err(|_| directory_error())?;
    for child in children {
        if entries.len() >= MAXIMUM_DIRECTORY_ENTRIES {
            is_truncated = true;
            break;
        }
        let child = child.map_err(|_| directory_error())?;
        let metadata = fs::symlink_metadata(child.path()).map_err(|_| directory_error())?;
        if is_link_or_reparse_point(&metadata) {
            continue;
        }
        let Some(name) = child.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        if !valid_component(&name) {
            continue;
        }
        let is_directory = metadata.is_dir();
        if !is_directory && !metadata.is_file() {
            continue;
        }
        entries.push(entry_from_metadata(
            relative_path,
            name,
            &metadata,
            is_directory,
        ));
    }
    sort_entries(&mut entries);
    let root_metadata = fs::metadata(project_root).map_err(|_| directory_error())?;
    Ok(ProjectDirectoryListing {
        project_id: project_id.to_owned(),
        path: relative_path.to_owned(),
        parent_path: parent_path(relative_path),
        is_writable: !root_metadata.permissions().readonly(),
        entries,
        is_truncated,
    })
}

fn read_file(
    project_root: &Path,
    project_id: &str,
    relative_path: &str,
) -> Result<ProjectFileContent, String> {
    let file_path = resolve_existing_path(project_root, relative_path, false)?;
    let metadata = fs::symlink_metadata(&file_path).map_err(|_| file_error())?;
    if is_link_or_reparse_point(&metadata) || !metadata.is_file() {
        return Err(file_error());
    }
    let is_image = is_previewable_image(&file_path);
    let maximum_bytes = if is_image {
        MAXIMUM_IMAGE_PREVIEW_BYTES
    } else {
        MAXIMUM_TEXT_PREVIEW_BYTES
    };
    if metadata.len() > maximum_bytes {
        return Err(file_too_large(metadata.len(), maximum_bytes));
    }
    let bytes = read_bounded(&file_path, maximum_bytes).map_err(|_| file_error())?;
    let is_binary = bytes
        .iter()
        .take(BINARY_SAMPLE_BYTES)
        .any(|byte| *byte == 0);
    let (content_encoding, content) = if is_binary {
        ("base64", BASE64.encode(&bytes))
    } else {
        ("utf8", String::from_utf8_lossy(&bytes).into_owned())
    };
    let name = file_path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(file_error)?
        .to_owned();
    let content_type = mime_guess::from_path(&file_path)
        .first_raw()
        .unwrap_or("application/octet-stream")
        .to_owned();
    Ok(ProjectFileContent {
        project_id: project_id.to_owned(),
        path: relative_path.to_owned(),
        name,
        content_type,
        content_encoding,
        is_binary,
        is_image,
        is_writable: !metadata.permissions().readonly(),
        size: metadata.len(),
        modified_at_unix_ms: metadata.modified().ok().and_then(unix_milliseconds),
        revision: content_revision(&bytes),
        content,
    })
}

fn mutation_kind(value: &str) -> Result<MutationKind, String> {
    match value {
        "file" => Ok(MutationKind::File),
        "directory" => Ok(MutationKind::Directory),
        _ => Err("项目文件类型无效。".into()),
    }
}

fn valid_component(value: &str) -> bool {
    !value.is_empty()
        && value != "."
        && value != ".."
        && value.len() <= 1_024
        && !value.contains('/')
        && !value.contains('\\')
        && !value.contains(':')
        && !value.chars().any(char::is_control)
}

fn parent_path(path: &str) -> Option<String> {
    if path.is_empty() {
        None
    } else {
        Some(
            path.rsplit_once('/')
                .map(|(parent, _)| parent)
                .unwrap_or_default()
                .to_owned(),
        )
    }
}

fn child_path(parent: &str, name: &str) -> String {
    if parent.is_empty() {
        name.to_owned()
    } else {
        format!("{parent}/{name}")
    }
}

fn ignored_search_directory(name: &str) -> bool {
    IGNORED_SEARCH_DIRECTORIES.contains(&name)
}

fn is_previewable_image(path: &Path) -> bool {
    path.extension()
        .and_then(|extension| extension.to_str())
        .map(|extension| {
            PREVIEWABLE_IMAGE_EXTENSIONS.contains(&extension.to_ascii_lowercase().as_str())
        })
        .unwrap_or(false)
}

#[cfg(windows)]
fn is_link_or_reparse_point(metadata: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    metadata.file_type().is_symlink() || metadata.file_attributes() & 0x400 != 0
}

#[cfg(not(windows))]
fn is_link_or_reparse_point(metadata: &fs::Metadata) -> bool {
    metadata.file_type().is_symlink()
}

fn unix_milliseconds(time: std::time::SystemTime) -> Option<i64> {
    let value = time.duration_since(UNIX_EPOCH).ok()?.as_millis();
    i64::try_from(value).ok()
}

fn required(field: &str, value: String) -> Result<String, String> {
    let value = value.trim();
    if value.is_empty() || value.len() > 1_024 || value.chars().any(char::is_control) {
        Err(format!("{field} is invalid"))
    } else {
        Ok(value.to_owned())
    }
}

fn invalid_path() -> String {
    "项目目录路径无效。".into()
}
fn directory_error() -> String {
    "无法读取项目目录。".into()
}
fn file_error() -> String {
    "无法读取项目文件。".into()
}
fn search_error() -> String {
    "无法搜索项目文件。".into()
}
fn file_too_large(size: u64, maximum: u64) -> String {
    format!(
        "文件过大，无法预览（{} 字节；上限 {} 字节）。",
        size, maximum
    )
}
