use super::*;

#[tauri::command]
pub(crate) async fn list_media_studio_models(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    owner_user_id: String,
) -> Result<Vec<MediaStudioModelOption>, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    manager.activate_session(&owner_user_id, generation)?;
    let catalog = authentication
        .model_catalog_for_owner(&owner_user_id)
        .await
        .map_err(|error| error.message)?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    present_model_catalog(&owner_user_id, catalog)
}

#[tauri::command]
pub(crate) async fn load_media_studio_image_history(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    owner_user_id: String,
    after: Option<ImageHistoryCursor>,
    limit: Option<usize>,
) -> Result<ImageHistoryPage, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let preview_session_token = manager.activate_session(&owner_user_id, generation)?;
    let history = manager.history.clone();
    let load_owner = owner_user_id.clone();
    let mut page = tauri::async_runtime::spawn_blocking(move || {
        history.load_image_page(&load_owner, after, limit.unwrap_or(10))
    })
    .await
    .map_err(|_| "图片历史读取任务异常退出。".to_owned())??;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    for item in &mut page.items {
        *item = manager.present_history_item(item.clone(), &preview_session_token);
    }
    Ok(page)
}

#[tauri::command]
pub(crate) async fn load_media_studio_video_history(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    owner_user_id: String,
    after: Option<VideoHistoryCursor>,
    limit: Option<usize>,
) -> Result<VideoHistoryPage, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let preview_session_token = manager.activate_session(&owner_user_id, generation)?;
    let history = manager.video_history.clone();
    let load_owner = owner_user_id.clone();
    let mut page = tauri::async_runtime::spawn_blocking(move || {
        history.load_page(&load_owner, after, limit.unwrap_or(10))
    })
    .await
    .map_err(|_| "视频历史读取任务异常退出。".to_owned())??;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    for item in &mut page.items {
        *item = manager.present_video_history_item(item.clone(), &preview_session_token);
    }
    Ok(page)
}

#[tauri::command]
pub(crate) async fn pick_media_studio_reference_images(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    resources: State<'_, MachineResourceGovernor>,
    input: MediaStudioReferenceSelectionInput,
) -> Result<MediaImageReferenceImportResult, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let preview_session_token = manager.activate_session(&input.owner_user_id, generation)?;
    let (epoch, presentation_id) =
        manager
            .references
            .begin_scope(&input.owner_user_id, generation, &input.presentation_id)?;
    let paths = rfd::AsyncFileDialog::new()
        .set_title("选择参考图")
        .add_filter("图片", &["png", "jpg", "jpeg", "webp"])
        .pick_files()
        .await
        .unwrap_or_default()
        .into_iter()
        .map(|handle| handle.path().to_path_buf())
        .collect::<Vec<_>>();
    authentication
        .require_session_generation(&input.owner_user_id, generation)
        .await?;
    let references = manager.references.clone();
    let owner_user_id = input.owner_user_id.clone();
    let staged_presentation_id = presentation_id.clone();
    let _permit = resources
        .acquire(
            MachineResourceKind::MediaWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    let mut result = tauri::async_runtime::spawn_blocking(move || {
        references.stage_paths(
            &owner_user_id,
            generation,
            &staged_presentation_id,
            epoch,
            paths,
        )
    })
    .await
    .map_err(|_| "参考图读取任务异常退出。".to_owned())?;
    if let Err(error) = authentication
        .require_session_generation(&input.owner_user_id, generation)
        .await
    {
        let _ = manager.references.close_presentation(
            &input.owner_user_id,
            generation,
            &presentation_id,
        );
        return Err(error);
    }
    present_reference_previews(
        &manager,
        &input.owner_user_id,
        generation,
        &presentation_id,
        &preview_session_token,
        &mut result,
    );
    Ok(result)
}

#[tauri::command]
pub(crate) async fn pick_agent_avatar(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    resources: State<'_, MachineResourceGovernor>,
    input: MediaStudioReferenceSelectionInput,
) -> Result<Option<MediaImageReferenceDraft>, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let preview_session_token = manager.activate_session(&input.owner_user_id, generation)?;
    let (epoch, presentation_id) =
        manager
            .references
            .begin_scope(&input.owner_user_id, generation, &input.presentation_id)?;
    let Some(handle) = rfd::AsyncFileDialog::new()
        .set_title("选择 Agent 头像")
        .add_filter("图片", &["png", "jpg", "jpeg", "webp"])
        .pick_file()
        .await
    else {
        return Ok(None);
    };
    authentication
        .require_session_generation(&input.owner_user_id, generation)
        .await?;
    let references = manager.references.clone();
    let owner_user_id = input.owner_user_id.clone();
    let staged_presentation_id = presentation_id.clone();
    let path = handle.path().to_path_buf();
    let _permit = resources
        .acquire(
            MachineResourceKind::MediaWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    let mut result = tauri::async_runtime::spawn_blocking(move || {
        references.stage_paths(
            &owner_user_id,
            generation,
            &staged_presentation_id,
            epoch,
            vec![path],
        )
    })
    .await
    .map_err(|_| "头像读取任务异常退出。".to_owned())?;
    if let Err(error) = authentication
        .require_session_generation(&input.owner_user_id, generation)
        .await
    {
        let _ = manager.references.close_presentation(
            &input.owner_user_id,
            generation,
            &presentation_id,
        );
        return Err(error);
    }
    if let Some(error) = result.errors.first() {
        return Err(error.clone());
    }
    present_reference_previews(
        &manager,
        &input.owner_user_id,
        generation,
        &presentation_id,
        &preview_session_token,
        &mut result,
    );
    result
        .references
        .into_iter()
        .next()
        .map(Some)
        .ok_or_else(|| "这张图片已经选中。".to_owned())
}
