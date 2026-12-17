use super::*;

pub(in crate::story_studio) fn begin_story_video_generation(
    project: &mut StoryProject,
    input: &StoryVideoGenerationStartInput,
    attempt_id: &str,
    prompt: String,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    let attempt_id = Uuid::parse_str(attempt_id)
        .map(|value| value.to_string())
        .map_err(|_| "剧情视频生成请求无效。".to_owned())?;
    let segment_index = project
        .segments
        .iter()
        .position(|segment| segment.id == input.segment_id)
        .ok_or_else(|| "剧情分段已不存在，请刷新后重试。".to_owned())?;
    let segment = &project.segments[segment_index];
    if segment.detail.is_none()
        || segment.first_frames.confirmed_image_id.is_none()
        || segment.attempt.is_some()
        || segment.video.is_some()
        || !matches!(input.size.as_str(), "768P" | "2K")
        || !project
            .models
            .supported_video_durations
            .as_ref()
            .is_none_or(|values| values.contains(&segment.seconds))
    {
        return Err("剧情分段尚未准备好生成视频。".into());
    }
    match segment.video_guidance_mode {
        StoryVideoGuidanceMode::FirstFrame => {}
        StoryVideoGuidanceMode::FirstAndLastFrames => {
            if segment.last_frames.confirmed_image_id.is_none() {
                return Err("当前分段缺少已确认的尾帧。".into());
            }
        }
        StoryVideoGuidanceMode::PreviousVideo => {
            if segment_index == 0 || project.segments[segment_index - 1].video.is_none() {
                return Err("当前分段缺少上一段完成视频。".into());
            }
        }
        StoryVideoGuidanceMode::SourceVideo => {
            if segment.archived_videos.last().is_none() {
                return Err("当前分段缺少可供修改的原视频。".into());
            }
        }
    }
    let prompt = prompt.trim().to_owned();
    if prompt.is_empty() || prompt.chars().count() > 7_000 {
        return Err("剧情视频提示词无效。".into());
    }
    project.segments[segment_index].attempt = Some(StoryVideoAttempt {
        id: attempt_id,
        model_config_id: project.models.video_model_id.clone(),
        prompt,
        size: input.size.clone(),
        ratio: project.ratio.clone(),
        seconds: segment.seconds,
        job_id: None,
        status: "submitting".into(),
        created_at_unix_ms: now_unix_ms,
    });
    project.segments[segment_index].error = None;
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

pub(in crate::story_studio) fn update_story_video_generation_progress(
    project: &mut StoryProject,
    input: &StoryVideoGenerationPollInput,
    attempt_id: &str,
    job_id: Option<&str>,
    status: &str,
    now_unix_ms: u64,
) -> Result<(), String> {
    if project.id != input.project_id {
        return Err("剧情视频任务与当前项目不匹配。".into());
    }
    let segment = project
        .segments
        .iter_mut()
        .find(|segment| segment.id == input.segment_id)
        .ok_or_else(|| "剧情分段已不存在，请刷新后重试。".to_owned())?;
    let attempt = segment
        .attempt
        .as_mut()
        .filter(|attempt| attempt.id == attempt_id)
        .ok_or_else(|| "剧情视频提交身份已经变化。".to_owned())?;
    if let Some(job_id) = job_id {
        let job_id = job_id.trim();
        if job_id.is_empty()
            || job_id.len() > 1_024
            || attempt
                .job_id
                .as_ref()
                .is_some_and(|existing| existing != job_id)
        {
            return Err("剧情视频服务商任务身份无效。".into());
        }
        attempt.job_id = Some(job_id.to_owned());
    }
    let status = status.trim();
    if status.is_empty() || status.len() > 128 {
        return Err("剧情视频任务状态无效。".into());
    }
    attempt.status = status.to_owned();
    segment.error = None;
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

pub(in crate::story_studio) fn fail_story_video_generation(
    project: &mut StoryProject,
    input: &StoryVideoGenerationPollInput,
    attempt_id: &str,
    error: &str,
    before_submission: bool,
    now_unix_ms: u64,
) -> Result<(), String> {
    if project.id != input.project_id {
        return Err("剧情视频任务与当前项目不匹配。".into());
    }
    let segment = project
        .segments
        .iter_mut()
        .find(|segment| segment.id == input.segment_id)
        .ok_or_else(|| "剧情分段已不存在，请刷新后重试。".to_owned())?;
    let attempt = segment
        .attempt
        .as_ref()
        .filter(|attempt| attempt.id == attempt_id)
        .ok_or_else(|| "剧情视频提交身份已经变化。".to_owned())?;
    if before_submission {
        if attempt.job_id.is_some() {
            return Err("服务商任务已创建，不能按提交前失败清理。".into());
        }
        segment.attempt = None;
    }
    let bounded = error
        .chars()
        .filter(|character| !character.is_control() || matches!(character, '\n' | '\r' | '\t'))
        .take(2_000)
        .collect::<String>();
    segment.error = Some(if bounded.trim().is_empty() {
        "剧情视频生成失败。".into()
    } else {
        bounded
    });
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

pub(in crate::story_studio) struct StoryVideoCompletion<'a> {
    pub project_id: &'a str,
    pub segment_id: &'a str,
    pub attempt_id: &'a str,
    pub filename: String,
    pub job_id: String,
    pub model_name: String,
}

pub(in crate::story_studio) fn complete_story_video_generation(
    project: &mut StoryProject,
    completion: StoryVideoCompletion<'_>,
    now_unix_ms: u64,
) -> Result<(), String> {
    if project.id != completion.project_id {
        return Err("剧情视频结果与当前项目不匹配。".into());
    }
    let segment = project
        .segments
        .iter_mut()
        .find(|segment| segment.id == completion.segment_id)
        .ok_or_else(|| "剧情分段已不存在，请刷新后重试。".to_owned())?;
    let attempt = segment
        .attempt
        .as_mut()
        .filter(|attempt| attempt.id == completion.attempt_id)
        .ok_or_else(|| "剧情视频提交身份已经变化。".to_owned())?;
    if attempt
        .job_id
        .as_ref()
        .is_some_and(|existing| existing != &completion.job_id)
    {
        return Err("剧情视频服务商任务身份已经变化。".into());
    }
    attempt.job_id = Some(completion.job_id.clone());
    attempt.status = "completed".into();
    segment.video = Some(StoryVideo {
        filename: completion.filename,
        job_id: completion.job_id,
        model_name: completion.model_name,
    });
    segment.error = None;
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

pub(in crate::story_studio) struct StoryActualVideoLastFrame<'a> {
    pub segment_id: &'a str,
    pub video_job_id: &'a str,
    pub filename: String,
}

/// Attaches the frame decoded from a completed video without replacing a separately generated
/// tail frame that the user may have confirmed as provider guidance.
pub(in crate::story_studio) fn apply_actual_video_last_frame(
    project: &mut StoryProject,
    frame: StoryActualVideoLastFrame<'_>,
    now_unix_ms: u64,
) -> Result<(), String> {
    let index = project
        .segments
        .iter()
        .position(|segment| {
            segment.id == frame.segment_id
                && segment
                    .video
                    .as_ref()
                    .is_some_and(|video| video.job_id == frame.video_job_id)
        })
        .ok_or_else(|| "剧情视频尾帧与当前成片不匹配。".to_owned())?;
    if let Some(existing_id) = project.segments[index]
        .last_frames
        .images
        .iter()
        .find(|image| image.derived_from_video_job_id.as_deref() == Some(frame.video_job_id))
        .map(|image| image.id.clone())
    {
        project.segments[index].actual_video_last_frame_id = Some(existing_id);
    } else {
        let image = StoryImage {
            id: Uuid::new_v4().to_string(),
            filename: frame.filename,
            mime_type: "image/png".into(),
            source_resource_id: Some(frame.segment_id.to_owned()),
            generation_attempt_id: None,
            provider_result_id: Some(frame.video_job_id.to_owned()),
            provider_asset_id: Some("video-last-frame".into()),
            derived_from_video_job_id: Some(frame.video_job_id.to_owned()),
        };
        project.segments[index].actual_video_last_frame_id = Some(image.id.clone());
        project.segments[index].last_frames.images.push(image);
    }
    project.reconcile_inherited_first_frames();
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

pub(in crate::story_studio) fn apply_story_video_guidance(
    project: &mut StoryProject,
    input: StoryVideoGuidanceInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    let index = project
        .segments
        .iter()
        .position(|segment| segment.id == input.segment_id)
        .ok_or_else(|| "剧情分段已不存在，请刷新后重试。".to_owned())?;
    let segment = &project.segments[index];
    if segment.attempt.is_some() || segment.video.is_some() {
        return Err("当前分段存在视频任务或已完成视频，不能切换引导方式。".into());
    }
    match input.mode {
        StoryVideoGuidanceMode::FirstFrame => {}
        StoryVideoGuidanceMode::FirstAndLastFrames => {
            if segment.last_frames.confirmed_image_id.is_none() {
                return Err("请先确认尾帧，再启用首尾帧引导。".into());
            }
        }
        StoryVideoGuidanceMode::PreviousVideo => {
            if index == 0 || project.segments[index - 1].video.is_none() {
                return Err("当前分段没有可用的上一段成片。".into());
            }
        }
        StoryVideoGuidanceMode::SourceVideo => {
            if segment.archived_videos.is_empty() {
                return Err("当前分段没有可用于重做的原视频。".into());
            }
        }
    }
    project.segments[index].video_guidance_mode = input.mode;
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}
