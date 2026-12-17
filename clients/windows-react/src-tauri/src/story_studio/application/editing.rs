use super::*;

pub(in crate::story_studio) fn apply_story_project_settings(
    project: &mut StoryProject,
    input: StoryProjectSettingsInput,
    owner_user_id: &str,
    available_models: &[GatewayModelConfig],
    now_unix_ms: u64,
) -> Result<(), String> {
    if input.project_id != project.id {
        return Err("剧情设置已过期，请重新打开后再保存。".into());
    }
    let models = validated_model_selection(input.models, owner_user_id, available_models)?;
    if (has_unresolved_video(project) && models.video_model_id != project.models.video_model_id)
        || (has_unresolved_image(project) && models.image_model_id != project.models.image_model_id)
    {
        return Err("上次提交结果尚未确认，请先核对服务商任务记录。".into());
    }
    project.title = input.title.trim().to_owned();
    project.description = input.description;
    project.models = models;
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

pub(in crate::story_studio) fn apply_story_project_source(
    project: &mut StoryProject,
    input: StoryProjectSourceInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    if input.project_id != project.id
        || input.base_fingerprint.is_empty()
        || project_fingerprint(project)? != input.base_fingerprint
    {
        return Err("剧情项目已被修改，请重新打开后再保存。".into());
    }
    // Matches macOS StoryStudioViewModel.saveSource: source metadata is frozen once an outline
    // exists, because changing character offsets would invalidate every segment source range.
    if !project.segments.is_empty() {
        return Err("剧情已经生成分段，不能再修改原文、风格或画面比例。".into());
    }
    project.source = input.source;
    project.style = input.style;
    project.ratio = input.ratio;
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

pub(in crate::story_studio) fn apply_story_resource_prompt(
    project: &mut StoryProject,
    input: StoryResourcePromptInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    if input.project_id != project.id
        || input.base_fingerprint.is_empty()
        || project_fingerprint(project)? != input.base_fingerprint
    {
        return Err("剧情项目已被修改，请重新打开后再保存。".into());
    }
    let mut next = update_resource_prompt(project, &input.resource_id, input.prompt)?;
    next.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    *project = next;
    Ok(())
}

pub(in crate::story_studio) fn apply_story_segment_edit(
    project: &mut StoryProject,
    input: StorySegmentEditInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    if input.project_id != project.id
        || input.base_fingerprint.is_empty()
        || project_fingerprint(project)? != input.base_fingerprint
    {
        return Err("剧情项目已被修改，请重新打开后再保存。".into());
    }
    let mut next = apply_segment_edit(project, input.segment)?;
    next.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    *project = next;
    Ok(())
}

pub(in crate::story_studio) fn apply_story_segment_duration(
    project: &mut StoryProject,
    input: StorySegmentDurationInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    if !(2..=15).contains(&input.seconds)
        || project
            .models
            .supported_video_durations
            .as_ref()
            .is_some_and(|durations| !durations.contains(&input.seconds))
    {
        return Err("当前视频模型不支持这个分段时长。".into());
    }
    let segment = project
        .segments
        .iter()
        .find(|segment| segment.id == input.segment_id)
        .filter(|segment| segment.attempt.is_none() && segment.video.is_none())
        .ok_or_else(|| "当前分段不能修改时长。".to_owned())?;
    if segment.seconds == input.seconds {
        return Ok(());
    }
    let seconds = input.seconds;
    let relations = project
        .relations
        .iter()
        .filter(|relation| relation.segment_id == input.segment_id)
        .map(|relation| {
            let start_second = relation.start_second.min(seconds.saturating_sub(1));
            let mut end_second = relation.end_second.min(seconds);
            if end_second <= start_second {
                end_second = seconds.min(start_second.saturating_add(1));
            }
            super::super::domain::StorySegmentRelationEdit {
                id: relation.id.clone(),
                character_id: relation.character_id.clone(),
                scene_id: relation.scene_id.clone(),
                action: relation.action.clone(),
                position: relation.position.clone(),
                start_second,
                end_second,
            }
        })
        .collect();
    let edit = StorySegmentEdit {
        segment_id: segment.id.clone(),
        title: segment.title.clone(),
        synopsis: segment.synopsis.clone(),
        kind: segment.kind,
        seconds,
        detail: None,
        character_ids: segment.character_ids.clone(),
        scene_ids: segment.scene_ids.clone(),
        prop_ids: segment.prop_ids.clone(),
        video_guidance_mode: segment.video_guidance_mode,
        relations,
    };
    let mut next = apply_segment_edit(project, edit)?;
    next.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    *project = next;
    Ok(())
}

pub(in crate::story_studio) fn apply_story_segment_structure(
    project: &mut StoryProject,
    input: StorySegmentStructureInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    if input.project_id != project.id
        || input.base_fingerprint.is_empty()
        || project_fingerprint(project)? != input.base_fingerprint
    {
        return Err("剧情项目已被修改，请重新打开后再保存。".into());
    }
    let has_unresolved_jobs = project
        .characters
        .iter()
        .map(|value| &value.media)
        .chain(project.scenes.iter().map(|value| &value.media))
        .chain(project.props.iter().map(|value| &value.media))
        .any(|media| media.generation_attempt_id.is_some())
        || project.segments.iter().any(|segment| {
            segment.attempt.is_some()
                || segment.first_frames.generation_attempt_id.is_some()
                || segment.last_frames.generation_attempt_id.is_some()
        });
    if has_unresolved_jobs
        || project
            .segments
            .iter()
            .any(|segment| segment.video.is_some())
    {
        return Err("存在进行中的媒体任务或已完成视频，不能调整剧情结构。".into());
    }
    match input.mutation.operation {
        StorySegmentStructureOperation::Add => {
            if input.mutation.segment_id.is_some() || input.mutation.offset.is_some() {
                return Err("新增剧情分段参数无效。".into());
            }
            let end = project.source.chars().count();
            if end == 0 {
                return Err("请先填写剧情原文。".into());
            }
            project.segments.push(StorySegment {
                id: Uuid::new_v4().to_string(),
                title: "新分段".into(),
                synopsis: "请编辑本段剧情与镜头计划".into(),
                kind: StorySegmentKind::Story,
                seconds: 15,
                source_range: StorySourceRange {
                    start: end.saturating_sub(1),
                    end,
                },
                character_ids: Vec::new(),
                scene_ids: Vec::new(),
                prop_ids: Vec::new(),
                detail: None,
                first_frames: StoryImageCollection::default(),
                user_selected_first_frame_id: None,
                inherited_first_frame_source_segment_id: None,
                last_frames: StoryImageCollection::default(),
                actual_video_last_frame_id: None,
                video_guidance_mode: StoryVideoGuidanceMode::FirstFrame,
                attempt: None,
                previous_attempts: Vec::new(),
                video: None,
                archived_videos: Vec::new(),
                error: None,
            });
        }
        StorySegmentStructureOperation::Delete => {
            let segment_id = input
                .mutation
                .segment_id
                .filter(|_| input.mutation.offset.is_none())
                .ok_or_else(|| "删除剧情分段参数无效。".to_owned())?;
            let count = project.segments.len();
            project.segments.retain(|segment| segment.id != segment_id);
            if count == project.segments.len() {
                return Err("剧情分段已经变化，请重新打开后再试。".into());
            }
            project
                .relations
                .retain(|relation| relation.segment_id != segment_id);
        }
        StorySegmentStructureOperation::Move => {
            let segment_id = input
                .mutation
                .segment_id
                .ok_or_else(|| "剧情分段移动参数无效。".to_owned())?;
            let offset = input
                .mutation
                .offset
                .ok_or_else(|| "剧情分段移动参数无效。".to_owned())?;
            if !matches!(offset, -1 | 1) {
                return Err("剧情分段移动参数无效。".into());
            }
            let index = project
                .segments
                .iter()
                .position(|segment| segment.id == segment_id)
                .ok_or_else(|| "剧情分段已经变化，请重新打开后再试。".to_owned())?;
            let target = index as isize + offset as isize;
            if target < 0 || target >= project.segments.len() as isize {
                return Err("剧情分段无法继续移动。".into());
            }
            project.segments.swap(index, target as usize);
        }
    }
    for segment in &mut project.segments {
        segment.detail = None;
        segment.first_frames.confirmed_image_id = None;
        segment.last_frames.confirmed_image_id = None;
    }
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}

pub(in crate::story_studio) fn apply_story_image_confirmation(
    project: &mut StoryProject,
    input: StoryImageConfirmationInput,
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
        _ => return Err("剧情图片确认目标无效。".into()),
    };
    let mut next = confirm_image(project, &target, &input.image_id)?
        .ok_or_else(|| "剧情图片确认状态没有变化。".to_owned())?;
    next.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    *project = next;
    Ok(())
}

pub(in crate::story_studio) fn apply_story_last_frame_clear(
    project: &mut StoryProject,
    input: StoryLastFrameClearInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    let mut next = clear_confirmed_last_frame(project, &input.segment_id)?
        .ok_or_else(|| "剧情尾帧确认状态没有变化。".to_owned())?;
    next.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    *project = next;
    Ok(())
}

pub(in crate::story_studio) fn allow_story_image_retry(
    project: &mut StoryProject,
    input: StoryImageRetryInput,
    now_unix_ms: u64,
) -> Result<(), String> {
    require_story_fingerprint(project, &input.project_id, &input.base_fingerprint)?;
    match (input.resource_id, input.segment_id, input.frame_role) {
        (Some(resource_id), None, None) => {
            let media = project
                .characters
                .iter_mut()
                .find(|value| value.id == resource_id)
                .map(|value| &mut value.media)
                .or_else(|| {
                    project
                        .scenes
                        .iter_mut()
                        .find(|value| value.id == resource_id)
                        .map(|value| &mut value.media)
                })
                .or_else(|| {
                    project
                        .props
                        .iter_mut()
                        .find(|value| value.id == resource_id)
                        .map(|value| &mut value.media)
                })
                .ok_or_else(|| "剧情图片目标已不存在。".to_owned())?;
            if media.generation_attempt_id.take().is_none() {
                return Err("当前图片没有需要核对的提交。".into());
            }
        }
        (None, Some(segment_id), Some(role)) => {
            let segment = project
                .segments
                .iter_mut()
                .find(|value| value.id == segment_id)
                .ok_or_else(|| "剧情图片目标已不存在。".to_owned())?;
            let frames = match role {
                StoryFrameRoleInput::First => &mut segment.first_frames,
                StoryFrameRoleInput::Last => &mut segment.last_frames,
            };
            if frames.generation_attempt_id.take().is_none() {
                return Err("当前图片没有需要核对的提交。".into());
            }
        }
        _ => return Err("剧情图片目标无效。".into()),
    }
    project.updated_at_unix_ms = now_unix_ms.max(project.updated_at_unix_ms);
    project.validate()
}
