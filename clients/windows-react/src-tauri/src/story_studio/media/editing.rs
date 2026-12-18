use super::*;

impl StoryStudioManager {
    pub(in crate::story_studio) fn create_project(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        input: StoryProjectCreationInput,
        available_models: &[GatewayModelConfig],
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.activate_session(owner_user_id, authentication_generation)?;
        let project = make_story_project(
            input,
            owner_user_id,
            available_models,
            current_unix_milliseconds(),
        )?;
        self.store.save(owner_user_id, &project)?;
        self.project_snapshot(
            owner_user_id,
            authentication_generation,
            presentation_id,
            &session,
            &project,
        )
    }

    fn edit_project(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        project_id: String,
        change: impl FnOnce(&mut super::super::domain::StoryProject, u64) -> Result<(), String>,
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.require_active_session(owner, generation, None)?.token;
        let check = || {
            self.require_active_session(owner, generation, Some(&session))?;
            self.media
                .require_open_presentation(owner, generation, presentation)
        };
        check()?;
        let project = self.store.mutate_project(owner, &project_id, |project| {
            check()?;
            change(project, current_unix_milliseconds())?;
            check()
        })?;
        self.project_snapshot(owner, generation, presentation, &session, &project)
    }

    pub(in crate::story_studio) fn update_project_settings(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        input: StoryProjectSettingsInput,
        available_models: &[GatewayModelConfig],
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner_user_id,
            authentication_generation,
            presentation_id,
            input.project_id.clone(),
            |project, now| {
                apply_story_project_settings(project, input, owner_user_id, available_models, now)
            },
        )
    }

    pub(in crate::story_studio) fn update_project_source(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        input: StoryProjectSourceInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner_user_id,
            authentication_generation,
            presentation_id,
            input.project_id.clone(),
            |project, now| apply_story_project_source(project, input, now),
        )
    }

    pub(in crate::story_studio) fn update_resource_prompt(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        input: StoryResourcePromptInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner_user_id,
            authentication_generation,
            presentation_id,
            input.project_id.clone(),
            |project, now| apply_story_resource_prompt(project, input, now),
        )
    }

    pub(in crate::story_studio) fn update_segment(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        input: StorySegmentEditInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner_user_id,
            authentication_generation,
            presentation_id,
            input.project_id.clone(),
            |project, now| apply_story_segment_edit(project, input, now),
        )
    }

    pub(in crate::story_studio) fn update_segment_duration(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        input: StorySegmentDurationInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner_user_id,
            authentication_generation,
            presentation_id,
            input.project_id.clone(),
            |project, now| apply_story_segment_duration(project, input, now),
        )
    }

    pub(in crate::story_studio) fn update_segment_structure(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        input: StorySegmentStructureInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner_user_id,
            authentication_generation,
            presentation_id,
            input.project_id.clone(),
            |project, now| {
                super::super::application::apply_story_segment_structure(project, input, now)
            },
        )
    }

    pub(in crate::story_studio) fn confirm_story_image(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryImageConfirmationInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner,
            generation,
            presentation,
            input.project_id.clone(),
            |project, now| {
                super::super::application::apply_story_image_confirmation(project, input, now)
            },
        )
    }

    pub(in crate::story_studio) fn clear_story_last_frame(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryLastFrameClearInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner,
            generation,
            presentation,
            input.project_id.clone(),
            |project, now| {
                super::super::application::apply_story_last_frame_clear(project, input, now)
            },
        )
    }

    pub(in crate::story_studio) fn allow_story_image_retry(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryImageRetryInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner,
            generation,
            presentation,
            input.project_id.clone(),
            |project, now| allow_story_image_retry(project, input, now),
        )
    }

    pub(in crate::story_studio) fn confirm_latest_story_resource_images(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryLatestResourceImagesInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner,
            generation,
            presentation,
            input.project_id.clone(),
            |project, now| {
                super::super::application::apply_story_latest_resource_images(project, input, now)
            },
        )
    }

    pub(in crate::story_studio) fn confirm_latest_story_frames(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryLatestFramesInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner,
            generation,
            presentation,
            input.project_id.clone(),
            |project, now| {
                super::super::application::apply_story_latest_frames(project, input, now)
            },
        )
    }

    pub(in crate::story_studio) fn update_video_guidance(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryVideoGuidanceInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner,
            generation,
            presentation,
            input.project_id.clone(),
            |project, now| apply_story_video_guidance(project, input, now),
        )
    }

    pub(in crate::story_studio) fn archive_completed_video(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryCompletedVideoArchiveInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner,
            generation,
            presentation,
            input.project_id.clone(),
            |project, now| archive_completed_story_video(project, input, now),
        )
    }

    pub(in crate::story_studio) fn allow_story_video_retry(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryVideoRetryInput,
    ) -> Result<StoryProjectSnapshot, String> {
        self.edit_project(
            owner,
            generation,
            presentation,
            input.project_id.clone(),
            |project, now| allow_story_video_retry(project, input, now),
        )
    }

    pub(in crate::story_studio) fn import_local_story_image(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryImageImportInput,
        path: &Path,
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.require_active_session(owner, generation, None)?.token;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let png = normalized_local_png(path)?;
        let filename = format!("image-{}.png", Uuid::new_v4().simple());
        let stored_filename = filename.clone();
        let project_id = input.project_id.clone();
        let project = self.store.mutate_project_with_image(
            owner,
            &project_id,
            &filename,
            &png,
            |project| {
                super::super::application::apply_story_image_import(
                    project,
                    input,
                    stored_filename,
                    current_unix_milliseconds(),
                )
            },
        )?;
        self.project_snapshot(owner, generation, presentation, &session, &project)
    }

    pub(in crate::story_studio) fn import_generated_story_image(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryImageImportInput,
        source: &[u8],
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.require_active_session(owner, generation, None)?.token;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let png = normalized_story_png(source)?;
        let filename = format!("image-{}.png", Uuid::new_v4().simple());
        let stored_filename = filename.clone();
        let project_id = input.project_id.clone();
        let project = self.store.mutate_project_with_image(
            owner,
            &project_id,
            &filename,
            &png,
            |project| {
                super::super::application::apply_story_image_import(
                    project,
                    input,
                    stored_filename,
                    current_unix_milliseconds(),
                )
            },
        )?;
        self.project_snapshot(owner, generation, presentation, &session, &project)
    }
}
