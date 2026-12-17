use super::*;

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(in crate::story_studio) struct StorySegmentRelationEdit {
    pub id: String,
    pub character_id: String,
    pub scene_id: String,
    pub action: String,
    pub position: String,
    pub start_second: u8,
    pub end_second: u8,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(in crate::story_studio) struct StorySegmentEdit {
    pub segment_id: String,
    pub title: String,
    pub synopsis: String,
    pub kind: StorySegmentKind,
    pub seconds: u8,
    pub detail: Option<StorySegmentDetail>,
    pub character_ids: Vec<String>,
    pub scene_ids: Vec<String>,
    pub prop_ids: Vec<String>,
    pub video_guidance_mode: StoryVideoGuidanceMode,
    pub relations: Vec<StorySegmentRelationEdit>,
}

pub(in crate::story_studio) fn apply_segment_edit(
    project: &StoryProject,
    edit: StorySegmentEdit,
) -> Result<StoryProject, String> {
    let mut next = project.clone();
    let index = next
        .segments
        .iter()
        .position(|segment| segment.id == edit.segment_id)
        .filter(|index| {
            next.segments[*index].attempt.is_none() && next.segments[*index].video.is_none()
        })
        .ok_or_else(invalid_target)?;
    if let Some(detail) = &edit.detail {
        detail.validate(edit.seconds)?;
    }
    let relations = edit
        .relations
        .into_iter()
        .map(|relation| StorySegmentRelation {
            id: relation.id,
            segment_id: edit.segment_id.clone(),
            character_id: relation.character_id,
            scene_id: relation.scene_id,
            action: relation.action,
            position: relation.position,
            start_second: relation.start_second,
            end_second: relation.end_second,
        })
        .collect::<Vec<_>>();
    let original = &next.segments[index];
    let original_relations = next
        .relations
        .iter()
        .filter(|relation| relation.segment_id == edit.segment_id)
        .cloned()
        .collect::<Vec<_>>();
    let changes_continuity = original.synopsis != edit.synopsis
        || original.kind != edit.kind
        || original.seconds != edit.seconds
        || original.detail.as_ref().map(|detail| &detail.continuity_in)
            != edit.detail.as_ref().map(|detail| &detail.continuity_in)
        || original
            .detail
            .as_ref()
            .map(|detail| &detail.continuity_out)
            != edit.detail.as_ref().map(|detail| &detail.continuity_out)
        || original.character_ids != edit.character_ids
        || original.scene_ids != edit.scene_ids
        || original.prop_ids != edit.prop_ids
        || original_relations != relations;
    if changes_continuity {
        let segment_count = next.segments.len();
        for adjacent in [index.checked_sub(1), index.checked_add(1)]
            .into_iter()
            .flatten()
            .filter(|adjacent| *adjacent < segment_count)
        {
            if next.segments[adjacent].attempt.is_none() {
                next.segments[adjacent].detail = None;
                next.segments[adjacent].first_frames.confirmed_image_id = None;
                next.segments[adjacent].last_frames.confirmed_image_id = None;
            }
        }
    }
    let segment = &mut next.segments[index];
    segment.title = edit.title;
    segment.synopsis = edit.synopsis;
    segment.kind = edit.kind;
    segment.seconds = edit.seconds;
    segment.detail = edit.detail;
    segment.character_ids = edit.character_ids;
    segment.scene_ids = edit.scene_ids;
    segment.prop_ids = edit.prop_ids;
    segment.video_guidance_mode = edit.video_guidance_mode;
    segment.first_frames.confirmed_image_id = None;
    segment.last_frames.confirmed_image_id = None;
    next.relations
        .retain(|relation| relation.segment_id != edit.segment_id);
    next.relations.extend(relations);
    next.validate()?;
    Ok(next)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::story_studio) enum StoryImageTarget {
    Resource {
        resource_id: String,
    },
    Frame {
        segment_id: String,
        role: StoryFrameRole,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::story_studio) enum StoryFrameRole {
    First,
    Last,
}

pub(in crate::story_studio) fn attach_imported_image(
    project: &StoryProject,
    target: &StoryImageTarget,
    image: StoryImage,
    confirms_imported_image: bool,
) -> Result<StoryProject, String> {
    let mut next = project.clone();
    match target {
        StoryImageTarget::Resource { resource_id } => {
            let should_confirm = {
                let media = next
                    .resource_media(resource_id)
                    .ok_or_else(invalid_target)?;
                confirms_imported_image || media.confirmed_image_id.is_none()
            };
            let image_id = image.id.clone();
            let media = next
                .resource_media_mut(resource_id)
                .ok_or_else(invalid_target)?;
            media.images.push(image);
            if should_confirm {
                media.confirmed_image_id = Some(image_id);
                next.invalidate_dependent_frames(resource_id);
            }
        }
        StoryImageTarget::Frame { segment_id, role } => {
            let segment = next
                .segments
                .iter_mut()
                .find(|segment| segment.id == *segment_id && segment.attempt.is_none())
                .ok_or_else(invalid_target)?;
            let image_id = image.id.clone();
            match role {
                StoryFrameRole::First => {
                    let should_confirm = confirms_imported_image
                        || segment.first_frames.confirmed_image_id.is_none();
                    segment.first_frames.images.push(image);
                    if should_confirm {
                        segment.first_frames.confirmed_image_id = Some(image_id.clone());
                        segment.user_selected_first_frame_id = Some(image_id);
                        segment.inherited_first_frame_source_segment_id = None;
                    }
                }
                StoryFrameRole::Last => {
                    let should_confirm =
                        confirms_imported_image || segment.last_frames.confirmed_image_id.is_none();
                    segment.last_frames.images.push(image);
                    if should_confirm {
                        segment.last_frames.confirmed_image_id = Some(image_id);
                    }
                }
            }
        }
    }
    next.validate()?;
    Ok(next)
}

pub(in crate::story_studio) fn confirm_image(
    project: &StoryProject,
    target: &StoryImageTarget,
    image_id: &str,
) -> Result<Option<StoryProject>, String> {
    let mut next = project.clone();
    match target {
        StoryImageTarget::Resource { resource_id } => {
            let media = next
                .resource_media(resource_id)
                .ok_or_else(invalid_target)?;
            if !media.images.iter().any(|image| image.id == image_id)
                || media.confirmed_image_id.as_deref() == Some(image_id)
            {
                return Ok(None);
            }
            if next.has_unresolved_dependent_video(resource_id) {
                return Err("存在尚未核对的服务商提交，暂时不能切换素材版本。".into());
            }
            next.resource_media_mut(resource_id)
                .ok_or_else(invalid_target)?
                .confirmed_image_id = Some(image_id.to_owned());
            next.invalidate_dependent_frames(resource_id);
        }
        StoryImageTarget::Frame { segment_id, role } => {
            let segment = next
                .segments
                .iter_mut()
                .find(|segment| segment.id == *segment_id && segment.attempt.is_none())
                .ok_or_else(invalid_target)?;
            let media = match role {
                StoryFrameRole::First => &mut segment.first_frames,
                StoryFrameRole::Last => &mut segment.last_frames,
            };
            if !media.images.iter().any(|image| image.id == image_id) {
                return Ok(None);
            }
            media.confirmed_image_id = Some(image_id.to_owned());
            if *role == StoryFrameRole::First {
                segment.user_selected_first_frame_id = Some(image_id.to_owned());
                segment.inherited_first_frame_source_segment_id = None;
            }
        }
    }
    next.validate()?;
    Ok(Some(next))
}

pub(in crate::story_studio) fn clear_confirmed_last_frame(
    project: &StoryProject,
    segment_id: &str,
) -> Result<Option<StoryProject>, String> {
    let mut next = project.clone();
    let segment = next
        .segments
        .iter_mut()
        .find(|segment| {
            segment.id == segment_id && segment.attempt.is_none() && segment.video.is_none()
        })
        .ok_or_else(invalid_target)?;
    if segment.last_frames.confirmed_image_id.is_none()
        && segment.video_guidance_mode != StoryVideoGuidanceMode::FirstAndLastFrames
    {
        return Ok(None);
    }
    segment.last_frames.confirmed_image_id = None;
    if segment.video_guidance_mode == StoryVideoGuidanceMode::FirstAndLastFrames {
        segment.video_guidance_mode = StoryVideoGuidanceMode::FirstFrame;
    }
    next.validate()?;
    Ok(Some(next))
}

pub(in crate::story_studio) fn confirm_latest_resource_images(
    project: &StoryProject,
    resource_ids: &[String],
) -> Result<Option<StoryProject>, String> {
    let requested = resource_ids
        .iter()
        .map(String::as_str)
        .collect::<HashSet<_>>();
    if requested.is_empty() {
        return Ok(None);
    }
    let mut next = project.clone();
    let known_ids = next
        .characters
        .iter()
        .map(|value| value.id.clone())
        .chain(next.scenes.iter().map(|value| value.id.clone()))
        .chain(next.props.iter().map(|value| value.id.clone()))
        .filter(|id| requested.contains(id.as_str()))
        .collect::<Vec<_>>();
    let mut changed = false;
    for resource_id in known_ids {
        let latest_id = next
            .resource_media(&resource_id)
            .and_then(|media| media.images.last())
            .map(|image| image.id.clone());
        let Some(latest_id) = latest_id else { continue };
        if next
            .resource_media(&resource_id)
            .is_some_and(|media| media.confirmed_image_id.as_deref() == Some(&latest_id))
        {
            continue;
        }
        if next.has_unresolved_dependent_video(&resource_id) {
            return Err("存在尚未核对的服务商提交，暂时不能切换素材版本。".into());
        }
        next.resource_media_mut(&resource_id)
            .ok_or_else(invalid_target)?
            .confirmed_image_id = Some(latest_id);
        next.invalidate_dependent_frames(&resource_id);
        changed = true;
    }
    if !changed {
        return Ok(None);
    }
    next.validate()?;
    Ok(Some(next))
}

pub(in crate::story_studio) fn confirm_latest_frames(
    project: &StoryProject,
    segment_id: &str,
    use_confirmed_last_frame_for_video: bool,
) -> Result<Option<StoryProject>, String> {
    let mut next = project.clone();
    let segment = next
        .segments
        .iter_mut()
        .find(|segment| {
            segment.id == segment_id && segment.attempt.is_none() && segment.video.is_none()
        })
        .ok_or_else(invalid_target)?;
    let mut changed = false;
    if segment.first_frames.confirmed_image_id.is_none() {
        if let Some(latest) = segment.first_frames.images.last() {
            segment.first_frames.confirmed_image_id = Some(latest.id.clone());
            segment.user_selected_first_frame_id = Some(latest.id.clone());
            segment.inherited_first_frame_source_segment_id = None;
            changed = true;
        }
    }
    if segment.last_frames.confirmed_image_id.is_none() {
        if let Some(latest) = segment.last_frames.images.last() {
            segment.last_frames.confirmed_image_id = Some(latest.id.clone());
            changed = true;
        }
    }
    if use_confirmed_last_frame_for_video
        && segment.last_frames.confirmed_image_id.is_some()
        && segment.video_guidance_mode != StoryVideoGuidanceMode::FirstAndLastFrames
    {
        segment.video_guidance_mode = StoryVideoGuidanceMode::FirstAndLastFrames;
        changed = true;
    }
    if !changed {
        return Ok(None);
    }
    next.validate()?;
    Ok(Some(next))
}

pub(super) fn all_unique<'a, T: Eq + std::hash::Hash + 'a>(
    mut values: impl Iterator<Item = &'a T>,
) -> bool {
    let mut seen = HashSet::new();
    values.all(|value| seen.insert(value))
}

pub(super) fn validate_profile_fields<'a>(
    values: impl IntoIterator<Item = &'a String>,
) -> Result<(), String> {
    if values
        .into_iter()
        .any(|value| value.trim().is_empty() || value.chars().count() > 600)
    {
        Err(invalid_story())
    } else {
        Ok(())
    }
}

pub(in crate::story_studio) fn valid_storage_filename(value: &str) -> bool {
    !value.is_empty()
        && !value.starts_with('.')
        && !value.contains('/')
        && !value.contains('\\')
        && value != "."
        && value != ".."
}

pub(super) fn invalid_story() -> String {
    "剧情数据无效，请重新打开后再试。".into()
}

pub(super) fn invalid_target() -> String {
    "剧情媒体目标已经变化，请重新选择后再试。".into()
}
