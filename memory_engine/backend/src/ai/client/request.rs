// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::time::Duration;

use chatos_service_runtime::http_body::{
    read_response_preview_text_limited_or_message, ERROR_BODY_PREVIEW_LIMIT_BYTES,
};
use futures_util::StreamExt;
use reqwest::{header::CONTENT_TYPE, Response};
use serde_json::{json, Value};
use tokio::time;

use super::super::parsing::{
    extract_responses_stream_text, extract_stream_error_message, trim_or_truncate_for_log,
};
use super::super::protocol::{build_responses_endpoint, build_responses_input};
use super::{AiClient, GeneratedMemoryPayload};

pub(super) async fn send_text_request(
    client: &AiClient,
    api_key: &str,
    system_prompt: &str,
    user_prompt: &str,
    requested_max_tokens: Option<i64>,
    effective_temperature: f64,
    response_format: Option<&Value>,
) -> Result<GeneratedMemoryPayload, String> {
    request_responses(
        client,
        api_key,
        system_prompt,
        user_prompt,
        requested_max_tokens,
        effective_temperature,
        response_format,
    )
    .await
}

async fn request_responses(
    client: &AiClient,
    api_key: &str,
    system_prompt: &str,
    user_prompt: &str,
    requested_max_tokens: Option<i64>,
    effective_temperature: f64,
    response_format: Option<&Value>,
) -> Result<GeneratedMemoryPayload, String> {
    let endpoint = build_responses_endpoint(client.base_url.as_str());
    let body = build_responses_body(
        client.model.as_str(),
        system_prompt,
        user_prompt,
        Some(requested_max_tokens.unwrap_or(client.budget.output_reserve_tokens)),
        effective_temperature,
        false,
        true,
        false,
        response_format,
    );

    let input_tokens = estimate_request_input_tokens(&body)?;
    if input_tokens > client.budget.input_limit()? {
        return Err(format!("context_length_exceeded: complete Memory request requires {input_tokens} input tokens; model {} published capacity is {}", client.model, client.budget.input_limit()?));
    }
    if body["max_output_tokens"]
        .as_i64()
        .is_some_and(|output| output > client.budget.output_reserve_tokens)
    {
        return Err("requested output exceeds the model's frozen output reserve".into());
    }
    if chatos_service_runtime::model_transport::ModelTransport::preset(&client.budget.provider)
        .is_some()
    {
        return send_direct(client, api_key, &body).await;
    }
    send_stream_request(client, api_key, endpoint.as_str(), &body).await
}

// Memory already splits requests and validates the returned payload against
// its own schema. Never run interactive history compaction for this workload.
async fn send_direct(
    client: &AiClient,
    api_key: &str,
    body: &Value,
) -> Result<GeneratedMemoryPayload, String> {
    use chatos_ai_runtime::{AiRequestHandler, AiRequestOptions};
    let mut instructions = body["instructions"].as_str().unwrap_or("").to_owned();
    let mut options = AiRequestOptions::default();
    if let Some(format) = body.pointer("/text/format") {
        if chatos_service_runtime::model_transport::ModelTransport::resolve(&client.budget.provider)
            .memory_json_object()
        {
            options.json_object = true;
            instructions.push_str("\nReturn a JSON object matching this schema:\n");
            instructions.push_str(&format["schema"].to_string());
        } else {
            options.output_format = Some(
                serde_json::from_value(format.clone())
                    .map_err(|err| format!("invalid Memory JSON schema: {err}"))?,
            );
        }
    }
    let handler = AiRequestHandler::from_client(client.http.clone());
    let response = time::timeout(
        Duration::from_secs(client.timeout_secs),
        handler.handle_request_with_options(
            &client.base_url,
            api_key,
            body["input"].clone(),
            client.model.clone(),
            Some(instructions),
            None,
            body["temperature"].as_f64(),
            body["max_output_tokens"].as_i64(),
            Some(client.budget.provider.clone()),
            None,
            options,
        ),
    )
    .await
    .map_err(|_| format!("ai request timed out after {}s", client.timeout_secs))??;
    if response.response_status.as_deref() != Some("completed")
        || response.provider_error.is_some()
        || response.tool_calls.is_some()
    {
        return Err(format!(
            "Memory model failed to complete: {:?}",
            response.finish_reason
        ));
    }
    Ok(GeneratedMemoryPayload {
        text: response.content,
        usage: response
            .usage
            .as_ref()
            .map(chatos_ai_runtime::extract_usage_snapshot),
    })
}

#[allow(clippy::too_many_arguments)]
fn build_responses_body(
    model: &str,
    system_prompt: &str,
    user_prompt: &str,
    requested_max_tokens: Option<i64>,
    effective_temperature: f64,
    no_system_messages: bool,
    input_as_list: bool,
    disable_thinking: bool,
    response_format: Option<&Value>,
) -> Value {
    let wrapped_user_prompt = if no_system_messages && !system_prompt.trim().is_empty() {
        format!(
            "【系统上下文】\n{}\n\n{}",
            system_prompt.trim(),
            user_prompt
        )
    } else {
        user_prompt.to_string()
    };
    let mut body = json!({
        "model": model,
        "temperature": effective_temperature,
        "stream": true,
        "input": build_responses_input(wrapped_user_prompt.as_str(), input_as_list),
        "store": false,
        "prompt_cache_key": format!("memory-engine-summary:{model}"),
    });
    if let Some(requested_max_tokens) = requested_max_tokens {
        body["max_output_tokens"] = json!(requested_max_tokens);
    }
    if !no_system_messages && !system_prompt.trim().is_empty() {
        body["instructions"] = Value::String(system_prompt.to_string());
    }
    if disable_thinking {
        body["thinking"] = json!({ "type": "disabled" });
    }
    if let Some(response_format) = response_format {
        body["text"] = json!({"format": response_format});
    }
    body
}

fn estimate_request_input_tokens(body: &Value) -> Result<i64, String> {
    let encoded = serde_json::to_string(body).map_err(|e| e.to_string())?;
    Ok(crate::services::ai_pipeline::estimate_tokens_text(&encoded))
}

pub(super) fn payload_request_tokens(
    client: &AiClient,
    system: &str,
    prompt: &str,
    format: &Value,
) -> Result<i64, String> {
    let body = build_responses_body(
        &client.model,
        system,
        prompt,
        Some(client.budget.output_reserve_tokens),
        client.temperature,
        false,
        true,
        false,
        Some(format),
    );
    estimate_request_input_tokens(&body)
}

async fn send_stream_request(
    client: &AiClient,
    api_key: &str,
    endpoint: &str,
    body: &Value,
) -> Result<GeneratedMemoryPayload, String> {
    let response = time::timeout(
        Duration::from_secs(client.timeout_secs),
        client
            .http
            .post(endpoint)
            .bearer_auth(api_key)
            .header("Content-Type", "application/json")
            .header("Accept", "text/event-stream")
            .json(body)
            .send(),
    )
    .await
    .map_err(|_| {
        format!(
            "ai request timed out after {}s while waiting for response headers",
            client.timeout_secs
        )
    })?
    .map_err(|err| format!("ai request failed: {err}"))?;

    if !response.status().is_success() {
        let status = response.status();
        let response_body =
            read_response_preview_text_limited_or_message(response, ERROR_BODY_PREVIEW_LIMIT_BYTES)
                .await;
        return Err(format!(
            "ai request status={} endpoint={} body={}",
            status, endpoint, response_body
        ));
    }

    if !is_sse_response(&response) {
        let content_type = response
            .headers()
            .get(CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .unwrap_or("unknown");
        return Err(format!(
            "ai stream expected content-type text/event-stream but got {}",
            content_type
        ));
    }

    read_streamed_text_response(client, response).await
}

async fn read_streamed_text_response(
    client: &AiClient,
    response: Response,
) -> Result<GeneratedMemoryPayload, String> {
    let mut stream = response.bytes_stream();
    let mut output = GeneratedMemoryPayload {
        text: String::new(),
        usage: None,
    };
    let mut saw_stream_text = false;
    let mut buffer = Vec::new();

    while let Some(next_chunk) =
        time::timeout(Duration::from_secs(client.timeout_secs), stream.next())
            .await
            .map_err(|_| {
                format!(
                    "ai request timed out after {}s while waiting for stream data",
                    client.timeout_secs
                )
            })?
    {
        let bytes = next_chunk.map_err(|err| format!("ai stream read failed: {err}"))?;
        buffer.extend_from_slice(&bytes);

        while let Some((index, delimiter_len)) = find_sse_event_delimiter(buffer.as_slice()) {
            let raw_event = decode_sse_event_bytes(buffer[..index].to_vec())?;
            buffer.drain(..index + delimiter_len);
            if process_sse_event(raw_event.as_str(), &mut output, &mut saw_stream_text)? {
                return finalize_stream_output(output);
            }
        }
    }

    if !bytes_trimmed_empty(buffer.as_slice()) {
        let raw_event = decode_sse_event_bytes(buffer)?;
        if process_sse_event(raw_event.as_str(), &mut output, &mut saw_stream_text)? {
            return finalize_stream_output(output);
        }
    }

    finalize_stream_output(output)
}

fn decode_sse_event_bytes(bytes: Vec<u8>) -> Result<String, String> {
    let mut event = String::from_utf8(bytes)
        .map_err(|err| format!("ai stream event utf-8 decode failed: {err}"))?;
    normalize_sse_newlines(&mut event);
    Ok(event)
}

fn find_sse_event_delimiter(buffer: &[u8]) -> Option<(usize, usize)> {
    let mut index = 0;
    while index < buffer.len() {
        if index + 1 < buffer.len() {
            if buffer[index] == b'\n' && buffer[index + 1] == b'\n' {
                return Some((index, 2));
            }
            if buffer[index] == b'\r' && buffer[index + 1] == b'\r' {
                return Some((index, 2));
            }
        }
        if index + 3 < buffer.len() && &buffer[index..index + 4] == b"\r\n\r\n" {
            return Some((index, 4));
        }
        index += 1;
    }
    None
}

fn bytes_trimmed_empty(buffer: &[u8]) -> bool {
    buffer.iter().all(|byte| byte.is_ascii_whitespace())
}

#[cfg(test)]
mod tests;

fn process_sse_event(
    raw_event: &str,
    output: &mut GeneratedMemoryPayload,
    saw_stream_text: &mut bool,
) -> Result<bool, String> {
    let mut payload_lines = Vec::new();
    for line in raw_event.lines() {
        if let Some(rest) = line.strip_prefix("data:") {
            payload_lines.push(rest.trim_start());
        }
    }

    if payload_lines.is_empty() {
        return Ok(false);
    }

    let payload = payload_lines.join("\n");
    if payload.trim() == "[DONE]" {
        return Ok(true);
    }

    let value: Value = serde_json::from_str(payload.as_str()).map_err(|err| {
        format!(
            "ai stream event decode failed: {} payload={}",
            err,
            trim_or_truncate_for_log(payload.as_str(), 800)
        )
    })?;

    if let Some(message) = extract_stream_error_message(&value) {
        return Err(format!("ai stream error: {}", message));
    }

    let text = extract_responses_stream_text(&value, *saw_stream_text);
    if let Some(text) = text {
        *saw_stream_text = true;
        output.text.push_str(text.as_str());
    }

    if let Some(usage) = value.pointer("/response/usage") {
        let usage = chatos_ai_runtime::extract_usage_snapshot(usage);
        if usage.input_tokens >= 0
            && usage.output_tokens >= 0
            && (0..=usage.input_tokens).contains(&usage.cached_tokens)
        {
            output.usage = Some(usage);
        }
    }

    Ok(is_terminal_stream_event(&value))
}

fn finalize_stream_output(
    output: GeneratedMemoryPayload,
) -> Result<GeneratedMemoryPayload, String> {
    if output.text.trim().is_empty() {
        Err("ai empty content".to_string())
    } else {
        Ok(output)
    }
}

fn is_sse_response(response: &Response) -> bool {
    response
        .headers()
        .get(CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .map(|value| value.to_ascii_lowercase().contains("text/event-stream"))
        .unwrap_or(false)
}

fn normalize_sse_newlines(buffer: &mut String) {
    if buffer.contains('\r') {
        *buffer = buffer.replace("\r\n", "\n").replace('\r', "\n");
    }
}

fn is_terminal_stream_event(value: &Value) -> bool {
    matches!(
        value.get("type").and_then(Value::as_str),
        Some("response.completed") | Some("response.failed")
    )
}
