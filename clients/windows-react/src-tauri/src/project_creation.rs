mod transaction;
use transaction::*;
mod journal;
use journal::*;
#[cfg(test)]
mod tests;

use crate::{
    app_data_transaction::{create_owned_file, ensure_owned_directory},
    authentication::AuthenticationManager,
    connector_state,
    host_lifecycle::validate_owner,
    machine_resource_governor::{
        MachineResourceGovernor, MachineResourceKind, MachineResourcePriority,
    },
    workspace_index::open_project_registry,
};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs::{self, OpenOptions},
    io::Read,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tauri::{AppHandle, Manager, State};

const JOURNAL_SCHEMA_VERSION: u32 = 1;
const MAXIMUM_JOURNALS: usize = 64;
const MAXIMUM_JOURNAL_DIRECTORY_ENTRIES: usize = MAXIMUM_JOURNALS * 2;
const MAXIMUM_JOURNAL_BYTES: u64 = 1_024 * 1_024;
const MAXIMUM_PENDING_SELECTIONS: usize = 32;
const SELECTION_LIFETIME: Duration = Duration::from_secs(15 * 60);

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProjectDirectorySelection {
    selection_id: String,
    directory_name: String,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CreatedLocalProject {
    id: String,
    name: String,
    revision: i64,
}

#[derive(Clone, Debug)]
struct PendingSelection {
    owner_user_id: String,
    presentation_id: String,
    canonical_root: PathBuf,
    created_at: Instant,
    saving: bool,
}

#[derive(Default)]
pub struct ProjectCreationManager {
    selections: Mutex<HashMap<String, PendingSelection>>,
    closed_presentations: Mutex<HashMap<String, Instant>>,
    transaction: Arc<Mutex<()>>,
}

impl ProjectCreationManager {
    pub(crate) fn transaction_lock(&self) -> Arc<Mutex<()>> {
        Arc::clone(&self.transaction)
    }

    fn stage(
        &self,
        owner_user_id: &str,
        presentation_id: &str,
        canonical_root: PathBuf,
        directory_name: String,
    ) -> Result<ProjectDirectorySelection, String> {
        let presentation_key = presentation_key(owner_user_id, presentation_id);
        let mut closed = self
            .closed_presentations
            .lock()
            .map_err(|_| creation_error())?;
        closed.retain(|_, closed_at| closed_at.elapsed() <= SELECTION_LIFETIME);
        if closed.contains_key(&presentation_key) {
            return Err(selection_expired());
        }
        drop(closed);
        let mut selections = self.selections.lock().map_err(|_| creation_error())?;
        selections.retain(|_, selection| {
            selection.created_at.elapsed() <= SELECTION_LIFETIME
                && !(selection.owner_user_id == owner_user_id
                    && selection.presentation_id == presentation_id)
        });
        if selections.len() >= MAXIMUM_PENDING_SELECTIONS {
            return Err("待处理的文件夹选择过多，请关闭其他创建窗口后重试。".into());
        }
        let selection_id = format!("folder-selection-{}", uuid::Uuid::new_v4());
        selections.insert(
            selection_id.clone(),
            PendingSelection {
                owner_user_id: owner_user_id.to_owned(),
                presentation_id: presentation_id.to_owned(),
                canonical_root,
                created_at: Instant::now(),
                saving: false,
            },
        );
        Ok(ProjectDirectorySelection {
            selection_id,
            directory_name,
        })
    }

    fn begin_save(
        &self,
        owner_user_id: &str,
        presentation_id: &str,
        selection_id: &str,
    ) -> Result<PendingSelection, String> {
        let mut selections = self.selections.lock().map_err(|_| creation_error())?;
        selections.retain(|_, selection| selection.created_at.elapsed() <= SELECTION_LIFETIME);
        let selection = selections
            .get_mut(selection_id)
            .ok_or_else(selection_expired)?;
        if selection.owner_user_id != owner_user_id
            || selection.presentation_id != presentation_id
            || selection.saving
        {
            return Err(selection_expired());
        }
        selection.saving = true;
        Ok(selection.clone())
    }

    fn finish_save(&self, selection_id: &str, succeeded: bool) {
        let Ok(mut selections) = self.selections.lock() else {
            return;
        };
        if succeeded {
            selections.remove(selection_id);
        } else if let Some(selection) = selections.get_mut(selection_id) {
            selection.saving = false;
        }
    }

    fn discard(&self, owner_user_id: &str, presentation_id: &str) {
        if let Ok(mut closed) = self.closed_presentations.lock() {
            closed.retain(|_, closed_at| closed_at.elapsed() <= SELECTION_LIFETIME);
            if closed.len() >= MAXIMUM_PENDING_SELECTIONS * 2 {
                if let Some(oldest) = closed
                    .iter()
                    .min_by_key(|(_, closed_at)| *closed_at)
                    .map(|(key, _)| key.clone())
                {
                    closed.remove(&oldest);
                }
            }
            closed.insert(
                presentation_key(owner_user_id, presentation_id),
                Instant::now(),
            );
        }
        let Ok(mut selections) = self.selections.lock() else {
            return;
        };
        selections.retain(|_, selection| {
            selection.owner_user_id != owner_user_id
                || selection.presentation_id != presentation_id
                || selection.saving
        });
    }
}

fn presentation_key(owner_user_id: &str, presentation_id: &str) -> String {
    format!("{owner_user_id}\0{presentation_id}")
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct WorkspaceGrant {
    id: String,
    absolute_root: String,
    fingerprint: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct JournalProject {
    id: String,
    name: String,
    description: String,
    created_at_unix_ms: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct CreationJournal {
    schema_version: u32,
    owner_user_id: String,
    workspace: WorkspaceGrant,
    project: JournalProject,
}

#[derive(Clone, Debug)]
struct RegistryBinding {
    workspace_id: String,
    relative_root: String,
}

#[tauri::command]
pub async fn pick_project_directory(
    owner_user_id: String,
    presentation_id: String,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, ProjectCreationManager>,
) -> Result<Option<ProjectDirectorySelection>, String> {
    validate_owner(&owner_user_id)?;
    validate_route_identifier(&presentation_id, "presentationId")?;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let selected = rfd::AsyncFileDialog::new()
        .set_title("选择项目根目录")
        .pick_folder()
        .await;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let Some(selected) = selected else {
        return Ok(None);
    };
    let requested = selected.path().to_path_buf();
    let (canonical_root, directory_name) =
        tauri::async_runtime::spawn_blocking(move || prepare_selected_directory(&requested))
            .await
            .map_err(|_| "文件夹选择任务异常退出。".to_owned())??;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    manager
        .stage(
            &owner_user_id,
            &presentation_id,
            canonical_root,
            directory_name,
        )
        .map(Some)
}

#[tauri::command]
pub async fn discard_project_directory_selection(
    owner_user_id: String,
    presentation_id: String,
    manager: State<'_, ProjectCreationManager>,
) -> Result<(), String> {
    validate_owner(&owner_user_id)?;
    validate_route_identifier(&presentation_id, "presentationId")?;
    manager.discard(&owner_user_id, &presentation_id);
    Ok(())
}

#[allow(clippy::too_many_arguments)]
#[tauri::command]
pub async fn create_local_project(
    app: AppHandle,
    owner_user_id: String,
    presentation_id: String,
    selection_id: String,
    name: String,
    description: String,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, ProjectCreationManager>,
    resources: State<'_, MachineResourceGovernor>,
) -> Result<CreatedLocalProject, String> {
    validate_owner(&owner_user_id)?;
    validate_route_identifier(&presentation_id, "presentationId")?;
    validate_route_identifier(&selection_id, "selectionId")?;
    let name = validate_project_name(name)?;
    let description = validate_project_description(description)?;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let _permit = resources
        .acquire(
            MachineResourceKind::CodeReadWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    let selection = manager.begin_save(&owner_user_id, &presentation_id, &selection_id)?;
    let transaction_lock = Arc::clone(&manager.transaction);
    let app_data_directory = app.path().app_data_dir().map_err(|_| creation_error())?;
    let owner = owner_user_id.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        let _guard = transaction_lock.lock().map_err(|_| creation_error())?;
        create_project_transaction(&app_data_directory, &owner, &selection, &name, &description)
    })
    .await
    .map_err(|_| "项目创建任务异常退出。".to_owned())?;
    manager.finish_save(&selection_id, result.is_ok());
    result
}

pub(crate) fn recover_project_creations(
    app_data_directory: &Path,
    owner_user_id: &str,
) -> Result<(), String> {
    let connector_directory = connector_directory(app_data_directory)?;
    let journal_directory = journal_directory(&connector_directory)?;
    let journals = load_journals(&journal_directory)?;
    for (path, journal) in journals {
        if journal.owner_user_id != owner_user_id {
            continue;
        }
        validate_journal(&journal)?;
        let database = connector_directory.join("Projects.sqlite3");
        let mut connection = open_project_registry(&database)?;
        ensure_journal_project(&mut connection, &journal)?;
        ensure_workspace_grant(app_data_directory, owner_user_id, &journal.workspace)?;
        let _ = remove_journal(&path);
    }
    Ok(())
}

fn validate_project_name(value: String) -> Result<String, String> {
    let value = value.trim();
    if value.is_empty() || value.len() > 1_024 || value.chars().any(char::is_control) {
        Err("请输入有效的项目名称。".into())
    } else {
        Ok(value.to_owned())
    }
}

fn validate_project_description(value: String) -> Result<String, String> {
    let value = value.trim();
    if value.len() > 16_384 || value.contains('\0') {
        Err("项目说明无效。".into())
    } else {
        Ok(value.to_owned())
    }
}

fn validate_route_identifier(value: &str, field: &str) -> Result<(), String> {
    if value.is_empty()
        || value.trim() != value
        || value.len() > 1_024
        || value.chars().any(char::is_control)
        || value.contains('/')
        || value.contains('\\')
        || value == "."
        || value == ".."
    {
        Err(format!("{field} 无效。"))
    } else {
        Ok(())
    }
}

fn valid_relative_root(value: &str) -> bool {
    value.trim() == value
        && !value.contains('\\')
        && !value.contains(':')
        && !value.chars().any(char::is_control)
        && (value.is_empty()
            || value
                .split('/')
                .all(|component| !component.is_empty() && component != "." && component != ".."))
}

fn path_key(path: &Path) -> Result<String, String> {
    let value = path.to_str().ok_or_else(invalid_directory)?;
    #[cfg(windows)]
    let value = value.to_lowercase();
    #[cfg(not(windows))]
    let value = value.to_owned();
    Ok(value)
}

fn unix_milliseconds() -> Result<i64, String> {
    let value = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| creation_error())?
        .as_millis();
    i64::try_from(value).map_err(|_| creation_error())
}

fn sha256(value: &str) -> String {
    format!("{:x}", Sha256::digest(value.as_bytes()))
}

fn selection_expired() -> String {
    "文件夹授权已过期或属于其他创建窗口，请重新选择。".into()
}

fn invalid_directory() -> String {
    "请选择可访问的本机文件夹作为项目根目录。".into()
}

fn duplicate_project() -> String {
    "该文件夹已经注册为当前账号的项目。".into()
}

fn creation_error() -> String {
    "无法安全创建项目。".into()
}
