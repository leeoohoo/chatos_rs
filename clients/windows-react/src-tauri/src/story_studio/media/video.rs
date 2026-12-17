use super::*;

impl StoryStudioManager {
    pub(in crate::story_studio) fn begin_video_generation(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryVideoGenerationStartInput,
    ) -> Result<StoryVideoGenerationIntent, String> {
        let session = self.activate_session(owner, generation)?;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let attempt_id = Uuid::new_v4().to_string();
        let prompt = {
            let project = self.store.load_native_project(owner, &input.project_id)?;
            story_video_prompt(&project, &input.segment_id, &input.user_ideas)?
        };
        // Validate the latest manifest and read every selected media input before making the
        // durable attempt visible. Local read failures therefore cannot create fake provider work.
        let mut prepared = self.store.load_native_project(owner, &input.project_id)?;
        begin_story_video_generation(&mut prepared, &input, &attempt_id, prompt.clone(), 0)?;
        let provider_request = self.story_video_provider_request(
            owner,
            &prepared,
            &input.segment_id,
            &attempt_id,
            &prompt,
        )?;
        let project_id = input.project_id.clone();
        let segment_id = input.segment_id.clone();
        let saved_attempt_id = attempt_id.clone();
        let project = self.store.mutate_project(owner, &project_id, |project| {
            begin_story_video_generation(
                project,
                &input,
                &saved_attempt_id,
                prompt,
                current_unix_milliseconds(),
            )
        })?;
        let snapshot =
            self.project_snapshot(owner, generation, presentation, &session, &project)?;
        Ok(StoryVideoGenerationIntent {
            snapshot,
            project_id,
            segment_id,
            attempt_id,
            provider_request,
        })
    }

    pub(super) fn story_video_provider_request(
        &self,
        owner: &str,
        project: &StoryProject,
        segment_id: &str,
        attempt_id: &str,
        prompt: &str,
    ) -> Result<StoryVideoProviderRequest, String> {
        let index = project
            .segments
            .iter()
            .position(|segment| segment.id == segment_id)
            .ok_or_else(media_error)?;
        let segment = &project.segments[index];
        let attempt = segment
            .attempt
            .as_ref()
            .filter(|attempt| attempt.id == attempt_id)
            .ok_or_else(media_error)?;
        let owner_hash = owner_hash(owner)?;
        let read_image =
            |collection: &StoryImageCollection| -> Result<StoryVideoMediaInput, String> {
                let image = confirmed_story_image(collection).ok_or_else(media_error)?;
                Ok(StoryVideoMediaInput {
                    mime_type: image.mime_type.clone(),
                    bytes: self.store.read_media_asset(
                        &owner_hash,
                        &project.id,
                        &image.filename,
                        &image.mime_type,
                        MAXIMUM_STORY_IMAGE_BYTES,
                    )?,
                })
            };
        let (first_frame, last_frame, reference_video, reference_purpose) =
            match segment.video_guidance_mode {
                StoryVideoGuidanceMode::FirstFrame => (
                    Some(read_image(&segment.first_frames)?),
                    None,
                    None,
                    StoryVideoReferencePurpose::Reference,
                ),
                StoryVideoGuidanceMode::FirstAndLastFrames => (
                    Some(read_image(&segment.first_frames)?),
                    Some(read_image(&segment.last_frames)?),
                    None,
                    StoryVideoReferencePurpose::Reference,
                ),
                StoryVideoGuidanceMode::PreviousVideo => {
                    let video = index
                        .checked_sub(1)
                        .and_then(|previous| project.segments[previous].video.as_ref())
                        .ok_or_else(media_error)?;
                    (
                        None,
                        None,
                        Some(StoryVideoMediaInput {
                            mime_type: "video/mp4".into(),
                            bytes: self.store.read_media_asset(
                                &owner_hash,
                                &project.id,
                                &video.filename,
                                "video/mp4",
                                MAXIMUM_STORY_VIDEO_BYTES,
                            )?,
                        }),
                        StoryVideoReferencePurpose::Extend,
                    )
                }
                StoryVideoGuidanceMode::SourceVideo => {
                    let video = segment.archived_videos.last().ok_or_else(media_error)?;
                    (
                        None,
                        None,
                        Some(StoryVideoMediaInput {
                            mime_type: "video/mp4".into(),
                            bytes: self.store.read_media_asset(
                                &owner_hash,
                                &project.id,
                                &video.filename,
                                "video/mp4",
                                MAXIMUM_STORY_VIDEO_BYTES,
                            )?,
                        }),
                        StoryVideoReferencePurpose::Edit,
                    )
                }
            };
        Ok(StoryVideoProviderRequest {
            model_config_id: attempt.model_config_id.clone(),
            prompt: prompt.to_owned(),
            size: attempt.size.clone(),
            seconds: attempt.seconds,
            ratio: attempt.ratio.clone(),
            first_frame,
            last_frame,
            reference_video,
            reference_purpose,
            attempt_id: attempt_id.to_owned(),
        })
    }

    pub(in crate::story_studio) fn record_video_submission(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryVideoGenerationPollInput,
        attempt_id: &str,
        job_id: &str,
        status: &str,
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.activate_session(owner, generation)?;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let project_id = input.project_id.clone();
        let project = self.store.mutate_project(owner, &project_id, |project| {
            update_story_video_generation_progress(
                project,
                &input,
                attempt_id,
                Some(job_id),
                status,
                current_unix_milliseconds(),
            )
        })?;
        self.project_snapshot(owner, generation, presentation, &session, &project)
    }

    pub(in crate::story_studio) fn prepare_video_poll(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        input: StoryVideoGenerationPollInput,
    ) -> Result<StoryVideoPollIntent, String> {
        let session = self.activate_session(owner, generation)?;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let project = self.store.load_native_project(owner, &input.project_id)?;
        let segment = project
            .segments
            .iter()
            .find(|segment| segment.id == input.segment_id && segment.video.is_none())
            .ok_or_else(|| "剧情视频任务已完成或目标已变化。".to_owned())?;
        let attempt = segment
            .attempt
            .clone()
            .ok_or_else(|| "当前分段没有可恢复的视频任务。".to_owned())?;
        let provider_job_id = attempt.job_id.clone().ok_or_else(|| {
            "上次提交没有可靠的服务商任务 ID，请先核对账单后再决定是否重试。".to_owned()
        })?;
        let snapshot =
            self.project_snapshot(owner, generation, presentation, &session, &project)?;
        Ok(StoryVideoPollIntent {
            snapshot,
            project_id: input.project_id,
            segment_id: input.segment_id,
            attempt,
            provider_job_id,
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(in crate::story_studio) fn record_video_waiting(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        project_id: &str,
        segment_id: &str,
        attempt_id: &str,
        job_id: &str,
        status: &str,
    ) -> Result<StoryProjectSnapshot, String> {
        self.record_video_submission(
            owner,
            generation,
            presentation,
            StoryVideoGenerationPollInput {
                project_id: project_id.to_owned(),
                segment_id: segment_id.to_owned(),
            },
            attempt_id,
            job_id,
            status,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub(in crate::story_studio) fn record_video_failure(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        project_id: &str,
        segment_id: &str,
        attempt_id: &str,
        error: &str,
        before_submission: bool,
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.activate_session(owner, generation)?;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let input = StoryVideoGenerationPollInput {
            project_id: project_id.to_owned(),
            segment_id: segment_id.to_owned(),
        };
        let project = self.store.mutate_project(owner, project_id, |project| {
            fail_story_video_generation(
                project,
                &input,
                attempt_id,
                error,
                before_submission,
                current_unix_milliseconds(),
            )
        })?;
        self.project_snapshot(owner, generation, presentation, &session, &project)
    }

    #[allow(clippy::too_many_arguments)]
    pub(in crate::story_studio) fn complete_video_generation(
        &self,
        owner: &str,
        generation: u64,
        presentation: &str,
        project_id: &str,
        segment_id: &str,
        attempt_id: &str,
        job_id: String,
        model_name: String,
        bytes: &[u8],
    ) -> Result<StoryProjectSnapshot, String> {
        let session = self.activate_session(owner, generation)?;
        self.media
            .require_open_presentation(owner, generation, presentation)?;
        let filename = format!("video-{}.mp4", Uuid::new_v4().simple());
        let stored_filename = filename.clone();
        let completed_job_id = job_id.clone();
        let mut project = self.store.mutate_project_with_video(
            owner,
            project_id,
            &filename,
            bytes,
            |project| {
                complete_story_video_generation(
                    project,
                    StoryVideoCompletion {
                        project_id,
                        segment_id,
                        attempt_id,
                        filename: stored_filename,
                        job_id,
                        model_name,
                    },
                    current_unix_milliseconds(),
                )
            },
        )?;
        project = self.attach_actual_video_last_frame(
            owner,
            project,
            segment_id,
            Some((&completed_job_id, bytes)),
        );
        self.project_snapshot(owner, generation, presentation, &session, &project)
    }

    pub(in crate::story_studio) fn recover_actual_video_last_frame(
        &self,
        owner: &str,
        project: StoryProject,
        segment_id: &str,
    ) -> StoryProject {
        self.attach_actual_video_last_frame(owner, project, segment_id, None)
    }

    pub(super) fn attach_actual_video_last_frame(
        &self,
        owner: &str,
        project: StoryProject,
        segment_id: &str,
        completed_result: Option<(&str, &[u8])>,
    ) -> StoryProject {
        let Some(segment) = project
            .segments
            .iter()
            .find(|segment| segment.id == segment_id)
        else {
            return project;
        };
        let Some(video) = segment.video.as_ref() else {
            return project;
        };
        if completed_result.is_some_and(|(job_id, _)| job_id != video.job_id) {
            return project;
        }
        let video_job_id = video.job_id.clone();
        let video_filename = video.filename.clone();
        let existing_tail = segment
            .last_frames
            .images
            .iter()
            .find(|image| image.derived_from_video_job_id.as_deref() == Some(&video_job_id));
        if existing_tail.is_some_and(|image| {
            segment.actual_video_last_frame_id.as_deref() == Some(image.id.as_str())
        }) {
            return project;
        }
        if let Some(existing_tail) = existing_tail {
            let filename = existing_tail.filename.clone();
            return self
                .store
                .mutate_project(owner, &project.id, |project| {
                    apply_actual_video_last_frame(
                        project,
                        StoryActualVideoLastFrame {
                            segment_id,
                            video_job_id: &video_job_id,
                            filename,
                        },
                        current_unix_milliseconds(),
                    )
                })
                .unwrap_or(project);
        }

        let loaded_bytes;
        let video_bytes = if let Some((_, bytes)) = completed_result {
            bytes
        } else {
            loaded_bytes = match self
                .store
                .read_video_asset(owner, &project.id, &video_filename)
            {
                Ok(bytes) => bytes,
                Err(_) => return project,
            };
            loaded_bytes.as_slice()
        };
        // Keep the provider-completed video successful even if Windows cannot decode its
        // container locally. This matches macOS: continuity extraction is best effort and never
        // turns a billed, saved video into a failed generation.
        let Ok(png) = super::super::video_tail::last_frame_png(video_bytes) else {
            return project;
        };
        let frame_filename = format!("image-{}.png", Uuid::new_v4().simple());
        let stored_frame_filename = frame_filename.clone();
        self.store
            .mutate_project_with_image(owner, &project.id, &frame_filename, &png, |project| {
                apply_actual_video_last_frame(
                    project,
                    StoryActualVideoLastFrame {
                        segment_id,
                        video_job_id: &video_job_id,
                        filename: stored_frame_filename,
                    },
                    current_unix_milliseconds(),
                )
            })
            .unwrap_or(project)
    }
}
