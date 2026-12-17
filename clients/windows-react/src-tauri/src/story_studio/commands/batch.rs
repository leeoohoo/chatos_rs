use super::*;

#[tauri::command]
pub(crate) async fn preview_story_media_batch(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryMediaBatchPreviewCommandInput,
) -> Result<StoryMediaBatchPreviewResult, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    validate_planning_presentation(
        &manager,
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.preview.project_id,
    )
    .await?;
    let catalog =
        load_current_catalog(&authentication, &manager, &input.owner_user_id, generation).await?;
    let store = manager.store();
    let owner = input.owner_user_id;
    let load_owner = owner.clone();
    let preview = input.preview;
    let project_id = preview.project_id.clone();
    let prepared = tauri::async_runtime::spawn_blocking(move || {
        let project = store.load_native_project(&load_owner, &project_id)?;
        Ok(preview_media_batch(
            &project,
            &load_owner,
            &catalog,
            preview,
        ))
    })
    .await
    .map_err(|_| "批量制作预览任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    prepared
}

#[tauri::command]
pub(crate) async fn load_story_media_batch_history(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryMediaBatchHistoryInput,
) -> Result<StoryMediaBatchHistoryPage, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    validate_planning_presentation(
        &manager,
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.project_id,
    )
    .await?;
    let store = manager.store();
    let owner = input.owner_user_id;
    let load_owner = owner.clone();
    let project_id = input.project_id;
    let page = tauri::async_runtime::spawn_blocking(move || {
        store.load_media_batch_history(
            &load_owner,
            &project_id,
            input.after,
            input.limit.unwrap_or(20),
        )
    })
    .await
    .map_err(|_| "批量制作历史读取任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    page
}

#[tauri::command]
pub(crate) async fn start_story_media_batch(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryMediaBatchStartCommandInput,
) -> Result<StoryMediaBatchSnapshot, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    validate_planning_presentation(
        &manager,
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.request.project_id,
    )
    .await?;
    let catalog =
        load_current_catalog(&authentication, &manager, &input.owner_user_id, generation).await?;
    let store = manager.store();
    let owner = input.owner_user_id;
    let persist_owner = owner.clone();
    let request = input.request;
    let prepared = tauri::async_runtime::spawn_blocking(move || {
        let project = store.load_native_project(&persist_owner, &request.project_id)?;
        let mut preparation = prepare_media_batch(
            &project,
            &persist_owner,
            &catalog,
            StoryMediaBatchPreviewInput {
                project_id: request.project_id,
                base_fingerprint: request.base_fingerprint,
                kind: request.kind,
                target_ids: Some(request.target_ids),
                user_ideas: request.user_ideas.clone(),
            },
        )?;
        preparation.preview_id = uuid::Uuid::parse_str(&request.preview_id)
            .map(|value| value.to_string())
            .map_err(|_| "批量制作预览标识无效。".to_owned())?;
        let (has_unfinished, unreadable) =
            store.inspect_media_batches(&persist_owner, &preparation.project_id)?;
        if has_unfinished || unreadable > 0 {
            return Err("还有未结束或无法核对的制作批次，请先恢复或核对旧批次。".into());
        }
        let record = StoryMediaBatchRecord::from_preparation(
            batch_owner_hash(&persist_owner)?,
            project,
            &preparation,
            request.user_ideas,
            current_unix_milliseconds(),
        )?;
        store.save_media_batch(&persist_owner, &record)?;
        Ok(record.snapshot(&persist_owner))
    })
    .await
    .map_err(|_| "批量制作启动任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    prepared
}

#[tauri::command]
pub(crate) async fn start_story_direct_video_queue(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    media_manager: State<'_, MediaStudioManager>,
    story_manager: State<'_, StoryStudioManager>,
    input: StoryMediaBatchStartCommandInput,
) -> Result<StoryDirectVideoQueueOutcome, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    validate_planning_presentation(
        &story_manager,
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.request.project_id,
    )
    .await?;
    let catalog = load_current_catalog(
        &authentication,
        &story_manager,
        &input.owner_user_id,
        generation,
    )
    .await?;
    let store = story_manager.store();
    let owner = input.owner_user_id;
    let presentation = input.presentation_id;
    let request = input.request;
    let project_id = request.project_id.clone();
    let load_owner = owner.clone();
    let load_project_id = project_id.clone();
    let (queue_id, target_ids, user_ideas) = tauri::async_runtime::spawn_blocking(move || {
        let project = store.load_native_project(&load_owner, &load_project_id)?;
        let preparation = prepare_media_batch(
            &project,
            &load_owner,
            &catalog,
            StoryMediaBatchPreviewInput {
                project_id: request.project_id,
                base_fingerprint: request.base_fingerprint,
                kind: request.kind,
                target_ids: Some(request.target_ids),
                user_ideas: request.user_ideas.clone(),
            },
        )?;
        let queue_id = uuid::Uuid::parse_str(&request.preview_id)
            .map(|value| value.to_string())
            .map_err(|_| "剧情视频队列标识无效。".to_owned())?;
        if preparation.kind != StoryMediaBatchKind::Videos
            || preparation.execution_mode != StoryMediaBatchExecutionMode::DirectVideos
            || preparation
                .steps
                .iter()
                .any(|step| step.kind != StoryMediaBatchKind::Videos)
        {
            return Err("剧情视频队列与已确认的制作预览不一致，请重新确认。".into());
        }
        let requested = preparation
            .requested_target_ids
            .iter()
            .map(String::as_str)
            .collect::<HashSet<_>>();
        let ordered = project
            .segments
            .iter()
            .filter(|segment| requested.contains(segment.id.as_str()))
            .map(|segment| segment.id.clone())
            .collect::<Vec<_>>();
        if ordered.len() != requested.len() {
            return Err("所选剧情视频目标已经变化，请重新确认。".into());
        }
        Ok::<_, String>((queue_id, ordered, request.user_ideas))
    })
    .await
    .map_err(|_| "剧情视频队列准备任务异常退出。".to_owned())??;
    require_current_generation(&authentication, &story_manager, &owner, generation).await?;
    let _lease =
        story_manager
            .batch_executions
            .begin(&owner, generation, &project_id, &queue_id)?;
    let mut completed_target_ids = Vec::with_capacity(target_ids.len());
    let mut latest_project = present_project(
        &story_manager,
        &owner,
        generation,
        &presentation,
        &project_id,
    )
    .await?;
    for segment_id in target_ids {
        require_current_generation(&authentication, &story_manager, &owner, generation).await?;
        let store = story_manager.store();
        let fingerprint_owner = owner.clone();
        let fingerprint_project_id = project_id.clone();
        let base_fingerprint = tauri::async_runtime::spawn_blocking(move || {
            let current = store.load_native_project(&fingerprint_owner, &fingerprint_project_id)?;
            project_fingerprint(&current)
        })
        .await
        .map_err(|_| "剧情视频队列项目读取任务异常退出。".to_owned())??;
        let mut outcome = start_story_video_generation_impl(
            &app,
            &authentication,
            &media_manager,
            &story_manager,
            StoryVideoGenerationStartCommandInput {
                owner_user_id: owner.clone(),
                presentation_id: presentation.clone(),
                request: StoryVideoGenerationStartInput {
                    project_id: project_id.clone(),
                    base_fingerprint,
                    segment_id: segment_id.clone(),
                    size: "768P".into(),
                    user_ideas: user_ideas.clone(),
                },
            },
        )
        .await?;
        while !outcome.terminal {
            tokio::time::sleep(std::time::Duration::from_secs(3)).await;
            outcome = poll_story_video_generation_impl(
                &app,
                &authentication,
                &media_manager,
                &story_manager,
                StoryVideoGenerationPollCommandInput {
                    owner_user_id: owner.clone(),
                    presentation_id: presentation.clone(),
                    request: StoryVideoGenerationPollInput {
                        project_id: project_id.clone(),
                        segment_id: segment_id.clone(),
                    },
                },
            )
            .await?;
        }
        if outcome.status != "completed" {
            return Err("当前剧情视频没有成功完成，已停止后续顺序任务。".into());
        }
        latest_project = outcome.project;
        completed_target_ids.push(segment_id);
    }
    Ok(StoryDirectVideoQueueOutcome {
        project: latest_project,
        completed_target_ids,
    })
}

#[tauri::command]
pub(crate) async fn resume_story_media_batch(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    media_manager: State<'_, MediaStudioManager>,
    story_manager: State<'_, StoryStudioManager>,
    input: StoryMediaBatchIdentityInput,
) -> Result<StoryMediaBatchExecutionOutcome, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    validate_planning_presentation(
        &story_manager,
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.project_id,
    )
    .await?;
    StoryMediaBatchRuntime {
        authentication: &authentication,
        media_manager: &media_manager,
        story_manager: &story_manager,
        app: &app,
        owner_user_id: &input.owner_user_id,
        authentication_generation: generation,
        presentation_id: &input.presentation_id,
    }
    .resume(&input.project_id, &input.batch_id)
    .await
}

#[tauri::command]
pub(crate) async fn abandon_story_media_batch(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryMediaBatchIdentityInput,
) -> Result<StoryMediaBatchSnapshot, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    validate_planning_presentation(
        &manager,
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.project_id,
    )
    .await?;
    let store = manager.store();
    let owner = input.owner_user_id;
    let persist_owner = owner.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        let current = store.load_native_project(&persist_owner, &input.project_id)?;
        let mut batch =
            store.load_media_batch(&persist_owner, &input.project_id, &input.batch_id)?;
        batch.abandon(current, current_unix_milliseconds())?;
        store.commit_media_batch(&persist_owner, &mut batch)?;
        Ok(batch.snapshot(&persist_owner))
    })
    .await
    .map_err(|_| "批量制作结束任务异常退出。".to_owned())?;
    require_current_generation(&authentication, &manager, &owner, generation).await?;
    result
}
