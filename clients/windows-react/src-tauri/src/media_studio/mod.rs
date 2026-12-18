mod history;
mod provider;
mod reference;
mod video_history;
mod video_input;
mod video_job;
mod video_provider;
mod workflow;

mod preview;
mod story_image;
mod story_video;
#[cfg(test)]
use preview::media_preview_response;
mod cleanup;
use cleanup::*;
mod history_commands;
pub(crate) use history_commands::*;
mod input_commands;
pub(crate) use input_commands::*;
mod video_commands;
pub(crate) use video_commands::*;

use serde::{Deserialize, Serialize};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::{atomic::Ordering, Arc, Mutex},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tauri::{http, State};
use uuid::Uuid;

use crate::{
    app_data_maintenance::try_remove_stale_owned_directory_tree,
    app_owned_export::try_remove_stale_owned_file,
    authentication::{AuthenticationManager, GatewayModelConfig},
    host_lifecycle::validate_owner,
    machine_resource_governor::{
        MachineResourceGovernor, MachineResourceKind, MachineResourcePriority,
    },
};
use history::{
    ImageGenerationOutcome, ImageHistoryCursor, ImageHistoryItem, ImageHistoryPage,
    MediaStudioHistoryStore,
};
use provider::{
    make_provider_request, parse_provider_response, provider_error_detail, resolve_image_model,
    ImageGenerationRequest,
};
use reference::{
    MediaImageReferenceDraft, MediaImageReferenceImportResult, MediaImageReferenceVault,
};
use video_history::{
    MediaStudioVideoHistoryStore, VideoHistoryCursor, VideoHistoryItem, VideoHistoryPage,
};
use video_input::{MediaVideoAudioDraft, MediaVideoInputVault};
use video_job::{
    MediaStudioVideoJobRegistry, MediaStudioVideoJobSnapshot, VideoPollStart, VideoPollWork,
};
use video_provider::{
    make_video_create_request, make_video_result, parse_video_job, parse_video_job_with_fallback,
    resolve_video_model, video_content_endpoint, video_job_endpoint, VideoGenerationRequest,
    VideoInput, VideoReferencePurpose, MAXIMUM_VIDEO_BYTES, MAXIMUM_VIDEO_JOB_RESPONSE_BYTES,
};
use workflow::MediaWorkflow;
pub(crate) use workflow::{
    delete_media_studio_workflow, list_media_studio_workflows, run_media_studio_workflow,
    save_media_studio_workflow, MediaStudioWorkflowStore,
};

const MAXIMUM_PROVIDER_RESPONSE_BYTES: usize = 48 * 1_024 * 1_024;
const MAXIMUM_IMAGE_REFERENCES: usize = 8;
const STALE_HISTORY_TEMPORARY_AGE: Duration = Duration::from_secs(24 * 60 * 60);
const MAXIMUM_HISTORY_CLEANUP_ENTRIES_PER_ROOT: usize = 10_000;
const MAXIMUM_HISTORY_CLEANUP_TREE_ENTRIES: usize = 20_000;

#[derive(Clone)]
pub(crate) struct MediaStudioManager {
    history: MediaStudioHistoryStore,
    video_history: MediaStudioVideoHistoryStore,
    workflows: MediaStudioWorkflowStore,
    provider_client: reqwest::Client,
    preview_session: Arc<Mutex<Option<MediaPreviewSession>>>,
    references: MediaImageReferenceVault,
    video_inputs: MediaVideoInputVault,
    video_jobs: MediaStudioVideoJobRegistry,
}

pub(crate) struct StoryGeneratedImage {
    pub bytes: Vec<u8>,
    pub provider_result_id: String,
    pub provider_asset_id: String,
}

#[derive(Clone)]
pub(crate) struct StoryImageReference {
    pub name: String,
    pub mime_type: String,
    pub bytes: Vec<u8>,
}

pub(crate) struct StoryVideoMediaInput {
    pub mime_type: String,
    pub bytes: Vec<u8>,
}

#[derive(Clone, Copy)]
pub(crate) enum StoryVideoReferencePurpose {
    Reference,
    Edit,
    Extend,
}

pub(crate) struct StoryVideoProviderRequest {
    pub model_config_id: String,
    pub prompt: String,
    pub size: String,
    pub seconds: u8,
    pub ratio: String,
    pub first_frame: Option<StoryVideoMediaInput>,
    pub last_frame: Option<StoryVideoMediaInput>,
    pub reference_video: Option<StoryVideoMediaInput>,
    pub reference_purpose: StoryVideoReferencePurpose,
    pub attempt_id: String,
}

pub(crate) struct StorySubmittedVideoJob {
    pub job_id: String,
    pub status: String,
    pub percent: Option<f64>,
}

pub(crate) enum StoryVideoPollOutcome {
    Waiting {
        job_id: String,
        status: String,
        percent: Option<f64>,
    },
    Completed {
        job_id: String,
        model_name: String,
        bytes: Vec<u8>,
    },
    Failed {
        message: String,
    },
}

pub(crate) struct StoryVideoProviderError {
    pub message: String,
    pub request_may_have_been_submitted: bool,
}

#[derive(Clone)]
struct MediaPreviewSession {
    owner_hash: String,
    authentication_generation: u64,
    token: String,
}

impl MediaStudioManager {
    pub(crate) fn new(app_data_directory: PathBuf) -> Result<Self, String> {
        let provider_client = reqwest::Client::builder()
            .connect_timeout(std::time::Duration::from_secs(10))
            .timeout(std::time::Duration::from_secs(10 * 60))
            .build()
            .map_err(|_| "无法初始化图片生成网络客户端。".to_owned())?;
        Ok(Self {
            history: MediaStudioHistoryStore::new(app_data_directory.clone())?,
            video_history: MediaStudioVideoHistoryStore::new(app_data_directory.clone()),
            workflows: MediaStudioWorkflowStore::new(app_data_directory.clone())?,
            provider_client,
            preview_session: Arc::new(Mutex::new(None)),
            references: MediaImageReferenceVault::new(
                app_data_directory
                    .join("MediaStudio")
                    .join("ReferenceVault"),
            )?,
            video_inputs: MediaVideoInputVault::new(
                app_data_directory
                    .join("MediaStudio")
                    .join("VideoInputVault"),
            )?,
            video_jobs: MediaStudioVideoJobRegistry::new(app_data_directory),
        })
    }

    pub(crate) fn from_runtime() -> Result<Self, String> {
        let app_data_directory = dirs::data_local_dir()
            .ok_or_else(|| "无法定位应用数据目录。".to_owned())?
            .join("com.chatos.windows");
        Self::new(app_data_directory)
    }

    pub(crate) async fn cleanup_stale_temporaries(&self) -> usize {
        let image_accounts = self.history.temporary_cleanup_root();
        let video_accounts = self.video_history.temporary_cleanup_root();
        let workflow_accounts = self.workflows.temporary_cleanup_root();
        tauri::async_runtime::spawn_blocking(move || {
            let cutoff = SystemTime::now()
                .checked_sub(STALE_HISTORY_TEMPORARY_AGE)
                .unwrap_or(UNIX_EPOCH);
            cleanup_history_temporaries(&image_accounts, &video_accounts, cutoff)
                .saturating_add(cleanup_workflow_temporaries(&workflow_accounts, cutoff))
        })
        .await
        .unwrap_or_default()
    }

    fn activate_session(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
    ) -> Result<String, String> {
        let owner_hash = history::owner_hash(owner_user_id);
        let mut session = self
            .preview_session
            .lock()
            .map_err(|_| "图片预览状态不可用。".to_owned())?;
        if let Some(active) = session.as_ref() {
            if active.owner_hash == owner_hash
                && active.authentication_generation == authentication_generation
            {
                return Ok(active.token.clone());
            }
        }
        self.references.reset();
        self.video_inputs.reset();
        self.video_jobs.reset();
        let token = Uuid::new_v4().to_string();
        *session = Some(MediaPreviewSession {
            owner_hash,
            authentication_generation,
            token: token.clone(),
        });
        Ok(token)
    }

    pub(crate) fn reset(&self) {
        if let Ok(mut session) = self.preview_session.lock() {
            *session = None;
        }
        self.references.reset();
        self.video_inputs.reset();
        self.video_jobs.reset();
    }

    pub(crate) fn list_workflows(&self, owner_user_id: &str) -> Result<Vec<MediaWorkflow>, String> {
        self.workflows.list(owner_user_id)
    }

    pub(crate) fn save_workflow(
        &self,
        owner_user_id: &str,
        workflow: &MediaWorkflow,
    ) -> Result<bool, String> {
        self.workflows.save(owner_user_id, workflow)
    }

    pub(crate) fn delete_workflow(
        &self,
        owner_user_id: &str,
        workflow_id: &str,
    ) -> Result<(), String> {
        self.workflows.delete(owner_user_id, workflow_id)
    }

    fn present_history_item(
        &self,
        mut item: ImageHistoryItem,
        preview_session_token: &str,
    ) -> ImageHistoryItem {
        for asset in &mut item.images {
            asset.preview_url = Some(media_preview_url(
                preview_session_token,
                &item.id,
                &asset.content_token,
            ));
        }
        item
    }

    fn present_video_history_item(
        &self,
        mut item: VideoHistoryItem,
        preview_session_token: &str,
    ) -> VideoHistoryItem {
        item.preview_url = Some(media_preview_url(
            preview_session_token,
            &item.id,
            &item.content_token,
        ));
        item
    }
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaStudioImageGenerationRequest {
    presentation_id: String,
    model_config_id: String,
    prompt: String,
    size: Option<String>,
    count: u8,
    #[serde(default)]
    reference_image_ids: Vec<String>,
    client_request_id: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaStudioVideoGenerationRequest {
    presentation_id: String,
    model_config_id: String,
    prompt: String,
    size: String,
    seconds: u8,
    ratio: String,
    input_image_id: Option<String>,
    reference_audio_id: Option<String>,
    client_request_id: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaStudioReferenceSelectionInput {
    owner_user_id: String,
    presentation_id: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaStudioReferenceDiscardInput {
    owner_user_id: String,
    presentation_id: String,
    reference_ids: Vec<String>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaStudioVideoAudioDiscardInput {
    owner_user_id: String,
    presentation_id: String,
    reference_audio_id: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaStudioVideoJobInput {
    owner_user_id: String,
    presentation_id: String,
    job_id: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaStudioHistoryReferenceInput {
    record_id: String,
    content_token: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaStudioHistoryReferenceSelectionInput {
    owner_user_id: String,
    presentation_id: String,
    assets: Vec<MediaStudioHistoryReferenceInput>,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MediaStudioModelOption {
    id: String,
    name: String,
    provider: String,
    model_name: String,
    workload: MediaStudioModelWorkload,
    enabled: bool,
    task_enabled: bool,
    has_api_key: bool,
    supports_image_input: bool,
}

#[derive(Clone, Copy, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum MediaStudioModelWorkload {
    Chat,
    Image,
    Video,
}

impl From<chatos_service_runtime::model_workload::ModelWorkload> for MediaStudioModelWorkload {
    fn from(value: chatos_service_runtime::model_workload::ModelWorkload) -> Self {
        use chatos_service_runtime::model_workload::ModelWorkload;
        match value {
            ModelWorkload::Chat => Self::Chat,
            ModelWorkload::Image => Self::Image,
            ModelWorkload::Video => Self::Video,
        }
    }
}

#[tauri::command]
pub(crate) async fn generate_media_studio_image(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    owner_user_id: String,
    request: MediaStudioImageGenerationRequest,
) -> Result<ImageGenerationOutcome, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let preview_session_token = manager.activate_session(&owner_user_id, generation)?;
    let references = manager.references.clone();
    let reference_owner = owner_user_id.clone();
    let reference_presentation = request.presentation_id.clone();
    let reference_ids = request.reference_image_ids.clone();
    let reference_images = tauri::async_runtime::spawn_blocking(move || {
        references.resolve(
            &reference_owner,
            generation,
            &reference_presentation,
            &reference_ids,
        )
    })
    .await
    .map_err(|_| "参考图读取任务异常退出。".to_owned())??;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let provider_request_input = ImageGenerationRequest {
        model_config_id: request.model_config_id.clone(),
        prompt: request.prompt.clone(),
        size: request.size.clone(),
        count: request.count,
        reference_images,
        client_request_id: request.client_request_id.clone(),
    };
    let mut models = authentication
        .resolved_models_for_owner(&owner_user_id, vec![request.model_config_id.clone()])
        .await
        .map_err(|error| error.message)?;
    if models.len() != 1 {
        return Err("所选模型已不可用。".into());
    }
    let runtime = resolve_image_model(&owner_user_id, &request.model_config_id, models.remove(0))?;
    authentication.save_model_credential(
        &owner_user_id,
        &runtime.model_config_id,
        &runtime.api_key,
    )?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let provider_request = make_provider_request(&runtime, &provider_request_input)?;
    let response = manager
        .provider_client
        .post(provider_request.url)
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::CONTENT_TYPE, provider_request.content_type)
        .bearer_auth(&runtime.api_key)
        .body(provider_request.body)
        .send()
        .await
        .map_err(|_| "无法连接图片模型服务。".to_owned())?;
    let status = response.status();
    let body = read_provider_response(response).await?;
    if !status.is_success() {
        return Err(format!(
            "模型请求失败（HTTP {}）：{}",
            status.as_u16(),
            provider_error_detail(&body, &runtime.api_key)
        ));
    }
    let result = parse_provider_response(&provider_request_input, &runtime, &body)?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    Ok(persist_generation_result(
        &manager,
        &owner_user_id,
        request.prompt.trim(),
        result,
        &preview_session_token,
    )
    .await)
}

async fn persist_generation_result(
    manager: &MediaStudioManager,
    owner_user_id: &str,
    prompt: &str,
    result: provider::ImageGenerationResult,
    preview_session_token: &str,
) -> ImageGenerationOutcome {
    match manager
        .history
        .persist_image(owner_user_id, prompt, &result)
        .await
    {
        Ok(item) => ImageGenerationOutcome::Saved {
            item: manager.present_history_item(item, preview_session_token),
        },
        Err(persistence_error_message) => ImageGenerationOutcome::GeneratedWithoutPersistence {
            result,
            persistence_error_message,
        },
    }
}

pub(crate) fn media_studio_protocol(
    manager: MediaStudioManager,
    request: http::Request<Vec<u8>>,
) -> http::Response<Vec<u8>> {
    manager.protocol_response(request)
}

fn story_video_input(input: StoryVideoMediaInput) -> VideoInput {
    VideoInput {
        mime_type: input.mime_type,
        bytes: input.bytes,
    }
}

fn media_preview_url(session_token: &str, record_id: &str, content_token: &str) -> String {
    #[cfg(target_os = "windows")]
    {
        format!("http://chatos-media.localhost/{session_token}/{record_id}/{content_token}")
    }
    #[cfg(not(target_os = "windows"))]
    {
        format!("chatos-media://localhost/{session_token}/{record_id}/{content_token}")
    }
}

fn media_reference_preview_url(session_token: &str, presentation_id: &str, token: &str) -> String {
    #[cfg(target_os = "windows")]
    {
        format!("http://chatos-media.localhost/{session_token}/reference/{presentation_id}/{token}")
    }
    #[cfg(not(target_os = "windows"))]
    {
        format!("chatos-media://localhost/{session_token}/reference/{presentation_id}/{token}")
    }
}

fn valid_uuid(value: &str) -> bool {
    Uuid::parse_str(value)
        .map(|uuid| uuid.to_string() == value)
        .unwrap_or(false)
}

fn valid_content_token(value: &str) -> bool {
    value.len() == 32
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

async fn read_provider_response(mut response: reqwest::Response) -> Result<Vec<u8>, String> {
    if response
        .content_length()
        .is_some_and(|length| length > MAXIMUM_PROVIDER_RESPONSE_BYTES as u64)
    {
        return Err("模型返回的数据过大。".into());
    }
    let mut body = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| "无法读取图片模型响应。".to_owned())?
    {
        if body.len().saturating_add(chunk.len()) > MAXIMUM_PROVIDER_RESPONSE_BYTES {
            return Err("模型返回的数据过大。".into());
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

async fn read_bounded_response(
    mut response: reqwest::Response,
    maximum_bytes: usize,
    read_error: &str,
    too_large_error: &str,
) -> Result<Vec<u8>, String> {
    if response
        .content_length()
        .is_some_and(|length| length > maximum_bytes as u64)
    {
        return Err(too_large_error.into());
    }
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| read_error.to_owned())? {
        if body.len().saturating_add(chunk.len()) > maximum_bytes {
            return Err(too_large_error.into());
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

fn present_model_catalog(
    owner_user_id: &str,
    catalog: Vec<GatewayModelConfig>,
) -> Result<Vec<MediaStudioModelOption>, String> {
    let mut models = catalog
        .into_iter()
        .filter(|model| {
            model.owner_user_id == owner_user_id
                && model.enabled
                && model.has_api_key
                && !model.id.trim().is_empty()
                && !model.name.trim().is_empty()
                && !model.provider.trim().is_empty()
                && !model.model.trim().is_empty()
        })
        .map(|model| MediaStudioModelOption {
            workload: chatos_service_runtime::model_workload::ModelWorkload::for_model(
                &model.model,
            )
            .into(),
            id: model.id,
            name: model.name,
            provider: model.provider,
            model_name: model.model,
            enabled: model.enabled,
            task_enabled: model.task_enabled.unwrap_or(model.enabled),
            has_api_key: model.has_api_key,
            supports_image_input: model.supports_images,
        })
        .collect::<Vec<_>>();
    models.sort_by(|left, right| {
        image_model_rank(left)
            .cmp(&image_model_rank(right))
            .then_with(|| left.name.to_lowercase().cmp(&right.name.to_lowercase()))
    });
    Ok(models)
}

fn image_model_rank(model: &MediaStudioModelOption) -> u8 {
    match model.workload {
        MediaStudioModelWorkload::Image => 0,
        MediaStudioModelWorkload::Chat => 1,
        MediaStudioModelWorkload::Video => 2,
    }
}

#[cfg(test)]
mod tests;
