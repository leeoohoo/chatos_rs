mod execution;
mod storage;
use execution::*;
#[cfg(test)]
mod tests;

use base64::{engine::general_purpose::STANDARD as BASE64, Engine as _};
use chatos_ai_runtime::simple_prompt::SimplePromptOptions;
use chatos_ai_runtime::{
    build_responses_text_input, run_compatible_prompt_with, AiRequestHandler, ModelRuntimeConfig,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::{HashMap, HashSet},
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::SystemTime,
};
use tauri::{AppHandle, Emitter, State};
use uuid::Uuid;

#[path = "workflow/video_options.rs"]
mod video_options;

use video_options::{
    default_video_ratio, default_video_seconds, default_video_size,
    normalize_legacy_workflow_defaults, validate_video_options, VIDEO_POLL_INTERVAL,
};

use crate::{
    app_data_transaction::{ensure_owned_directory, replace_owned_file},
    authentication::{AuthenticationManager, GatewayModelConfig},
    host_lifecycle::validate_owner,
};

const MAXIMUM_MANIFEST_BYTES: usize = 2 * 1_024 * 1_024;
const MAXIMUM_IMAGE_BYTES: usize = 20 * 1_024 * 1_024;
const MAXIMUM_TEXT_LENGTH: usize = 20_000;
const MEDIA_WORKFLOW_SYSTEM_PROMPT: &str = r#"你是 AI 创作工作流中的文本节点。完整执行节点要求，输出可直接交给下游文本、图片或视频节点使用的成品，而不是简短建议、过程说明或任务摘要。

准确分析所有提供的图片和当前工作文本，不臆造不可见信息。严格遵循用户指定的语言、格式和篇幅；用户未限制篇幅时，应提供完成任务所需的充分细节。

当节点要求生成图片或视频提示词时，直接给出完整、可复制使用的专业提示词：明确每份参考素材的用途、需要保留与修改的内容，并覆盖主体、构图、姿态、镜头、光线、色彩、材质、环境及必要的约束或负面要求。不要只解释应该怎么写。"#;

fn validate_workflow_text_capability(
    model: &GatewayModelConfig,
) -> Result<(String, usize, usize, String), String> {
    let context_window_tokens = model
        .context_window_tokens
        .and_then(|value| usize::try_from(value).ok())
        .filter(|value| *value > 0)
        .ok_or_else(|| "文本模型缺少有效上下文窗口。".to_owned())?;
    let output_reserve_tokens = model
        .output_reserve_tokens
        .and_then(|value| usize::try_from(value).ok())
        .filter(|value| *value > 0)
        .ok_or_else(|| "文本模型缺少有效输出预留。".to_owned())?;
    let model_capability_revision = model
        .model_capability_revision
        .clone()
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| "文本模型缺少 capability revision。".to_owned())?;
    let protocol_overhead_estimator_id = model
        .protocol_overhead_estimator_id
        .clone()
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| "文本模型缺少协议开销估算器。".to_owned())?;
    if output_reserve_tokens >= context_window_tokens
        || model.max_output_tokens.is_some_and(|value| {
            value <= 0
                || u128::try_from(value).map_or(true, |value| value > output_reserve_tokens as u128)
        })
    {
        return Err("文本模型能力快照无效。".into());
    }
    Ok((
        model_capability_revision,
        context_window_tokens,
        output_reserve_tokens,
        protocol_overhead_estimator_id,
    ))
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub(crate) enum MediaWorkflowNodeKind {
    Text,
    Image,
    Video,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaWorkflowImageReference {
    pub id: String,
    pub name: String,
    pub mime_type: String,
    pub filename: String,
    pub byte_count: usize,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaWorkflowNode {
    pub id: String,
    pub kind: MediaWorkflowNodeKind,
    pub model_config_id: String,
    pub prompt: String,
    #[serde(default)]
    pub reference_images: Vec<MediaWorkflowImageReference>,
    #[serde(default = "default_image_size")]
    pub image_size: String,
    #[serde(default = "default_video_size")]
    pub video_size: String,
    #[serde(default = "default_video_ratio")]
    pub video_ratio: String,
    #[serde(default = "default_video_seconds")]
    pub video_seconds: u16,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaWorkflow {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub input_prompt: String,
    #[serde(default)]
    pub input_images: Vec<MediaWorkflowImageReference>,
    pub nodes: Vec<MediaWorkflowNode>,
    pub created_at_unix_ms: u64,
    pub updated_at_unix_ms: u64,
}

fn default_image_size() -> String {
    "1024x1024".into()
}

pub(crate) fn validate_workflow(workflow: &MediaWorkflow) -> Result<(), String> {
    if Uuid::parse_str(&workflow.id).is_err() {
        return Err("工作流标识无效。".into());
    }
    let name = workflow.name.trim();
    if name.is_empty() || name.len() > 128 {
        return Err("工作流名称无效。".into());
    }
    if workflow.input_prompt.chars().count() > MAXIMUM_TEXT_LENGTH {
        return Err("工作流输入提示词过长。".into());
    }
    if workflow.nodes.is_empty() || workflow.nodes.len() > 8 {
        return Err("工作流必须包含 1–8 个模型节点。".into());
    }
    let mut node_ids = HashSet::new();
    let mut video_index = None;
    for (index, node) in workflow.nodes.iter().enumerate() {
        if Uuid::parse_str(&node.id).is_err() || !node_ids.insert(node.id.as_str()) {
            return Err("工作流包含重复或无效节点。".into());
        }
        if node.model_config_id.trim().is_empty() || node.model_config_id.len() > 1_024 {
            return Err("节点缺少有效模型。".into());
        }
        let prompt = node.prompt.trim();
        if prompt.is_empty() || prompt.chars().count() > MAXIMUM_TEXT_LENGTH {
            return Err("节点提示词不能为空或过长。".into());
        }
        let maximum_references = if node.kind == MediaWorkflowNodeKind::Video {
            if video_index.replace(index).is_some() || index + 1 != workflow.nodes.len() {
                return Err("视频节点只能出现一次并且必须位于流程末尾。".into());
            }
            if !validate_video_options(&node.video_size, &node.video_ratio, node.video_seconds) {
                return Err("视频节点尺寸、比例或时长无效。".into());
            }
            1
        } else {
            8
        };
        validate_references(&node.reference_images, maximum_references)?;
    }
    validate_references(&workflow.input_images, 8)
}

fn validate_references(
    references: &[MediaWorkflowImageReference],
    maximum: usize,
) -> Result<(), String> {
    if references.len() > maximum {
        return Err("工作流参考图数量超过限制。".into());
    }
    let mut ids = HashSet::new();
    for reference in references {
        if Uuid::parse_str(&reference.id).is_err()
            || !ids.insert(reference.id.as_str())
            || reference.name.is_empty()
            || reference.name.chars().count() > 255
            || !reference
                .mime_type
                .to_ascii_lowercase()
                .starts_with("image/")
            || reference.filename.is_empty()
            || reference.filename
                != Path::new(&reference.filename)
                    .file_name()
                    .and_then(|v| v.to_str())
                    .unwrap_or_default()
            || reference.filename.starts_with('.')
            || reference.byte_count == 0
            || reference.byte_count > MAXIMUM_IMAGE_BYTES
        {
            return Err("工作流参考图无效。".into());
        }
    }
    Ok(())
}

#[derive(Clone)]
pub(crate) struct MediaStudioWorkflowStore {
    root: PathBuf,
    write_lock: Arc<Mutex<()>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct WorkflowDeleteInput {
    owner_user_id: String,
    workflow_id: String,
}

#[tauri::command]
pub(crate) fn list_media_studio_workflows(
    owner_user_id: String,
    manager: State<'_, super::MediaStudioManager>,
) -> Result<Vec<MediaWorkflow>, String> {
    manager.list_workflows(&owner_user_id)
}

#[tauri::command]
pub(crate) fn save_media_studio_workflow(
    owner_user_id: String,
    workflow: MediaWorkflow,
    manager: State<'_, super::MediaStudioManager>,
) -> Result<bool, String> {
    manager.save_workflow(&owner_user_id, &workflow)
}

#[tauri::command]
pub(crate) fn delete_media_studio_workflow(
    input: WorkflowDeleteInput,
    manager: State<'_, super::MediaStudioManager>,
) -> Result<(), String> {
    manager.delete_workflow(&input.owner_user_id, &input.workflow_id)
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MediaWorkflowRunRequest {
    pub owner_user_id: String,
    pub workflow_id: String,
    pub client_request_id: String,
}

const MEDIA_WORKFLOW_RUN_EVENT: &str = "media-workflow-run";

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "camelCase")]
pub(crate) enum MediaWorkflowNodeRunResult {
    Text {
        text: String,
    },
    Images {
        item: super::history::ImageHistoryItem,
    },
    Video {
        item: super::video_history::VideoHistoryItem,
    },
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MediaWorkflowCompletedNode {
    node_id: String,
    result: MediaWorkflowNodeRunResult,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct MediaWorkflowNodeRunEvent {
    owner_user_id: String,
    workflow_id: String,
    client_request_id: String,
    node_id: String,
    phase: String,
    progress: Option<String>,
    result: Option<MediaWorkflowNodeRunResult>,
    error_message: Option<String>,
}

struct WorkflowRunEventScope<'a> {
    app: &'a AppHandle,
    request: &'a MediaWorkflowRunRequest,
    workflow_id: &'a str,
    node_id: &'a str,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MediaWorkflowRunResult {
    pub workflow_id: String,
    pub client_request_id: String,
    pub status: String,
    pub final_text: String,
    pub image_record_ids: Vec<String>,
    pub video_record_ids: Vec<String>,
    pub node_results: Vec<MediaWorkflowCompletedNode>,
    pub error_message: Option<String>,
}

fn emit_workflow_node_event(
    scope: &WorkflowRunEventScope<'_>,
    phase: &str,
    progress: Option<String>,
    result: Option<MediaWorkflowNodeRunResult>,
    error_message: Option<String>,
) -> Result<(), String> {
    scope
        .app
        .emit(
            MEDIA_WORKFLOW_RUN_EVENT,
            MediaWorkflowNodeRunEvent {
                owner_user_id: scope.request.owner_user_id.clone(),
                workflow_id: scope.workflow_id.to_owned(),
                client_request_id: scope.request.client_request_id.clone(),
                node_id: scope.node_id.to_owned(),
                phase: phase.to_owned(),
                progress,
                result,
                error_message,
            },
        )
        .map_err(|_| "工作流节点状态发布失败。".to_owned())
}

#[tauri::command]
pub(crate) async fn run_media_studio_workflow(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, super::MediaStudioManager>,
    request: MediaWorkflowRunRequest,
) -> Result<MediaWorkflowRunResult, String> {
    validate_owner(&request.owner_user_id)?;
    if request.client_request_id.trim().is_empty() || request.client_request_id.len() > 1_024 {
        return Err("工作流运行请求标识无效。".into());
    }
    let workflow = manager
        .list_workflows(&request.owner_user_id)?
        .into_iter()
        .find(|workflow| workflow.id == request.workflow_id)
        .ok_or_else(|| "工作流不存在。".to_owned())?;
    validate_workflow(&workflow)?;
    let generation = authentication
        .session_generation_for_owner(&request.owner_user_id)
        .await?;
    let models = resolve_workflow_models(
        &authentication,
        &request.owner_user_id,
        generation,
        &workflow,
    )
    .await?;
    let preview_token = manager.activate_session(&request.owner_user_id, generation)?;
    // Workflow execution starts at the first model node. The legacy input fields
    // remain deserializable for compatibility, but are intentionally not part of
    // the execution snapshot (matching the macOS runner).
    let mut current_text = String::new();
    let mut current_images = Vec::new();
    let mut image_record_ids = Vec::new();
    let mut video_record_ids = Vec::new();
    let mut node_results = Vec::new();
    for node in &workflow.nodes {
        let event_scope = WorkflowRunEventScope {
            app: &app,
            request: &request,
            workflow_id: &workflow.id,
            node_id: &node.id,
        };
        emit_workflow_node_event(&event_scope, "running", None, None, None)?;
        let node_result: Result<MediaWorkflowNodeRunResult, String> = async {
            authentication
                .require_session_generation(&request.owner_user_id, generation)
                .await?;
            let references = manager.workflows.resolve_images(
                &request.owner_user_id,
                &node.reference_images,
                &workflow.id,
            )?;
            let prompt = format!(
                "节点要求：\n{}\n\n当前工作文本：\n{}",
                node.prompt.trim(),
                current_text
            );
            let model = models
                .get(&node.model_config_id)
                .cloned()
                .ok_or_else(|| "工作流模型快照不完整。".to_owned())?;
            match node.kind {
                MediaWorkflowNodeKind::Text => {
                    current_text = generate_workflow_text(
                        &authentication,
                        &manager,
                        &request.owner_user_id,
                        generation,
                        model,
                        &prompt,
                        &current_images,
                        &references,
                    )
                    .await?;
                    Ok(MediaWorkflowNodeRunResult::Text {
                        text: current_text.clone(),
                    })
                }
                MediaWorkflowNodeKind::Image => {
                    let input = super::provider::ImageGenerationRequest {
                        model_config_id: node.model_config_id.clone(),
                        prompt: prompt.clone(),
                        size: Some(node.image_size.clone()),
                        count: 1,
                        reference_images: current_images
                            .iter()
                            .cloned()
                            .chain(references.iter().cloned())
                            .collect(),
                        client_request_id: format!("{}-{}", request.client_request_id, node.id),
                    };
                    if input.reference_images.len() > 8 {
                        return Err("当前图片与节点参考图合计不能超过 8 张。".into());
                    }
                    let (item, next_image) = generate_workflow_image(
                        &authentication,
                        &manager,
                        &request.owner_user_id,
                        generation,
                        input,
                        model,
                        &preview_token,
                    )
                    .await?;
                    image_record_ids.push(item.id.clone());
                    current_images = vec![next_image];
                    Ok(MediaWorkflowNodeRunResult::Images { item })
                }
                MediaWorkflowNodeKind::Video => {
                    if current_images.len() + references.len() > 1 {
                        return Err("视频节点最多只能接收一张首帧图片。".into());
                    }
                    let input_image =
                        current_images
                            .first()
                            .or_else(|| references.first())
                            .map(|image| super::video_provider::VideoInput {
                                mime_type: image.mime_type.clone(),
                                bytes: image.bytes.clone(),
                            });
                    let item = generate_workflow_video(
                        &event_scope,
                        &authentication,
                        &manager,
                        &request.owner_user_id,
                        generation,
                        super::video_provider::VideoGenerationRequest {
                            model_config_id: node.model_config_id.clone(),
                            prompt,
                            size: node.video_size.clone(),
                            seconds: node.video_seconds as u8,
                            ratio: node.video_ratio.clone(),
                            input_image,
                            last_frame_image: None,
                            reference_video: None,
                            reference_audio: None,
                            reference_purpose:
                                super::video_provider::VideoReferencePurpose::Reference,
                            client_request_id: format!("{}-{}", request.client_request_id, node.id),
                        },
                        model,
                        &preview_token,
                    )
                    .await?;
                    video_record_ids.push(item.id.clone());
                    Ok(MediaWorkflowNodeRunResult::Video { item })
                }
            }
        }
        .await;
        match node_result {
            Ok(result) => {
                emit_workflow_node_event(
                    &event_scope,
                    "completed",
                    None,
                    Some(result.clone()),
                    None,
                )?;
                node_results.push(MediaWorkflowCompletedNode {
                    node_id: node.id.clone(),
                    result,
                });
            }
            Err(error) => {
                let _ = emit_workflow_node_event(
                    &event_scope,
                    "failed",
                    None,
                    None,
                    Some(error.clone()),
                );
                return Err(error);
            }
        }
    }
    Ok(MediaWorkflowRunResult {
        workflow_id: workflow.id,
        client_request_id: request.client_request_id,
        status: "completed".into(),
        final_text: current_text,
        image_record_ids,
        video_record_ids,
        node_results,
        error_message: None,
    })
}
