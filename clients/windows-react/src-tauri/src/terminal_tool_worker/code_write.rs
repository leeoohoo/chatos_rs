mod commit;
use commit::*;
mod operations;
use operations::*;
#[cfg(test)]
mod tests;

use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    ffi::OsStr,
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    path::{Component, Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

use crate::secure_file::{is_windows_reparse_point, single_link_regular_file};

const MAXIMUM_WRITE_BYTES: usize = 2 * 1_024 * 1_024;
const MAXIMUM_OPERATIONS_PER_BATCH: usize = 200;
const EDIT_SESSION_TTL: Duration = Duration::from_secs(6 * 60 * 60);
const STALE_EDIT_ARTIFACT_AGE: Duration = Duration::from_secs(24 * 60 * 60);
const MAXIMUM_EDIT_ARTIFACTS_PER_DIRECTORY: usize = 2_000;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(super) struct EditScope {
    pub(super) owner_user_id: String,
    pub(super) workspace_scope_id: String,
    pub(super) conversation_id: String,
    pub(super) run_id: String,
}

#[derive(Debug)]
pub(super) struct CodeWriteError {
    pub(super) message: String,
    pub(super) known_pre_effect: bool,
}

impl CodeWriteError {
    fn rejected(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            known_pre_effect: true,
        }
    }

    fn commit_failed() -> Self {
        Self {
            message: "The staged project edit could not be committed safely.".into(),
            known_pre_effect: false,
        }
    }
}

#[derive(Clone, Default)]
pub(super) struct CodeWriteStore {
    inner: Arc<Mutex<StoreState>>,
}

#[derive(Default)]
struct StoreState {
    sessions: HashMap<String, EditSession>,
    session_by_scope: HashMap<EditScope, String>,
    evidence_by_scope: HashMap<EditScope, ProjectWriteEvidence>,
}

struct ProjectWriteEvidence {
    readback_after_commit: bool,
    recorded_at: Instant,
}

#[derive(Clone)]
struct EditSession {
    id: String,
    scope: EditScope,
    project_root: PathBuf,
    owned_paths: Vec<String>,
    purpose: Option<String>,
    files: HashMap<String, FileState>,
    staged_operation_count: usize,
    opened_at: Instant,
}

#[derive(Clone)]
struct FileState {
    path: String,
    base: FileSnapshot,
    working: FileSnapshot,
    staged_operations: usize,
}

impl FileState {
    fn has_changes(&self) -> bool {
        self.base != self.working
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum FileSnapshot {
    Missing,
    Directory,
    File(String),
}

impl FileSnapshot {
    fn sha256(&self) -> Option<String> {
        match self {
            Self::File(content) => Some(format!("{:x}", Sha256::digest(content.as_bytes()))),
            Self::Missing | Self::Directory => None,
        }
    }

    fn content(&self) -> Option<&str> {
        match self {
            Self::File(content) => Some(content),
            Self::Missing | Self::Directory => None,
        }
    }
}

enum ExpectedSha {
    Missing,
    Hash(String),
}

impl ExpectedSha {
    fn matches(&self, snapshot: &FileSnapshot) -> bool {
        match (self, snapshot) {
            (Self::Missing, FileSnapshot::Missing) => true,
            (Self::Hash(expected), FileSnapshot::File(_)) => {
                snapshot.sha256().as_deref() == Some(expected)
            }
            _ => false,
        }
    }
}

impl CodeWriteStore {
    pub(super) fn call(
        &self,
        name: &str,
        arguments: &Map<String, Value>,
        scope: EditScope,
        project_root: &Path,
        owned_paths: &[String],
    ) -> Result<Value, CodeWriteError> {
        let canonical_root = fs::canonicalize(project_root)
            .map_err(|_| CodeWriteError::rejected("The project edit session is unavailable."))?;
        if !canonical_root.is_dir() {
            return Err(CodeWriteError::rejected(
                "The project edit session is unavailable.",
            ));
        }
        let mut state = self.lock();
        state.prune_expired();
        if name != "open_edit_session" {
            let session_id = required_string(arguments, "session_id")?;
            let session = state
                .sessions
                .get(session_id)
                .filter(|session| session.scope == scope)
                .ok_or_else(session_unavailable)?;
            if session.project_root != canonical_root || session.owned_paths != owned_paths {
                return Err(session_unavailable());
            }
        }
        match name {
            "open_edit_session" => state.open(arguments, scope, canonical_root, owned_paths),
            "stage_edit_batch" => state.stage(arguments, &scope),
            "commit_edit_session" => state.commit(arguments, &scope),
            "abort_edit_session" => state.abort(arguments, &scope),
            _ => Err(CodeWriteError::rejected(
                "The requested project edit tool is unavailable.",
            )),
        }
    }

    pub(super) fn release_run(&self, run_id: &str) {
        let mut state = self.lock();
        let ids = state
            .sessions
            .values()
            .filter(|session| session.scope.run_id == run_id)
            .map(|session| session.id.clone())
            .collect::<Vec<_>>();
        for id in ids {
            state.remove_session(&id);
        }
    }

    pub(super) fn reset(&self) {
        let mut state = self.lock();
        state.sessions.clear();
        state.session_by_scope.clear();
        state.evidence_by_scope.clear();
    }

    pub(super) fn record_project_read(&self, scope: &EditScope) {
        let mut state = self.lock();
        state.prune_expired();
        if let Some(evidence) = state.evidence_by_scope.get_mut(scope) {
            evidence.readback_after_commit = true;
        }
    }

    pub(super) fn completion_verified(&self, owner_user_id: &str, run_id: &str) -> bool {
        let mut state = self.lock();
        state.prune_expired();
        state.evidence_by_scope.iter().any(|(scope, evidence)| {
            scope.owner_user_id == owner_user_id
                && scope.run_id == run_id
                && evidence.readback_after_commit
        })
    }

    fn lock(&self) -> MutexGuard<'_, StoreState> {
        self.inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

impl StoreState {
    fn open(
        &mut self,
        arguments: &Map<String, Value>,
        scope: EditScope,
        project_root: PathBuf,
        owned_paths: &[String],
    ) -> Result<Value, CodeWriteError> {
        let fresh = optional_bool(arguments, "fresh")?.unwrap_or(false);
        let purpose = optional_string(arguments, "purpose", 8_000)?;
        if !fresh {
            if let Some(existing_id) = self.session_by_scope.get(&scope) {
                let existing = self
                    .sessions
                    .get(existing_id)
                    .ok_or_else(session_unavailable)?;
                if existing.project_root != project_root || existing.owned_paths != owned_paths {
                    return Err(session_unavailable());
                }
                return Ok(session_result(existing, true));
            }
        }
        if let Some(existing_id) = self.session_by_scope.get(&scope).cloned() {
            self.remove_session(&existing_id);
        }
        let id = Uuid::new_v4().to_string();
        let session = EditSession {
            id: id.clone(),
            scope: scope.clone(),
            project_root,
            owned_paths: owned_paths.to_vec(),
            purpose,
            files: HashMap::new(),
            staged_operation_count: 0,
            opened_at: Instant::now(),
        };
        let result = session_result(&session, false);
        self.sessions.insert(id.clone(), session);
        self.session_by_scope.insert(scope, id);
        Ok(result)
    }

    fn stage(
        &mut self,
        arguments: &Map<String, Value>,
        scope: &EditScope,
    ) -> Result<Value, CodeWriteError> {
        let session_id = required_string(arguments, "session_id")?;
        let operations = arguments
            .get("operations")
            .and_then(Value::as_array)
            .filter(|operations| {
                !operations.is_empty() && operations.len() <= MAXIMUM_OPERATIONS_PER_BATCH
            })
            .ok_or_else(|| invalid_arguments("operations must contain between 1 and 200 items"))?;
        let current = self
            .sessions
            .get(session_id)
            .filter(|session| &session.scope == scope)
            .cloned()
            .ok_or_else(session_unavailable)?;
        let mut session = current;
        let mut changed_paths = HashSet::new();
        let mut matches = Vec::new();
        for operation in operations {
            let operation = operation
                .as_object()
                .ok_or_else(|| invalid_arguments("operations contains an invalid item"))?;
            let result = apply_operation(operation, &mut session)?;
            if result.changed {
                changed_paths.insert(result.path.clone());
            }
            if let Some(match_result) = result.match_result {
                matches.push(json!({"path": result.path, "match": match_result}));
            }
        }
        session.staged_operation_count += operations.len();
        let mut pending = session
            .files
            .values()
            .filter(|file| file.has_changes())
            .collect::<Vec<_>>();
        pending.sort_by(|left, right| left.path.cmp(&right.path));
        let pending_paths = pending
            .iter()
            .map(|file| path_summary(file))
            .collect::<Vec<_>>();
        let mut batch_paths = changed_paths.into_iter().collect::<Vec<_>>();
        batch_paths.sort();
        let changed = !batch_paths.is_empty();
        let staged_operation_count = session.staged_operation_count;
        self.sessions.insert(session_id.to_owned(), session);
        Ok(json!({
            "outcome": if changed { "applied" } else { "already_applied" },
            "changed": changed,
            "changed_target_count": batch_paths.len(),
            "result": {
                "session_id": session_id,
                "staged_operation_count": staged_operation_count,
                "batch_operation_count": operations.len(),
                "batch_changed_paths": batch_paths,
                "pending_target_count": pending_paths.len(),
                "pending_paths": pending_paths,
            },
            "matches": matches,
        }))
    }

    fn commit(
        &mut self,
        arguments: &Map<String, Value>,
        scope: &EditScope,
    ) -> Result<Value, CodeWriteError> {
        let session_id = required_string(arguments, "session_id")?;
        let session = self
            .sessions
            .get(session_id)
            .filter(|session| &session.scope == scope)
            .cloned()
            .ok_or_else(session_unavailable)?;
        let mut changed = session
            .files
            .values()
            .filter(|file| file.has_changes())
            .cloned()
            .collect::<Vec<_>>();
        changed.sort_by(|left, right| left.path.cmp(&right.path));
        for file in &changed {
            validate_ownership(&file.path, &session.owned_paths)?;
        }
        validate_current_baselines(&changed, &session.project_root)?;
        if changed.is_empty() {
            self.evidence_by_scope.insert(
                session.scope.clone(),
                ProjectWriteEvidence {
                    readback_after_commit: false,
                    recorded_at: Instant::now(),
                },
            );
            self.remove_session(session_id);
            return Ok(json!({
                "outcome": "already_applied",
                "changed": false,
                "changed_target_count": 0,
                "result": {
                    "session_id": session_id,
                    "committed_paths": [],
                    "staged_operation_count": session.staged_operation_count,
                }
            }));
        }
        apply_transaction(&changed, &session.project_root)?;
        self.evidence_by_scope.insert(
            session.scope.clone(),
            ProjectWriteEvidence {
                readback_after_commit: false,
                recorded_at: Instant::now(),
            },
        );
        self.remove_session(session_id);
        Ok(json!({
            "outcome": "applied",
            "changed": true,
            "changed_target_count": changed.len(),
            "result": {
                "session_id": session_id,
                "committed_paths": changed.iter().map(|file| file.path.clone()).collect::<Vec<_>>(),
                "staged_operation_count": session.staged_operation_count,
            },
            "files": changed.iter().map(|file| json!({
                "path": file.path,
                "change_kind": change_kind(file),
                "deleted": matches!(file.working, FileSnapshot::Missing),
            })).collect::<Vec<_>>(),
        }))
    }

    fn abort(
        &mut self,
        arguments: &Map<String, Value>,
        scope: &EditScope,
    ) -> Result<Value, CodeWriteError> {
        let session_id = required_string(arguments, "session_id")?;
        let session = self
            .sessions
            .get(session_id)
            .filter(|session| &session.scope == scope)
            .cloned()
            .ok_or_else(session_unavailable)?;
        let discarded = session
            .files
            .values()
            .filter(|file| file.has_changes())
            .count();
        self.remove_session(session_id);
        Ok(json!({
            "outcome": "already_applied",
            "changed": false,
            "changed_target_count": 0,
            "result": {
                "session_id": session_id,
                "discarded_target_count": discarded,
                "staged_operation_count": session.staged_operation_count,
            }
        }))
    }

    fn prune_expired(&mut self) {
        let expired = self
            .sessions
            .values()
            .filter(|session| session.opened_at.elapsed() >= EDIT_SESSION_TTL)
            .map(|session| session.id.clone())
            .collect::<Vec<_>>();
        for id in expired {
            self.remove_session(&id);
        }
        self.evidence_by_scope
            .retain(|_, evidence| evidence.recorded_at.elapsed() < EDIT_SESSION_TTL);
    }

    fn remove_session(&mut self, session_id: &str) {
        let Some(session) = self.sessions.remove(session_id) else {
            return;
        };
        if self
            .session_by_scope
            .get(&session.scope)
            .map(String::as_str)
            == Some(session_id)
        {
            self.session_by_scope.remove(&session.scope);
        }
    }
}

struct StageResult {
    path: String,
    changed: bool,
    match_result: Option<Value>,
}

fn apply_operation(
    operation: &Map<String, Value>,
    session: &mut EditSession,
) -> Result<StageResult, CodeWriteError> {
    let kind = required_string(operation, "kind")?;
    let path = normalize_path(required_string(operation, "path")?)?;
    validate_ownership(&path, &session.owned_paths)?;
    validate_no_path_overlap(&path, kind, &session.files)?;
    let mut state = state_for_operation(&path, operation, session)?;
    let match_result = match kind {
        "write" => {
            let content = required_raw_string(operation, "content")?;
            validate_write_size(content)?;
            if matches!(state.working, FileSnapshot::Directory) {
                return Err(invalid_arguments("the target is a directory"));
            }
            state.working = FileSnapshot::File(content.to_owned());
            None
        }
        "append" => {
            let content = required_raw_string(operation, "content")?;
            let current = match &state.working {
                FileSnapshot::File(content) => content.as_str(),
                FileSnapshot::Missing => "",
                FileSnapshot::Directory => {
                    return Err(invalid_arguments("the target is a directory"));
                }
            };
            let next = format!("{current}{content}");
            validate_write_size(&next)?;
            state.working = FileSnapshot::File(next);
            None
        }
        "replace_text" => {
            let FileSnapshot::File(content) = &state.working else {
                return Err(invalid_arguments(
                    "replace_text requires an existing text file",
                ));
            };
            let old_text = required_raw_string(operation, "old_text")?;
            let new_text = required_raw_string(operation, "new_text")?;
            let start_line = optional_usize(operation, "start_line")?;
            let end_line = optional_usize(operation, "end_line")?;
            if start_line.is_some() != end_line.is_some() {
                return Err(invalid_arguments(
                    "start_line and end_line must be provided together",
                ));
            }
            let expected_matches = optional_usize(operation, "expected_matches")?.unwrap_or(1);
            if expected_matches == 0 {
                return Err(invalid_arguments("expected_matches must be positive"));
            }
            let (replacement, actual) = replace_text(
                content,
                old_text,
                new_text,
                start_line,
                end_line,
                expected_matches,
            )?;
            validate_write_size(&replacement)?;
            let changed = replacement != *content;
            state.working = FileSnapshot::File(replacement);
            Some(json!({"match_count": actual, "changed": changed}))
        }
        "delete" => {
            if matches!(state.working, FileSnapshot::Directory) {
                return Err(invalid_arguments("directory deletion is not supported"));
            }
            state.working = FileSnapshot::Missing;
            None
        }
        _ => return Err(invalid_arguments("the edit operation kind is unsupported")),
    };
    state.staged_operations += 1;
    let changed = state.has_changes();
    session.files.insert(path.clone(), state);
    Ok(StageResult {
        path,
        changed,
        match_result,
    })
}
