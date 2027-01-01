// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::time::Instant;

use serde_json::{json, Value};
use tracing::{info, warn};

use crate::compat::extract_usage_snapshot;
use crate::request::automatic::RequestFailure;
use crate::request::{AiRequestHandler, AiRequestOptions, AiResponse, StreamCallbacks};
use crate::traits::ModelRequest;

use super::options::AiRuntimeOptions;

const PROVIDER_ERROR_DETAIL_MAX_CHARS: usize = 2_000;

pub(super) async fn dispatch_model_request(
    request_handler: &AiRequestHandler,
    request: &ModelRequest,
    options: &AiRuntimeOptions,
    iteration: usize,
    iteration_reason: &str,
    input_item_count: usize,
    input_bytes: usize,
    tool_count: usize,
    request_attempt: usize,
    stream_output: bool,
    provider_stream: bool,
    force_identity_encoding: bool,
) -> Result<AiResponse, RequestFailure> {
    log_model_request_dispatch(
        request_handler,
        request,
        options,
        iteration,
        iteration_reason,
        input_item_count,
        input_bytes,
        tool_count,
        request_attempt,
        provider_stream,
        force_identity_encoding,
    );
    emit_before_model_request_callbacks(
        request_handler,
        request,
        options,
        iteration,
        iteration_reason,
        input_item_count,
        tool_count,
        request_attempt,
        provider_stream,
    );

    let started_at = Instant::now();
    let raw_result = request_handler
        .try_request(
            request.base_url.as_str(),
            request.api_key.as_str(),
            request.input.clone(),
            request.model.clone(),
            request.instructions.clone(),
            Some(request.tools.clone()),
            request.temperature,
            chatos_service_runtime::model_transport::ModelTransport::resolve(&request.provider)
                .output_limit(request.max_output_tokens, request.output_reserve_tokens),
            Some(request.provider.clone()),
            request.thinking_level.clone(),
            build_ai_request_options(
                request,
                options,
                stream_output,
                provider_stream,
                force_identity_encoding,
            ),
        )
        .await;
    let model_request_ms = started_at.elapsed().as_millis();
    if let Some(callback) = &options.callbacks.on_model_response {
        callback(build_model_response_event_payload(
            &raw_result,
            request,
            iteration,
            iteration_reason,
            request_attempt,
            model_request_ms,
        ));
    }
    let result = raw_result.and_then(|response| {
        if let Some(error) = failed_ai_response_error(&response) {
            Err(error.into())
        } else {
            Ok(response)
        }
    });
    log_model_request_result(
        &result,
        request,
        options,
        iteration,
        iteration_reason,
        request_attempt,
        provider_stream,
        model_request_ms,
    );
    result
}

fn log_model_request_dispatch(
    request_handler: &AiRequestHandler,
    request: &ModelRequest,
    options: &AiRuntimeOptions,
    iteration: usize,
    iteration_reason: &str,
    input_item_count: usize,
    input_bytes: usize,
    tool_count: usize,
    request_attempt: usize,
    provider_stream: bool,
    force_identity_encoding: bool,
) {
    info!(
        conversation_id = options.conversation_id.as_deref().unwrap_or(""),
        conversation_turn_id = options.conversation_turn_id.as_deref().unwrap_or(""),
        iteration,
        reason = iteration_reason,
        model = request.model.as_str(),
        provider = request.provider.as_str(),
        supports_responses = request.supports_responses,
        input_item_count,
        input_bytes,
        tool_count,
        request_attempt,
        provider_stream,
        read_timeout_seconds = request_handler.read_timeout_seconds(),
        connection_mode = if force_identity_encoding {
            "isolated_retry"
        } else {
            "pooled"
        },
        "ai runtime dispatching model request"
    );
}

fn emit_before_model_request_callbacks(
    request_handler: &AiRequestHandler,
    request: &ModelRequest,
    options: &AiRuntimeOptions,
    iteration: usize,
    iteration_reason: &str,
    input_item_count: usize,
    tool_count: usize,
    request_attempt: usize,
    provider_stream: bool,
) {
    if let Some(callback) = &options.callbacks.on_turn_phase {
        callback(build_model_request_phase_payload(
            request,
            iteration,
            iteration_reason,
            input_item_count,
            tool_count,
            request_attempt,
            provider_stream,
            request_handler.read_timeout_seconds(),
        ));
    }
    if let Some(callback) = &options.callbacks.on_before_model_input {
        callback(request.input.clone());
    }
}

fn build_ai_request_options(
    request: &ModelRequest,
    options: &AiRuntimeOptions,
    stream_output: bool,
    provider_stream: bool,
    force_identity_encoding: bool,
) -> AiRequestOptions {
    let prompt_cache_key = request.prompt_cache_key.clone().or_else(|| {
        if request.provider_managed_limits {
            return None;
        }
        options
            .conversation_id
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(|value| format!("chatos:{value}"))
    });
    AiRequestOptions {
        callbacks: StreamCallbacks {
            on_activity: options.callbacks.on_model_stream_activity.clone(),
            on_tool_delta: stream_output
                .then(|| options.callbacks.on_model_tool_delta.clone())
                .flatten(),
            on_chunk: stream_output
                .then(|| options.callbacks.on_chunk.clone())
                .flatten(),
            on_thinking: stream_output
                .then(|| options.callbacks.on_thinking.clone())
                .flatten(),
        },
        prompt_cache_key,
        previous_response_id: None,
        request_cwd: request.request_cwd.clone(),
        include_prompt_cache_retention: request.include_prompt_cache_retention,
        request_body_limit_bytes: request.request_body_limit_bytes,
        abort_token: options.abort_token.clone(),
        force_identity_encoding,
        on_before_send_model_request: options.callbacks.on_before_send_model_request.clone(),
        on_transport_phase: options.callbacks.on_model_transport_phase.clone(),
        stream: provider_stream,
        output_format: request.output_format.clone(),
        json_object: false,
        responses_compaction_threshold: request
            .supports_responses
            .then_some(request.responses_compaction_threshold)
            .flatten(),
    }
}

fn log_model_request_result(
    result: &Result<AiResponse, RequestFailure>,
    request: &ModelRequest,
    options: &AiRuntimeOptions,
    iteration: usize,
    iteration_reason: &str,
    request_attempt: usize,
    provider_stream: bool,
    model_request_ms: u128,
) {
    match result {
        Ok(response) => {
            let usage = response.usage.as_ref().map(extract_usage_snapshot);
            info!(
                conversation_id = options.conversation_id.as_deref().unwrap_or(""),
                conversation_turn_id = options.conversation_turn_id.as_deref().unwrap_or(""),
                iteration,
                reason = iteration_reason,
                model = request.model.as_str(),
                provider = request.provider.as_str(),
                request_attempt,
                provider_stream,
                model_request_ms,
                response_id = response.response_id.as_deref().unwrap_or(""),
                provider_request_id = response.provider_request_id.as_deref().unwrap_or(""),
                response_status = response.response_status.as_deref().unwrap_or(""),
                terminal_event_type = response.terminal_event_type.as_deref().unwrap_or(""),
                terminal_event_seen = response.terminal_event_seen,
                tool_call_count = response
                    .tool_calls
                    .as_ref()
                    .and_then(|value| value.as_array())
                    .map(Vec::len)
                    .unwrap_or_default(),
                input_tokens = usage.map(|usage| usage.input_tokens).unwrap_or(-1),
                cached_tokens = usage.map(|usage| usage.cached_tokens).unwrap_or(0),
                output_tokens = usage.map(|usage| usage.output_tokens).unwrap_or(-1),
                "ai runtime model request completed"
            );
        }
        Err(error) => warn!(
            conversation_id = options.conversation_id.as_deref().unwrap_or(""),
            conversation_turn_id = options.conversation_turn_id.as_deref().unwrap_or(""),
            iteration,
            reason = iteration_reason,
            model = request.model.as_str(),
            provider = request.provider.as_str(),
            request_attempt,
            provider_stream,
            model_request_ms,
            error = error.as_str(),
            "ai runtime model request failed"
        ),
    }
}

fn build_model_response_event_payload(
    result: &Result<AiResponse, RequestFailure>,
    request: &ModelRequest,
    iteration: usize,
    reason: &str,
    request_attempt: usize,
    elapsed_ms: u128,
) -> Value {
    match result {
        Ok(response) => {
            let usage = response.usage.as_ref().map(extract_usage_snapshot);
            let mut output_item_types = serde_json::Map::new();
            for item in &response.response_output_items {
                let item_type = item
                    .get("type")
                    .and_then(Value::as_str)
                    .unwrap_or("unknown");
                let count = output_item_types
                    .get(item_type)
                    .and_then(Value::as_u64)
                    .unwrap_or_default()
                    .saturating_add(1);
                output_item_types.insert(item_type.to_string(), json!(count));
            }
            json!({
                "model": request.model,
                "iteration": iteration,
                "reason": reason,
                "request_attempt": request_attempt,
                "elapsed_ms": u64::try_from(elapsed_ms).unwrap_or(u64::MAX),
                "http_status": response.provider_http_status,
                "response_id": response.response_id,
                "provider_request_id": response.provider_request_id,
                "terminal_event_type": response.terminal_event_type,
                "terminal_event_seen": response.terminal_event_seen,
                "response_status": response.response_status,
                "incomplete_reason": response.incomplete_details
                    .as_ref()
                    .and_then(|value| value.get("reason"))
                    .cloned(),
                "parsed_sse_event_count": response.parsed_stream_event_count,
                "malformed_sse_event_count": response.malformed_stream_event_count,
                "output_item_count": response.response_output_items.len(),
                "output_item_types": output_item_types,
                "content_chars": response.content.chars().count(),
                "reasoning_chars": response.reasoning.as_deref().map(|value| value.chars().count()).unwrap_or_default(),
                "tool_call_count": response.tool_calls.as_ref().and_then(Value::as_array).map(Vec::len).unwrap_or_default(),
                "input_tokens": usage.map(|value| value.input_tokens),
                "cached_tokens": usage.map(|value| value.cached_tokens),
                "output_tokens": usage.map(|value| value.output_tokens),
                "reasoning_tokens": response.usage.as_ref()
                    .and_then(|value| value.pointer("/output_tokens_details/reasoning_tokens"))
                    .cloned(),
                "raw_response_persisted": false,
            })
        }
        Err(error) => json!({
            "model": request.model,
            "iteration": iteration,
            "reason": reason,
            "request_attempt": request_attempt,
            "elapsed_ms": u64::try_from(elapsed_ms).unwrap_or(u64::MAX),
            "response_status": "transport_or_parse_error",
            "error_kind": model_response_error_kind(error.as_str()),
            "raw_response_persisted": false,
        }),
    }
}

fn model_response_error_kind(error: &str) -> &'static str {
    use crate::error_policy::{permanent_provider_error, ProviderRejection};
    match permanent_provider_error(error) {
        Some(ProviderRejection::Authentication) => return "authentication",
        Some(ProviderRejection::Quota) => return "quota",
        None => {}
    }
    let normalized = error.to_ascii_lowercase();
    if normalized.contains("incomplete responses sse stream") {
        "incomplete_sse_stream"
    } else if normalized.contains("timeout") || normalized.contains("timed out") {
        "timeout"
    } else if normalized.contains("status 429") || normalized.contains("rate limit") {
        "rate_limit"
    } else if normalized.contains("parse") || normalized.contains("malformed") {
        "parse"
    } else if normalized.contains("connect") || normalized.contains("transport") {
        "transport"
    } else {
        "provider_error"
    }
}

fn build_model_request_phase_payload(
    request: &ModelRequest,
    iteration: usize,
    iteration_reason: &str,
    input_item_count: usize,
    tool_count: usize,
    request_attempt: usize,
    provider_stream: bool,
    read_timeout_seconds: Option<u64>,
) -> Value {
    json!({
        "phase": "model_request",
        "reason": iteration_reason,
        "iteration": iteration,
        "request_attempt": request_attempt,
        "stream": provider_stream,
        "model": request.model,
        "input_item_count": input_item_count,
        "tool_count": tool_count,
        "read_timeout_seconds": read_timeout_seconds,
    })
}

fn failed_ai_response_error(response: &AiResponse) -> Option<String> {
    let finish_reason = response
        .finish_reason
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty());
    let response_failed = finish_reason.is_some_and(|value| {
        value.eq_ignore_ascii_case("failed") || value.eq_ignore_ascii_case("incomplete")
    }) || response.response_status.as_deref().is_some_and(|value| {
        value.eq_ignore_ascii_case("failed") || value.eq_ignore_ascii_case("incomplete")
    });
    if !response_failed && response.provider_error.is_none() {
        return None;
    }

    let mut parts = vec![format!(
        "finish_reason={}",
        finish_reason.unwrap_or("unknown")
    )];
    if let Some(response_id) = response
        .response_id
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        parts.push(format!("response_id={response_id}"));
    }
    if let Some(request_id) = response.provider_request_id.as_deref() {
        parts.push(format!("provider_request_id={request_id}"));
    }
    if let Some(incomplete_reason) = response
        .incomplete_details
        .as_ref()
        .and_then(|value| value.get("reason"))
        .and_then(Value::as_str)
    {
        parts.push(format!("incomplete_reason={incomplete_reason}"));
    }
    parts.push(format!(
        "provider_error={}",
        response
            .provider_error
            .as_ref()
            .map(provider_error_detail)
            .unwrap_or_else(|| "unavailable".to_string())
    ));
    Some(format!("ai response failed: {}", parts.join("; ")))
}

fn provider_error_detail(value: &Value) -> String {
    let detail = value
        .as_object()
        .map(|object| {
            ["code", "type", "message"]
                .into_iter()
                .filter_map(|key| {
                    object
                        .get(key)
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|value| !value.is_empty())
                        .map(|value| format!("{key}={value}"))
                })
                .collect::<Vec<_>>()
                .join("; ")
        })
        .filter(|detail| !detail.is_empty())
        .or_else(|| value.as_str().map(str::trim).map(ToOwned::to_owned))
        .filter(|detail| !detail.is_empty())
        .unwrap_or_else(|| value.to_string());
    truncate_chars(detail.as_str(), PROVIDER_ERROR_DETAIL_MAX_CHARS)
}

fn truncate_chars(value: &str, max_chars: usize) -> String {
    let mut output = value.chars().take(max_chars).collect::<String>();
    if value.chars().count() > max_chars {
        output.push_str("...<truncated>");
    }
    output
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn failed_response_preserves_provider_error_details() {
        let response = AiResponse {
            content: String::new(),
            reasoning: None,
            tool_calls: None,
            finish_reason: Some("failed".to_string()),
            provider_error: Some(json!({
                "code": "server_is_overloaded",
                "type": "server_error",
                "message": "Our servers are currently overloaded."
            })),
            usage: None,
            response_id: Some("resp_1".to_string()),
            response_output_items: Vec::new(),
            ..AiResponse::default()
        };

        let error = failed_ai_response_error(&response).expect("failed response error");

        assert!(error.contains("finish_reason=failed"));
        assert!(error.contains("response_id=resp_1"));
        assert!(error.contains("code=server_is_overloaded"));
        assert!(error.contains("message=Our servers are currently overloaded."));
    }

    #[test]
    fn failed_response_without_provider_error_remains_actionable() {
        let response = AiResponse {
            content: String::new(),
            reasoning: None,
            tool_calls: None,
            finish_reason: Some("failed".to_string()),
            provider_error: None,
            usage: None,
            response_id: None,
            response_output_items: Vec::new(),
            ..AiResponse::default()
        };

        assert_eq!(
            failed_ai_response_error(&response).as_deref(),
            Some("ai response failed: finish_reason=failed; provider_error=unavailable")
        );
    }

    #[test]
    fn incomplete_response_is_an_error_and_preserves_the_official_reason() {
        let response = AiResponse {
            finish_reason: Some("incomplete".to_string()),
            response_status: Some("incomplete".to_string()),
            incomplete_details: Some(json!({"reason": "max_output_tokens"})),
            response_id: Some("resp_incomplete".to_string()),
            provider_request_id: Some("req_abc".to_string()),
            terminal_event_type: Some("response.incomplete".to_string()),
            terminal_event_seen: true,
            ..AiResponse::default()
        };

        let error = failed_ai_response_error(&response).expect("incomplete response error");

        assert!(error.contains("finish_reason=incomplete"));
        assert!(error.contains("incomplete_reason=max_output_tokens"));
        assert!(error.contains("provider_request_id=req_abc"));
    }

    #[test]
    fn model_response_event_is_bounded_and_contains_terminal_diagnostics() {
        let response = AiResponse {
            content: "visible".repeat(50_000),
            reasoning: Some("private reasoning".repeat(50_000)),
            response_status: Some("incomplete".to_string()),
            incomplete_details: Some(json!({"reason": "max_output_tokens"})),
            terminal_event_type: Some("response.incomplete".to_string()),
            terminal_event_seen: true,
            provider_request_id: Some("req_abc".to_string()),
            provider_http_status: Some(200),
            parsed_stream_event_count: 84,
            malformed_stream_event_count: 0,
            response_output_items: vec![json!({"type": "reasoning", "summary": "secret"})],
            usage: Some(json!({
                "input_tokens": 210_000,
                "output_tokens": 4_000,
                "output_tokens_details": {"reasoning_tokens": 3_900}
            })),
            ..AiResponse::default()
        };
        let request = ModelRequest::openai_compatible(
            "https://api.openai.com/v1",
            "secret",
            "gpt-5.6-sol",
            "openai",
            Value::Null,
        );

        let payload = build_model_response_event_payload(
            &Ok(response),
            &request,
            84,
            "tool_results",
            1,
            1_234,
        );

        assert_eq!(payload["terminal_event_type"], "response.incomplete");
        assert_eq!(payload["incomplete_reason"], "max_output_tokens");
        assert_eq!(payload["reasoning_tokens"], 3_900);
        assert_eq!(payload["output_item_types"]["reasoning"], 1);
        assert_eq!(payload["raw_response_persisted"], false);
        assert!(payload.to_string().len() < 2_000);
        assert!(!payload.to_string().contains("private reasoning"));
        assert!(!payload.to_string().contains("secret"));
    }

    #[test]
    fn model_request_phase_payload_is_streaming_and_does_not_expose_request_content() {
        let request = ModelRequest::openai_compatible(
            "https://example.com/v1",
            "secret-key",
            "gpt-5.5",
            "openai_compatible",
            json!([{"role": "user", "content": "secret prompt"}]),
        );

        let payload = build_model_request_phase_payload(
            &request,
            2,
            "tool_results",
            123,
            10,
            1,
            true,
            Some(300),
        );

        assert_eq!(payload["phase"], "model_request");
        assert_eq!(payload["model"], "gpt-5.5");
        assert_eq!(payload["iteration"], 2);
        assert_eq!(payload["request_attempt"], 1);
        assert_eq!(payload["stream"], true);
        assert_eq!(payload["read_timeout_seconds"], 300);
        assert!(payload.get("input").is_none());
        assert!(payload.get("instructions").is_none());
        assert!(payload.get("api_key").is_none());
    }
}
