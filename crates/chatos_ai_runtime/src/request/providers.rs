// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Vendor policy is separate from wire codecs and the Agent's Responses history.
mod anthropic;
mod deepseek;
mod gemini;
mod glm;
mod kimi;
mod native;
mod openai;
pub(super) use anthropic::supports_compaction as claude_compaction;
pub(crate) use glm::base as glm_base;
pub(super) use kimi::requires_chat as kimi_requires_chat;

use super::{AiResponse, ModelTransport, StreamCallbacks, WireProtocol};
use serde_json::{json, Value};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

#[derive(Default, Clone, Copy)]
pub(super) struct ChatFeatures {
    pub temperature: bool,
    pub stream_usage: bool,
    pub strict_tools: bool,
    pub schema: bool,
    pub reasoning_content: bool,
}

pub(super) fn chat_payload(
    source: &Value,
    vendor: &str,
    level: Option<&str>,
) -> Result<Value, String> {
    let level = level.map(|s| s.trim().to_ascii_lowercase());
    let explicit = level.as_deref().filter(|s| !s.is_empty() && *s != "auto");
    match vendor {
        "deepseek" => deepseek::chat(source, explicit),
        "kimi" => kimi::chat(source, explicit),
        "glm" => glm::chat(source, explicit),
        _ => openai::chat(source),
    }
}
fn effort(level: &str) -> &'static str {
    match level {
        "max" | "xhigh" => "max",
        "low" | "minimal" => "low",
        _ => "high",
    }
}
fn enabled(level: &str) -> bool {
    !matches!(level, "none" | "disabled" | "off")
}

pub(super) fn prepare(
    base: &str,
    mut source: Value,
    transport: ModelTransport,
    level: Option<&str>,
) -> Result<(String, Value), String> {
    use WireProtocol::*;
    let base = base.trim_end_matches('/');
    let base = if transport.vendor == "glm" {
        glm::base(base, transport.protocol == Responses)
    } else {
        base
    };
    if source["input"].as_array().is_some_and(|items| {
        items.iter().any(|item| {
            item.get("chatos_native").is_some()
                && item["chatos_native"]["vendor"] != transport.vendor
        })
    }) {
        return Err("cannot transfer native continuation state to another provider".into());
    }
    let path = transport.endpoint();
    let url = if base.ends_with(&format!("/{path}")) {
        base.to_string()
    } else {
        format!("{base}/{path}")
    };
    let body = match transport.protocol {
        ChatCompletions => chat_payload(&source, transport.vendor, level)?,
        Responses => {
            openai::responses(&mut source, transport)?;
            match transport.vendor {
                "deepseek" => deepseek::responses(&mut source)?,
                "kimi" => kimi::responses(&mut source),
                "glm" => glm::responses(&mut source, level),
                _ => {}
            }
            source
        }
        AnthropicMessages => anthropic::encode(&source, level)?,
        GeminiGenerateContent => return gemini::encode(base, &source, level),
    };
    Ok((url, body))
}

pub(super) async fn parse(
    protocol: WireProtocol,
    response: reqwest::Response,
    callbacks: StreamCallbacks,
    token: Option<CancellationToken>,
    timeout: Option<Duration>,
    phase: &(impl Fn(&'static str, Option<Value>) + Sync),
) -> Result<AiResponse, String> {
    let mut state = native::Output::default();
    state.response.provider_http_status = Some(response.status().as_u16());
    state.response.provider_request_id = ["request-id", "x-request-id", "x-goog-request-id"]
        .into_iter()
        .find_map(|k| response.headers().get(k)?.to_str().ok().map(str::to_owned));
    let mut claude = anthropic::Decoder::default();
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
                first = false;
                phase("first_response_event", None);
            }
            let had_output = state.has_output;
            let terminal = state.response.terminal_event_seen;
            let result = if event.get("error").is_some_and(|v| !v.is_null()) {
                let code = event["error"]["type"]
                    .as_str()
                    .or_else(|| event["error"]["status"].as_str())
                    .unwrap_or("provider_error");
                Err(format!(
                    "native provider error: {}",
                    super::http::log_preview(code)
                ))
            } else if protocol == WireProtocol::AnthropicMessages {
                claude.ingest(event, &mut state, &callbacks)
            } else {
                gemini::ingest(event, &mut state, &callbacks)
            };
            error = result.err();
            if !had_output && state.has_output {
                phase("first_model_output", None);
            }
            if !terminal && state.response.terminal_event_seen {
                phase("response_terminal", None);
            }
        },
    )
    .await
    .map_err(|(err, _)| {
        let msg = err.into_message(super::http::format_reqwest_error);
        if state.has_output && msg != "aborted" {
            format!("Native output interrupted after streaming began: {msg}")
        } else {
            msg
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
        return Err("malformed native stream".into());
    }
    state.response.parsed_stream_event_count = stats.parsed_event_count;
    state.finish()
}
