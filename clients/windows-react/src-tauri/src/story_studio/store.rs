#![cfg_attr(not(test), allow(dead_code))]

mod batches;
mod cleanup;
mod planning;
use cleanup::*;
mod storage;
use storage::*;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
#[cfg(unix)]
use std::fs::File;
use std::{
    collections::HashSet,
    fs::{self, OpenOptions},
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

use crate::{
    app_data_transaction::{ensure_owned_directory, replace_owned_file},
    app_owned_export::try_remove_stale_owned_file,
};

use super::{
    batch::{StoryMediaBatchHistoryPage, StoryMediaBatchRecord, MAXIMUM_MEDIA_BATCH_BYTES},
    domain::{valid_storage_filename, StoryProject},
    planning::{project_fingerprint, StoryPlanningRun, StoryPlanningStatus},
    projection::StoryProjectSnapshot,
};

const MAXIMUM_PROJECT_BYTES: usize = 8 * 1_024 * 1_024;
const MAXIMUM_PLANNING_RUN_BYTES: usize = 64 * 1_024 * 1_024;
pub(super) const MAXIMUM_STORY_IMAGE_BYTES: usize = 20 * 1_024 * 1_024;
pub(super) const MAXIMUM_STORY_VIDEO_BYTES: usize = 512 * 1_024 * 1_024;
const DEFAULT_PROJECT_PAGE_SIZE: usize = 40;
const MAXIMUM_PROJECT_PAGE_SIZE: usize = 200;
const DEFAULT_HISTORY_PAGE_SIZE: usize = 20;
const STALE_STORY_TEMPORARY_AGE: Duration = Duration::from_secs(24 * 60 * 60);
const MAXIMUM_STORY_CLEANUP_ENTRIES: usize = 20_000;
const MAXIMUM_STORY_HISTORY_SCAN_ENTRIES: usize = 20_000;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryProjectCursor {
    pub modified_at_unix_ms: u64,
    pub record_id: String,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryProjectPage {
    pub items: Vec<StoryProjectSnapshot>,
    pub next_cursor: Option<StoryProjectCursor>,
    pub unreadable_count: usize,
}

#[derive(Clone, Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryPlanningHistoryPage {
    pub runs: Vec<super::planning::StoryPlanningRunSnapshot>,
    pub next_cursor: Option<StoryProjectCursor>,
    pub unreadable_count: usize,
    pub recovered_project: Option<StoryProjectSnapshot>,
}

pub(super) struct NativeStoryProjectPage {
    pub items: Vec<StoryProject>,
    pub next_cursor: Option<StoryProjectCursor>,
    pub unreadable_count: usize,
}

#[derive(Clone)]
pub(super) struct StoryProjectStore {
    root: PathBuf,
    mutation_lock: Arc<Mutex<()>>,
}

impl StoryProjectStore {
    pub(super) fn new(app_data_directory: PathBuf) -> Result<Self, String> {
        if !app_data_directory.exists() {
            ensure_owned_directory(&app_data_directory).map_err(|_| store_error())?;
        }
        validate_private_directory(&app_data_directory)?;
        let root = private_child_directory(&app_data_directory, "StoryStudio")?;
        Ok(Self {
            root,
            mutation_lock: Arc::new(Mutex::new(())),
        })
    }

    #[cfg(test)]
    pub(super) fn for_tests(app_data_directory: PathBuf) -> Result<Self, String> {
        Self::new(app_data_directory)
    }

    pub(super) fn cleanup_stale_temporaries(&self) -> usize {
        let cutoff = SystemTime::now()
            .checked_sub(STALE_STORY_TEMPORARY_AGE)
            .unwrap_or(UNIX_EPOCH);
        self.cleanup_stale_temporaries_before(cutoff)
    }

    pub(super) fn cleanup_stale_temporaries_before(&self, cutoff: SystemTime) -> usize {
        let Ok(_guard) = self.mutation_lock.lock() else {
            return 0;
        };
        cleanup_story_temporaries(&self.root, cutoff)
    }

    pub(super) fn save(&self, owner_user_id: &str, project: &StoryProject) -> Result<(), String> {
        let owner = validate_owner(owner_user_id)?;
        let _guard = self.mutation_lock.lock().map_err(|_| store_error())?;
        self.save_locked(owner, project)
    }

    pub(super) fn mutate_project(
        &self,
        owner_user_id: &str,
        project_id: &str,
        mutation: impl FnOnce(&mut StoryProject) -> Result<(), String>,
    ) -> Result<StoryProject, String> {
        let owner = validate_owner(owner_user_id)?;
        let project_id = canonical_project_id(project_id)?;
        let _guard = self.mutation_lock.lock().map_err(|_| store_error())?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(store_error)?;
        let mut project = load_project_manifest(&projects.join(&project_id), &project_id)?;
        mutation(&mut project)?;
        self.save_locked(owner, &project)?;
        Ok(project)
    }

    pub(super) fn mutate_project_with_image(
        &self,
        owner_user_id: &str,
        project_id: &str,
        filename: &str,
        bytes: &[u8],
        mutation: impl FnOnce(&mut StoryProject) -> Result<(), String>,
    ) -> Result<StoryProject, String> {
        if !valid_storage_filename(filename)
            || !filename.ends_with(".png")
            || bytes.is_empty()
            || bytes.len() > MAXIMUM_STORY_IMAGE_BYTES
        {
            return Err(store_error());
        }
        let owner = validate_owner(owner_user_id)?;
        let project_id = canonical_project_id(project_id)?;
        let _guard = self.mutation_lock.lock().map_err(|_| store_error())?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(store_error)?;
        let project_directory = projects.join(&project_id);
        let mut project = load_project_manifest(&project_directory, &project_id)?;
        let asset = project_directory.join(filename);
        if fs::symlink_metadata(&asset).is_ok() {
            return Err(store_error());
        }
        write_private_file(&asset, bytes)?;
        if let Err(error) = mutation(&mut project) {
            let _ = fs::remove_file(&asset);
            return Err(error);
        }
        if let Err(error) = self.save_locked(owner, &project) {
            if let Ok(persisted) = load_project_manifest(&project_directory, &project_id) {
                if project_references_media(
                    &persisted,
                    filename,
                    "image/png",
                    MAXIMUM_STORY_IMAGE_BYTES,
                ) {
                    return Ok(persisted);
                }
            }
            let _ = fs::remove_file(&asset);
            return Err(error);
        }
        Ok(project)
    }

    pub(super) fn mutate_project_with_video(
        &self,
        owner_user_id: &str,
        project_id: &str,
        filename: &str,
        bytes: &[u8],
        mutation: impl FnOnce(&mut StoryProject) -> Result<(), String>,
    ) -> Result<StoryProject, String> {
        if !valid_storage_filename(filename)
            || !filename.ends_with(".mp4")
            || bytes.is_empty()
            || bytes.len() > MAXIMUM_STORY_VIDEO_BYTES
        {
            return Err(store_error());
        }
        let owner = validate_owner(owner_user_id)?;
        let project_id = canonical_project_id(project_id)?;
        let _guard = self.mutation_lock.lock().map_err(|_| store_error())?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(store_error)?;
        let project_directory = projects.join(&project_id);
        let mut project = load_project_manifest(&project_directory, &project_id)?;
        let asset = project_directory.join(filename);
        if fs::symlink_metadata(&asset).is_ok() {
            return Err(store_error());
        }
        write_private_file(&asset, bytes)?;
        if let Err(error) = mutation(&mut project) {
            let _ = fs::remove_file(&asset);
            return Err(error);
        }
        if let Err(error) = self.save_locked(owner, &project) {
            if let Ok(persisted) = load_project_manifest(&project_directory, &project_id) {
                if project_references_media(
                    &persisted,
                    filename,
                    "video/mp4",
                    MAXIMUM_STORY_VIDEO_BYTES,
                ) {
                    return Ok(persisted);
                }
            }
            let _ = fs::remove_file(&asset);
            return Err(error);
        }
        Ok(project)
    }

    pub(super) fn load_project(
        &self,
        owner_user_id: &str,
        project_id: &str,
    ) -> Result<StoryProjectSnapshot, String> {
        let project = self.load_native_project(owner_user_id, project_id)?;
        Ok(StoryProjectSnapshot::from_project(&project))
    }

    pub(super) fn load_native_project(
        &self,
        owner_user_id: &str,
        project_id: &str,
    ) -> Result<StoryProject, String> {
        let owner = validate_owner(owner_user_id)?;
        let project_id = canonical_project_id(project_id)?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(store_error)?;
        load_project_manifest(&projects.join(&project_id), &project_id)
    }

    pub(super) fn load_page(
        &self,
        owner_user_id: &str,
        after: Option<StoryProjectCursor>,
        requested_limit: usize,
    ) -> Result<StoryProjectPage, String> {
        let page = self.load_native_page(owner_user_id, after, requested_limit)?;
        Ok(StoryProjectPage {
            items: page
                .items
                .iter()
                .map(StoryProjectSnapshot::from_project)
                .collect(),
            next_cursor: page.next_cursor,
            unreadable_count: page.unreadable_count,
        })
    }

    pub(super) fn load_native_page(
        &self,
        owner_user_id: &str,
        after: Option<StoryProjectCursor>,
        requested_limit: usize,
    ) -> Result<NativeStoryProjectPage, String> {
        let owner = validate_owner(owner_user_id)?;
        if let Some(cursor) = &after {
            validate_cursor(cursor)?;
        }
        let limit = if requested_limit == 0 {
            DEFAULT_PROJECT_PAGE_SIZE
        } else {
            requested_limit.clamp(1, MAXIMUM_PROJECT_PAGE_SIZE)
        };
        let Some(projects_directory) = self.existing_projects_directory(owner)? else {
            return Ok(NativeStoryProjectPage {
                items: Vec::new(),
                next_cursor: None,
                unreadable_count: 0,
            });
        };

        let mut candidates = Vec::with_capacity(limit.saturating_add(1));
        for (visited, entry) in fs::read_dir(&projects_directory)
            .map_err(|_| store_error())?
            .enumerate()
        {
            if visited >= MAXIMUM_STORY_HISTORY_SCAN_ENTRIES {
                return Err(store_error());
            }
            let Ok(entry) = entry else { continue };
            let project_id = entry.file_name().to_string_lossy().into_owned();
            if canonical_project_id(&project_id).is_err() {
                continue;
            }
            let project_directory = entry.path();
            let Ok(directory_metadata) = fs::symlink_metadata(&project_directory) else {
                continue;
            };
            if !is_private_directory_metadata(&directory_metadata) {
                continue;
            }
            let manifest = project_directory.join("project.json");
            let Ok(metadata) = fs::symlink_metadata(&manifest) else {
                continue;
            };
            let cursor = StoryProjectCursor {
                modified_at_unix_ms: system_time_milliseconds(metadata.modified().ok()),
                record_id: project_id,
            };
            if after
                .as_ref()
                .is_some_and(|after| !cursor_is_after(&cursor, after))
            {
                continue;
            }
            retain_candidate(
                ProjectCandidate {
                    directory: project_directory,
                    cursor,
                },
                &mut candidates,
                limit.saturating_add(1),
            );
        }

        let has_more = candidates.len() > limit;
        let mut projects = Vec::with_capacity(limit);
        let mut unreadable_count = 0usize;
        for candidate in candidates.iter().take(limit) {
            match load_project_manifest(&candidate.directory, &candidate.cursor.record_id) {
                Ok(project) => projects.push(project),
                Err(_) => unreadable_count = unreadable_count.saturating_add(1),
            }
        }
        projects.sort_by(|left, right| {
            right
                .updated_at_unix_ms
                .cmp(&left.updated_at_unix_ms)
                .then_with(|| right.id.cmp(&left.id))
        });
        let next_cursor = has_more
            .then(|| {
                candidates
                    .get(limit.saturating_sub(1))
                    .map(|value| value.cursor.clone())
            })
            .flatten();
        Ok(NativeStoryProjectPage {
            items: projects,
            next_cursor,
            unreadable_count,
        })
    }

    pub(super) fn read_media_asset(
        &self,
        owner_hash: &str,
        project_id: &str,
        filename: &str,
        expected_mime_type: &str,
        maximum_bytes: usize,
    ) -> Result<Vec<u8>, String> {
        if !valid_owner_hash(owner_hash)
            || !valid_storage_filename(filename)
            || !matches!(
                maximum_bytes,
                MAXIMUM_STORY_IMAGE_BYTES | MAXIMUM_STORY_VIDEO_BYTES
            )
        {
            return Err(store_error());
        }
        let project_id = canonical_project_id(project_id)?;
        let projects = self
            .existing_projects_directory_for_hash(owner_hash)?
            .ok_or_else(store_error)?;
        let directory = projects.join(&project_id);
        let project = load_project_manifest(&directory, &project_id)?;
        if !project_references_media(&project, filename, expected_mime_type, maximum_bytes) {
            return Err(store_error());
        }
        read_private_file(&directory.join(filename), maximum_bytes)
    }

    pub(super) fn read_video_asset(
        &self,
        owner_user_id: &str,
        project_id: &str,
        filename: &str,
    ) -> Result<Vec<u8>, String> {
        let owner = validate_owner(owner_user_id)?;
        self.read_media_asset(
            &owner_hash(owner),
            project_id,
            filename,
            "video/mp4",
            MAXIMUM_STORY_VIDEO_BYTES,
        )
    }

    pub(super) fn apply_planning_run(
        &self,
        owner_user_id: &str,
        run: &StoryPlanningRun,
        now_unix_ms: u64,
    ) -> Result<(StoryPlanningRun, StoryProject), String> {
        let owner = validate_owner(owner_user_id)?;
        let owner_hash = owner_hash(owner);
        let project_id = canonical_project_id(&run.project_id)?;
        run.validate(&owner_hash, &project_id)?;
        if run.applied
            || run.abandoned_at_unix_ms.is_some()
            || run.checkpoint.status != StoryPlanningStatus::Completed
        {
            return Err(planning_store_error());
        }
        let _guard = self.mutation_lock.lock().map_err(|_| store_error())?;
        let projects = self
            .existing_projects_directory(owner)?
            .ok_or_else(planning_store_error)?;
        let project_directory = projects.join(&project_id);
        let current = load_project_manifest(&project_directory, &project_id)?;
        let current_fingerprint = project_fingerprint(&current)?;
        let draft_fingerprint = project_fingerprint(&run.draft)?;
        if current_fingerprint != run.base_project_fingerprint
            && current_fingerprint != draft_fingerprint
        {
            return Err("项目已被修改，不能覆盖旧规划；请保留草稿并启动新的规划。".into());
        }
        let mut project = if current_fingerprint == draft_fingerprint {
            current.clone()
        } else {
            run.draft.clone()
        };
        if current_fingerprint != draft_fingerprint {
            project.updated_at_unix_ms = now_unix_ms.max(current.updated_at_unix_ms);
        }
        project.validate()?;
        if current_fingerprint != draft_fingerprint {
            let bytes = serde_json::to_vec(&project).map_err(|_| store_error())?;
            if bytes.is_empty() || bytes.len() > MAXIMUM_PROJECT_BYTES {
                return Err(store_error());
            }
            commit_project_manifest(&project_directory, &bytes)?;
        }
        let mut applied = run.clone();
        applied.draft = project.clone();
        applied.applied = true;
        applied.updated_at_unix_ms = now_unix_ms;
        let bytes = serde_json::to_vec(&applied).map_err(|_| planning_store_error())?;
        if bytes.is_empty() || bytes.len() > MAXIMUM_PLANNING_RUN_BYTES {
            return Err(planning_store_error());
        }
        let runs_directory = private_child_directory(&project_directory, "runs")?;
        commit_private_json(
            &runs_directory,
            &format!("{}.json.tmp", applied.id()),
            &format!("{}.json", applied.id()),
            &bytes,
        )?;
        Ok((applied, project))
    }

    fn ensure_projects_directory(&self, owner: &str) -> Result<PathBuf, String> {
        validate_private_directory(&self.root)?;
        let accounts = private_child_directory(&self.root, "Accounts")?;
        let account = private_child_directory(&accounts, &owner_hash(owner))?;
        private_child_directory(&account, "Projects")
    }

    fn save_locked(&self, owner: &str, project: &StoryProject) -> Result<(), String> {
        project.validate()?;
        let project_id = canonical_project_id(&project.id)?;
        if project.id != project_id {
            return Err(store_error());
        }
        let bytes = serde_json::to_vec(project).map_err(|_| store_error())?;
        if bytes.is_empty() || bytes.len() > MAXIMUM_PROJECT_BYTES {
            return Err(store_error());
        }
        let projects = self.ensure_projects_directory(owner)?;
        let project_directory = private_child_directory(&projects, &project_id)?;
        commit_project_manifest(&project_directory, &bytes)
    }

    fn existing_projects_directory(&self, owner: &str) -> Result<Option<PathBuf>, String> {
        self.existing_projects_directory_for_hash(&owner_hash(owner))
    }

    fn existing_projects_directory_for_hash(
        &self,
        owner_hash: &str,
    ) -> Result<Option<PathBuf>, String> {
        if !valid_owner_hash(owner_hash) {
            return Err(store_error());
        }
        validate_private_directory(&self.root)?;
        let accounts = self.root.join("Accounts");
        if !validate_optional_private_directory(&accounts)? {
            return Ok(None);
        }
        let account = accounts.join(owner_hash);
        if !validate_optional_private_directory(&account)? {
            return Ok(None);
        }
        let projects = account.join("Projects");
        if !validate_optional_private_directory(&projects)? {
            return Ok(None);
        }
        Ok(Some(projects))
    }
}

#[derive(Clone)]
struct ProjectCandidate {
    directory: PathBuf,
    cursor: StoryProjectCursor,
}

fn retain_candidate(
    candidate: ProjectCandidate,
    values: &mut Vec<ProjectCandidate>,
    capacity: usize,
) {
    let index = values
        .iter()
        .position(|value| cursor_is_newer(&candidate.cursor, &value.cursor))
        .unwrap_or(values.len());
    if index >= capacity {
        return;
    }
    values.insert(index, candidate);
    if values.len() > capacity {
        values.pop();
    }
}

fn cursor_is_newer(left: &StoryProjectCursor, right: &StoryProjectCursor) -> bool {
    left.modified_at_unix_ms > right.modified_at_unix_ms
        || (left.modified_at_unix_ms == right.modified_at_unix_ms
            && left.record_id > right.record_id)
}

fn cursor_is_after(value: &StoryProjectCursor, cursor: &StoryProjectCursor) -> bool {
    value.modified_at_unix_ms < cursor.modified_at_unix_ms
        || (value.modified_at_unix_ms == cursor.modified_at_unix_ms
            && value.record_id < cursor.record_id)
}

fn validate_cursor(cursor: &StoryProjectCursor) -> Result<(), String> {
    canonical_project_id(&cursor.record_id).map(|_| ())
}

fn canonical_project_id(value: &str) -> Result<String, String> {
    let parsed = Uuid::parse_str(value).map_err(|_| store_error())?;
    let canonical = parsed.to_string();
    if canonical != value {
        return Err(store_error());
    }
    Ok(canonical)
}

fn validate_owner(value: &str) -> Result<&str, String> {
    let owner = value.trim();
    if owner.is_empty() || owner.len() > 1_024 {
        return Err("剧情项目缺少有效的账号上下文。".into());
    }
    Ok(owner)
}

fn owner_hash(owner_user_id: &str) -> String {
    format!("{:x}", Sha256::digest(owner_user_id.as_bytes()))
}

fn valid_owner_hash(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn system_time_milliseconds(value: Option<std::time::SystemTime>) -> u64 {
    value
        .and_then(|value| value.duration_since(std::time::UNIX_EPOCH).ok())
        .and_then(|value| value.as_millis().try_into().ok())
        .unwrap_or_default()
}

fn store_error() -> String {
    "剧情项目文件或记录无效。".into()
}

fn planning_store_error() -> String {
    "剧情规划运行记录无效，原文件已保留。".into()
}

fn page_history(
    candidates: &mut Vec<(PathBuf, StoryProjectCursor)>,
    limit: usize,
) -> Option<StoryProjectCursor> {
    candidates.sort_by(|left, right| {
        right
            .1
            .modified_at_unix_ms
            .cmp(&left.1.modified_at_unix_ms)
            .then_with(|| right.1.record_id.cmp(&left.1.record_id))
    });
    candidates.truncate(limit.saturating_add(1));
    let has_more = candidates.len() > limit;
    has_more
        .then(|| {
            candidates
                .get(limit.saturating_sub(1))
                .map(|item| item.1.clone())
        })
        .flatten()
}
