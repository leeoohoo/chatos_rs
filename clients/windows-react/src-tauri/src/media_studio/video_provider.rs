#[cfg(test)]
mod tests;

use base64::{engine::general_purpose::STANDARD as BASE64, Engine as _};
use image::{guess_format, ImageReader};
use reqwest::Url;
use serde_json::{json, Value};
use std::io::Cursor;

use crate::authentication::GatewayModelConfig;

pub(super) const MAXIMUM_VIDEO_BYTES: usize = 512 * 1_024 * 1_024;
pub(super) const MAXIMUM_VIDEO_JOB_RESPONSE_BYTES: usize = 2 * 1_024 * 1_024;
const MAXIMUM_IMAGE_BYTES: usize = 20 * 1_024 * 1_024;
const MAXIMUM_AUDIO_BYTES: usize = 20 * 1_024 * 1_024;
const MAXIMUM_REFERENCE_VIDEO_BYTES: usize = 47 * 1_024 * 1_024;
const MINI_MAX_RATIOS: [&str; 6] = ["16:9", "9:16", "1:1", "4:3", "3:4", "21:9"];

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct VideoInput {
    pub mime_type: String,
    pub bytes: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct VideoGenerationRequest {
    pub model_config_id: String,
    pub prompt: String,
    pub size: String,
    pub seconds: u8,
    pub ratio: String,
    pub input_image: Option<VideoInput>,
    pub last_frame_image: Option<VideoInput>,
    pub reference_video: Option<VideoInput>,
    pub reference_audio: Option<VideoInput>,
    pub reference_purpose: VideoReferencePurpose,
    pub client_request_id: String,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) enum VideoReferencePurpose {
    #[default]
    Reference,
    Edit,
    Extend,
}

#[derive(Clone)]
pub(super) struct ResolvedVideoModel {
    pub model_config_id: String,
    pub model_name: String,
    pub base_url: Url,
    pub api_key: String,
}

pub(super) struct ProviderVideoRequest {
    pub url: Url,
    pub body: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct ProviderVideoJob {
    pub id: String,
    pub status: String,
    pub progress: Option<f64>,
    pub model_name: Option<String>,
    pub error_message: Option<String>,
    pub content_url: Option<Url>,
}

impl ProviderVideoJob {
    pub fn is_completed(&self) -> bool {
        self.status == "completed"
    }

    pub fn is_failed(&self) -> bool {
        self.status == "failed" || self.error_message.is_some()
    }

    pub fn should_poll(&self) -> bool {
        !self.is_completed() && !self.is_failed()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct VideoGenerationResult {
    pub id: String,
    pub model_config_id: String,
    pub model_name: String,
    pub created_at_unix_ms: u64,
    pub mime_type: String,
    pub video_data: Vec<u8>,
}

pub(super) fn resolve_video_model(
    owner_user_id: &str,
    requested_model_config_id: &str,
    model: GatewayModelConfig,
) -> Result<ResolvedVideoModel, String> {
    if model.owner_user_id != owner_user_id
        || model.id != requested_model_config_id
        || !model.enabled
        || !model.has_api_key
    {
        return Err("模型配置与当前账号不匹配。".into());
    }
    let model_config_id = required("model_config_id", model.id)?;
    let model_name = required("model", model.model)?;
    if !model_name.eq_ignore_ascii_case("MiniMax-H3") {
        return Err(format!(
            "当前视频生成仅支持 MiniMax-H3，模型 {model_name} 暂不支持。"
        ));
    }
    let api_key = model
        .api_key
        .and_then(non_empty)
        .ok_or_else(|| "模型配置没有可用凭据。".to_owned())?;
    let base_url = model
        .base_url
        .and_then(non_empty)
        .ok_or_else(|| "模型配置没有 API 地址。".to_owned())?;
    Ok(ResolvedVideoModel {
        model_config_id,
        model_name,
        base_url: parse_provider_base_url(&base_url)?,
        api_key,
    })
}

pub(super) fn make_video_create_request(
    runtime: &ResolvedVideoModel,
    request: &VideoGenerationRequest,
) -> Result<ProviderVideoRequest, String> {
    validate_request(runtime, request)?;
    let mut metadata = json!({
        "ratio": if request.reference_purpose != VideoReferencePurpose::Reference
            || request.input_image.is_some()
        {
            "adaptive"
        } else {
            request.ratio.as_str()
        },
    });
    if let Some(image) = &request.input_image {
        metadata["first_frame_image"] = Value::String(data_url(image));
    }
    if let Some(audio) = &request.reference_audio {
        metadata["audio_url"] = Value::String(data_url(audio));
    }
    if let Some(image) = &request.last_frame_image {
        metadata["last_frame_image"] = Value::String(data_url(image));
    }
    if let Some(video) = &request.reference_video {
        metadata["video_url"] = Value::String(data_url(video));
    }
    let payload = json!({
        "model": runtime.model_name,
        "prompt": request.prompt.trim(),
        "duration": request.seconds,
        "size": request.size.to_ascii_lowercase(),
        "metadata": metadata,
    });
    Ok(ProviderVideoRequest {
        url: video_create_endpoint(&runtime.base_url)?,
        body: serde_json::to_vec(&payload).map_err(|_| "无法编码视频生成请求。")?,
    })
}

pub(super) fn video_job_endpoint(
    runtime: &ResolvedVideoModel,
    job_id: &str,
) -> Result<Url, String> {
    video_endpoint_with_job(&runtime.base_url, job_id, false)
}

pub(super) fn video_content_endpoint(
    runtime: &ResolvedVideoModel,
    job_id: &str,
) -> Result<Url, String> {
    video_endpoint_with_job(&runtime.base_url, job_id, true)
}

pub(super) fn parse_video_job(body: &[u8], api_key: &str) -> Result<ProviderVideoJob, String> {
    parse_video_job_with_fallback(body, api_key, None)
}

pub(super) fn parse_video_job_with_fallback(
    body: &[u8],
    api_key: &str,
    fallback_id: Option<&str>,
) -> Result<ProviderVideoJob, String> {
    if body.is_empty() || body.len() > MAXIMUM_VIDEO_JOB_RESPONSE_BYTES {
        return Err("模型返回的视频任务数据无效（响应为空或超过大小限制）。".into());
    }
    let root: Value = serde_json::from_slice(body)
        .map_err(|_| "模型返回的视频任务数据无效（响应不是有效 JSON）。".to_owned())?;
    let payload = video_job_payload(&root);
    let id = payload
        .get("task_id")
        .or_else(|| payload.get("taskId"))
        .or_else(|| payload.get("job_id"))
        .or_else(|| payload.get("jobId"))
        .or_else(|| payload.get("id"))
        .and_then(Value::as_str)
        .and_then(non_empty_ref)
        .filter(|value| value.len() <= 1_024)
        .map(str::to_owned)
        .or_else(|| {
            fallback_id
                .and_then(non_empty_ref)
                .filter(|value| value.len() <= 1_024)
                .map(str::to_owned)
        })
        .ok_or_else(|| video_job_shape_error(&root))?;
    // MiniMax creation responses commonly contain only task_id. Treat that as
    // queued; the subsequent GET supplies the authoritative status.
    let raw_status = payload
        .get("status")
        .or_else(|| payload.get("state"))
        .and_then(Value::as_str)
        .and_then(non_empty_ref)
        .filter(|value| value.len() <= 128)
        .map(str::to_ascii_lowercase)
        .unwrap_or_else(|| "queued".into());
    let status = normalized_video_status(&raw_status);
    let progress = payload
        .get("progress")
        .or_else(|| payload.get("percent"))
        .and_then(Value::as_f64)
        .filter(|value| value.is_finite())
        .map(|value| value.clamp(0.0, 100.0));
    let explicit_error = payload
        .get("error")
        .or_else(|| payload.get("failure"))
        .filter(|value| !value.is_null());
    let error_message = explicit_error
        .and_then(|value| {
            value
                .as_str()
                .or_else(|| value.get("message").and_then(Value::as_str))
                .or_else(|| value.get("detail").and_then(Value::as_str))
        })
        .and_then(non_empty_ref)
        .map(|value| sanitized_error(value, api_key))
        .or_else(|| explicit_error.map(|_| "模型未提供失败原因".to_owned()));
    let model_name = payload
        .get("model")
        .and_then(Value::as_str)
        .and_then(non_empty_ref)
        .filter(|value| value.len() <= 1_024)
        .map(str::to_owned);
    let content_url = payload
        .get("metadata")
        .and_then(|value| value.get("url"))
        .or_else(|| payload.get("video_url"))
        .or_else(|| payload.get("download_url"))
        .and_then(Value::as_str)
        // A provider may return a relative or HTTP result URL. Never follow
        // it; falling back to the authenticated canonical content endpoint
        // keeps the job usable without weakening the URL trust boundary.
        .and_then(|value| trusted_content_url(value).ok());
    Ok(ProviderVideoJob {
        id,
        status,
        progress,
        model_name,
        error_message,
        content_url,
    })
}

pub(super) fn video_job_shape_error(root: &Value) -> String {
    let Some(object) = root.as_object() else {
        return "模型返回的视频任务数据无效（响应不是 JSON 对象）。".into();
    };
    let mut keys = object.keys().map(String::as_str).collect::<Vec<_>>();
    keys.sort_unstable();
    let nested = ["data", "result", "task", "job"]
        .iter()
        .filter_map(|key| object.get(*key).and_then(Value::as_object))
        .flat_map(|value| value.keys().map(String::as_str))
        .collect::<Vec<_>>();
    let mut fields = keys;
    fields.extend(nested);
    fields.sort_unstable();
    fields.dedup();
    fields.truncate(20);
    let summary = if fields.is_empty() {
        "无".to_owned()
    } else {
        fields.join("、")
    };
    format!("模型返回的视频任务数据无效（响应字段：{summary}）。")
}

fn video_job_payload(root: &Value) -> &serde_json::Map<String, Value> {
    let Some(object) = root.as_object() else {
        return EMPTY_VIDEO_JOB_OBJECT.get_or_init(serde_json::Map::new);
    };
    for key in ["data", "result", "task", "job"] {
        if let Some(nested) = object.get(key).and_then(Value::as_object) {
            return nested;
        }
    }
    object
}

static EMPTY_VIDEO_JOB_OBJECT: std::sync::OnceLock<serde_json::Map<String, Value>> =
    std::sync::OnceLock::new();

fn normalized_video_status(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "queued" | "created" | "submitted" | "pending" => "queued".into(),
        "in_progress" | "in-progress" | "processing" | "running" => "in_progress".into(),
        "success" | "succeeded" | "complete" | "completed" | "done" => "completed".into(),
        "failed" | "failure" | "fail" | "error" | "cancelled" | "canceled" => "failed".into(),
        _ => "unknown".into(),
    }
}

pub(super) fn make_video_result(
    runtime: &ResolvedVideoModel,
    job: &ProviderVideoJob,
    mime_type: &str,
    video_data: Vec<u8>,
) -> Result<VideoGenerationResult, String> {
    if !job.is_completed() || video_data.is_empty() || video_data.len() > MAXIMUM_VIDEO_BYTES {
        return Err("模型没有返回可播放的视频文件。".into());
    }
    let mime_type = normalized_video_mime_type(mime_type)?;
    Ok(VideoGenerationResult {
        id: job.id.clone(),
        model_config_id: runtime.model_config_id.clone(),
        model_name: job
            .model_name
            .clone()
            .unwrap_or_else(|| runtime.model_name.clone()),
        created_at_unix_ms: unix_timestamp_milliseconds(),
        mime_type,
        video_data,
    })
}

fn validate_request(
    runtime: &ResolvedVideoModel,
    request: &VideoGenerationRequest,
) -> Result<(), String> {
    if request.model_config_id != runtime.model_config_id
        || request.client_request_id.trim().is_empty()
        || request.client_request_id.len() > 1_024
    {
        return Err("视频生成请求已失效，请重试。".into());
    }
    let prompt = request.prompt.trim();
    if prompt.is_empty() || prompt.chars().count() > 7_000 {
        return Err("MiniMax 视频提示词不能为空，且不能超过 7000 字符。".into());
    }
    if !matches!(request.size.as_str(), "768P" | "2K")
        || !(4..=15).contains(&request.seconds)
        || (request.input_image.is_none()
            && request.reference_purpose == VideoReferencePurpose::Reference
            && !MINI_MAX_RATIOS.contains(&request.ratio.as_str()))
    {
        return Err("视频尺寸或时长不受当前协议支持。".into());
    }
    if (request.reference_video.is_some() || request.reference_audio.is_some())
        && (request.input_image.is_some() || request.last_frame_image.is_some())
    {
        return Err("参考视频或音频不能与首尾帧同时发送，请重新选择生成方式。".into());
    }
    if request.reference_purpose != VideoReferencePurpose::Reference
        && request.reference_video.is_none()
    {
        return Err("视频编辑或续写缺少参考视频。".into());
    }
    if let Some(image) = &request.input_image {
        validate_input_image(image)?;
    }
    if let Some(audio) = &request.reference_audio {
        validate_reference_audio(audio)?;
    }
    if let Some(image) = &request.last_frame_image {
        if request.input_image.is_none() {
            return Err("尾帧必须与首帧一起发送。".into());
        }
        validate_input_image(image)?;
    }
    if let Some(video) = &request.reference_video {
        validate_reference_video(video)?;
    }
    Ok(())
}

fn validate_input_image(input: &VideoInput) -> Result<(), String> {
    if !matches!(
        input.mime_type.as_str(),
        "image/png" | "image/jpeg" | "image/webp"
    ) || input.bytes.is_empty()
        || input.bytes.len() > MAXIMUM_IMAGE_BYTES
    {
        return Err("参考图无效或超过 20 MB。".into());
    }
    let format = guess_format(&input.bytes).map_err(|_| "参考图无效或超过 20 MB。")?;
    let (width, height) = ImageReader::with_format(Cursor::new(&input.bytes), format)
        .into_dimensions()
        .map_err(|_| "参考图无效或超过 20 MB。")?;
    let ratio = width as f64 / height as f64;
    if !(256..=5_760).contains(&width)
        || !(256..=5_760).contains(&height)
        || !(0.4..=2.5).contains(&ratio)
    {
        return Err("MiniMax 参考图宽高须为 256–5760 像素，宽高比须为 0.4–2.5。".into());
    }
    Ok(())
}

fn validate_reference_audio(input: &VideoInput) -> Result<(), String> {
    if !matches!(
        input.mime_type.as_str(),
        "audio/mpeg"
            | "audio/mp3"
            | "audio/wav"
            | "audio/x-wav"
            | "audio/vnd.wave"
            | "audio/mp4"
            | "audio/x-m4a"
            | "audio/aac"
    ) || input.bytes.is_empty()
        || input.bytes.len() > MAXIMUM_AUDIO_BYTES
    {
        return Err("参考音频必须是有效的 MP3、WAV、M4A 或 AAC，且文件不能超过 20 MB。".into());
    }
    Ok(())
}

fn validate_reference_video(input: &VideoInput) -> Result<(), String> {
    if !matches!(input.mime_type.as_str(), "video/mp4" | "video/quicktime")
        || input.bytes.is_empty()
        || input.bytes.len() > MAXIMUM_REFERENCE_VIDEO_BYTES
    {
        return Err("参考视频必须是有效的 MP4 或 MOV，且文件不能超过 47 MB。".into());
    }
    Ok(())
}

fn data_url(input: &VideoInput) -> String {
    format!(
        "data:{};base64,{}",
        input.mime_type.to_ascii_lowercase(),
        BASE64.encode(&input.bytes)
    )
}

fn parse_provider_base_url(raw: &str) -> Result<Url, String> {
    let mut value = raw.trim().trim_end_matches('/').to_owned();
    for suffix in [
        "/images/generations",
        "/images/edits",
        "/chat/completions",
        "/responses",
    ] {
        if value.ends_with(suffix) {
            value.truncate(value.len() - suffix.len());
            break;
        }
    }
    if let Some(index) = value.rfind("/videos/") {
        value.truncate(index);
    } else if value.ends_with("/videos") {
        value.truncate(value.len() - "/videos".len());
    }
    let parsed = Url::parse(&value).map_err(|_| "模型 API 地址无效。")?;
    if !matches!(parsed.scheme(), "http" | "https")
        || parsed.host_str().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
    {
        return Err("模型 API 地址无效。".into());
    }
    Ok(parsed)
}

fn video_create_endpoint(base_url: &Url) -> Result<Url, String> {
    let mut url = base_url.clone();
    url.path_segments_mut()
        .map_err(|_| "模型 API 地址无效。".to_owned())?
        .pop_if_empty()
        .push("videos");
    Ok(url)
}

fn video_endpoint_with_job(
    base_url: &Url,
    job_id: &str,
    include_content: bool,
) -> Result<Url, String> {
    let job_id = non_empty_ref(job_id)
        .filter(|value| value.len() <= 1_024)
        .ok_or_else(|| "视频任务标识无效。".to_owned())?;
    let mut url = video_create_endpoint(base_url)?;
    let mut segments = url
        .path_segments_mut()
        .map_err(|_| "模型 API 地址无效。".to_owned())?;
    segments.push(job_id);
    if include_content {
        segments.push("content");
    }
    drop(segments);
    Ok(url)
}

fn trusted_content_url(raw: &str) -> Result<Url, String> {
    let url = Url::parse(raw).map_err(|_| "模型返回的视频内容地址无效。")?;
    if url.scheme() != "https"
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err("模型返回的视频内容地址无效。".into());
    }
    Ok(url)
}

fn normalized_video_mime_type(raw: &str) -> Result<String, String> {
    let value = raw
        .split(';')
        .next()
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase();
    match value.as_str() {
        "video/mp4" | "application/mp4" => Ok("video/mp4".into()),
        "video/quicktime" => Ok(value),
        _ => Err("模型没有返回可播放的视频文件。".into()),
    }
}

fn sanitized_error(raw: &str, api_key: &str) -> String {
    let value = if api_key.is_empty() {
        raw.to_owned()
    } else {
        raw.replace(api_key, "[已隐藏]")
    };
    value
        .chars()
        .filter(|character| !character.is_control() || matches!(character, '\n' | '\r' | '\t'))
        .take(2_000)
        .collect()
}

fn required(field: &str, value: String) -> Result<String, String> {
    non_empty(value).ok_or_else(|| format!("{field} 不能为空。"))
}

fn non_empty(value: String) -> Option<String> {
    let value = value.trim();
    (!value.is_empty()).then(|| value.to_owned())
}

fn non_empty_ref(value: &str) -> Option<&str> {
    let value = value.trim();
    (!value.is_empty()).then_some(value)
}

fn unix_timestamp_milliseconds() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .try_into()
        .unwrap_or(u64::MAX)
}
