use super::*;

impl StoryPlanningRuntime<'_> {
    pub(super) async fn model_step(
        &self,
        run: &mut StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
        model: &ResolvedStoryModel,
        runtime: &AiRuntime,
        active_model_input: &mut Vec<Value>,
    ) -> Result<(), String> {
        let mut attempt = 1usize;
        loop {
            if run.checkpoint.model_calls >= run.policy.maximum_model_calls {
                return Ok(());
            }
            run.checkpoint.model_calls = run.checkpoint.model_calls.saturating_add(1);
            self.persist(
                run,
                lease,
                "model_request",
                &format!(
                    "模型调用 {} / {}",
                    run.checkpoint.model_calls, run.policy.maximum_model_calls
                ),
            )
            .await?;
            let input = Value::Array(active_model_input.clone());
            let request_body_limit = usize::try_from(
                model
                    .capability
                    .context_window_tokens
                    .saturating_sub(model.capability.output_reserve_tokens),
            )
            .unwrap_or(usize::MAX / 4)
            .saturating_mul(4)
            .saturating_add(2 * 1_024 * 1_024);
            let transport =
                chatos_service_runtime::model_transport::ModelTransport::resolve(&model.provider);
            if transport.compaction == chatos_service_runtime::model_transport::Compaction::Upstream
                && serde_json::to_vec(&input)
                    .map_err(|_| "剧情规划模型历史无效。".to_owned())?
                    .len()
                    > request_body_limit
            {
                return Err(
                    "剧情规划上下文超过安全窗口，需要从已保存的业务检查点启动新运行。".into(),
                );
            }
            let mut request = ModelRequest::openai_compatible(
                model.base_url.clone(),
                model.api_key.clone(),
                model.model.clone(),
                model.provider.clone(),
                input,
            )
            .with_responses_support(model.supports_responses)
            .with_instructions(
                run.checkpoint
                    .messages
                    .iter()
                    .find(|message| message.role == StoryAgentMessageRole::System)
                    .map(|message| message.content.clone()),
            )
            .with_tools(
                tools::definitions(run.stage)
                    .iter()
                    .map(|value| {
                        chatos_ai_runtime::request::locally_validated_tool(
                            &model.provider,
                            value.provider_value(),
                        )
                    })
                    .collect(),
            )
            .with_temperature(model.temperature)
            .with_max_output_tokens(model.max_output_tokens)
            .with_thinking_level(model.thinking_level.clone())
            .with_request_body_limit_bytes(Some(request_body_limit))
            .with_max_transient_retries(Some(run.policy.maximum_request_retries as usize));
            request.model_capability_revision = model.capability.revision.clone();
            request.context_window_tokens = model.capability.context_window_tokens as usize;
            request.output_reserve_tokens = model.capability.output_reserve_tokens as usize;
            request.protocol_overhead_estimator_id =
                model.capability.protocol_overhead_estimator_id.clone();
            request.tokenizer_id = model.capability.tokenizer_id.clone();
            request.responses_compaction_threshold =
                Some(request.context_window_tokens - request.output_reserve_tokens);
            request.max_output_tokens = request
                .max_output_tokens
                .or(Some(request.output_reserve_tokens as i64));
            let options = AiRuntimeOptions::for_conversation(run.checkpoint.scope.clone())
                .with_conversation_turn_id(run.id().to_owned())
                .with_abort_token(Some(lease.cancellation.clone()));
            let outcome = runtime
                .execute_once(AiSingleStepRequest {
                    model_request: request,
                    runtime_options: options,
                    iteration: run.checkpoint.model_calls as usize,
                    reason: if attempt == 1 {
                        "story_planning"
                    } else {
                        "story_planning_retry"
                    }
                    .into(),
                    model_attempt: attempt,
                    force_identity_encoding: false,
                })
                .await?;
            self.require_active(lease).await?;
            match &outcome {
                AiSingleStepOutcome::Retry {
                    retry_input_items: Some(items),
                    ..
                } => *active_model_input = items.clone(),
                AiSingleStepOutcome::ToolCommand { response, .. }
                | AiSingleStepOutcome::Continue { response, .. }
                | AiSingleStepOutcome::Final(response) => {
                    *active_model_input = response.request_input_items.clone()
                }
                _ => {}
            }
            match outcome {
                AiSingleStepOutcome::ToolCommand {
                    response,
                    tool_calls,
                } => {
                    self.record_model_response(run, response, Some(tool_calls), lease)
                        .await?;
                    return Ok(());
                }
                AiSingleStepOutcome::Final(response) => {
                    self.record_model_response(run, response, None, lease)
                        .await?;
                    run.checkpoint.messages.push(StoryAgentMessage {
                        role: StoryAgentMessageRole::User,
                        content: "请根据已保存的业务状态继续调用工具；只有调用结束工具并通过业务校验才能结束。".into(),
                        tool_calls: Vec::new(),
                        tool_call_id: None,
                        response_output_json: None,
                        usage: None,
                    });
                    self.persist(run, lease, "model_response", "模型未调用工具，已要求继续")
                        .await?;
                    return Ok(());
                }
                AiSingleStepOutcome::Continue { response, .. } => {
                    self.record_model_response(run, response, None, lease)
                        .await?;
                    run.checkpoint.messages.push(StoryAgentMessage {
                        role: StoryAgentMessageRole::User,
                        content: "请继续调用剧情规划工具推进尚未完成的业务状态。".into(),
                        tool_calls: Vec::new(),
                        tool_call_id: None,
                        response_output_json: None,
                        usage: None,
                    });
                    self.persist(run, lease, "model_response", "模型返回空结果，已要求继续")
                        .await?;
                    return Ok(());
                }
                AiSingleStepOutcome::Retry {
                    error,
                    next_model_attempt,
                    backoff_ms,
                    ..
                } => {
                    if attempt > run.policy.maximum_request_retries as usize {
                        return self.fail_model(run, lease, &error).await;
                    }
                    self.persist(run, lease, "model_retry", "模型请求暂时失败，正在重试")
                        .await?;
                    tokio::select! {
                        _ = lease.cancellation.cancelled() => return Err("剧情规划已取消。".into()),
                        _ = tokio::time::sleep(Duration::from_millis(backoff_ms)) => {}
                    }
                    attempt = next_model_attempt;
                }
                AiSingleStepOutcome::Failed { error } => {
                    return self.fail_model(run, lease, &error).await;
                }
                AiSingleStepOutcome::Cancelled => {
                    return self
                        .stop::<()>(
                            run,
                            lease,
                            StoryPlanningStatus::Paused,
                            "剧情规划已取消，检查点已保存。",
                            "paused",
                        )
                        .await;
                }
            }
        }
    }

    pub(super) async fn record_model_response(
        &self,
        run: &mut StoryPlanningRun,
        response: chatos_ai_runtime::AiRuntimeResult,
        tool_calls: Option<Value>,
        lease: &StoryPlanningExecutionLease,
    ) -> Result<(), String> {
        let calls = tool_calls
            .as_ref()
            .map(parse_story_tool_calls)
            .transpose()?
            .unwrap_or_default();
        if calls.len() > MAXIMUM_TOOL_CALLS_PER_RESPONSE
            || calls
                .iter()
                .map(|value| &value.id)
                .collect::<std::collections::HashSet<_>>()
                .len()
                != calls.len()
            || calls.iter().any(|value| {
                value.id.trim().is_empty()
                    || value.name.trim().is_empty()
                    || run.checkpoint.receipts.contains_key(&value.id)
            })
        {
            return Err("模型没有返回有效且完整的工具调用。".into());
        }
        let usage = response.usage.as_ref().map(usage_from_value);
        if let Some(usage) = &usage {
            let accumulated = run.checkpoint.usage.get_or_insert(StoryAgentUsage {
                input_tokens: 0,
                cached_tokens: 0,
                output_tokens: 0,
                requests: 0,
            });
            accumulated.input_tokens = accumulated.input_tokens.saturating_add(usage.input_tokens);
            accumulated.cached_tokens = accumulated
                .cached_tokens
                .saturating_add(usage.cached_tokens);
            accumulated.output_tokens = accumulated
                .output_tokens
                .saturating_add(usage.output_tokens);
            accumulated.requests = accumulated.requests.saturating_add(usage.requests);
        }
        run.checkpoint.no_progress_rounds = run.checkpoint.no_progress_rounds.saturating_add(1);
        run.checkpoint.messages.push(StoryAgentMessage {
            role: StoryAgentMessageRole::Assistant,
            content: response.content,
            tool_calls: calls.clone(),
            tool_call_id: None,
            response_output_json: Some(
                serde_json::to_vec(&response.response_output_items)
                    .map_err(|_| "模型响应无法保存。".to_owned())?,
            ),
            usage,
        });
        if calls.len() > 1 && calls.iter().any(|value| value.name == "story_finish") {
            for call in calls {
                let rejected = super::super::planning::StoryAgentToolOutcome {
                    content: "结束工具必须单独调用；本批次没有执行任何工具。".into(),
                    made_progress: false,
                    is_error: true,
                };
                run.checkpoint
                    .receipts
                    .insert(call.id.clone(), rejected.clone());
                run.checkpoint.messages.push(StoryAgentMessage {
                    role: StoryAgentMessageRole::Tool,
                    content: rejected.content,
                    tool_calls: Vec::new(),
                    tool_call_id: Some(call.id),
                    response_output_json: None,
                    usage: None,
                });
            }
        } else {
            run.checkpoint.pending_calls = calls;
        }
        self.persist(
            run,
            lease,
            "model_response",
            &format!("收到 {} 个工具调用", run.checkpoint.pending_calls.len()),
        )
        .await
    }
}
