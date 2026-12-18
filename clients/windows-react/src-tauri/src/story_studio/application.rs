#![cfg_attr(not(test), allow(dead_code))]

mod editing;
pub(super) use editing::*;
mod images;
pub(super) use images::*;
mod video;
pub(super) use video::*;

use serde::Deserialize;
use uuid::Uuid;

use crate::authentication::GatewayModelConfig;

use super::{
    domain::{
        apply_segment_edit, attach_imported_image, clear_confirmed_last_frame, confirm_image,
        confirm_latest_frames, confirm_latest_resource_images, update_resource_prompt,
        StoryFrameRole, StoryImage, StoryImageCollection, StoryImageTarget, StoryModelSelection,
        StoryProject, StorySegment, StorySegmentEdit, StorySegmentKind, StorySourceRange,
        StoryVideo, StoryVideoAttempt, StoryVideoGuidanceMode, STORY_SCHEMA_VERSION,
    },
    planning::project_fingerprint,
};

const DEFAULT_STORY_STYLE: &str = "自然光，电影感，保持角色外观、服装与场景一致";
const DEFAULT_STORY_RATIO: &str = "16:9";

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryModelSelectionInput {
    pub text_model_id: String,
    pub image_model_id: String,
    pub video_model_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryProjectCreationInput {
    pub title: String,
    pub description: String,
    pub models: StoryModelSelectionInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryProjectSettingsInput {
    pub project_id: String,
    pub title: String,
    pub description: String,
    pub models: StoryModelSelectionInput,
}

/// Narrow source-editor intent. React never submits a persisted StoryProject, so native-only
/// media/provider identities and schema metadata remain owned by the canonical Rust project.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryProjectSourceInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub source: String,
    pub style: String,
    pub ratio: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryResourcePromptInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub resource_id: String,
    pub prompt: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StorySegmentEditInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub segment: StorySegmentEdit,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StorySegmentDurationInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub segment_id: String,
    pub seconds: u8,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum StorySegmentStructureOperation {
    Add,
    Delete,
    Move,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StorySegmentStructureMutation {
    pub operation: StorySegmentStructureOperation,
    pub segment_id: Option<String>,
    pub offset: Option<i8>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StorySegmentStructureInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub mutation: StorySegmentStructureMutation,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum StoryFrameRoleInput {
    First,
    Last,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryImageConfirmationInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub resource_id: Option<String>,
    pub segment_id: Option<String>,
    pub frame_role: Option<StoryFrameRoleInput>,
    pub image_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryLastFrameClearInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub segment_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryLatestResourceImagesInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub resource_ids: Vec<String>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryLatestFramesInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub segment_id: String,
    pub use_confirmed_last_frame_for_video: bool,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryImageImportInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub resource_id: Option<String>,
    pub segment_id: Option<String>,
    pub frame_role: Option<StoryFrameRoleInput>,
    pub confirms_imported_image: bool,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryImageRetryInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub resource_id: Option<String>,
    pub segment_id: Option<String>,
    pub frame_role: Option<StoryFrameRoleInput>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryAssetImageGenerationInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub resource_id: String,
    pub user_ideas: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryFrameImageGenerationInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub segment_id: String,
    pub frame_role: StoryFrameRoleInput,
    pub reference_resource_ids: Vec<String>,
    pub user_ideas: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryVideoGenerationStartInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub segment_id: String,
    pub size: String,
    pub user_ideas: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryVideoGenerationPollInput {
    pub project_id: String,
    pub segment_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryVideoGuidanceInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub segment_id: String,
    pub mode: StoryVideoGuidanceMode,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryCompletedVideoArchiveInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub segment_id: String,
    pub use_source_video: bool,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryVideoRetryInput {
    pub project_id: String,
    pub base_fingerprint: String,
    pub segment_id: String,
}

pub(super) fn make_story_project(
    input: StoryProjectCreationInput,
    owner_user_id: &str,
    available_models: &[GatewayModelConfig],
    now_unix_ms: u64,
) -> Result<StoryProject, String> {
    let project = StoryProject {
        id: Uuid::new_v4().to_string(),
        version: STORY_SCHEMA_VERSION,
        title: input.title.trim().to_owned(),
        description: input.description.trim().to_owned(),
        models: validated_model_selection(input.models, owner_user_id, available_models)?,
        source: String::new(),
        style: DEFAULT_STORY_STYLE.into(),
        ratio: DEFAULT_STORY_RATIO.into(),
        summary: String::new(),
        characters: Vec::new(),
        scenes: Vec::new(),
        props: Vec::new(),
        segments: Vec::new(),
        relations: Vec::new(),
        created_at_unix_ms: now_unix_ms,
        updated_at_unix_ms: now_unix_ms,
    };
    project.validate()?;
    Ok(project)
}

fn require_story_fingerprint(
    project: &StoryProject,
    project_id: &str,
    base_fingerprint: &str,
) -> Result<(), String> {
    if project_id != project.id
        || base_fingerprint.is_empty()
        || project_fingerprint(project)? != base_fingerprint
    {
        Err("剧情项目已被修改，请重新打开后再保存。".into())
    } else {
        Ok(())
    }
}

pub(super) fn apply_story_latest_resource_images(
    project: &mut StoryProject,
    input: StoryLatestResourceImagesInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    let mut next = confirm_latest_resource_images(project, &input.resource_ids)?
        .ok_or_else(|| "剧情素材确认状态没有变化。".to_owned())?;
    next.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    *project = next;
    Ok(())
}

pub(super) fn apply_story_latest_frames(
    project: &mut StoryProject,
    input: StoryLatestFramesInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    let mut next = confirm_latest_frames(
        project,
        &input.segment_id,
        input.use_confirmed_last_frame_for_video,
    )?
    .ok_or_else(|| "剧情帧确认状态没有变化。".to_owned())?;
    next.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    *project = next;
    Ok(())
}

pub(super) fn apply_story_image_import(
    project: &mut StoryProject,
    input: StoryImageImportInput,
    filename: String,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    let target = match (input.resource_id, input.segment_id, input.frame_role) {
        (Some(resource_id), None, None) => StoryImageTarget::Resource { resource_id },
        (None, Some(segment_id), Some(role)) => StoryImageTarget::Frame {
            segment_id,
            role: match role {
                StoryFrameRoleInput::First => StoryFrameRole::First,
                StoryFrameRoleInput::Last => StoryFrameRole::Last,
            },
        },
        _ => return Err("剧情图片导入目标无效。".into()),
    };
    let image = StoryImage {
        id: Uuid::new_v4().to_string(),
        filename,
        mime_type: "image/png".into(),
        source_resource_id: None,
        generation_attempt_id: None,
        provider_result_id: None,
        provider_asset_id: None,
        derived_from_video_job_id: None,
    };
    let mut next = attach_imported_image(project, &target, image, input.confirms_imported_image)?;
    next.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    *project = next;
    Ok(())
}

pub(super) fn archive_completed_story_video(
    project: &mut StoryProject,
    input: StoryCompletedVideoArchiveInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    let segment = project
        .segments
        .iter_mut()
        .find(|segment| segment.id == input.segment_id)
        .ok_or_else(|| "剧情分段已不存在，请刷新后重试。".to_owned())?;
    let video = segment
        .video
        .take()
        .ok_or_else(|| "当前分段没有可归档的完成视频。".to_owned())?;
    if !segment
        .archived_videos
        .iter()
        .any(|existing| existing.job_id == video.job_id)
    {
        segment.archived_videos.push(video);
    }
    if let Some(attempt) = segment.attempt.take() {
        if !segment
            .previous_attempts
            .iter()
            .any(|existing| existing.id == attempt.id)
        {
            segment.previous_attempts.push(attempt);
        }
    }
    segment.actual_video_last_frame_id = None;
    segment.error = None;
    segment.video_guidance_mode = if input.use_source_video {
        StoryVideoGuidanceMode::SourceVideo
    } else if segment.last_frames.confirmed_image_id.is_some() {
        StoryVideoGuidanceMode::FirstAndLastFrames
    } else {
        StoryVideoGuidanceMode::FirstFrame
    };
    project.reconcile_inherited_first_frames();
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

pub(super) fn allow_story_video_retry(
    project: &mut StoryProject,
    input: StoryVideoRetryInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    let segment = project
        .segments
        .iter_mut()
        .find(|segment| segment.id == input.segment_id)
        .filter(|segment| segment.video.is_none())
        .ok_or_else(|| "当前分段不能解锁视频重试。".to_owned())?;
    let attempt = segment
        .attempt
        .take()
        .ok_or_else(|| "当前分段没有需要核对的视频任务。".to_owned())?;
    if !segment
        .previous_attempts
        .iter()
        .any(|previous| previous.id == attempt.id)
    {
        segment.previous_attempts.push(attempt);
    }
    segment.error = None;
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

fn validated_model_selection(
    input: StoryModelSelectionInput,
    owner_user_id: &str,
    available_models: &[GatewayModelConfig],
) -> Result<StoryModelSelection, String> {
    eligible_model(&input.text_model_id, owner_user_id, available_models)?;
    eligible_model(&input.image_model_id, owner_user_id, available_models)?;
    let video = eligible_model(&input.video_model_id, owner_user_id, available_models)?;
    Ok(StoryModelSelection {
        text_model_id: input.text_model_id,
        image_model_id: input.image_model_id,
        video_model_id: input.video_model_id,
        supported_video_durations: Some(video_durations(&video.model)),
    })
}

fn eligible_model<'a>(
    model_id: &str,
    owner_user_id: &str,
    available_models: &'a [GatewayModelConfig],
) -> Result<&'a GatewayModelConfig, String> {
    available_models
        .iter()
        .find(|model| {
            model.id == model_id
                && model.owner_user_id == owner_user_id
                && model.enabled
                && model.has_api_key
        })
        .ok_or_else(|| "所选模型已不可用，请刷新模型列表并重新选择。".into())
}

fn video_durations(model_name: &str) -> Vec<u8> {
    let value = model_name.trim().to_ascii_lowercase();
    match value.as_str() {
        "minimax-h3" => (4..=15).collect(),
        "minimax-h3-max" => (5..=15).collect(),
        _ if value.contains("seedance-2-5") || value.contains("seedance-2.5") => (4..=30).collect(),
        _ if value.contains("seedance-2-0") || value.contains("seedance-2.0") => (4..=15).collect(),
        _ => vec![4, 8, 12],
    }
}

fn has_unresolved_video(project: &StoryProject) -> bool {
    project
        .segments
        .iter()
        .any(|segment| segment.attempt.is_some() && segment.video.is_none())
}

fn has_unresolved_image(project: &StoryProject) -> bool {
    project
        .characters
        .iter()
        .any(|value| value.media.generation_attempt_id.is_some())
        || project
            .scenes
            .iter()
            .any(|value| value.media.generation_attempt_id.is_some())
        || project
            .props
            .iter()
            .any(|value| value.media.generation_attempt_id.is_some())
        || project.segments.iter().any(|value| {
            value.first_frames.generation_attempt_id.is_some()
                || value.last_frames.generation_attempt_id.is_some()
        })
}

#[cfg(test)]
pub(super) fn default_story_style() -> &'static str {
    DEFAULT_STORY_STYLE
}
