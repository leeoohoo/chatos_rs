mod commands;
pub use commands::*;
mod listing;
use listing::*;
mod transfer;
use transfer::*;
#[cfg(test)]
mod tests;

use super::{
    ssh::{
        connection_fingerprint, is_reparse_point, user_facing_failure, NativeOpenSshTester,
        ProcessOutcome, ResetFuture, SshConnectionMaterial, SshProcessInput, SshProcessOutput,
        SshProcessProgress, INTERACTIVE_SESSION_TIMEOUT,
    },
    HostCommandClient, RemoteConnectionManager,
};
use crate::app_owned_export::try_remove_stale_owned_file;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
    sync::Mutex as StandardMutex,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tauri::State;

use crate::atomic_file::replace_file;

const REMOTE_OPERATION_TIMEOUT: Duration = Duration::from_secs(30);
const MAXIMUM_REMOTE_PATH_BYTES: usize = 4_096;
const MAXIMUM_REMOTE_NAME_BYTES: usize = 1_024;
const MAXIMUM_DIRECTORY_ENTRIES: usize = 1_000;
const MAXIMUM_DIRECTORY_OUTPUT_BYTES: usize = 2 * 1_024 * 1_024;
const LISTING_MARKER: &str = "__CHATOS_REMOTE_LIST_V1__";
const COMMITTED_MARKER: &str = "__CHATOS_REMOTE_MUTATION_COMMITTED_V1__";
const TRUNCATED_MARKER: &str = "__CHATOS_REMOTE_LIST_TRUNCATED_V1__";
const DOWNLOAD_SIZE_MARKER: &str = "__CHATOS_REMOTE_DOWNLOAD_SIZE_V1__";
const MAXIMUM_TRANSFER_BYTES: u64 = 8 * 1_024 * 1_024 * 1_024;
const MAXIMUM_PENDING_SELECTIONS: usize = 32;
const SELECTION_LIFETIME: Duration = Duration::from_secs(15 * 60);
const TRANSFER_TIMEOUT: Duration = Duration::from_secs(60 * 60);
const TRANSFER_PROCESS_LIFETIME: Duration = Duration::from_secs(65 * 60);
const STALE_DOWNLOAD_TEMPORARY_AGE: Duration = Duration::from_secs(24 * 60 * 60);
const MAXIMUM_DOWNLOAD_CLEANUP_ENTRIES: usize = 2_000;
const DOWNLOAD_TEMPORARY_PREFIX: &str = ".chatos-download-";

type FileFuture<'a> = Pin<Box<dyn Future<Output = Result<SshProcessProgress, String>> + Send + 'a>>;

pub(super) trait RemoteFileExecutor: Send + Sync {
    fn execute(
        &self,
        key: String,
        fingerprint: String,
        connection: SshConnectionMaterial,
        command: String,
        verification_code: Option<String>,
        request_timeout: Duration,
        process_lifetime: Duration,
        input: SshProcessInput,
        output: SshProcessOutput,
    ) -> FileFuture<'_>;

    fn reset(&self) -> ResetFuture<'_>;
}

impl RemoteFileExecutor for NativeOpenSshTester {
    fn execute(
        &self,
        key: String,
        fingerprint: String,
        connection: SshConnectionMaterial,
        command: String,
        verification_code: Option<String>,
        request_timeout: Duration,
        process_lifetime: Duration,
        input: SshProcessInput,
        output: SshProcessOutput,
    ) -> FileFuture<'_> {
        Box::pin(self.run_remote_command(
            key,
            fingerprint,
            connection,
            command,
            verification_code,
            request_timeout,
            process_lifetime,
            input,
            output,
        ))
    }

    fn reset(&self) -> ResetFuture<'_> {
        <Self as super::ssh::RemoteConnectionTester>::reset(self)
    }
}

#[cfg(test)]
pub(super) struct DisabledRemoteFileExecutor;

#[cfg(test)]
impl RemoteFileExecutor for DisabledRemoteFileExecutor {
    fn execute(
        &self,
        _key: String,
        _fingerprint: String,
        _connection: SshConnectionMaterial,
        _command: String,
        _verification_code: Option<String>,
        _request_timeout: Duration,
        _process_lifetime: Duration,
        _input: SshProcessInput,
        _output: SshProcessOutput,
    ) -> FileFuture<'_> {
        Box::pin(async { Err("远端文件执行器未配置。".into()) })
    }

    fn reset(&self) -> ResetFuture<'_> {
        Box::pin(async {})
    }
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RemoteFileOperationInput {
    operation_id: String,
    connection_id: String,
    #[serde(default)]
    verification_code: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum LocalSelectionKind {
    Upload,
    Download,
}

#[derive(Clone, Debug)]
struct PendingLocalSelection {
    owner_user_id: String,
    presentation_id: String,
    kind: LocalSelectionKind,
    path: PathBuf,
    file_name: String,
    size: Option<u64>,
    created_at: Instant,
}

#[derive(Default)]
pub(super) struct RemoteFileSelectionStore {
    selections: StandardMutex<HashMap<String, PendingLocalSelection>>,
}

impl RemoteFileSelectionStore {
    fn stage(
        &self,
        owner_user_id: &str,
        presentation_id: &str,
        kind: LocalSelectionKind,
        path: PathBuf,
        file_name: String,
        size: Option<u64>,
    ) -> Result<PresentedRemoteLocalFileSelection, String> {
        validate_presentation_id(presentation_id)?;
        let mut selections = self
            .selections
            .lock()
            .map_err(|_| local_selection_error())?;
        selections.retain(|_, selection| selection.created_at.elapsed() <= SELECTION_LIFETIME);
        if selections.len() >= MAXIMUM_PENDING_SELECTIONS {
            return Err("待处理的远端文件选择过多，请关闭其他远端文件窗口后重试。".into());
        }
        let selection_id = format!("remote-file-selection-{}", uuid::Uuid::new_v4());
        selections.insert(
            selection_id.clone(),
            PendingLocalSelection {
                owner_user_id: owner_user_id.to_owned(),
                presentation_id: presentation_id.to_owned(),
                kind,
                path,
                file_name: file_name.clone(),
                size,
                created_at: Instant::now(),
            },
        );
        Ok(PresentedRemoteLocalFileSelection {
            selection_id,
            file_name,
            size,
        })
    }

    fn resolve(
        &self,
        owner_user_id: &str,
        presentation_id: &str,
        selection_id: &str,
        kind: LocalSelectionKind,
    ) -> Result<PendingLocalSelection, String> {
        validate_presentation_id(presentation_id)?;
        validate_selection_id(selection_id)?;
        let mut selections = self
            .selections
            .lock()
            .map_err(|_| local_selection_error())?;
        selections.retain(|_, selection| selection.created_at.elapsed() <= SELECTION_LIFETIME);
        let selection = selections
            .get(selection_id)
            .filter(|selection| {
                selection.owner_user_id == owner_user_id
                    && selection.presentation_id == presentation_id
                    && selection.kind == kind
            })
            .ok_or_else(selection_expired)?;
        Ok(selection.clone())
    }

    fn consume(&self, selection_id: &str) {
        if let Ok(mut selections) = self.selections.lock() {
            selections.remove(selection_id);
        }
    }

    fn discard(&self, owner_user_id: &str, presentation_id: &str) {
        if let Ok(mut selections) = self.selections.lock() {
            selections.retain(|_, selection| {
                selection.owner_user_id != owner_user_id
                    || selection.presentation_id != presentation_id
            });
        }
    }

    pub(super) fn reset(&self) {
        if let Ok(mut selections) = self.selections.lock() {
            selections.clear();
        }
    }
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PresentedRemoteLocalFileSelection {
    selection_id: String,
    file_name: String,
    size: Option<u64>,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum PresentedRemoteDownloadResponse {
    Completed { file_name: String, size: u64 },
    VerificationRequired { prompt: String },
}

#[derive(Clone, Copy, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PresentedRemoteFileKind {
    Directory,
    File,
    Symlink,
    Other,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PresentedRemoteFileEntry {
    name: String,
    path: String,
    kind: PresentedRemoteFileKind,
    size: Option<u64>,
    modified_at_epoch_seconds: Option<i64>,
    permissions: Option<String>,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PresentedRemoteDirectoryListing {
    path: String,
    parent_path: Option<String>,
    entries: Vec<PresentedRemoteFileEntry>,
    truncated: bool,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum PresentedRemoteDirectoryResult {
    Completed {
        listing: PresentedRemoteDirectoryListing,
    },
    VerificationRequired {
        prompt: String,
    },
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PresentedRemoteFileMutationResult {
    committed: bool,
    refreshed_listing: Option<PresentedRemoteDirectoryListing>,
    message: Option<String>,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum PresentedRemoteFileMutationResponse {
    Completed {
        result: PresentedRemoteFileMutationResult,
    },
    VerificationRequired {
        prompt: String,
    },
}

impl RemoteConnectionManager {
    async fn execute_remote_file_listing(
        &self,
        client: &dyn HostCommandClient,
        owner_user_id: &str,
        input: &RemoteFileOperationInput,
        requested_path: Option<String>,
    ) -> Result<SshProcessProgress, String> {
        validate_operation_id(&input.operation_id)?;
        let _mutation = self.mutation.lock().await;
        if input.verification_code.is_none() {
            self.file_executor.reset().await;
        }
        let material = self
            .saved_material(client, owner_user_id, &input.connection_id)
            .await?;
        let path = match requested_path {
            Some(path) => validate_remote_path(&path)?,
            None => {
                validate_remote_path(material.spec.default_remote_path.as_deref().unwrap_or("."))?
            }
        };
        let operation = RemoteFileOperation {
            identity: format!("list\0{path}"),
            command: listing_script(&path),
        };
        let fingerprint = operation_fingerprint(&material, &operation);
        self.file_executor
            .execute(
                format!("remote-file:{}", input.operation_id),
                fingerprint,
                material,
                operation.command,
                input.verification_code.clone(),
                REMOTE_OPERATION_TIMEOUT,
                INTERACTIVE_SESSION_TIMEOUT,
                SshProcessInput::None,
                SshProcessOutput::Capture {
                    maximum_bytes: MAXIMUM_DIRECTORY_OUTPUT_BYTES,
                },
            )
            .await
    }
}

fn validate_operation_id(value: &str) -> Result<(), String> {
    if value.is_empty()
        || value.len() > 128
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'))
    {
        Err("远端文件操作标识无效。".into())
    } else {
        Ok(())
    }
}

fn validate_presentation_id(value: &str) -> Result<(), String> {
    if value.is_empty() || value.len() > 128 || value.chars().any(char::is_control) {
        Err("远端文件窗口标识无效。".into())
    } else {
        Ok(())
    }
}

fn validate_selection_id(value: &str) -> Result<(), String> {
    if value.starts_with("remote-file-selection-")
        && value.len() <= 128
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    {
        Ok(())
    } else {
        Err(selection_expired())
    }
}

fn validate_local_file_name(value: &str) -> Result<String, String> {
    let value = value.trim();
    if value.is_empty()
        || value.len() > MAXIMUM_REMOTE_NAME_BYTES
        || matches!(value, "." | "..")
        || value.contains(['/', '\\', '\0'])
        || value.chars().any(char::is_control)
    {
        Err("本机文件名无效。".into())
    } else {
        Ok(value.to_owned())
    }
}

fn validate_remote_path(value: &str) -> Result<String, String> {
    let value = value.trim();
    if value.is_empty()
        || value.len() > MAXIMUM_REMOTE_PATH_BYTES
        || value.chars().any(char::is_control)
    {
        Err("远端路径无效。".into())
    } else {
        Ok(value.to_owned())
    }
}

fn validate_resolved_remote_path(value: &str) -> Result<String, String> {
    let value = validate_remote_path(value)?;
    if !value.starts_with('/') || (value.len() > 1 && value.ends_with('/')) {
        Err(remote_response_error())
    } else {
        Ok(value)
    }
}

fn validate_mutable_remote_path(value: &str) -> Result<String, String> {
    let value = validate_remote_path(value)?;
    if matches!(value.as_str(), "/" | "." | ".." | "~") || value.ends_with('/') {
        Err("不能修改远端根目录。".into())
    } else {
        Ok(value)
    }
}

fn validate_remote_name(value: &str) -> Result<String, String> {
    let value = value.trim();
    if value.is_empty()
        || value.len() > MAXIMUM_REMOTE_NAME_BYTES
        || matches!(value, "." | "..")
        || value.contains(['/', '\0'])
        || value.chars().any(char::is_control)
    {
        Err("远端文件名无效。".into())
    } else {
        Ok(value.to_owned())
    }
}

fn split_remote_path(path: &str) -> Result<(String, String), String> {
    let (parent, name) = match path.rsplit_once('/') {
        Some(("", name)) => ("/".to_owned(), name),
        Some((parent, name)) => (parent.to_owned(), name),
        None => (".".to_owned(), path),
    };
    Ok((validate_remote_path(&parent)?, validate_remote_name(name)?))
}

fn parent_remote_path(path: &str) -> Option<String> {
    if path == "/" {
        return None;
    }
    path.rsplit_once('/').map_or_else(
        || Some(".".into()),
        |(parent, _)| Some(if parent.is_empty() { "/" } else { parent }.into()),
    )
}

fn join_remote_path(parent: &str, name: &str) -> String {
    if parent == "/" {
        format!("/{name}")
    } else {
        format!("{parent}/{name}")
    }
}

fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

fn nul_fields(bytes: &[u8]) -> Vec<&[u8]> {
    let mut fields = bytes.split(|byte| *byte == 0).collect::<Vec<_>>();
    if fields.last().is_some_and(|field| field.is_empty()) {
        fields.pop();
    }
    fields
}

fn has_nul_field(bytes: &[u8], expected: &[u8]) -> bool {
    nul_fields(bytes).contains(&expected)
}

fn utf8_field(bytes: &[u8]) -> Result<&str, String> {
    std::str::from_utf8(bytes).map_err(|_| remote_response_error())
}

fn parse_optional_u64(bytes: &[u8]) -> Result<Option<u64>, String> {
    if bytes.is_empty() {
        Ok(None)
    } else {
        utf8_field(bytes)?
            .parse()
            .map(Some)
            .map_err(|_| remote_response_error())
    }
}

fn parse_optional_i64(bytes: &[u8]) -> Result<Option<i64>, String> {
    if bytes.is_empty() {
        Ok(None)
    } else {
        utf8_field(bytes)?
            .parse()
            .map(Some)
            .map_err(|_| remote_response_error())
    }
}

fn optional_safe_field(bytes: &[u8], maximum: usize) -> Result<Option<String>, String> {
    if bytes.is_empty() {
        return Ok(None);
    }
    let value = utf8_field(bytes)?;
    if value.len() > maximum || value.chars().any(char::is_control) {
        return Err(remote_response_error());
    }
    Ok(Some(value.to_owned()))
}

fn remote_file_failure(stderr: &[u8]) -> String {
    let lower = String::from_utf8_lossy(stderr).to_lowercase();
    if lower.contains("no such file") || lower.contains("not found") {
        "远端文件或目录不存在。".into()
    } else if lower.contains("file exists") {
        "远端已存在同名文件或目录。".into()
    } else if lower.contains("permission denied (") || lower.contains("permission denied,") {
        user_facing_failure(stderr)
    } else if lower.contains("permission denied") {
        "没有权限执行远端文件操作。".into()
    } else if lower.contains("is a directory") || lower.contains("not a directory") {
        "远端文件类型与当前操作不匹配。".into()
    } else {
        user_facing_failure(stderr)
    }
}

fn remote_response_error() -> String {
    "远端目录返回了无法安全解析的数据。".into()
}

fn local_selection_error() -> String {
    "无法安全使用所选本机文件。".into()
}

fn selection_expired() -> String {
    "本机文件选择已失效，请重新选择。".into()
}
