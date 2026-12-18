use super::*;

#[derive(Clone)]
pub(super) struct ResolvedStoryModel {
    pub(super) base_url: String,
    pub(super) api_key: String,
    pub(super) model: String,
    pub(super) provider: String,
    pub(super) supports_responses: bool,
    pub(super) temperature: Option<f64>,
    pub(super) max_output_tokens: Option<i64>,
    pub(super) thinking_level: Option<String>,
    pub(super) capability: super::super::planning::StoryModelCapabilitySnapshot,
}

pub(super) fn resolved_model(
    owner_user_id: &str,
    expected_model_id: &str,
    model: GatewayModelConfig,
) -> Result<ResolvedStoryModel, String> {
    if model.id != expected_model_id
        || model.owner_user_id != owner_user_id
        || !model.enabled
        || !model.has_api_key
        || model.model.trim().is_empty()
        || model.provider.trim().is_empty()
    {
        return Err("所选文字模型已不可用。".into());
    }
    let api_key = model
        .api_key
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| "文字模型没有可用凭据。".to_owned())?;
    let base_url = model
        .base_url
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| "文字模型没有 API 地址。".to_owned())?;
    let parsed = reqwest::Url::parse(&base_url).map_err(|_| "文字模型 API 地址无效。")?;
    if !matches!(parsed.scheme(), "http" | "https")
        || parsed.host_str().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.fragment().is_some()
    {
        return Err("文字模型 API 地址无效。".into());
    }
    let capability = super::super::planning::StoryModelCapabilitySnapshot {
        revision: model
            .model_capability_revision
            .filter(|value| !value.trim().is_empty())
            .ok_or_else(|| "文字模型缺少 capability revision。".to_owned())?,
        context_window_tokens: model
            .context_window_tokens
            .and_then(|value| u64::try_from(value).ok())
            .filter(|value| *value >= 2_048)
            .ok_or_else(|| "文字模型缺少有效上下文窗口。".to_owned())?,
        output_reserve_tokens: model
            .output_reserve_tokens
            .and_then(|value| u64::try_from(value).ok())
            .filter(|value| *value >= 256)
            .ok_or_else(|| "文字模型缺少有效输出预留。".to_owned())?,
        protocol_overhead_estimator_id: model
            .protocol_overhead_estimator_id
            .filter(|value| !value.trim().is_empty())
            .ok_or_else(|| "文字模型缺少协议开销估算器。".to_owned())?,
        tokenizer_id: model.tokenizer_id.filter(|value| !value.trim().is_empty()),
    };
    if capability.output_reserve_tokens >= capability.context_window_tokens
        || model
            .max_output_tokens
            .is_some_and(|value| value <= 0 || value as u64 > capability.output_reserve_tokens)
    {
        return Err("文字模型能力快照无效。".into());
    }
    Ok(ResolvedStoryModel {
        base_url,
        api_key,
        model: model.model,
        provider: model.provider,
        supports_responses: model.supports_responses,
        temperature: model.temperature,
        max_output_tokens: model.max_output_tokens,
        thinking_level: model.task_thinking_level,
        capability,
    })
}

pub(in crate::story_studio) fn checkpoint_input(
    messages: &[StoryAgentMessage],
) -> Result<Vec<Value>, String> {
    let mut items = Vec::new();
    for message in messages {
        match message.role {
            StoryAgentMessageRole::System => {}
            StoryAgentMessageRole::User => items.push(json!({
                "type": "message", "role": "user", "content": message.content
            })),
            StoryAgentMessageRole::Assistant => {
                if let Some(bytes) = &message.response_output_json {
                    let output: Vec<Value> = serde_json::from_slice(bytes)
                        .map_err(|_| "剧情规划模型历史无效。".to_owned())?;
                    items.extend(output);
                } else if !message.content.trim().is_empty() {
                    items.push(json!({
                        "type": "message", "role": "assistant", "content": message.content
                    }));
                }
                if message.response_output_json.is_none() {
                    items.extend(message.tool_calls.iter().map(|call| {
                        build_function_call_item(&call.id, &call.name, &call.arguments)
                    }));
                }
            }
            StoryAgentMessageRole::Tool => {
                let call_id = message
                    .tool_call_id
                    .as_deref()
                    .filter(|value| !value.trim().is_empty())
                    .ok_or_else(|| "剧情规划工具历史无效。".to_owned())?;
                items.push(build_function_call_output_item(call_id, &message.content));
            }
        }
    }
    Ok(items)
}

pub(super) fn parse_story_tool_calls(value: &Value) -> Result<Vec<StoryAgentToolCall>, String> {
    parse_tool_calls_value(value)
        .iter()
        .map(|call| {
            let id = extract_tool_call_id(call)
                .map(str::to_owned)
                .ok_or_else(|| "模型工具调用缺少 ID。".to_owned())?;
            let name = extract_tool_call_name(call)
                .map(str::to_owned)
                .ok_or_else(|| "模型工具调用缺少名称。".to_owned())?;
            Ok(StoryAgentToolCall {
                id,
                name,
                arguments: tool_call_arguments_text(call),
            })
        })
        .collect()
}

pub(super) fn prepare_for_resume(run: &mut StoryPlanningRun) -> Result<(), String> {
    if run.applied || run.abandoned_at_unix_ms.is_some() {
        return Err("剧情规划运行已经结束，不能恢复。".into());
    }
    if let Some(in_flight) = run.checkpoint.in_flight_call_id.clone() {
        let call = run
            .checkpoint
            .pending_calls
            .iter()
            .find(|value| value.id == in_flight)
            .ok_or_else(|| "剧情规划运行记录无效。".to_owned())?;
        if !tools::definitions(run.stage)
            .iter()
            .any(|definition| definition.name == call.name)
        {
            return Err("剧情规划运行记录无效。".into());
        }
        if let Some(receipt) = run.tool_receipts.get(&in_flight) {
            if receipt.name != call.name || receipt.arguments != call.arguments {
                return Err("剧情规划运行记录无效。".into());
            }
            run.checkpoint
                .receipts
                .insert(in_flight.clone(), receipt.outcome.clone());
        }
        run.checkpoint.in_flight_call_id = None;
    }
    run.checkpoint.no_progress_rounds = 0;
    run.policy = StoryAgentRunPolicy::default();
    Ok(())
}

pub(super) fn call_fingerprint(call: &StoryAgentToolCall) -> String {
    let normalized = serde_json::from_str::<Value>(&call.arguments)
        .ok()
        .and_then(|value| serde_json::to_string(&value).ok())
        .unwrap_or_else(|| call.arguments.clone());
    format!(
        "{:x}",
        Sha256::digest(format!("{}:{normalized}", call.name).as_bytes())
    )
}

pub(super) fn story_policy_from_managed_settings(
    settings: &GatewayNativeAgentRuntimeSettings,
) -> Option<StoryAgentRunPolicy> {
    let policy = StoryAgentRunPolicy {
        maximum_model_calls: u32::try_from(settings.maximum_model_calls).ok()?,
        request_timeout_seconds: u32::try_from(settings.request_timeout_seconds).ok()?,
        run_timeout_seconds: u32::try_from(settings.run_timeout_seconds).ok()?,
        maximum_request_retries: u8::try_from(settings.maximum_request_retries).ok()?,
        maximum_no_progress_rounds: u8::try_from(settings.maximum_no_progress_rounds).ok()?,
        context: StoryAgentContextPolicy {
            window_tokens: u32::try_from(settings.context_window_tokens).ok()?,
            output_reserve_tokens: u32::try_from(settings.output_reserve_tokens).ok()?,
        },
    };
    policy.validate().then_some(policy)
}

pub(super) fn usage_from_value(value: &Value) -> StoryAgentUsage {
    let input_tokens = usage_number(value, &["input_tokens", "prompt_tokens"]);
    let output_tokens = usage_number(value, &["output_tokens", "completion_tokens"]);
    let cached_tokens = value
        .get("input_tokens_details")
        .or_else(|| value.get("prompt_tokens_details"))
        .and_then(|details| usage_number_option(details, &["cached_tokens"]))
        .unwrap_or_default();
    StoryAgentUsage {
        input_tokens,
        cached_tokens,
        output_tokens,
        requests: 1,
    }
}

pub(super) fn usage_number(value: &Value, keys: &[&str]) -> u64 {
    usage_number_option(value, keys).unwrap_or_default()
}

pub(super) fn usage_number_option(value: &Value, keys: &[&str]) -> Option<u64> {
    keys.iter()
        .find_map(|key| value.get(*key).and_then(Value::as_u64))
}

pub(super) fn safe_provider_error(message: &str) -> String {
    let lower = message.to_ascii_lowercase();
    if lower.contains("401") || lower.contains("403") || lower.contains("unauthorized") {
        "文字模型鉴权失败，请检查模型配置。".into()
    } else if lower.contains("429") || lower.contains("rate") {
        "文字模型请求过于频繁，请稍后恢复运行。".into()
    } else if lower.contains("timeout") || lower.contains("timed out") {
        "文字模型请求超时，检查点已保存，可稍后恢复。".into()
    } else {
        "文字模型请求失败，检查点已保存，可在确认模型服务后恢复。".into()
    }
}

pub(super) fn clipped(value: &str, maximum: usize) -> String {
    value.chars().take(maximum).collect()
}

pub(super) fn current_unix_milliseconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|value| value.as_millis().try_into().ok())
        .unwrap_or_default()
}
