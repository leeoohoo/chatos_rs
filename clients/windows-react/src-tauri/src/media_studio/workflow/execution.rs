use super::*;

pub(super) async fn resolve_workflow_models(
    authentication: &AuthenticationManager,
    owner: &str,
    generation: u64,
    workflow: &MediaWorkflow,
) -> Result<HashMap<String, GatewayModelConfig>, String> {
    let mut ids = workflow
        .nodes
        .iter()
        .map(|node| node.model_config_id.clone())
        .collect::<Vec<_>>();
    ids.sort();
    ids.dedup();
    let resolved = authentication
        .resolved_models_for_owner(owner, ids.clone())
        .await
        .map_err(|error| error.message)?;
    authentication
        .require_session_generation(owner, generation)
        .await?;
    let models = resolved
        .into_iter()
        .map(|model| (model.id.clone(), model))
        .collect::<HashMap<_, _>>();
    if models.len() != ids.len() || ids.iter().any(|id| !models.contains_key(id)) {
        return Err("工作流中的模型已不可用。".into());
    }
    validate_workflow_models(owner, workflow, &models)?;
    Ok(models)
}

pub(super) fn validate_workflow_models(
    owner: &str,
    workflow: &MediaWorkflow,
    models: &HashMap<String, GatewayModelConfig>,
) -> Result<(), String> {
    use chatos_service_runtime::model_workload::ModelWorkload;

    let mut has_images = false;
    for node in &workflow.nodes {
        let model = models
            .get(&node.model_config_id)
            .ok_or_else(|| "工作流中的模型已不可用。".to_owned())?;
        if model.owner_user_id != owner
            || model.id != node.model_config_id
            || !model.enabled
            || !model.has_api_key
        {
            return Err("工作流模型配置与当前账号不匹配。".into());
        }
        match node.kind {
            MediaWorkflowNodeKind::Text => {
                if ModelWorkload::for_model(&model.model) != ModelWorkload::Chat {
                    return Err("文本节点所选模型不支持文本生成。".into());
                }
                validate_workflow_text_capability(model)?;
                if (has_images || !node.reference_images.is_empty()) && !model.supports_images {
                    return Err("文本节点所选模型不支持读取当前图片输入。".into());
                }
            }
            MediaWorkflowNodeKind::Image => {
                super::super::provider::resolve_image_model(
                    owner,
                    &node.model_config_id,
                    model.clone(),
                )?;
                has_images = true;
            }
            MediaWorkflowNodeKind::Video => {
                super::super::video_provider::resolve_video_model(
                    owner,
                    &node.model_config_id,
                    model.clone(),
                )?;
            }
        }
    }
    Ok(())
}

pub(super) async fn generate_workflow_video(
    event_scope: &WorkflowRunEventScope<'_>,
    authentication: &AuthenticationManager,
    manager: &super::super::MediaStudioManager,
    owner: &str,
    generation: u64,
    request: super::super::video_provider::VideoGenerationRequest,
    model: GatewayModelConfig,
    preview_token: &str,
) -> Result<super::super::video_history::VideoHistoryItem, String> {
    let runtime =
        super::super::video_provider::resolve_video_model(owner, &request.model_config_id, model)?;
    let wire = super::super::video_provider::make_video_create_request(&runtime, &request)?;
    let reservation =
        manager
            .video_jobs
            .reserve_workflow(owner, generation, event_scope.workflow_id)?;
    let response = manager
        .provider_client
        .post(wire.url)
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .bearer_auth(&runtime.api_key)
        .body(wire.body)
        .send()
        .await
        .map_err(|_| "无法连接视频模型服务。".to_owned())?;
    let status = response.status();
    let body = super::super::read_bounded_response(
        response,
        super::super::video_provider::MAXIMUM_VIDEO_JOB_RESPONSE_BYTES,
        "无法读取视频模型响应。",
        "模型返回的视频任务数据过大。",
    )
    .await?;
    if !status.is_success() {
        return Err(format!("创建视频任务失败（HTTP {}）。", status.as_u16()));
    }
    let provider_job = super::super::video_provider::parse_video_job(&body, &runtime.api_key)?;
    authentication
        .require_session_generation(owner, generation)
        .await?;
    let snapshot = manager.video_jobs.attach(
        reservation,
        request.client_request_id,
        request.prompt,
        runtime,
        provider_job,
    )?;
    emit_workflow_video_progress(event_scope, &snapshot)?;
    if snapshot.terminal {
        return workflow_video_snapshot_result(snapshot);
    }
    let mut snapshot = snapshot;
    loop {
        authentication
            .require_session_generation(owner, generation)
            .await?;
        let start = manager.video_jobs.begin_poll(
            owner,
            generation,
            event_scope.workflow_id,
            &snapshot.job_id,
        )?;
        let super::super::video_job::VideoPollStart::Work(work) = start else {
            let super::super::video_job::VideoPollStart::Snapshot(snapshot) = start else {
                unreachable!()
            };
            let snapshot = *snapshot;
            if snapshot.terminal {
                return workflow_video_snapshot_result(snapshot);
            }
            continue;
        };
        snapshot = match super::super::advance_video_job(
            authentication,
            manager,
            owner,
            generation,
            preview_token,
            &work,
        )
        .await
        {
            Ok(snapshot) => snapshot,
            Err(error) => {
                let _ = manager.video_jobs.fail(&work, error.clone());
                return Err(error);
            }
        };
        emit_workflow_video_progress(event_scope, &snapshot)?;
        if snapshot.terminal {
            return workflow_video_snapshot_result(snapshot);
        }
        // Keep workflow video polling aligned with the standalone Windows flow and macOS.
        // MiniMax jobs commonly take several minutes; polling faster while retaining the
        // shared 180-poll ceiling would turn that ceiling into a false early timeout.
        tokio::time::sleep(VIDEO_POLL_INTERVAL).await;
    }
}

pub(super) fn emit_workflow_video_progress(
    event_scope: &WorkflowRunEventScope<'_>,
    snapshot: &super::super::video_job::MediaStudioVideoJobSnapshot,
) -> Result<(), String> {
    let progress = snapshot
        .percent
        .map(|percent| format!("{percent:.0}%"))
        .or_else(|| Some(snapshot.status.clone()));
    emit_workflow_node_event(event_scope, "running", progress, None, None)
}

pub(super) fn workflow_video_snapshot_result(
    snapshot: super::super::video_job::MediaStudioVideoJobSnapshot,
) -> Result<super::super::video_history::VideoHistoryItem, String> {
    if let Some(result) = snapshot.result {
        return Ok(result);
    }
    Err(snapshot
        .error_message
        .unwrap_or_else(|| "视频生成失败。".into()))
}

pub(super) async fn generate_workflow_text(
    authentication: &AuthenticationManager,
    manager: &super::super::MediaStudioManager,
    owner: &str,
    generation: u64,
    model: GatewayModelConfig,
    prompt: &str,
    current_images: &[super::super::provider::ImageGenerationInput],
    references: &[super::super::provider::ImageGenerationInput],
) -> Result<String, String> {
    if chatos_service_runtime::model_workload::ModelWorkload::for_model(&model.model)
        != chatos_service_runtime::model_workload::ModelWorkload::Chat
    {
        return Err("所选模型不支持文本生成。".into());
    }
    if !model.enabled
        || !model.has_api_key
        || !(model.supports_images || current_images.is_empty() && references.is_empty())
    {
        return Err("文本模型不可用或不支持当前图片输入。".into());
    }
    let api_key = model
        .api_key
        .clone()
        .ok_or_else(|| "模型配置没有可用凭据。".to_owned())?;
    let base_url = model
        .base_url
        .clone()
        .ok_or_else(|| "模型配置没有 API 地址。".to_owned())?;
    let (
        model_capability_revision,
        context_window_tokens,
        output_reserve_tokens,
        protocol_overhead_estimator_id,
    ) = validate_workflow_text_capability(&model)?;
    let config = ModelRuntimeConfig {
        provider_managed_limits: true,
        model_capability_revision,
        context_window_tokens,
        output_reserve_tokens,
        protocol_overhead_estimator_id,
        tokenizer_id: model.tokenizer_id.clone(),
        base_url,
        api_key,
        model: model.model.clone(),
        provider: model.provider.clone(),
        supports_responses: model.supports_responses,
        supports_images: Some(model.supports_images),
        max_output_tokens: model.max_output_tokens,
        thinking_level: model.task_thinking_level.clone(),
        ..Default::default()
    };
    let mut images = current_images.to_vec();
    images.extend_from_slice(references);
    let handler = AiRequestHandler::from_client(manager.provider_client.clone());
    let response = run_compatible_prompt_with(
        &handler,
        &config,
        prompt,
        SimplePromptOptions {
            system_prompt: Some(MEDIA_WORKFLOW_SYSTEM_PROMPT.to_owned()),
            max_output_tokens: model.max_output_tokens,
            ..Default::default()
        },
        |value, input_as_list| {
            if images.is_empty() {
                return build_responses_text_input(value, input_as_list);
            }
            let mut content = vec![json!({ "type": "input_text", "text": value })];
            content.extend(images.iter().map(|image| json!({
                "type": "input_image",
                "image_url": format!("data:{};base64,{}", image.mime_type, BASE64.encode(&image.bytes)),
            })));
            json!([{ "type": "message", "role": "user", "content": content }])
        },
    )
    .await?;
    authentication
        .require_session_generation(owner, generation)
        .await?;
    let text = response.content.trim().to_owned();
    if text.is_empty() {
        return Err("文本节点没有返回内容。".into());
    }
    Ok(text)
}

pub(super) async fn generate_workflow_image(
    authentication: &AuthenticationManager,
    manager: &super::super::MediaStudioManager,
    owner: &str,
    generation: u64,
    request: super::super::provider::ImageGenerationRequest,
    model: GatewayModelConfig,
    preview_token: &str,
) -> Result<
    (
        super::super::history::ImageHistoryItem,
        super::super::provider::ImageGenerationInput,
    ),
    String,
> {
    let runtime =
        super::super::provider::resolve_image_model(owner, &request.model_config_id, model)?;
    let wire = super::super::provider::make_provider_request(&runtime, &request)?;
    let response = manager
        .provider_client
        .post(wire.url)
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::CONTENT_TYPE, wire.content_type)
        .bearer_auth(&runtime.api_key)
        .body(wire.body)
        .send()
        .await
        .map_err(|_| "无法连接图片模型服务。".to_owned())?;
    let status = response.status();
    let body = super::super::read_provider_response(response).await?;
    if !status.is_success() {
        return Err(format!("图片节点生成失败（HTTP {}）。", status.as_u16()));
    }
    let result = super::super::provider::parse_provider_response(&request, &runtime, &body)?;
    authentication
        .require_session_generation(owner, generation)
        .await?;
    let outcome = super::super::persist_generation_result(
        manager,
        owner,
        &request.prompt,
        result,
        preview_token,
    )
    .await;
    let item = match outcome {
        super::super::history::ImageGenerationOutcome::Saved { item } => item,
        super::super::history::ImageGenerationOutcome::GeneratedWithoutPersistence { .. } => {
            return Err("图片已生成但保存失败，工作流已停止。".into());
        }
    };
    let asset = item
        .images
        .first()
        .cloned()
        .ok_or_else(|| "图片节点没有返回结果。".to_owned())?;
    let (mime_type, bytes) = manager.history.read_history_asset(
        &super::super::history::owner_hash(owner),
        &item.id,
        &asset.content_token,
    )?;
    Ok((
        item,
        super::super::provider::ImageGenerationInput {
            name: format!("workflow-{}.png", asset.id),
            mime_type,
            bytes,
        },
    ))
}
