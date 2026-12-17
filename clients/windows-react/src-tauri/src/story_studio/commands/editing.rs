use super::*;

#[tauri::command]
pub(crate) async fn create_story_project(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryProjectCreateCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let catalog =
        load_current_catalog(&authentication, &manager, &input.owner_user_id, generation).await?;
    let work = manager.inner().clone();
    let owner = input.owner_user_id;
    let save_owner = owner.clone();
    let presentation_id = input.presentation_id;
    let project = input.project;
    let saved = tauri::async_runtime::spawn_blocking(move || {
        work.create_project(&save_owner, generation, &presentation_id, project, &catalog)
    })
    .await
    .map_err(|_| "剧情项目创建任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    saved
}

#[tauri::command]
pub(crate) async fn update_story_project_settings(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryProjectSettingsCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let catalog =
        load_current_catalog(&authentication, &manager, &input.owner_user_id, generation).await?;
    let work = manager.inner().clone();
    let owner = input.owner_user_id;
    let save_owner = owner.clone();
    let presentation_id = input.presentation_id;
    let change = input.change;
    let saved = tauri::async_runtime::spawn_blocking(move || {
        work.update_project_settings(&save_owner, generation, &presentation_id, change, &catalog)
    })
    .await
    .map_err(|_| "剧情设置保存任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    saved
}

#[tauri::command]
pub(crate) async fn update_story_project_source(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryProjectSourceCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情原文保存任务异常退出。",
        move |work, owner, generation, presentation| {
            work.update_project_source(owner, generation, presentation, input.edit)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn update_story_resource_prompt(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryResourcePromptCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情素材描述保存任务异常退出。",
        move |work, owner, generation, presentation| {
            work.update_resource_prompt(owner, generation, presentation, input.edit)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn update_story_segment(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StorySegmentEditCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情分段保存任务异常退出。",
        move |work, owner, generation, presentation| {
            work.update_segment(owner, generation, presentation, input.edit)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn update_story_segment_duration(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StorySegmentDurationCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情分段时长保存任务异常退出。",
        move |work, owner, generation, presentation| {
            work.update_segment_duration(owner, generation, presentation, input.change)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn update_story_segment_structure(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StorySegmentStructureCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情结构保存任务异常退出。",
        move |work, owner, generation, presentation| {
            work.update_segment_structure(owner, generation, presentation, input.edit)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn confirm_story_image(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryImageConfirmationCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情图片确认任务异常退出。",
        move |work, owner, generation, presentation| {
            work.confirm_story_image(owner, generation, presentation, input.confirmation)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn clear_story_last_frame(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryLastFrameClearCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情尾帧取消任务异常退出。",
        move |work, owner, generation, presentation| {
            work.clear_story_last_frame(owner, generation, presentation, input.change)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn allow_story_image_retry(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryImageRetryCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情图片重试解锁任务异常退出。",
        move |work, owner, generation, presentation| {
            work.allow_story_image_retry(owner, generation, presentation, input.target)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn confirm_latest_story_resource_images(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryLatestResourceImagesCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情素材批量确认任务异常退出。",
        move |work, owner, generation, presentation| {
            work.confirm_latest_story_resource_images(
                owner,
                generation,
                presentation,
                input.confirmation,
            )
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn confirm_latest_story_frames(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryLatestFramesCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情帧批量确认任务异常退出。",
        move |work, owner, generation, presentation| {
            work.confirm_latest_story_frames(owner, generation, presentation, input.confirmation)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn import_local_story_image(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    resources: State<'_, MachineResourceGovernor>,
    input: StoryLocalImageImportCommandInput,
) -> Result<Option<StoryProjectSnapshot>, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let Some(handle) = rfd::AsyncFileDialog::new()
        .set_title("选择剧情图片")
        .add_filter("图片", &["png", "jpg", "jpeg", "webp"])
        .pick_file()
        .await
    else {
        return Ok(None);
    };
    authentication
        .require_session_generation(&input.owner_user_id, generation)
        .await?;
    let path = handle.path().to_path_buf();
    let work = manager.inner().clone();
    let owner = input.owner_user_id;
    let saved_owner = owner.clone();
    let _permit = resources
        .acquire(
            MachineResourceKind::MediaWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    let result = tauri::async_runtime::spawn_blocking(move || {
        work.import_local_story_image(
            &saved_owner,
            generation,
            &input.presentation_id,
            input.import,
            &path,
        )
    })
    .await
    .map_err(|_| "剧情图片导入任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    result.map(Some)
}

#[tauri::command]
pub(crate) async fn import_story_history_image(
    authentication: State<'_, AuthenticationManager>,
    media_manager: State<'_, MediaStudioManager>,
    story_manager: State<'_, StoryStudioManager>,
    resources: State<'_, MachineResourceGovernor>,
    input: StoryHistoryImageImportCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let media = media_manager.inner().clone();
    let story = story_manager.inner().clone();
    let owner = input.owner_user_id;
    let saved_owner = owner.clone();
    let _permit = resources
        .acquire(
            MachineResourceKind::MediaWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    let result = tauri::async_runtime::spawn_blocking(move || {
        let bytes =
            media.read_story_history_image(&saved_owner, &input.record_id, &input.content_token)?;
        story.import_generated_story_image(
            &saved_owner,
            generation,
            &input.presentation_id,
            input.import,
            &bytes,
        )
    })
    .await
    .map_err(|_| "生成图片导入任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &story_manager, &owner, generation).await?;
    result
}

/// Validate both sides of the blocking boundary, including when a write fails.
pub(super) async fn run_project_edit(
    authentication: &AuthenticationManager,
    manager: &StoryStudioManager,
    owner: String,
    presentation: String,
    join_error: &'static str,
    edit: impl FnOnce(&StoryStudioManager, &str, u64, &str) -> Result<StoryProjectSnapshot, String>
        + Send
        + 'static,
) -> Result<StoryProjectSnapshot, String> {
    validate_owner(&owner)?;
    let generation = authentication.session_generation_for_owner(&owner).await?;
    let work = manager.clone();
    let save_owner = owner.clone();
    let saved = tauri::async_runtime::spawn_blocking(move || {
        edit(&work, &save_owner, generation, &presentation)
    })
    .await
    .map_err(|_| join_error.to_owned())?;
    require_current_generation(authentication, manager, &owner, generation).await?;
    saved
}
