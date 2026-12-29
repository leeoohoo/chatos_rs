// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Chat completions can end with an empty choices array carrying usage.
//! A transport EOF (or [DONE] by itself) never commits a tool batch.
use super::{AiResponse, StreamCallbacks};
use crate::tool_call::{build_function_call_item, build_function_tool_call};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashSet},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Tool {
    id: String,
    name: String,
    arguments: String,
}
#[derive(Default)]
struct State {
    response: AiResponse,
    tools: BTreeMap<u64, Tool>,
    first_output: bool,
}

impl State {
    fn ingest(&mut self, event: Value, callbacks: &StreamCallbacks) -> Result<(), String> {
        if let Some(error) = event.get("error").filter(|v| !v.is_null()) {
            return Err(format!(
                "Chat provider error: {}",
                super::http::log_preview(&error.to_string())
            ));
        }
        if let Some(id) = event["id"].as_str() {
            self.response.response_id = Some(id.to_owned());
        }
        if event["usage"].is_object() {
            self.response.usage = Some(normalize_usage(&event["usage"]));
        }
        let choices = event["choices"]
            .as_array()
            .ok_or("Chat response missing choices")?;
        if choices.is_empty() {
            return Ok(());
        }
        if choices.len() != 1 || choices[0]["index"].as_u64().unwrap_or(0) != 0 {
            return Err("expected a single Chat completion choice".into());
        }
        if self.response.terminal_event_seen {
            return Err("unexpected Chat choice after finish_reason".into());
        }
        let choice = &choices[0];
        let message = choice
            .get("delta")
            .or_else(|| choice.get("message"))
            .unwrap_or(&Value::Null);
        if let Some(text) = message["content"]
            .as_str()
            .or_else(|| message["refusal"].as_str())
            .filter(|s| !s.is_empty())
        {
            self.first_output = true;
            self.response.content.push_str(text);
            if let Some(cb) = &callbacks.on_chunk {
                cb(text.into());
            }
        }
        if let Some(text) = message["reasoning_content"]
            .as_str()
            .filter(|s| !s.is_empty())
        {
            self.first_output = true;
            self.response
                .reasoning
                .get_or_insert_with(String::new)
                .push_str(text);
            if let Some(cb) = &callbacks.on_thinking {
                cb(text.into());
            }
        }
        if let Some(calls) = message["tool_calls"].as_array() {
            for (i, call) in calls.iter().enumerate() {
                if call["type"].as_str().is_some_and(|t| t != "function") {
                    return Err("unsupported Chat tool type".into());
                }
                let index = match call["index"].as_u64() {
                    Some(index) => index,
                    None if choice.get("message").is_some() => i as u64,
                    None => return Err("streamed Chat tool call missing index".into()),
                };
                self.first_output = true;
                let tool = self.tools.entry(index).or_default();
                if let Some(id) = call["id"].as_str().filter(|v| !v.is_empty()) {
                    if !tool.id.is_empty() && tool.id != id {
                        return Err("Chat tool ID changed during stream".into());
                    }
                    tool.id = id.to_owned();
                }
                if let Some(name) = call["function"]["name"].as_str() {
                    tool.name.push_str(name);
                }
                if let Some(piece) = call["function"]["arguments"].as_str() {
                    tool.arguments.push_str(piece);
                }
                callbacks.tool_delta(
                    index,
                    Some(&tool.name),
                    call["function"]["arguments"].as_str(),
                );
            }
        }
        if let Some(reason) = choice["finish_reason"].as_str().filter(|s| !s.is_empty()) {
            let status = match reason {
                "stop" | "tool_calls" => "completed",
                "length" | "content_filter" | "sensitive" => "incomplete",
                other => return Err(format!("Chat completion failed: {other}")),
            };
            self.response.terminal_event_seen = true;
            self.response.terminal_event_type = Some("chat.completion.finish_reason".into());
            self.response.finish_reason = Some(reason.to_owned());
            self.response.response_status = Some(status.into());
            if status == "incomplete" {
                self.response.incomplete_details =
                    Some(json!({"reason": if reason=="length" {"max_output_tokens"}else{reason}}));
            }
        }
        Ok(())
    }

    fn finish(self) -> Result<AiResponse, String> {
        let mut result = self.response;
        if !result.terminal_event_seen {
            return Err("incomplete Chat stream: missing finish_reason".into());
        }
        if result.response_status.as_deref() != Some("completed") {
            return Ok(result);
        }
        if (result.finish_reason.as_deref() == Some("tool_calls")) == self.tools.is_empty() {
            return Err("Chat finish_reason and tool calls disagree".into());
        }
        if let Some(text) = &result.reasoning {
            result.response_output_items.push(json!({"type":"reasoning","summary":[],"content":[{"type":"reasoning_text","text":text}]}));
        }
        if !result.content.is_empty() {
            result.response_output_items.push(json!({"type":"message","role":"assistant","content":[{"type":"output_text","text":result.content}]}));
        }
        let mut ids = HashSet::new();
        let mut calls = Vec::new();
        for (index, tool) in self.tools {
            if index != calls.len() as u64
                || tool.id.trim().is_empty()
                || tool.name.trim().is_empty()
                || !ids.insert(tool.id.clone())
                || !serde_json::from_str::<Value>(&tool.arguments).is_ok_and(|a| a.is_object())
            {
                return Err("invalid or incomplete Chat tool call".into());
            }
            result.response_output_items.push(build_function_call_item(
                &tool.id,
                &tool.name,
                &tool.arguments,
            ));
            calls.push(build_function_tool_call(
                &tool.id,
                &tool.name,
                &tool.arguments,
            ));
        }
        if !calls.is_empty() {
            result.tool_calls = Some(Value::Array(calls));
        }
        Ok(result)
    }
}

fn normalize_usage(usage: &Value) -> Value {
    let mut out = usage.clone();
    for (src, dst) in [
        ("prompt_tokens", "input_tokens"),
        ("completion_tokens", "output_tokens"),
        ("prompt_tokens_details", "input_tokens_details"),
        ("completion_tokens_details", "output_tokens_details"),
    ] {
        if let Some(value) = usage.get(src) {
            out[dst] = value.clone();
        }
    }
    if let Some(cached) = usage["prompt_cache_hit_tokens"].as_u64() {
        if !out["input_tokens_details"].is_object() {
            out["input_tokens_details"] = json!({});
        }
        out["input_tokens_details"]["cached_tokens"] = json!(cached);
    }
    out
}

pub(super) async fn parse(
    response: reqwest::Response,
    callbacks: StreamCallbacks,
    token: Option<CancellationToken>,
    timeout: Option<Duration>,
    phase: &(impl Fn(&'static str, Option<Value>) + Sync),
) -> Result<AiResponse, String> {
    let mut state = State::default();
    state.response.provider_http_status = Some(response.status().as_u16());
    state.response.provider_request_id = response
        .headers()
        .get("x-request-id")
        .or_else(|| response.headers().get("openai-request-id"))
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned);
    let mut error = None;
    let mut first = true;
    let stats = crate::stream::consume_sse_stream_with_end_reason(
        callbacks.body_stream(response),
        token,
        timeout,
        |event| {
            if error.is_some() {
                return;
            }
            if first {
                phase("first_response_event", None);
                first = false;
            }
            let had_output = state.first_output;
            let terminal = state.response.terminal_event_seen;
            error = state.ingest(event, &callbacks).err();
            if !had_output && state.first_output {
                phase("first_model_output", None);
            }
            if !terminal && state.response.terminal_event_seen {
                phase("response_terminal", None);
            }
        },
    )
    .await
    .map_err(|(err, _)| {
        let message = err.into_message(super::http::format_reqwest_error);
        if state.first_output && message != "aborted" {
            format!("Chat output interrupted after streaming began: {message}")
        } else {
            message
        }
    })?;
    phase(
        "response_body_ended",
        Some(
            json!({"parsed_event_count":stats.parsed_event_count,"malformed_event_count":stats.malformed_event_count}),
        ),
    );
    if let Some(error) = error {
        return Err(error);
    }
    if stats.malformed_event_count != 0 {
        return Err("malformed Chat stream".into());
    }
    state.response.parsed_stream_event_count = stats.parsed_event_count;
    state.finish()
}
