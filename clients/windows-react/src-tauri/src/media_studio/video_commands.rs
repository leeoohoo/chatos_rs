use super::*;

#[tauri::command]
pub(crate) async fn start_media_studio_video_generation(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    owner_user_id: String,
    request: MediaStudioVideoGenerationRequest,
) -> Result<MediaStudioVideoJobSnapshot, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    manager.activate_session(&owner_user_id, generation)?;

    let input_image = if let Some(reference_id) = request.input_image_id.as_deref() {
        let references = manager.references.clone();
        let reference_owner = owner_user_id.clone();
        let presentation_id = request.presentation_id.clone();
        let reference_id = reference_id.to_owned();
        let mut values = tauri::async_runtime::spawn_blocking(move || {
            references.resolve(
                &reference_owner,
                generation,
                &presentation_id,
                &[reference_id],
            )
        })
        .await
        .map_err(|_| "视频首帧读取任务异常退出。".to_owned())??;
        values.pop().map(|value| VideoInput {
            mime_type: value.mime_type,
            bytes: value.bytes,
        })
    } else {
        None
    };
    let reference_audio = request
        .reference_audio_id
        .as_deref()
        .map(|audio_id| {
            manager.video_inputs.resolve(
                &owner_user_id,
                generation,
                &request.presentation_id,
                audio_id,
            )
        })
        .transpose()?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;

    let provider_input = VideoGenerationRequest {
        model_config_id: request.model_config_id.clone(),
        prompt: request.prompt.clone(),
        size: request.size.clone(),
        seconds: request.seconds,
        ratio: request.ratio.clone(),
        input_image,
        last_frame_image: None,
        reference_video: None,
        reference_audio,
        reference_purpose: video_provider::VideoReferencePurpose::Reference,
        client_request_id: request.client_request_id.clone(),
    };
    let runtime = video_runtime(&authentication, &owner_user_id, &request.model_config_id).await?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let wire = make_video_create_request(&runtime, &provider_input)?;
    let (reservation, provider_job) = submit_video(
        &manager.video_jobs,
        &manager.provider_client,
        &owner_user_id,
        generation,
        &request.presentation_id,
        &provider_input,
        &runtime,
        wire,
    )
    .await?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let Some(provider_job) = provider_job else {
        return Ok(MediaStudioVideoJobSnapshot::review(
            provider_input.client_request_id,
            video_job::UNCERTAIN,
        ));
    };
    manager.video_jobs.attach(
        reservation,
        provider_input.client_request_id,
        provider_input.prompt,
        runtime,
        provider_job,
    )
}

async fn video_runtime(
    authentication: &AuthenticationManager,
    owner: &str,
    model_id: &str,
) -> Result<video_provider::ResolvedVideoModel, String> {
    let mut models = authentication
        .resolved_models_for_owner(owner, vec![model_id.to_owned()])
        .await
        .map_err(|error| error.message)?;
    if models.len() != 1 {
        return Err("所选模型已不可用。".into());
    }
    let runtime = resolve_video_model(owner, model_id, models.remove(0))?;
    authentication.save_model_credential(owner, &runtime.model_config_id, &runtime.api_key)?;
    Ok(runtime)
}

pub(super) async fn submit_video(
    registry: &MediaStudioVideoJobRegistry,
    client: &reqwest::Client,
    owner: &str,
    generation: u64,
    page: &str,
    request: &VideoGenerationRequest,
    runtime: &video_provider::ResolvedVideoModel,
    wire: video_provider::ProviderVideoRequest,
) -> Result<
    (
        Arc<video_job::Reservation>,
        Option<video_provider::ProviderVideoJob>,
    ),
    String,
> {
    let reservation = registry.prepare(owner, generation, page, request, runtime)?;
    // A transport error, rejection, or unreadable response after POST does
    // not prove the provider never accepted the request.
    let job = post_video(client, runtime, wire)
        .await
        .ok()
        .filter(|job| registry.accepted(&reservation, job).is_ok());
    Ok((reservation, job))
}

async fn post_video(
    client: &reqwest::Client,
    runtime: &video_provider::ResolvedVideoModel,
    wire: video_provider::ProviderVideoRequest,
) -> Result<video_provider::ProviderVideoJob, String> {
    let response = client
        .post(wire.url)
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .bearer_auth(&runtime.api_key)
        .body(wire.body)
        .send()
        .await
        .map_err(|_| "无法连接视频模型服务。".to_owned())?;
    let status = response.status();
    let body = read_bounded_response(
        response,
        MAXIMUM_VIDEO_JOB_RESPONSE_BYTES,
        "无法读取视频模型响应。",
        "模型返回的视频任务数据过大。",
    )
    .await?;
    if !status.is_success() {
        return Err(format!(
            "创建视频任务失败（HTTP {}）：{}",
            status.as_u16(),
            provider_error_detail(&body, &runtime.api_key)
        ));
    }
    parse_video_job(&body, &runtime.api_key)
}

#[tauri::command]
pub(crate) async fn recover_media_studio_video_generation(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    owner_user_id: String,
    presentation_id: String,
) -> Result<Option<MediaStudioVideoJobSnapshot>, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    manager.activate_session(&owner_user_id, generation)?;
    let Some(recovery) =
        manager
            .video_jobs
            .recover(&owner_user_id, generation, &presentation_id)?
    else {
        return Ok(None);
    };
    if let Some(review) = recovery.review() {
        return Ok(Some(review));
    }
    let runtime = video_runtime(&authentication, &owner_user_id, recovery.model_id()).await?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    manager.video_jobs.resume(recovery, runtime).map(Some)
}

#[tauri::command]
pub(crate) async fn poll_media_studio_video_generation(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    input: MediaStudioVideoJobInput,
) -> Result<MediaStudioVideoJobSnapshot, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let preview_session_token = manager.activate_session(&input.owner_user_id, generation)?;
    let start = manager.video_jobs.begin_poll(
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.job_id,
    )?;
    let VideoPollStart::Work(work) = start else {
        let VideoPollStart::Snapshot(snapshot) = start else {
            unreachable!()
        };
        return Ok(*snapshot);
    };
    match advance_video_job(
        &authentication,
        &manager,
        &input.owner_user_id,
        generation,
        &preview_session_token,
        &work,
    )
    .await
    {
        Ok(snapshot) => Ok(snapshot),
        Err(error) => manager.video_jobs.fail(&work, error.clone()).or(Err(error)),
    }
}

#[tauri::command]
pub(crate) async fn cancel_media_studio_video_generation(
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, MediaStudioManager>,
    input: MediaStudioVideoJobInput,
) -> Result<(), String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    manager.video_jobs.cancel(
        &input.owner_user_id,
        generation,
        &input.presentation_id,
        &input.job_id,
    )
}

pub(super) async fn advance_video_job(
    authentication: &AuthenticationManager,
    manager: &MediaStudioManager,
    owner_user_id: &str,
    generation: u64,
    preview_session_token: &str,
    work: &VideoPollWork,
) -> Result<MediaStudioVideoJobSnapshot, String> {
    if work.cancelled.load(Ordering::Acquire) {
        return Err("视频生成已取消。".into());
    }
    let provider_job = if work.provider_job.should_poll() {
        authentication
            .require_session_generation(owner_user_id, generation)
            .await?;
        let url = video_job_endpoint(&work.runtime, &work.provider_job.id)?;
        let response = manager
            .provider_client
            .get(url)
            .header(reqwest::header::ACCEPT, "application/json")
            .bearer_auth(&work.runtime.api_key)
            .send()
            .await
            .map_err(|_| "无法查询视频生成任务。".to_owned())?;
        let status = response.status();
        let body = read_bounded_response(
            response,
            MAXIMUM_VIDEO_JOB_RESPONSE_BYTES,
            "无法读取视频任务响应。",
            "模型返回的视频任务数据过大。",
        )
        .await?;
        if !status.is_success() {
            return Err(format!(
                "查询视频任务失败（HTTP {}）：{}",
                status.as_u16(),
                provider_error_detail(&body, &work.runtime.api_key)
            ));
        }
        authentication
            .require_session_generation(owner_user_id, generation)
            .await?;
        if work.cancelled.load(Ordering::Acquire) {
            return Err("视频生成已取消。".into());
        }
        parse_video_job_with_fallback(&body, &work.runtime.api_key, Some(&work.provider_job.id))?
    } else {
        work.provider_job.clone()
    };

    if provider_job.is_failed() {
        return Err(format!(
            "视频生成失败：{}",
            provider_job
                .error_message
                .as_deref()
                .filter(|value| !value.trim().is_empty())
                .unwrap_or("模型未提供失败原因")
        ));
    }
    if provider_job.should_poll() {
        return manager.video_jobs.update_waiting(work, provider_job);
    }
    manager
        .video_jobs
        .begin_download(work, provider_job.clone())?;
    authentication
        .require_session_generation(owner_user_id, generation)
        .await?;
    if work.cancelled.load(Ordering::Acquire) {
        return Err("视频生成已取消。".into());
    }

    let (response, forwards_credential) = if let Some(url) = provider_job.content_url.clone() {
        (
            manager
                .provider_client
                .get(url)
                .header(reqwest::header::ACCEPT, "video/mp4")
                .send()
                .await,
            false,
        )
    } else {
        let url = video_content_endpoint(&work.runtime, &provider_job.id)?;
        (
            manager
                .provider_client
                .get(url)
                .header(reqwest::header::ACCEPT, "video/mp4")
                .bearer_auth(&work.runtime.api_key)
                .send()
                .await,
            true,
        )
    };
    let response = response.map_err(|_| "无法下载生成的视频。".to_owned())?;
    if !forwards_credential && response.url().scheme() != "https" {
        return Err("模型返回的视频下载地址无效。".into());
    }
    let status = response.status();
    let mime_type = response
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .unwrap_or("video/mp4")
        .to_owned();
    let body = read_bounded_response(
        response,
        MAXIMUM_VIDEO_BYTES,
        "无法读取生成的视频。",
        "模型返回的视频文件过大。",
    )
    .await?;
    if !status.is_success() {
        return Err(format!(
            "下载视频内容失败（HTTP {}）：{}",
            status.as_u16(),
            provider_error_detail(
                &body,
                if forwards_credential {
                    &work.runtime.api_key
                } else {
                    ""
                }
            )
        ));
    }
    authentication
        .require_session_generation(owner_user_id, generation)
        .await?;
    if work.cancelled.load(Ordering::Acquire) {
        return Err("视频生成已取消。".into());
    }
    let result = make_video_result(&work.runtime, &provider_job, &mime_type, body)?;
    manager.video_jobs.begin_saving(work)?;
    let history = manager.video_history.clone();
    let owner = owner_user_id.to_owned();
    let prompt = work.prompt.trim().to_owned();
    let cancelled = Arc::clone(&work.cancelled);
    let record_id = work.record_id.clone();
    let persisted = tauri::async_runtime::spawn_blocking(move || {
        history.persist_record(&owner, record_id, &prompt, &result, &cancelled)
    })
    .await
    .map_err(|_| "视频历史保存任务异常退出。".to_owned())?;
    authentication
        .require_session_generation(owner_user_id, generation)
        .await?;
    if work.cancelled.load(Ordering::Acquire) {
        return Err("视频生成已取消。".into());
    }
    match persisted {
        Ok(item) => manager.video_jobs.complete(
            work,
            manager.present_video_history_item(item, preview_session_token),
        ),
        Err(error) => manager
            .video_jobs
            .fail(work, format!("视频已生成，但未能保存到本机：{error}")),
    }
}
