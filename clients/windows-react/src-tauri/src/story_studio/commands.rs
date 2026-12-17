#![cfg_attr(not(test), allow(dead_code))]

mod batch;
pub(crate) use batch::*;
mod editing;
pub(crate) use editing::*;
mod generation;
pub(crate) use generation::*;
mod planning;
pub(crate) use planning::*;

use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use tauri::{AppHandle, Emitter, State};

use crate::{
    authentication::AuthenticationManager,
    host_lifecycle::validate_owner,
    machine_resource_governor::{
        MachineResourceGovernor, MachineResourceKind, MachineResourcePriority,
    },
    media_studio::{MediaStudioManager, StoryVideoPollOutcome},
};

use super::{
    application::{
        StoryAssetImageGenerationInput, StoryCompletedVideoArchiveInput,
        StoryFrameImageGenerationInput, StoryImageConfirmationInput, StoryImageImportInput,
        StoryImageRetryInput, StoryLastFrameClearInput, StoryLatestFramesInput,
        StoryLatestResourceImagesInput, StoryProjectCreationInput, StoryProjectSettingsInput,
        StoryProjectSourceInput, StoryResourcePromptInput, StorySegmentDurationInput,
        StorySegmentEditInput, StorySegmentStructureInput, StoryVideoGenerationPollInput,
        StoryVideoGenerationStartInput, StoryVideoGuidanceInput, StoryVideoRetryInput,
    },
    batch::{
        batch_owner_hash, prepare_media_batch, preview_media_batch, StoryMediaBatchExecutionMode,
        StoryMediaBatchHistoryPage, StoryMediaBatchKind, StoryMediaBatchPreviewInput,
        StoryMediaBatchPreviewResult, StoryMediaBatchRecord, StoryMediaBatchSnapshot,
        StoryMediaBatchStartInput,
    },
    batch_execution::{StoryMediaBatchExecutionOutcome, StoryMediaBatchRuntime},
    media::StoryStudioManager,
    planning::{project_fingerprint, StoryPlanningRunSnapshot, StoryPlanningStage},
    projection::StoryProjectSnapshot,
    runtime::{abandon_run, StoryPlanningOutcome, StoryPlanningRuntime},
    store::{StoryPlanningHistoryPage, StoryProjectCursor, StoryProjectPage},
};

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryMediaBatchPreviewCommandInput {
    owner_user_id: String,
    presentation_id: String,
    preview: StoryMediaBatchPreviewInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryMediaBatchHistoryInput {
    owner_user_id: String,
    presentation_id: String,
    project_id: String,
    after: Option<StoryProjectCursor>,
    limit: Option<usize>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryMediaBatchStartCommandInput {
    owner_user_id: String,
    presentation_id: String,
    request: StoryMediaBatchStartInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryMediaBatchIdentityInput {
    owner_user_id: String,
    presentation_id: String,
    project_id: String,
    batch_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryCatalogInput {
    owner_user_id: String,
    presentation_id: String,
    after: Option<StoryProjectCursor>,
    limit: Option<usize>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryProjectReadInput {
    owner_user_id: String,
    presentation_id: String,
    project_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryProjectCreateCommandInput {
    owner_user_id: String,
    presentation_id: String,
    project: StoryProjectCreationInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryProjectSettingsCommandInput {
    owner_user_id: String,
    presentation_id: String,
    change: StoryProjectSettingsInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryProjectSourceCommandInput {
    owner_user_id: String,
    presentation_id: String,
    edit: StoryProjectSourceInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryResourcePromptCommandInput {
    owner_user_id: String,
    presentation_id: String,
    edit: StoryResourcePromptInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StorySegmentEditCommandInput {
    owner_user_id: String,
    presentation_id: String,
    edit: StorySegmentEditInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StorySegmentDurationCommandInput {
    owner_user_id: String,
    presentation_id: String,
    change: StorySegmentDurationInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StorySegmentStructureCommandInput {
    owner_user_id: String,
    presentation_id: String,
    edit: StorySegmentStructureInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryImageConfirmationCommandInput {
    owner_user_id: String,
    presentation_id: String,
    confirmation: StoryImageConfirmationInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryLastFrameClearCommandInput {
    owner_user_id: String,
    presentation_id: String,
    change: StoryLastFrameClearInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryLatestResourceImagesCommandInput {
    owner_user_id: String,
    presentation_id: String,
    confirmation: StoryLatestResourceImagesInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryLatestFramesCommandInput {
    owner_user_id: String,
    presentation_id: String,
    confirmation: StoryLatestFramesInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryLocalImageImportCommandInput {
    owner_user_id: String,
    presentation_id: String,
    import: StoryImageImportInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryImageRetryCommandInput {
    owner_user_id: String,
    presentation_id: String,
    target: StoryImageRetryInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryHistoryImageImportCommandInput {
    owner_user_id: String,
    presentation_id: String,
    record_id: String,
    content_token: String,
    import: StoryImageImportInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryAssetImageGenerationCommandInput {
    owner_user_id: String,
    presentation_id: String,
    request: StoryAssetImageGenerationInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryFrameImageGenerationCommandInput {
    owner_user_id: String,
    presentation_id: String,
    request: StoryFrameImageGenerationInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryVideoGenerationStartCommandInput {
    owner_user_id: String,
    presentation_id: String,
    request: StoryVideoGenerationStartInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryVideoGenerationPollCommandInput {
    owner_user_id: String,
    presentation_id: String,
    request: StoryVideoGenerationPollInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryVideoGuidanceCommandInput {
    owner_user_id: String,
    presentation_id: String,
    change: StoryVideoGuidanceInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryCompletedVideoArchiveCommandInput {
    owner_user_id: String,
    presentation_id: String,
    change: StoryCompletedVideoArchiveInput,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryVideoRetryCommandInput {
    owner_user_id: String,
    presentation_id: String,
    change: StoryVideoRetryInput,
}

#[derive(Clone, Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryVideoGenerationCommandOutcome {
    project: StoryProjectSnapshot,
    status: String,
    percent: Option<f64>,
    terminal: bool,
}

#[derive(Clone, Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryDirectVideoQueueOutcome {
    project: StoryProjectSnapshot,
    completed_target_ids: Vec<String>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryPresentationInput {
    owner_user_id: String,
    presentation_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryPlanningStartInput {
    owner_user_id: String,
    presentation_id: String,
    project_id: String,
    stage: StoryPlanningStage,
    target_ids: Vec<String>,
    user_ideas: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryPlanningResumeInput {
    owner_user_id: String,
    presentation_id: String,
    project_id: String,
    run_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryPlanningAbandonInput {
    owner_user_id: String,
    presentation_id: String,
    project_id: String,
    run_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct StoryPlanningHistoryInput {
    owner_user_id: String,
    presentation_id: String,
    project_id: String,
    after: Option<StoryProjectCursor>,
    limit: Option<usize>,
}

#[tauri::command]
pub(crate) async fn load_story_planning_history(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryPlanningHistoryInput,
) -> Result<StoryPlanningHistoryPage, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    validate_planning_presentation(
        &manager,
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.project_id,
    )
    .await?;
    let store = manager.store();
    let owner = input.owner_user_id;
    let load_owner = owner.clone();
    let presentation = input.presentation_id;
    let project_id = input.project_id;
    let load_project_id = project_id.clone();
    let mut page = tauri::async_runtime::spawn_blocking(move || {
        store.load_planning_history(
            &load_owner,
            &load_project_id,
            input.after,
            input.limit.unwrap_or(20),
        )
    })
    .await
    .map_err(|_| "剧情规划历史读取任务异常退出。".to_owned())??;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    if page.recovered_project.is_some() {
        page.recovered_project =
            Some(present_project(&manager, &owner, generation, &presentation, &project_id).await?);
    }
    Ok(page)
}

#[tauri::command]
pub(crate) async fn load_story_projects(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryCatalogInput,
) -> Result<StoryProjectPage, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let work = manager.inner().clone();
    let owner = input.owner_user_id;
    let load_owner = owner.clone();
    let presentation_id = input.presentation_id;
    let after = input.after;
    let limit = input.limit.unwrap_or(40);
    let loaded = tauri::async_runtime::spawn_blocking(move || {
        work.present_page(&load_owner, generation, &presentation_id, after, limit)
    })
    .await
    .map_err(|_| "剧情项目目录读取任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    loaded
}

#[tauri::command]
pub(crate) async fn load_story_project(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryProjectReadInput,
) -> Result<StoryProjectSnapshot, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let work = manager.inner().clone();
    let owner = input.owner_user_id;
    let load_owner = owner.clone();
    let presentation_id = input.presentation_id;
    let project_id = input.project_id;
    let loaded = tauri::async_runtime::spawn_blocking(move || {
        work.present_project(&load_owner, generation, &presentation_id, &project_id)
    })
    .await
    .map_err(|_| "剧情项目读取任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    loaded
}
