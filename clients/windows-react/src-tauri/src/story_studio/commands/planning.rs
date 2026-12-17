use super::*;

#[tauri::command]
pub(crate) async fn update_story_video_guidance(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryVideoGuidanceCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情视频引导设置保存异常退出。",
        move |work, owner, generation, presentation| {
            work.update_video_guidance(owner, generation, presentation, input.change)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn archive_story_completed_video(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryCompletedVideoArchiveCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "完成视频归档任务异常退出。",
        move |work, owner, generation, presentation| {
            work.archive_completed_video(owner, generation, presentation, input.change)
        },
    )
    .await
}

#[tauri::command]
pub(crate) async fn allow_story_video_retry(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryVideoRetryCommandInput,
) -> Result<StoryProjectSnapshot, String> {
    run_project_edit(
        &authentication,
        &manager,
        input.owner_user_id,
        input.presentation_id,
        "剧情视频重试解锁任务异常退出。",
        move |work, owner, generation, presentation| {
            work.allow_story_video_retry(owner, generation, presentation, input.change)
        },
    )
    .await
}

pub(super) fn emit_story_video_event(
    app: &AppHandle,
    presentation_id: &str,
    project: &StoryProjectSnapshot,
    status: &str,
    percent: Option<f64>,
    terminal: bool,
) -> Result<(), String> {
    app.emit(
        "story-video-generation",
        serde_json::json!({
            "presentationId": presentation_id,
            "project": project,
            "status": status,
            "percent": percent,
            "terminal": terminal
        }),
    )
    .map_err(|_| "剧情视频生成状态发布失败。".to_owned())
}

#[tauri::command]
pub(crate) async fn discard_story_studio_presentation(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryPresentationInput,
) -> Result<(), String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    manager.discard_presentation(&input.owner_user_id, generation, &input.presentation_id)
}

#[tauri::command]
pub(crate) async fn start_story_planning(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryPlanningStartInput,
) -> Result<StoryPlanningOutcome, String> {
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
    let runtime = StoryPlanningRuntime {
        authentication: &authentication,
        manager: &manager,
        app: &app,
        owner_user_id: &input.owner_user_id,
        authentication_generation: generation,
        presentation_id: &input.presentation_id,
    };
    let mut outcome = runtime
        .start(
            &input.project_id,
            input.stage,
            input.target_ids,
            input.user_ideas,
        )
        .await?;
    require_current_generation(&authentication, &manager, &input.owner_user_id, generation).await?;
    if outcome.project.is_some() {
        outcome.project = Some(
            present_project(
                &manager,
                &input.owner_user_id,
                generation,
                &input.presentation_id,
                &input.project_id,
            )
            .await?,
        );
    }
    Ok(outcome)
}

#[tauri::command]
pub(crate) async fn resume_story_planning(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryPlanningResumeInput,
) -> Result<StoryPlanningOutcome, String> {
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
    let runtime = StoryPlanningRuntime {
        authentication: &authentication,
        manager: &manager,
        app: &app,
        owner_user_id: &input.owner_user_id,
        authentication_generation: generation,
        presentation_id: &input.presentation_id,
    };
    let mut outcome = runtime.resume(&input.project_id, &input.run_id).await?;
    require_current_generation(&authentication, &manager, &input.owner_user_id, generation).await?;
    if outcome.project.is_some() {
        outcome.project = Some(
            present_project(
                &manager,
                &input.owner_user_id,
                generation,
                &input.presentation_id,
                &input.project_id,
            )
            .await?,
        );
    }
    Ok(outcome)
}

#[tauri::command]
pub(crate) async fn abandon_story_planning(
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, StoryStudioManager>,
    input: StoryPlanningAbandonInput,
) -> Result<StoryPlanningRunSnapshot, String> {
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
    let snapshot = abandon_run(
        &authentication,
        &manager,
        &input.owner_user_id,
        generation,
        &input.project_id,
        &input.run_id,
    )
    .await?;
    app.emit(
        "story-planning-run",
        serde_json::json!({
            "presentationId": input.presentation_id,
            "run": snapshot.clone()
        }),
    )
    .map_err(|_| "剧情规划状态发布失败。".to_owned())?;
    Ok(snapshot)
}

pub(super) async fn validate_planning_presentation(
    manager: &StoryStudioManager,
    owner_user_id: &str,
    generation: u64,
    presentation_id: &str,
    project_id: &str,
) -> Result<(), String> {
    present_project(
        manager,
        owner_user_id,
        generation,
        presentation_id,
        project_id,
    )
    .await
    .map(|_| ())
}

pub(super) async fn present_project(
    manager: &StoryStudioManager,
    owner_user_id: &str,
    generation: u64,
    presentation_id: &str,
    project_id: &str,
) -> Result<StoryProjectSnapshot, String> {
    let work = manager.clone();
    let owner = owner_user_id.to_owned();
    let presentation = presentation_id.to_owned();
    let project = project_id.to_owned();
    tauri::async_runtime::spawn_blocking(move || {
        work.present_project(&owner, generation, &presentation, &project)
    })
    .await
    .map_err(|_| "剧情项目读取任务异常退出。".to_owned())?
}

pub(super) async fn load_current_catalog(
    authentication: &AuthenticationManager,
    manager: &StoryStudioManager,
    owner_user_id: &str,
    generation: u64,
) -> Result<Vec<crate::authentication::GatewayModelConfig>, String> {
    let catalog = authentication.model_catalog_for_owner(owner_user_id).await;
    require_current_generation(authentication, manager, owner_user_id, generation).await?;
    catalog.map_err(|error| error.message)
}

pub(super) async fn require_current_generation(
    authentication: &AuthenticationManager,
    manager: &StoryStudioManager,
    owner_user_id: &str,
    generation: u64,
) -> Result<(), String> {
    if let Err(error) = authentication
        .require_session_generation(owner_user_id, generation)
        .await
    {
        manager.reset_session_if_matches(owner_user_id, generation);
        return Err(error);
    }
    Ok(())
}

pub(super) fn current_unix_milliseconds() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .try_into()
        .unwrap_or(u64::MAX)
}
