use super::*;

impl StoryStudioManager {
    pub(in crate::story_studio) fn begin_asset_image_generation(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryAssetImageGenerationInput,
    ) -> Result<StoryAssetImageGenerationIntent, String> {
        let session = self.activate_session(owner, generation)?;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let project_id = input.project_id.clone();
        let resource_id = input.resource_id.clone();
        let user_ideas = input.user_ideas.clone();
        let attempt_id = Uuid::new_v4().to_string();
        let saved_attempt_id = attempt_id.clone();
        let project = self.store.mutate_project(owner, &project_id, |project| {
            begin_story_asset_image_generation(
                project,
                &input,
                &saved_attempt_id,
                current_unix_milliseconds(),
            )
        })?;
        let prompt = story_asset_image_prompt(&project, &resource_id, &user_ideas)?;
        let model_config_id = project.models.image_model_id.clone();
        let snapshot =
            self.project_snapshot(owner, generation, presentation, &session, &project)?;
        Ok(StoryAssetImageGenerationIntent {
            snapshot,
            project_id,
            resource_id,
            attempt_id,
            model_config_id,
            prompt,
        })
    }

    pub(in crate::story_studio) fn complete_asset_image_generation(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        project_id: &str,
        resource_id: &str,
        attempt_id: &str,
        provider_result_id: String,
        provider_asset_id: String,
        source: &[u8],
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.activate_session(owner, generation)?;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let png = normalized_story_png(source)?;
        let filename = format!("image-{}.png", Uuid::new_v4().simple());
        let stored_filename = filename.clone();
        let project = self.store.mutate_project_with_image(
            owner,
            project_id,
            &filename,
            &png,
            |project| {
                complete_story_asset_image_generation(
                    project,
                    StoryAssetImageCompletion {
                        project_id,
                        resource_id,
                        attempt_id,
                        filename: stored_filename,
                        provider_result_id,
                        provider_asset_id,
                    },
                    current_unix_milliseconds(),
                )
            },
        )?;
        self.project_snapshot(owner, generation, presentation, &session, &project)
    }

    pub(in crate::story_studio) fn begin_frame_image_generation(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryFrameImageGenerationInput,
    ) -> Result<StoryFrameImageGenerationIntent, String> {
        let session = self.activate_session(owner, generation)?;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let attempt_id = Uuid::new_v4().to_string();
        let mut prepared = self.store.load_native_project(owner, &input.project_id)?;
        begin_story_frame_image_generation(&mut prepared, &input, &attempt_id, 0)?;
        let references = self.frame_image_references(owner, &prepared, &input)?;
        let prompt = story_frame_image_prompt(
            &prepared,
            &input,
            references.previous_tail_index,
            references.current_first_index,
        )?;
        let project_id = input.project_id.clone();
        let segment_id = input.segment_id.clone();
        let frame_role = input.frame_role;
        let saved_attempt_id = attempt_id.clone();
        let project = self.store.mutate_project(owner, &project_id, |project| {
            begin_story_frame_image_generation(
                project,
                &input,
                &saved_attempt_id,
                current_unix_milliseconds(),
            )
        })?;
        let snapshot =
            self.project_snapshot(owner, generation, presentation, &session, &project)?;
        Ok(StoryFrameImageGenerationIntent {
            snapshot,
            project_id,
            segment_id,
            frame_role,
            attempt_id,
            model_config_id: project.models.image_model_id.clone(),
            prompt,
            references: references.values,
        })
    }

    pub(super) fn frame_image_references(
        &self,
        owner: &str,
        project: &StoryProject,
        input: &StoryFrameImageGenerationInput,
    ) -> Result<StoryFrameImageReferences, String> {
        let segment_index = project
            .segments
            .iter()
            .position(|segment| segment.id == input.segment_id)
            .ok_or_else(media_error)?;
        let segment = &project.segments[segment_index];
        let ordered_ids = segment
            .character_ids
            .iter()
            .chain(segment.scene_ids.iter())
            .chain(segment.prop_ids.iter())
            .filter(|id| input.reference_resource_ids.contains(id))
            .cloned()
            .collect::<Vec<_>>();
        let owner_hash = owner_hash(owner)?;
        let mut references = Vec::with_capacity(ordered_ids.len() + 1);
        for resource_id in &ordered_ids {
            let media = project
                .resource_media(resource_id)
                .ok_or_else(media_error)?;
            let image = media
                .confirmed_image_id
                .as_ref()
                .and_then(|id| media.images.iter().find(|image| &image.id == id))
                .ok_or_else(media_error)?;
            references.push(StoryImageReference {
                name: format!("{}.png", story_resource_name(project, resource_id)?),
                mime_type: image.mime_type.clone(),
                bytes: self.store.read_media_asset(
                    &owner_hash,
                    &project.id,
                    &image.filename,
                    &image.mime_type,
                    MAXIMUM_STORY_IMAGE_BYTES,
                )?,
            });
        }
        let mut previous_tail_index = None;
        let mut current_first_index = None;
        let extra = match input.frame_role {
            StoryFrameRoleInput::First if segment_index > 0 => {
                confirmed_story_image(&project.segments[segment_index - 1].last_frames)
                    .map(|image| ("previous-segment-last-frame.png", image))
            }
            StoryFrameRoleInput::Last => confirmed_story_image(&segment.first_frames)
                .map(|image| ("current-segment-first-frame.png", image)),
            StoryFrameRoleInput::First => None,
        };
        if let Some((name, image)) = extra {
            references.push(StoryImageReference {
                name: name.into(),
                mime_type: image.mime_type.clone(),
                bytes: self.store.read_media_asset(
                    &owner_hash,
                    &project.id,
                    &image.filename,
                    &image.mime_type,
                    MAXIMUM_STORY_IMAGE_BYTES,
                )?,
            });
            match input.frame_role {
                StoryFrameRoleInput::First => previous_tail_index = Some(references.len()),
                StoryFrameRoleInput::Last => current_first_index = Some(references.len()),
            }
        }
        Ok(StoryFrameImageReferences {
            values: references,
            previous_tail_index,
            current_first_index,
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(in crate::story_studio) fn complete_frame_image_generation(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        project_id: &str,
        segment_id: &str,
        frame_role: StoryFrameRoleInput,
        attempt_id: &str,
        provider_result_id: String,
        provider_asset_id: String,
        source: &[u8],
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.activate_session(owner, generation)?;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let png = normalized_story_png(source)?;
        let filename = format!("image-{}.png", Uuid::new_v4().simple());
        let stored_filename = filename.clone();
        let project = self.store.mutate_project_with_image(
            owner,
            project_id,
            &filename,
            &png,
            |project| {
                complete_story_frame_image_generation(
                    project,
                    StoryFrameImageCompletion {
                        project_id,
                        segment_id,
                        frame_role,
                        attempt_id,
                        filename: stored_filename,
                        provider_result_id,
                        provider_asset_id,
                    },
                    current_unix_milliseconds(),
                )
            },
        )?;
        self.project_snapshot(owner, generation, presentation, &session, &project)
    }
}
