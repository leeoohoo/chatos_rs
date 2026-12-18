use super::*;

pub(crate) fn prepare_media_batch(
    project: &StoryProject,
    owner_user_id: &str,
    available_models: &[GatewayModelConfig],
    input: StoryMediaBatchPreviewInput,
) -> Result<StoryMediaBatchPreparation, String> {
    project.validate()?;
    let fingerprint = project_fingerprint(project)?;
    if input.project_id != project.id
        || input.base_fingerprint.is_empty()
        || input.base_fingerprint != fingerprint
    {
        return Err("剧情项目已被修改，请重新打开批量制作。".into());
    }
    validate_user_ideas(&input.user_ideas)?;

    let eligible_target_ids = eligible_target_ids(project, input.kind);
    let requested_target_ids = input
        .target_ids
        .unwrap_or_else(|| eligible_target_ids.clone());
    if requested_target_ids.is_empty()
        || requested_target_ids.len() > MAXIMUM_BATCH_STEPS
        || !all_unique(requested_target_ids.iter().map(String::as_str))
    {
        return Err("请选择至少一个可执行目标。".into());
    }
    let eligible = eligible_target_ids
        .iter()
        .map(String::as_str)
        .collect::<HashSet<_>>();
    if requested_target_ids
        .iter()
        .any(|target_id| !eligible.contains(target_id.as_str()))
    {
        return Err("所选目标状态已经变化，请刷新批量制作预览。".into());
    }

    let steps = match input.kind {
        StoryMediaBatchKind::Pipeline => pipeline_steps(project, &requested_target_ids)?,
        kind => requested_target_ids
            .iter()
            .map(|target_id| batch_step(kind, target_id))
            .collect(),
    };
    if steps.is_empty()
        || steps.len() > MAXIMUM_BATCH_STEPS
        || !all_unique(steps.iter().map(|step| step.id.as_str()))
        || steps
            .iter()
            .any(|step| step.kind == StoryMediaBatchKind::Pipeline)
    {
        return Err("批量制作步骤无效或超过 500 个，请缩小执行范围。".into());
    }
    validate_models_and_durations(project, owner_user_id, available_models, &steps)?;

    Ok(StoryMediaBatchPreparation {
        preview_id: Uuid::new_v4().to_string(),
        project_id: project.id.clone(),
        project_fingerprint: fingerprint,
        kind: input.kind,
        eligible_target_ids,
        requested_target_ids,
        steps,
        execution_mode: if input.kind == StoryMediaBatchKind::Videos {
            StoryMediaBatchExecutionMode::DirectVideos
        } else {
            StoryMediaBatchExecutionMode::PersistentBatch
        },
    })
}

pub(crate) fn eligible_target_ids(
    project: &StoryProject,
    kind: StoryMediaBatchKind,
) -> Vec<String> {
    match kind {
        StoryMediaBatchKind::Assets => resource_collections(project)
            .filter(|(_, media)| media.images.is_empty() && media.generation_attempt_id.is_none())
            .map(|(id, _)| id.to_owned())
            .collect(),
        StoryMediaBatchKind::Frames => project
            .segments
            .iter()
            .filter(|segment| {
                segment.detail.is_some()
                    && segment.attempt.is_none()
                    && segment.video.is_none()
                    && segment.first_frames.images.is_empty()
                    && segment.first_frames.generation_attempt_id.is_none()
                    && resources_are_confirmed(project, segment)
            })
            .map(|segment| segment.id.clone())
            .collect(),
        StoryMediaBatchKind::LastFrames => project
            .segments
            .iter()
            .filter(|segment| {
                segment.detail.is_some()
                    && segment.attempt.is_none()
                    && segment.video.is_none()
                    && segment.last_frames.images.is_empty()
                    && segment.last_frames.generation_attempt_id.is_none()
                    && resources_are_confirmed(project, segment)
            })
            .map(|segment| segment.id.clone())
            .collect(),
        StoryMediaBatchKind::Videos => project
            .segments
            .iter()
            .filter(|segment| segment_is_ready(segment))
            .map(|segment| segment.id.clone())
            .collect(),
        StoryMediaBatchKind::Pipeline => project
            .segments
            .iter()
            .filter(|segment| {
                segment.detail.is_some()
                    && segment.attempt.is_none()
                    && segment.video.is_none()
                    && segment.first_frames.generation_attempt_id.is_none()
                    && segment.last_frames.generation_attempt_id.is_none()
            })
            .map(|segment| segment.id.clone())
            .collect(),
    }
}

pub(super) fn pipeline_steps(
    project: &StoryProject,
    requested_target_ids: &[String],
) -> Result<Vec<StoryMediaBatchStepSnapshot>, String> {
    let requested = requested_target_ids
        .iter()
        .map(String::as_str)
        .collect::<HashSet<_>>();
    let segments = requested_target_ids
        .iter()
        .map(|target_id| {
            project
                .segments
                .iter()
                .find(|segment| &segment.id == target_id)
                .ok_or_else(|| "所选剧情分段已不存在。".to_owned())
        })
        .collect::<Result<Vec<_>, _>>()?;
    let referenced_resources = segments
        .iter()
        .flat_map(|segment| segment.resource_ids())
        .map(String::as_str)
        .collect::<HashSet<_>>();

    let mut steps = Vec::new();
    for (resource_id, media) in resource_collections(project) {
        if !referenced_resources.contains(resource_id) {
            continue;
        }
        if media.generation_attempt_id.is_some() {
            return Err("关联素材仍有未核对的图片提交，请先核对原任务。".into());
        }
        if media.confirmed_image_id.is_none() {
            require_no_unconfirmed_images(media)?;
            steps.push(batch_step(StoryMediaBatchKind::Assets, resource_id));
        }
    }
    // Keep each segment's first/tail pair adjacent, matching the macOS continuity queue.
    for segment in &segments {
        if segment.first_frames.confirmed_image_id.is_none() {
            require_no_unconfirmed_images(&segment.first_frames)?;
            steps.push(batch_step(StoryMediaBatchKind::Frames, &segment.id));
        }
        if segment.video_guidance_mode == StoryVideoGuidanceMode::FirstAndLastFrames
            && segment.last_frames.confirmed_image_id.is_none()
        {
            require_no_unconfirmed_images(&segment.last_frames)?;
            steps.push(batch_step(StoryMediaBatchKind::LastFrames, &segment.id));
        }
    }
    steps.extend(
        project
            .segments
            .iter()
            .filter(|segment| requested.contains(segment.id.as_str()))
            .map(|segment| batch_step(StoryMediaBatchKind::Videos, &segment.id)),
    );
    Ok(steps)
}

pub(super) fn validate_models_and_durations(
    project: &StoryProject,
    owner_user_id: &str,
    available_models: &[GatewayModelConfig],
    steps: &[StoryMediaBatchStepSnapshot],
) -> Result<(), String> {
    if steps
        .iter()
        .any(|step| step.kind != StoryMediaBatchKind::Videos)
    {
        require_eligible_model(
            &project.models.image_model_id,
            owner_user_id,
            available_models,
        )?;
    }
    if steps
        .iter()
        .any(|step| step.kind == StoryMediaBatchKind::Videos)
    {
        require_eligible_model(
            &project.models.video_model_id,
            owner_user_id,
            available_models,
        )?;
        if let Some(durations) = &project.models.supported_video_durations {
            let unsupported = steps.iter().any(|step| {
                step.kind == StoryMediaBatchKind::Videos
                    && project
                        .segments
                        .iter()
                        .find(|segment| segment.id == step.target_id)
                        .is_none_or(|segment| !durations.contains(&segment.seconds))
            });
            if unsupported {
                return Err("所选分段时长不受当前视频模型支持，请先调整时长。".into());
            }
        }
    }
    Ok(())
}

pub(super) fn require_eligible_model(
    model_id: &str,
    owner_user_id: &str,
    available_models: &[GatewayModelConfig],
) -> Result<(), String> {
    available_models
        .iter()
        .any(|model| {
            model.id == model_id
                && model.owner_user_id == owner_user_id
                && model.enabled
                && model.has_api_key
        })
        .then_some(())
        .ok_or_else(|| "所选模型已不可用，请刷新模型列表并重新选择。".into())
}

pub(super) fn validate_user_ideas(value: &str) -> Result<(), String> {
    if value.chars().count() > MAXIMUM_USER_IDEAS_CHARACTERS
        || value
            .chars()
            .any(|character| matches!(character as u32, 0..=8 | 11 | 12 | 14..=31 | 127))
    {
        return Err("批量制作补充要求无效。".into());
    }
    Ok(())
}

pub(super) fn require_no_unconfirmed_images(media: &StoryImageCollection) -> Result<(), String> {
    if media.images.is_empty() {
        Ok(())
    } else {
        Err("已有图片尚未确认版本。请先确认已有素材或首尾帧；一键执行不会替你选择已有版本。".into())
    }
}

pub(super) fn resource_collections(
    project: &StoryProject,
) -> impl Iterator<Item = (&str, &StoryImageCollection)> {
    project
        .characters
        .iter()
        .map(|resource| (resource.id.as_str(), &resource.media))
        .chain(
            project
                .scenes
                .iter()
                .map(|resource| (resource.id.as_str(), &resource.media)),
        )
        .chain(
            project
                .props
                .iter()
                .map(|resource| (resource.id.as_str(), &resource.media)),
        )
}

pub(super) fn resources_are_confirmed(project: &StoryProject, segment: &StorySegment) -> bool {
    segment.resource_ids().all(|resource_id| {
        project
            .resource_media(resource_id)
            .is_some_and(|media| media.confirmed_image_id.is_some())
    })
}

pub(super) fn segment_is_ready(segment: &StorySegment) -> bool {
    segment.detail.is_some()
        && segment.first_frames.confirmed_image_id.is_some()
        && segment.attempt.is_none()
        && segment.video.is_none()
}

pub(super) fn batch_step(
    kind: StoryMediaBatchKind,
    target_id: &str,
) -> StoryMediaBatchStepSnapshot {
    let prefix = match kind {
        StoryMediaBatchKind::Assets => "assets",
        StoryMediaBatchKind::Frames => "frames",
        StoryMediaBatchKind::LastFrames => "lastFrames",
        StoryMediaBatchKind::Videos => "videos",
        StoryMediaBatchKind::Pipeline => "pipeline",
    };
    StoryMediaBatchStepSnapshot {
        id: format!("{prefix}:{target_id}"),
        kind,
        target_id: target_id.to_owned(),
    }
}

pub(super) fn all_unique<'a>(values: impl Iterator<Item = &'a str>) -> bool {
    let mut seen = HashSet::new();
    values.into_iter().all(|value| seen.insert(value))
}

pub(super) fn valid_hash(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}
