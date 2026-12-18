use super::*;

#[tauri::command]
pub(crate) async fn pick_media_studio_video_reference_audio(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    resources: State<'_, MachineResourceGovernor>,
    input: MediaStudioReferenceSelectionInput,
) -> Result<Option<MediaVideoAudioDraft>, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    manager.activate_session(&input.owner_user_id, generation)?;
    let (epoch, presentation_id) = manager.video_inputs.begin_scope(
        &input.owner_user_id,
        generation,
        &input.presentation_id,
    )?;
    let path = rfd::AsyncFileDialog::new()
        .set_title("选择参考音频")
        .add_filter("音频", &["mp3", "wav", "m4a", "aac"])
        .pick_file()
        .await
        .map(|handle| handle.path().to_path_buf());
    let Some(path) = path else { return Ok(None) };
    authentication
        .require_session_generation(&input.owner_user_id, generation)
        .await?;
    let inputs = manager.video_inputs.clone();
    let owner_user_id = input.owner_user_id.clone();
    let staged_presentation_id = presentation_id.clone();
    let _permit = resources
        .acquire(
            MachineResourceKind::MediaWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    let result = tauri::async_runtime::spawn_blocking(move || {
        inputs.stage_path(
            &owner_user_id,
            generation,
            &staged_presentation_id,
            epoch,
            path,
        )
    })
    .await
    .map_err(|_| "参考音频读取任务异常退出。".to_owned())?;
    if let Err(error) = authentication
        .require_session_generation(&input.owner_user_id, generation)
        .await
    {
        let _ = manager.video_inputs.close_presentation(
            &input.owner_user_id,
            generation,
            &presentation_id,
        );
        return Err(error);
    }
    result.map(Some)
}

#[tauri::command]
pub(crate) async fn stage_media_studio_history_references(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    resources: State<'_, MachineResourceGovernor>,
    input: MediaStudioHistoryReferenceSelectionInput,
) -> Result<MediaImageReferenceImportResult, String> {
    validate_owner(&input.owner_user_id)?;
    if input.assets.len() > MAXIMUM_IMAGE_REFERENCES {
        return Err(format!(
            "参考图最多只能添加 {MAXIMUM_IMAGE_REFERENCES} 张。"
        ));
    }
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let preview_session_token = manager.activate_session(&input.owner_user_id, generation)?;
    let (epoch, presentation_id) =
        manager
            .references
            .begin_scope(&input.owner_user_id, generation, &input.presentation_id)?;
    let history = manager.history.clone();
    let references = manager.references.clone();
    let owner_hash = history::owner_hash(&input.owner_user_id);
    let owner_user_id = input.owner_user_id.clone();
    let command_owner_user_id = input.owner_user_id.clone();
    let staged_presentation_id = presentation_id.clone();
    let assets = input.assets;
    let _permit = resources
        .acquire(
            MachineResourceKind::MediaWorker,
            MachineResourcePriority::Interactive,
        )
        .await?;
    let mut result = tauri::async_runtime::spawn_blocking(move || {
        let mut values = Vec::new();
        let mut errors = Vec::new();
        for asset in assets {
            match history.read_history_asset(&owner_hash, &asset.record_id, &asset.content_token) {
                Ok((_mime_type, bytes)) => {
                    values.push((format!("generated-{}.png", asset.content_token), bytes))
                }
                Err(_) => errors.push("所选生成图片不存在或不属于当前账号。".into()),
            }
        }
        let mut result = references.stage_bytes(
            &owner_user_id,
            generation,
            &staged_presentation_id,
            epoch,
            values,
        );
        result.errors.splice(0..0, errors);
        result
    })
    .await
    .map_err(|_| "生成图片引用任务异常退出。".to_owned())?;
    if let Err(error) = authentication
        .require_session_generation(&command_owner_user_id, generation)
        .await
    {
        let _ = manager.references.close_presentation(
            &command_owner_user_id,
            generation,
            &presentation_id,
        );
        return Err(error);
    }
    present_reference_previews(
        &manager,
        &command_owner_user_id,
        generation,
        &presentation_id,
        &preview_session_token,
        &mut result,
    );
    Ok(result)
}

pub(super) fn present_reference_previews(
    manager: &MediaStudioManager,
    owner_user_id: &str,
    generation: u64,
    presentation_id: &str,
    preview_session_token: &str,
    result: &mut MediaImageReferenceImportResult,
) {
    for draft in &mut result.references {
        if let Some(token) = manager.references.token_for_reference(
            owner_user_id,
            generation,
            presentation_id,
            &draft.id,
        ) {
            draft.preview_url = Some(media_reference_preview_url(
                preview_session_token,
                presentation_id,
                &token,
            ));
        }
    }
}

#[tauri::command]
pub(crate) async fn discard_media_studio_reference_images(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    input: MediaStudioReferenceDiscardInput,
) -> Result<(), String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    manager.activate_session(&input.owner_user_id, generation)?;
    manager.references.discard(
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.reference_ids,
    )
}

#[tauri::command]
pub(crate) async fn discard_media_studio_video_reference_audio(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    input: MediaStudioVideoAudioDiscardInput,
) -> Result<(), String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    manager.video_inputs.discard(
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.reference_audio_id,
    )
}

#[tauri::command]
pub(crate) async fn discard_media_studio_presentation(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    input: MediaStudioReferenceSelectionInput,
) -> Result<(), String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let reference_result = manager.references.close_presentation(
        &input.owner_user_id,
        generation,
        &input.presentation_id,
    );
    let video_input_result = manager.video_inputs.close_presentation(
        &input.owner_user_id,
        generation,
        &input.presentation_id,
    );
    let video_job_result = manager.video_jobs.discard_presentation(
        &input.owner_user_id,
        generation,
        &input.presentation_id,
    );
    reference_result
        .and(video_input_result)
        .and(video_job_result)
}
