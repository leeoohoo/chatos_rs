use super::*;

pub(super) fn validate_relations(
    project: &super::super::domain::StoryProject,
    segment: &StorySegment,
) -> Result<(), String> {
    if segment.scene_ids.is_empty() {
        return Err(incomplete_plan());
    }
    let relations = project
        .relations
        .iter()
        .filter(|value| value.segment_id == segment.id)
        .collect::<Vec<_>>();
    if segment.character_ids.iter().any(|character_id| {
        !relations
            .iter()
            .any(|value| &value.character_id == character_id)
    }) {
        return Err(incomplete_plan());
    }
    let relation_ids = relations
        .iter()
        .map(|value| value.id.as_str())
        .collect::<HashSet<_>>();
    if relation_ids.len() != relations.len()
        || relations.iter().any(|value| {
            value.id.is_empty()
                || value.id.len() > 128
                || !segment.character_ids.contains(&value.character_id)
                || !segment.scene_ids.contains(&value.scene_id)
                || value.action.trim().is_empty()
                || char_count(&value.action) > 400
                || value.position.trim().is_empty()
                || char_count(&value.position) > 400
                || value.start_second >= value.end_second
                || value.end_second > segment.seconds
        })
    {
        return Err(incomplete_plan());
    }
    for (index, left) in relations.iter().enumerate() {
        if relations.iter().skip(index + 1).any(|right| {
            left.character_id == right.character_id
                && left.scene_id != right.scene_id
                && left.start_second.max(right.start_second) < left.end_second.min(right.end_second)
        }) {
            return Err(incomplete_plan());
        }
    }
    Ok(())
}

pub(super) fn validate_segment_detail(
    detail: &StorySegmentDetail,
    duration: u8,
) -> Result<(), String> {
    if !(2..=15).contains(&duration)
        || detail.first_frame_prompt.trim().is_empty()
        || char_count(&detail.first_frame_prompt) > 3_000
        || detail
            .last_frame_prompt
            .as_ref()
            .is_some_and(|value| value.trim().is_empty() || char_count(value) > 3_000)
        || !(1..=8).contains(&detail.shots.len())
        || char_count(&detail.continuity_in) > 1_000
        || char_count(&detail.continuity_out) > 1_000
        || char_count(&detail.audio) > 1_000
        || char_count(&detail.constraints) > 2_000
    {
        return Err(incomplete_plan());
    }
    let mut cursor = 0;
    for shot in &detail.shots {
        if shot.start != cursor
            || shot.end <= shot.start
            || shot.end > duration
            || shot.prompt.trim().is_empty()
            || char_count(&shot.prompt) > 2_000
        {
            return Err(incomplete_plan());
        }
        cursor = shot.end;
    }
    if cursor != duration {
        return Err(incomplete_plan());
    }
    Ok(())
}

pub(super) fn validate_character_profile(profile: &StoryCharacterProfile) -> Result<(), String> {
    validate_profile_fields([
        &profile.role_in_story,
        &profile.appearance,
        &profile.personality,
        &profile.motivation,
        &profile.relationships,
        &profile.costume,
        &profile.consistency_notes,
    ])
}

pub(super) fn validate_scene_profile(profile: &StorySceneProfile) -> Result<(), String> {
    validate_profile_fields([
        &profile.role_in_story,
        &profile.setting,
        &profile.spatial_layout,
        &profile.lighting_and_palette,
        &profile.key_elements,
        &profile.atmosphere,
        &profile.consistency_notes,
    ])
}

pub(super) fn validate_profile_fields<'a>(
    values: impl IntoIterator<Item = &'a String>,
) -> Result<(), String> {
    if values
        .into_iter()
        .any(|value| value.trim().is_empty() || char_count(value) > 600)
    {
        Err(incomplete_plan())
    } else {
        Ok(())
    }
}

pub(super) fn validate_identifier_and_name(id: &str, name: &str) -> Result<(), String> {
    if id.trim().is_empty() || id.len() > 128 || name.trim().is_empty() || char_count(name) > 120 {
        Err(incomplete_plan())
    } else {
        Ok(())
    }
}

pub(super) fn guard_no_resource_collision(
    run: &StoryPlanningRun,
    id: &str,
    kind: &str,
) -> Result<(), String> {
    let collision = (kind != "character"
        && run.draft.characters.iter().any(|value| value.id == id))
        || (kind != "scene" && run.draft.scenes.iter().any(|value| value.id == id))
        || (kind != "prop" && run.draft.props.iter().any(|value| value.id == id));
    if collision {
        Err(forbidden_target())
    } else {
        Ok(())
    }
}

pub(super) fn has_read_segment(run: &StoryPlanningRun, segment_id: &str) -> bool {
    run.tool_receipts.values().any(|receipt| {
        receipt.name == "story_read_segment"
            && !receipt.outcome.is_error
            && serde_json::from_str::<SegmentArguments>(&receipt.arguments)
                .is_ok_and(|value| value.segment_id == segment_id)
    })
}

pub(super) fn segment_state(segment: &StorySegment) -> Value {
    let detail = segment.detail.as_ref();
    json!({
        "id": segment.id,
        "title": segment.title,
        "synopsis": clipped(&segment.synopsis, 1_000),
        "kind": segment_kind(segment.kind),
        "seconds": segment.seconds,
        "hasConfirmedFirstFrame": segment.first_frames.confirmed_image_id.is_some(),
        "hasConfirmedLastFrame": segment.last_frames.confirmed_image_id.is_some(),
        "videoCompleted": segment.video.is_some(),
        "firstFramePrompt": detail.map(|value| clipped(&value.first_frame_prompt, 2_500)),
        "lastFramePrompt": detail.map(|value| {
            value.last_frame_prompt.as_ref().map(|prompt| clipped(prompt, 2_500)).unwrap_or_else(|| {
                [value.shots.last().map(|shot| shot.prompt.as_str()), Some(value.continuity_out.as_str())]
                    .into_iter().flatten().filter(|part| !part.trim().is_empty())
                    .collect::<Vec<_>>().join("\n")
            })
        }),
        "continuityIn": detail.map(|value| clipped(&value.continuity_in, 1_000)),
        "continuityOut": detail.map(|value| clipped(&value.continuity_out, 1_000)),
        "constraints": detail.map(|value| clipped(&value.constraints, 1_500)),
        "shots": detail.map(|value| value.shots.iter().map(|shot| json!({
            "start": shot.start, "end": shot.end, "prompt": clipped(&shot.prompt, 1_200)
        })).collect::<Vec<_>>()),
        "videoRequest": segment.attempt.as_ref().map(|value| json!({
            "modelConfigID": value.model_config_id, "size": value.size,
            "ratio": value.ratio, "status": value.status
        })),
        "videoModelName": segment.video.as_ref().map(|value| value.model_name.clone())
    })
}

pub(super) fn resource_summaries(project: &super::super::domain::StoryProject) -> Vec<Value> {
    project
        .characters
        .iter()
        .map(|value| json!({"id": value.id, "name": value.name, "kind": "character"}))
        .chain(
            project
                .scenes
                .iter()
                .map(|value| json!({"id": value.id, "name": value.name, "kind": "scene"})),
        )
        .chain(
            project
                .props
                .iter()
                .map(|value| json!({"id": value.id, "name": value.name, "kind": "prop"})),
        )
        .collect()
}

pub(super) fn resource_prompt<'a>(
    project: &'a super::super::domain::StoryProject,
    id: &str,
) -> Option<&'a str> {
    project
        .characters
        .iter()
        .find(|value| value.id == id)
        .map(|value| value.image_prompt.as_str())
        .or_else(|| {
            project
                .scenes
                .iter()
                .find(|value| value.id == id)
                .map(|value| value.image_prompt.as_str())
        })
        .or_else(|| {
            project
                .props
                .iter()
                .find(|value| value.id == id)
                .map(|value| value.image_prompt.as_str())
        })
}

pub(super) fn graph_resource_node(
    kind: &str,
    id: &str,
    name: &str,
    prompt: &str,
    confirmed: bool,
) -> Value {
    json!({
        "id": format!("{kind}:{id}"), "entityID": id, "kind": kind,
        "name": name, "summary": clipped(prompt, 300), "hasWrittenProfile": true,
        "hasConfirmedImage": confirmed, "hasVideo": false
    })
}

pub(super) fn parse_no_arguments(arguments: &str) -> Result<(), String> {
    let value: serde_json::Map<String, Value> = decode(arguments)?;
    if value.is_empty() {
        Ok(())
    } else {
        Err(forbidden_target())
    }
}

pub(super) fn decode<T: for<'de> Deserialize<'de>>(arguments: &str) -> Result<T, String> {
    serde_json::from_str(arguments).map_err(|_| "剧情规划工具参数无效。".into())
}

pub(super) fn json_outcome(
    value: Value,
    made_progress: bool,
) -> Result<StoryAgentToolOutcome, String> {
    serde_json::to_string(&value)
        .map(|content| StoryAgentToolOutcome {
            content,
            made_progress,
            is_error: false,
        })
        .map_err(|_| incomplete_plan())
}

pub(super) fn outcome(content: impl Into<String>, made_progress: bool) -> StoryAgentToolOutcome {
    StoryAgentToolOutcome {
        content: content.into(),
        made_progress,
        is_error: false,
    }
}

pub(super) fn char_count(value: &str) -> usize {
    value.chars().count()
}

pub(super) fn char_slice(value: &str, offset: usize, limit: usize) -> String {
    value.chars().skip(offset).take(limit).collect()
}

pub(super) fn clipped(value: &str, limit: usize) -> String {
    char_slice(value, 0, limit)
}

pub(super) fn unique(values: &[String]) -> bool {
    values.iter().collect::<HashSet<_>>().len() == values.len()
}

pub(super) fn stage_name(stage: StoryPlanningStage) -> &'static str {
    match stage {
        StoryPlanningStage::Outline => "outline",
        StoryPlanningStage::Refine => "refine",
    }
}

pub(super) fn segment_kind(kind: StorySegmentKind) -> &'static str {
    match kind {
        StorySegmentKind::Story => "story",
        StorySegmentKind::Transition => "transition",
    }
}

pub(super) fn incomplete_plan() -> String {
    "计划尚未完成：必须读完原文、连续覆盖全剧，并保存本阶段所有目标。".into()
}

pub(super) fn wrong_stage() -> String {
    "此工具不属于当前规划阶段。".into()
}

pub(super) fn forbidden_target() -> String {
    "目标不在本次授权范围内，或已经存在不可覆盖的结果。".into()
}
