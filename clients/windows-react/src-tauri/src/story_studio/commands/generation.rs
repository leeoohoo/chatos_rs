use super::*;

#[tauri::command]
pub(crate) async fn generate_story_asset_image(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    media_manager: State<'_, MediaStudioManager>,
    story_manager: State<'_, StoryStudioManager>,
    input: StoryAssetImageGenerationCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let owner = input.owner_user_id;
    let presentation = input.presentation_id;
    let story = story_manager.inner().clone();
    let begin_owner = owner.clone();
    let begin_presentation = presentation.clone();
    let intent = tauri::async_runtime::spawn_blocking(move || {
        story.begin_asset_image_generation(
            &begin_owner,
            generation,
            &begin_presentation,
            input.request,
        )
    })
    .await
    .map_err(|_| "剧情素材图片生成准备任务异常退出。".to_owned())??;
    require_current_generation(&authentication, &story_manager, &owner, generation).await?;
    app.emit(
        "story-asset-image-generation",
        serde_json::json!({
            "presentationId": presentation,
            "project": intent.snapshot.clone()
        }),
    )
    .map_err(|_| "剧情素材图片生成状态发布失败。".to_owned())?;

    let generated = media_manager
        .generate_story_image(
            &authentication,
            &owner,
            generation,
            &intent.model_config_id,
            intent.prompt,
            &intent.attempt_id,
            Vec::new(),
        )
        .await?;
    require_current_generation(&authentication, &story_manager, &owner, generation).await?;
    let story = story_manager.inner().clone();
    let complete_owner = owner.clone();
    let complete_presentation = presentation.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        story.complete_asset_image_generation(
            &complete_owner,
            generation,
            &complete_presentation,
            &intent.project_id,
            &intent.resource_id,
            &intent.attempt_id,
            generated.provider_result_id,
            generated.provider_asset_id,
            &generated.bytes,
        )
    })
    .await
    .map_err(|_| "剧情素材图片保存任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &story_manager, &owner, generation).await?;
    result
}

#[tauri::command]
pub(crate) async fn generate_story_frame_image(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    media_manager: State<'_, MediaStudioManager>,
    story_manager: State<'_, StoryStudioManager>,
    input: StoryFrameImageGenerationCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let owner = input.owner_user_id;
    let presentation = input.presentation_id;
    let story = story_manager.inner().clone();
    let begin_owner = owner.clone();
    let begin_presentation = presentation.clone();
    let intent = tauri::async_runtime::spawn_blocking(move || {
        story.begin_frame_image_generation(
            &begin_owner,
            generation,
            &begin_presentation,
            input.request,
        )
    })
    .await
    .map_err(|_| "剧情首尾帧生成准备任务异常退出。".to_owned())??;
    require_current_generation(&authentication, &story_manager, &owner, generation).await?;
    app.emit(
        "story-frame-image-generation",
        serde_json::json!({
            "presentationId": presentation,
            "project": intent.snapshot.clone()
        }),
    )
    .map_err(|_| "剧情首尾帧生成状态发布失败。".to_owned())?;
    let generated = media_manager
        .generate_story_image(
            &authentication,
            &owner,
            generation,
            &intent.model_config_id,
            intent.prompt,
            &intent.attempt_id,
            intent.references,
        )
        .await?;
    require_current_generation(&authentication, &story_manager, &owner, generation).await?;
    let story = story_manager.inner().clone();
    let complete_owner = owner.clone();
    let complete_presentation = presentation.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        story.complete_frame_image_generation(
            &complete_owner,
            generation,
            &complete_presentation,
            &intent.project_id,
            &intent.segment_id,
            intent.frame_role,
            &intent.attempt_id,
            generated.provider_result_id,
            generated.provider_asset_id,
            &generated.bytes,
        )
    })
    .await
    .map_err(|_| "剧情首尾帧图片保存任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &story_manager, &owner, generation).await?;
    result
}

#[tauri::command]
pub(crate) async fn start_story_video_generation(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    media_manager: State<'_, MediaStudioManager>,
    story_manager: State<'_, StoryStudioManager>,
    input: StoryVideoGenerationStartCommandInput,
) -> Result<StoryVideoGenerationCommandOutcome, String> {
    start_story_video_generation_impl(&app, &authentication, &media_manager, &story_manager, input)
        .await
}

pub(super) async fn start_story_video_generation_impl(
    app: &AppHandle,
    authentication: &AuthenticationManager,
    media_manager: &MediaStudioManager,
    story_manager: &StoryStudioManager,
    input: StoryVideoGenerationStartCommandInput,
) -> Result<StoryVideoGenerationCommandOutcome, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let owner = input.owner_user_id;
    let presentation = input.presentation_id;
    let story = story_manager.clone();
    let begin_owner = owner.clone();
    let begin_presentation = presentation.clone();
    let intent = tauri::async_runtime::spawn_blocking(move || {
        story.begin_video_generation(&begin_owner, generation, &begin_presentation, input.request)
    })
    .await
    .map_err(|_| "剧情视频生成准备任务异常退出。".to_owned())??;
    require_current_generation(authentication, story_manager, &owner, generation).await?;
    emit_story_video_event(
        app,
        &presentation,
        &intent.snapshot,
        "submitting",
        None,
        false,
    )?;

    let submitted = media_manager
        .submit_story_video(authentication, &owner, generation, intent.provider_request)
        .await;
    require_current_generation(authentication, story_manager, &owner, generation).await?;
    match submitted {
        Ok(job) => {
            let story = story_manager.clone();
            let save_owner = owner.clone();
            let save_presentation = presentation.clone();
            let project_id = intent.project_id;
            let segment_id = intent.segment_id;
            let attempt_id = intent.attempt_id;
            let status = job.status;
            let event_status = status.clone();
            let job_id = job.job_id;
            let project = tauri::async_runtime::spawn_blocking(move || {
                story.record_video_submission(
                    &save_owner,
                    generation,
                    &save_presentation,
                    StoryVideoGenerationPollInput {
                        project_id,
                        segment_id,
                    },
                    &attempt_id,
                    &job_id,
                    &status,
                )
            })
            .await
            .map_err(|_| "剧情视频任务身份保存异常退出。".to_owned())??;
            require_current_generation(authentication, story_manager, &owner, generation).await?;
            emit_story_video_event(
                app,
                &presentation,
                &project,
                &event_status,
                job.percent,
                false,
            )?;
            Ok(StoryVideoGenerationCommandOutcome {
                project,
                status: event_status,
                percent: job.percent,
                terminal: false,
            })
        }
        Err(error) => {
            let story = story_manager.clone();
            let save_owner = owner.clone();
            let save_presentation = presentation.clone();
            let project_id = intent.project_id;
            let segment_id = intent.segment_id;
            let attempt_id = intent.attempt_id;
            let message = error.message;
            let event_message = message.clone();
            let request_may_have_been_submitted = error.request_may_have_been_submitted;
            let project = tauri::async_runtime::spawn_blocking(move || {
                story.record_video_failure(
                    &save_owner,
                    generation,
                    &save_presentation,
                    &project_id,
                    &segment_id,
                    &attempt_id,
                    &message,
                    !request_may_have_been_submitted,
                )
            })
            .await
            .map_err(|_| "剧情视频失败状态保存异常退出。".to_owned())??;
            emit_story_video_event(
                app,
                &presentation,
                &project,
                if request_may_have_been_submitted {
                    "submission_unknown"
                } else {
                    "failed"
                },
                None,
                true,
            )?;
            Err(event_message)
        }
    }
}

#[tauri::command]
pub(crate) async fn poll_story_video_generation(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    media_manager: State<'_, MediaStudioManager>,
    story_manager: State<'_, StoryStudioManager>,
    input: StoryVideoGenerationPollCommandInput,
) -> Result<StoryVideoGenerationCommandOutcome, String> {
    poll_story_video_generation_impl(&app, &authentication, &media_manager, &story_manager, input)
        .await
}

pub(super) async fn poll_story_video_generation_impl(
    app: &AppHandle,
    authentication: &AuthenticationManager,
    media_manager: &MediaStudioManager,
    story_manager: &StoryStudioManager,
    input: StoryVideoGenerationPollCommandInput,
) -> Result<StoryVideoGenerationCommandOutcome, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let owner = input.owner_user_id;
    let presentation = input.presentation_id;
    let story = story_manager.clone();
    let prepare_owner = owner.clone();
    let prepare_presentation = presentation.clone();
    let intent = tauri::async_runtime::spawn_blocking(move || {
        story.prepare_video_poll(
            &prepare_owner,
            generation,
            &prepare_presentation,
            input.request,
        )
    })
    .await
    .map_err(|_| "剧情视频任务读取异常退出。".to_owned())??;
    require_current_generation(authentication, story_manager, &owner, generation).await?;
    emit_story_video_event(
        app,
        &presentation,
        &intent.snapshot,
        "checking",
        None,
        false,
    )?;
    let polled = media_manager
        .poll_story_video(
            authentication,
            &owner,
            generation,
            &intent.attempt.model_config_id,
            &intent.provider_job_id,
        )
        .await;
    require_current_generation(authentication, story_manager, &owner, generation).await?;
    let story = story_manager.clone();
    let save_owner = owner.clone();
    let save_presentation = presentation.clone();
    let project_id = intent.project_id;
    let segment_id = intent.segment_id;
    let attempt_id = intent.attempt.id;
    match polled {
        Ok(StoryVideoPollOutcome::Waiting {
            job_id,
            status,
            percent,
        }) => {
            let event_status = status.clone();
            let project = tauri::async_runtime::spawn_blocking(move || {
                story.record_video_waiting(
                    &save_owner,
                    generation,
                    &save_presentation,
                    &project_id,
                    &segment_id,
                    &attempt_id,
                    &job_id,
                    &status,
                )
            })
            .await
            .map_err(|_| "剧情视频进度保存异常退出。".to_owned())??;
            emit_story_video_event(app, &presentation, &project, &event_status, percent, false)?;
            Ok(StoryVideoGenerationCommandOutcome {
                project,
                status: event_status,
                percent,
                terminal: false,
            })
        }
        Ok(StoryVideoPollOutcome::Completed {
            job_id,
            model_name,
            bytes,
        }) => {
            let project = tauri::async_runtime::spawn_blocking(move || {
                story.complete_video_generation(
                    &save_owner,
                    generation,
                    &save_presentation,
                    &project_id,
                    &segment_id,
                    &attempt_id,
                    job_id,
                    model_name,
                    &bytes,
                )
            })
            .await
            .map_err(|_| "剧情视频保存任务异常退出。".to_owned())??;
            emit_story_video_event(app, &presentation, &project, "completed", Some(100.0), true)?;
            Ok(StoryVideoGenerationCommandOutcome {
                project,
                status: "completed".into(),
                percent: Some(100.0),
                terminal: true,
            })
        }
        Ok(StoryVideoPollOutcome::Failed { message }) | Err(message) => {
            let project = tauri::async_runtime::spawn_blocking(move || {
                story.record_video_failure(
                    &save_owner,
                    generation,
                    &save_presentation,
                    &project_id,
                    &segment_id,
                    &attempt_id,
                    &message,
                    false,
                )
            })
            .await
            .map_err(|_| "剧情视频失败状态保存异常退出。".to_owned())??;
            emit_story_video_event(app, &presentation, &project, "failed", None, true)?;
            Ok(StoryVideoGenerationCommandOutcome {
                project,
                status: "failed".into(),
                percent: None,
                terminal: true,
            })
        }
    }
}
