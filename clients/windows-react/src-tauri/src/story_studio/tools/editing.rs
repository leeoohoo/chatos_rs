use super::*;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct RelationArguments {
    #[serde(rename = "relationID")]
    pub(super) relation_id: String,
    #[serde(rename = "characterID")]
    pub(super) character_id: String,
    #[serde(rename = "sceneID")]
    pub(super) scene_id: String,
    pub(super) action: String,
    pub(super) position: String,
    pub(super) start_second: u8,
    pub(super) end_second: u8,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct SaveRelationsArguments {
    #[serde(rename = "segmentID")]
    pub(super) segment_id: String,
    #[serde(rename = "characterIDs")]
    pub(super) character_ids: Vec<String>,
    #[serde(rename = "sceneIDs")]
    pub(super) scene_ids: Vec<String>,
    #[serde(rename = "propIDs")]
    pub(super) prop_ids: Vec<String>,
    pub(super) relations: Vec<RelationArguments>,
}

pub(super) fn save_segment_relations(
    arguments: &str,
    run: &mut StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    let arguments: SaveRelationsArguments = decode(arguments)?;
    if run.stage != StoryPlanningStage::Outline && !run.target_ids.contains(&arguments.segment_id) {
        return Err(forbidden_target());
    }
    if arguments.character_ids.len() > 8
        || arguments.scene_ids.is_empty()
        || arguments.scene_ids.len() > 8
        || arguments.prop_ids.len() > 8
        || arguments.relations.len() > 8
        || !unique(&arguments.character_ids)
        || !unique(&arguments.scene_ids)
        || !unique(&arguments.prop_ids)
    {
        return Err(incomplete_plan());
    }
    let index = run
        .draft
        .segments
        .iter()
        .position(|value| value.id == arguments.segment_id)
        .ok_or_else(forbidden_target)?;
    if run.draft.segments[index].attempt.is_some()
        || run.draft.segments[index].video.is_some()
        || run.draft.segments[index].detail.is_some()
    {
        return Err(forbidden_target());
    }
    let relations = arguments
        .relations
        .into_iter()
        .map(|value| StorySegmentRelation {
            id: value.relation_id,
            segment_id: arguments.segment_id.clone(),
            character_id: value.character_id,
            scene_id: value.scene_id,
            action: value.action,
            position: value.position,
            start_second: value.start_second,
            end_second: value.end_second,
        })
        .collect::<Vec<_>>();
    let existing = run
        .draft
        .relations
        .iter()
        .filter(|value| value.segment_id == arguments.segment_id)
        .cloned()
        .collect::<Vec<_>>();
    if run.draft.segments[index].character_ids == arguments.character_ids
        && run.draft.segments[index].scene_ids == arguments.scene_ids
        && run.draft.segments[index].prop_ids == arguments.prop_ids
        && existing == relations
    {
        return Ok(outcome("关联关系已保存", false));
    }
    run.draft.segments[index].character_ids = arguments.character_ids;
    run.draft.segments[index].scene_ids = arguments.scene_ids;
    run.draft.segments[index].prop_ids = arguments.prop_ids;
    run.draft
        .relations
        .retain(|value| value.segment_id != arguments.segment_id);
    run.draft.relations.extend(relations);
    run.draft.validate()?;
    validate_relations(&run.draft, &run.draft.segments[index])?;
    Ok(outcome("本段人物、场景与动作关系已保存", true))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct SummaryArguments {
    pub(super) summary: String,
}

pub(super) fn save_summary(
    arguments: &str,
    run: &mut StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    if run.stage != StoryPlanningStage::Outline {
        return Err(wrong_stage());
    }
    let arguments: SummaryArguments = decode(arguments)?;
    if arguments.summary.trim().is_empty() || char_count(&arguments.summary) > 4_000 {
        return Err(incomplete_plan());
    }
    let changed = run.draft.summary != arguments.summary;
    run.draft.summary = arguments.summary;
    Ok(outcome("全剧摘要已保存", changed))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct UpsertAssetArguments {
    pub(super) id: String,
    pub(super) kind: String,
    pub(super) name: String,
    pub(super) prompt: String,
}

pub(super) fn upsert_asset(
    arguments: &str,
    run: &mut StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    if run.stage != StoryPlanningStage::Outline {
        return Err(wrong_stage());
    }
    let arguments: UpsertAssetArguments = decode(arguments)?;
    if arguments.kind != "prop" {
        return Err(wrong_stage());
    }
    validate_identifier_and_name(&arguments.id, &arguments.name)?;
    if arguments.prompt.trim().is_empty() || char_count(&arguments.prompt) > 2_000 {
        return Err(incomplete_plan());
    }
    let value = StoryProp {
        id: arguments.id.clone(),
        name: arguments.name,
        description: arguments.prompt.clone(),
        image_prompt: arguments.prompt,
        media: StoryImageCollection::default(),
    };
    if let Some(index) = run.draft.props.iter().position(|item| item.id == value.id) {
        if run.draft.props[index] == value {
            return Ok(outcome("素材定义已存在，无需重复创建", false));
        }
        if !run.draft.props[index].media.images.is_empty() {
            return Err(forbidden_target());
        }
        run.draft.props[index] = value;
    } else {
        guard_no_resource_collision(run, &value.id, "prop")?;
        run.draft.props.push(value);
    }
    run.draft.validate()?;
    Ok(outcome(format!("素材已保存：{}", arguments.id), true))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct CharacterProfileArguments {
    pub(super) id: String,
    pub(super) name: String,
    pub(super) profile: StoryCharacterProfile,
}

pub(super) fn save_character_profile(
    arguments: &str,
    run: &mut StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    if run.stage != StoryPlanningStage::Outline || run.read_through == 0 {
        return Err(wrong_stage());
    }
    let arguments: CharacterProfileArguments = decode(arguments)?;
    validate_identifier_and_name(&arguments.id, &arguments.name)?;
    validate_character_profile(&arguments.profile)?;
    let image_prompt = [
        arguments.profile.appearance.as_str(),
        arguments.profile.costume.as_str(),
        arguments.profile.consistency_notes.as_str(),
    ]
    .join("\n");
    let value = StoryCharacter {
        id: arguments.id.clone(),
        name: arguments.name.clone(),
        profile: arguments.profile,
        image_prompt,
        media: StoryImageCollection::default(),
    };
    if let Some(index) = run
        .draft
        .characters
        .iter()
        .position(|item| item.id == value.id)
    {
        if run.draft.characters[index] == value {
            return Ok(outcome("人物文字画像已保存", false));
        }
        if !run.draft.characters[index].media.images.is_empty() {
            return Err(forbidden_target());
        }
        run.draft.characters[index] = value;
    } else {
        guard_no_resource_collision(run, &value.id, "character")?;
        run.draft.characters.push(value);
    }
    run.draft.validate()?;
    Ok(outcome(
        format!("人物文字画像已保存：{}。没有生成图片。", arguments.name),
        true,
    ))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct SceneProfileArguments {
    pub(super) id: String,
    pub(super) name: String,
    pub(super) profile: StorySceneProfile,
}

pub(super) fn save_scene_profile(
    arguments: &str,
    run: &mut StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    if run.stage != StoryPlanningStage::Outline || run.read_through == 0 {
        return Err(wrong_stage());
    }
    let arguments: SceneProfileArguments = decode(arguments)?;
    validate_identifier_and_name(&arguments.id, &arguments.name)?;
    validate_scene_profile(&arguments.profile)?;
    let image_prompt = [
        arguments.profile.setting.as_str(),
        arguments.profile.spatial_layout.as_str(),
        arguments.profile.lighting_and_palette.as_str(),
        arguments.profile.key_elements.as_str(),
        arguments.profile.atmosphere.as_str(),
        arguments.profile.consistency_notes.as_str(),
    ]
    .join("\n");
    let value = StoryScene {
        id: arguments.id.clone(),
        name: arguments.name.clone(),
        profile: arguments.profile,
        image_prompt,
        media: StoryImageCollection::default(),
    };
    if let Some(index) = run.draft.scenes.iter().position(|item| item.id == value.id) {
        if run.draft.scenes[index] == value {
            return Ok(outcome("场景文字画像已保存", false));
        }
        if !run.draft.scenes[index].media.images.is_empty() {
            return Err(forbidden_target());
        }
        run.draft.scenes[index] = value;
    } else {
        guard_no_resource_collision(run, &value.id, "scene")?;
        run.draft.scenes.push(value);
    }
    run.draft.validate()?;
    Ok(outcome(
        format!("场景文字画像已保存：{}。没有生成图片。", arguments.name),
        true,
    ))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct AppendSegmentsArguments {
    pub(super) segments: Vec<AppendSegment>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct AppendSegment {
    pub(super) id: String,
    pub(super) title: String,
    pub(super) synopsis: String,
    pub(super) kind: StorySegmentKind,
    pub(super) seconds: u8,
    pub(super) source_start: usize,
    pub(super) source_end: usize,
}

pub(super) fn append_segments(
    arguments: &str,
    run: &mut StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    if run.stage != StoryPlanningStage::Outline {
        return Err(wrong_stage());
    }
    let arguments: AppendSegmentsArguments = decode(arguments)?;
    if !(1..=5).contains(&arguments.segments.len()) {
        return Err(incomplete_plan());
    }
    let durations = run
        .draft
        .models
        .supported_video_durations
        .clone()
        .unwrap_or_else(|| (2..=15).collect());
    let mut cursor = run
        .draft
        .segments
        .last()
        .map(|value| value.source_range.end)
        .unwrap_or(0);
    for value in arguments.segments {
        validate_identifier_and_name(&value.id, &value.title)?;
        let previous_kind = run.draft.segments.last().map(|segment| segment.kind);
        let valid_range = match value.kind {
            StorySegmentKind::Story => {
                value.source_start == cursor
                    && value.source_end > cursor
                    && value.source_end <= run.read_through
            }
            StorySegmentKind::Transition => {
                value.source_start == cursor && value.source_end == cursor
            }
        };
        if !valid_range
            || !durations.contains(&value.seconds)
            || (value.kind == StorySegmentKind::Transition
                && (previous_kind.is_none() || previous_kind == Some(StorySegmentKind::Transition)))
            || run
                .draft
                .segments
                .iter()
                .any(|segment| segment.id == value.id)
            || value.synopsis.trim().is_empty()
            || char_count(&value.synopsis) > 2_000
        {
            return Err(incomplete_plan());
        }
        let kind = value.kind;
        let source_end = value.source_end;
        run.draft.segments.push(StorySegment {
            id: value.id,
            title: value.title,
            synopsis: value.synopsis,
            kind,
            seconds: value.seconds,
            source_range: StorySourceRange {
                start: value.source_start,
                end: source_end,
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
        if kind == StorySegmentKind::Story {
            cursor = source_end;
        }
    }
    run.draft.validate()?;
    Ok(outcome(
        format!(
            "已追加分段（含明确类型与时长）；已覆盖原文至 {cursor} / {}",
            char_count(&run.draft.source)
        ),
        true,
    ))
}
