#![cfg_attr(not(test), allow(dead_code))]

mod planning;
pub(crate) use planning::*;
#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
};
use uuid::Uuid;

use crate::authentication::GatewayModelConfig;

use super::{
    domain::{StoryImageCollection, StoryProject, StorySegment, StoryVideoGuidanceMode},
    planning::project_fingerprint,
    store::StoryProjectCursor,
};

pub(super) const STORY_MEDIA_BATCH_VERSION: u32 = 1;
pub(super) const MAXIMUM_MEDIA_BATCH_BYTES: usize = 32 * 1_024 * 1_024;
const MAXIMUM_BATCH_STEPS: usize = 500;
const MAXIMUM_USER_IDEAS_CHARACTERS: usize = 2_000;
const MAXIMUM_BATCH_EVENTS: usize = 20_000;

#[derive(Clone, Default)]
pub(super) struct StoryMediaBatchExecutionRegistry {
    active: Arc<Mutex<HashSet<String>>>,
}

pub(super) struct StoryMediaBatchExecutionLease {
    active: Arc<Mutex<HashSet<String>>>,
    key: String,
}

impl StoryMediaBatchExecutionRegistry {
    pub(super) fn begin(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        project_id: &str,
        batch_id: &str,
    ) -> Result<StoryMediaBatchExecutionLease, String> {
        let key = format!(
            "{}:{authentication_generation}:{project_id}:{batch_id}",
            batch_owner_hash(owner_user_id)?
        );
        let mut active = self
            .active
            .lock()
            .map_err(|_| "批量制作执行状态不可用。".to_owned())?;
        if !active.insert(key.clone()) {
            return Err("这个制作批次正在执行，请勿重复启动。".into());
        }
        Ok(StoryMediaBatchExecutionLease {
            active: self.active.clone(),
            key,
        })
    }

    pub(super) fn reset(&self) {
        if let Ok(mut active) = self.active.lock() {
            active.clear();
        }
    }
}

impl Drop for StoryMediaBatchExecutionLease {
    fn drop(&mut self) {
        if let Ok(mut active) = self.active.lock() {
            active.remove(&self.key);
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "camelCase")]
pub(crate) enum StoryMediaBatchKind {
    Assets,
    Frames,
    LastFrames,
    Videos,
    Pipeline,
}

#[derive(Clone, Copy, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum StoryMediaBatchExecutionMode {
    PersistentBatch,
    DirectVideos,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryMediaBatchStepSnapshot {
    pub id: String,
    pub kind: StoryMediaBatchKind,
    pub target_id: String,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryMediaBatchPreparation {
    pub preview_id: String,
    pub project_id: String,
    pub project_fingerprint: String,
    pub kind: StoryMediaBatchKind,
    pub eligible_target_ids: Vec<String>,
    pub requested_target_ids: Vec<String>,
    pub steps: Vec<StoryMediaBatchStepSnapshot>,
    pub execution_mode: StoryMediaBatchExecutionMode,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryMediaBatchPreviewResult {
    pub eligible_target_ids: Vec<String>,
    pub preparation: Option<StoryMediaBatchPreparation>,
    pub validation_error: Option<String>,
}

pub(crate) fn preview_media_batch(
    project: &StoryProject,
    owner_user_id: &str,
    available_models: &[GatewayModelConfig],
    input: StoryMediaBatchPreviewInput,
) -> StoryMediaBatchPreviewResult {
    let eligible_target_ids = eligible_target_ids(project, input.kind);
    let has_selection = input
        .target_ids
        .as_ref()
        .map_or(!eligible_target_ids.is_empty(), |values| !values.is_empty());
    if !has_selection {
        return StoryMediaBatchPreviewResult {
            eligible_target_ids,
            preparation: None,
            validation_error: None,
        };
    }
    match prepare_media_batch(project, owner_user_id, available_models, input) {
        Ok(preparation) => StoryMediaBatchPreviewResult {
            eligible_target_ids,
            preparation: Some(preparation),
            validation_error: None,
        },
        Err(error) => StoryMediaBatchPreviewResult {
            eligible_target_ids,
            preparation: None,
            validation_error: Some(error),
        },
    }
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryMediaBatchPreviewInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub kind: StoryMediaBatchKind,
    /// `None` means "select every eligible target". An explicit empty selection is rejected.
    pub target_ids: Option<Vec<String>>,
    pub user_ideas: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryMediaBatchStartInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub preview_id: String,
    pub kind: StoryMediaBatchKind,
    pub target_ids: Vec<String>,
    pub user_ideas: String,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum StoryMediaBatchStatus {
    Ready,
    Running,
    Paused,
    NeedsReview,
    Completed,
    Abandoned,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct StoryMediaBatchStoredStep {
    pub id: String,
    pub kind: StoryMediaBatchKind,
    pub target_id: String,
    pub completed: bool,
    pub progress_status: Option<String>,
    /// Native-only idempotency key. Never projected over IPC.
    pub generation_intent_id: Option<String>,
    /// Native-only provider identity. Never projected over IPC.
    pub provider_job_id: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct StoryMediaBatchEvent {
    pub id: String,
    pub date_unix_ms: u64,
    pub detail: String,
}

/// Durable native production queue. Provider ids and the canonical draft stay behind Rust.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct StoryMediaBatchRecord {
    pub version: u32,
    pub id: String,
    pub owner_hash: String,
    pub project_id: String,
    /// Fingerprint expected in the canonical manifest before the draft is committed.
    pub expected_project_fingerprint: String,
    pub kind: StoryMediaBatchKind,
    pub requested_target_ids: Vec<String>,
    pub steps: Vec<StoryMediaBatchStoredStep>,
    pub status: StoryMediaBatchStatus,
    pub events: Vec<StoryMediaBatchEvent>,
    pub consent_at_unix_ms: u64,
    pub updated_at_unix_ms: u64,
    pub error: Option<String>,
    pub user_ideas: Option<String>,
    pub draft: StoryProject,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryMediaBatchStoredStepSnapshot {
    pub id: String,
    pub kind: StoryMediaBatchKind,
    pub target_id: String,
    pub completed: bool,
    pub progress_status: Option<String>,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryMediaBatchEventSnapshot {
    pub id: String,
    pub date_unix_ms: u64,
    pub detail: String,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryMediaBatchSnapshot {
    pub id: String,
    pub owner_user_id: String,
    pub project_id: String,
    pub kind: StoryMediaBatchKind,
    pub status: StoryMediaBatchStatus,
    pub steps: Vec<StoryMediaBatchStoredStepSnapshot>,
    pub events: Vec<StoryMediaBatchEventSnapshot>,
    pub consent_at_unix_ms: u64,
    pub updated_at_unix_ms: u64,
    pub error: Option<String>,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryMediaBatchHistoryPage {
    pub batches: Vec<StoryMediaBatchSnapshot>,
    pub next_cursor: Option<StoryProjectCursor>,
    pub unreadable_count: usize,
}

impl StoryMediaBatchRecord {
    pub(super) fn from_preparation(
        owner_hash: String,
        project: StoryProject,
        preparation: &StoryMediaBatchPreparation,
        user_ideas: String,
        now_unix_ms: u64,
    ) -> Result<Self, String> {
        if preparation.execution_mode != StoryMediaBatchExecutionMode::PersistentBatch
            || preparation.kind == StoryMediaBatchKind::Videos
            || preparation.project_id != project.id
            || preparation.project_fingerprint != project_fingerprint(&project)?
        {
            return Err("批量制作预览已过期，请重新预览。".into());
        }
        validate_user_ideas(&user_ideas)?;
        let normalized_ideas = user_ideas.trim().to_owned();
        let record = Self {
            version: STORY_MEDIA_BATCH_VERSION,
            id: preparation.preview_id.clone(),
            owner_hash,
            project_id: project.id.clone(),
            expected_project_fingerprint: preparation.project_fingerprint.clone(),
            kind: preparation.kind,
            requested_target_ids: preparation.requested_target_ids.clone(),
            steps: preparation
                .steps
                .iter()
                .map(|step| StoryMediaBatchStoredStep {
                    id: step.id.clone(),
                    kind: step.kind,
                    target_id: step.target_id.clone(),
                    completed: false,
                    progress_status: None,
                    generation_intent_id: None,
                    provider_job_id: None,
                })
                .collect(),
            status: StoryMediaBatchStatus::Ready,
            events: vec![StoryMediaBatchEvent {
                id: Uuid::new_v4().to_string(),
                date_unix_ms: now_unix_ms,
                detail: "用户已确认批量制作计划".into(),
            }],
            consent_at_unix_ms: now_unix_ms,
            updated_at_unix_ms: now_unix_ms,
            error: None,
            user_ideas: (!normalized_ideas.is_empty()).then_some(normalized_ideas),
            draft: project,
        };
        record.validate(&record.owner_hash, &record.project_id)?;
        Ok(record)
    }

    pub(super) fn validate(
        &self,
        expected_owner_hash: &str,
        expected_project_id: &str,
    ) -> Result<(), String> {
        let step_ids = self.steps.iter().map(|step| step.id.as_str());
        if self.version != STORY_MEDIA_BATCH_VERSION
            || Uuid::parse_str(&self.id).is_err()
            || !valid_hash(&self.owner_hash)
            || self.owner_hash != expected_owner_hash
            || Uuid::parse_str(&self.project_id).is_err()
            || self.project_id != expected_project_id
            || !valid_hash(&self.expected_project_fingerprint)
            || self.kind == StoryMediaBatchKind::Videos
            || self.requested_target_ids.is_empty()
            || self.requested_target_ids.len() > MAXIMUM_BATCH_STEPS
            || !all_unique(self.requested_target_ids.iter().map(String::as_str))
            || self.steps.is_empty()
            || self.steps.len() > MAXIMUM_BATCH_STEPS
            || !all_unique(step_ids)
            || self.events.len() > MAXIMUM_BATCH_EVENTS
            || self.draft.id != self.project_id
            || self.consent_at_unix_ms == 0
            || self.updated_at_unix_ms < self.consent_at_unix_ms
            || self
                .user_ideas
                .as_ref()
                .is_some_and(|value| validate_user_ideas(value).is_err())
            || self
                .error
                .as_ref()
                .is_some_and(|value| value.trim().is_empty() || value.chars().count() > 2_000)
        {
            return Err("批量制作记录无效。".into());
        }
        for step in &self.steps {
            let expected_id = batch_step(step.kind, &step.target_id).id;
            if step.kind == StoryMediaBatchKind::Pipeline
                || step.id != expected_id
                || step.target_id.is_empty()
                || step.target_id.len() > 1_024
                || step
                    .progress_status
                    .as_ref()
                    .is_some_and(|value| value.trim().is_empty() || value.chars().count() > 128)
                || step
                    .generation_intent_id
                    .as_ref()
                    .is_some_and(|value| Uuid::parse_str(value).is_err())
                || step
                    .provider_job_id
                    .as_ref()
                    .is_some_and(|value| value.trim().is_empty() || value.len() > 1_024)
            {
                return Err("批量制作记录无效。".into());
            }
        }
        if self.events.iter().any(|event| {
            Uuid::parse_str(&event.id).is_err()
                || event.date_unix_ms == 0
                || event.detail.trim().is_empty()
                || event.detail.chars().count() > 1_000
        }) {
            return Err("批量制作记录无效。".into());
        }
        self.draft.validate()
    }

    pub(super) fn snapshot(&self, owner_user_id: &str) -> StoryMediaBatchSnapshot {
        StoryMediaBatchSnapshot {
            id: self.id.clone(),
            owner_user_id: owner_user_id.to_owned(),
            project_id: self.project_id.clone(),
            kind: self.kind,
            status: self.status,
            steps: self
                .steps
                .iter()
                .map(|step| StoryMediaBatchStoredStepSnapshot {
                    id: step.id.clone(),
                    kind: step.kind,
                    target_id: step.target_id.clone(),
                    completed: step.completed,
                    progress_status: step.progress_status.clone(),
                })
                .collect(),
            events: self
                .events
                .iter()
                .map(|event| StoryMediaBatchEventSnapshot {
                    id: event.id.clone(),
                    date_unix_ms: event.date_unix_ms,
                    detail: event.detail.clone(),
                })
                .collect(),
            consent_at_unix_ms: self.consent_at_unix_ms,
            updated_at_unix_ms: self.updated_at_unix_ms,
            error: self.error.clone(),
        }
    }

    pub(super) fn is_finished(&self) -> bool {
        matches!(
            self.status,
            StoryMediaBatchStatus::Completed | StoryMediaBatchStatus::Abandoned
        )
    }

    pub(super) fn abandon(
        &mut self,
        current: StoryProject,
        now_unix_ms: u64,
    ) -> Result<(), String> {
        if self.is_finished() || current.id != self.project_id {
            return Err("制作批次已经结束或项目身份不匹配。".into());
        }
        let current_fingerprint = project_fingerprint(&current)?;
        let draft_fingerprint = project_fingerprint(&self.draft)?;
        if current_fingerprint != self.expected_project_fingerprint
            && current_fingerprint != draft_fingerprint
        {
            return Err("项目已被修改，不能结束旧制作批次。".into());
        }
        let image_intents = self
            .steps
            .iter()
            .filter(|step| step.kind != StoryMediaBatchKind::Videos)
            .filter_map(|step| step.generation_intent_id.as_deref())
            .collect::<HashSet<_>>();
        let mut draft = current;
        for resource in draft
            .characters
            .iter_mut()
            .map(|value| &mut value.media)
            .chain(draft.scenes.iter_mut().map(|value| &mut value.media))
            .chain(draft.props.iter_mut().map(|value| &mut value.media))
        {
            if resource
                .generation_attempt_id
                .as_deref()
                .is_some_and(|id| image_intents.contains(id))
            {
                resource.generation_attempt_id = None;
            }
        }
        for segment in &mut draft.segments {
            if segment
                .first_frames
                .generation_attempt_id
                .as_deref()
                .is_some_and(|id| image_intents.contains(id))
            {
                segment.first_frames.generation_attempt_id = None;
            }
            if segment
                .last_frames
                .generation_attempt_id
                .as_deref()
                .is_some_and(|id| image_intents.contains(id))
            {
                segment.last_frames.generation_attempt_id = None;
            }
        }
        draft.validate()?;
        self.draft = draft;
        self.status = StoryMediaBatchStatus::Abandoned;
        self.error = None;
        self.events.push(StoryMediaBatchEvent {
            id: Uuid::new_v4().to_string(),
            date_unix_ms: now_unix_ms,
            detail: "用户核对后结束本批，保留已有结果及视频任务".into(),
        });
        self.updated_at_unix_ms = now_unix_ms.max(self.updated_at_unix_ms);
        Ok(())
    }
}

pub(super) fn batch_owner_hash(owner_user_id: &str) -> Result<String, String> {
    let owner = owner_user_id.trim();
    if owner.is_empty() || owner.chars().count() > 1_024 {
        return Err("批量制作账号无效。".into());
    }
    Ok(format!("{:x}", Sha256::digest(owner.as_bytes())))
}
