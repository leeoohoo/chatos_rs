// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tracing::{info, warn};

use crate::request_payload::build_responses_request_payload;
use http::{
    log_preview, read_error_response_text_limited, retry_after_delay_ms, send_json_request,
    serialize_request_payload, validate_request_payload_size,
};
use streaming::parse_stream_response;

const DEFAULT_CONNECT_TIMEOUT_SECS: u64 = 15;
// This is an inactivity timeout: reqwest resets it whenever another response
// chunk arrives. Long-running streamed generations remain valid, while a
// provider that returns no headers or no further bytes is released promptly.
const DEFAULT_READ_TIMEOUT_SECS: u64 = 180;
const MAX_CONFIGURED_TIMEOUT_SECS: u64 = 7_200;
const AI_CONNECT_TIMEOUT_SECS_ENV: &str = "CHATOS_AI_CONNECT_TIMEOUT_SECS";
const AI_READ_TIMEOUT_SECS_ENV: &str = "CHATOS_AI_READ_TIMEOUT_SECS";

use chatos_service_runtime::model_transport::{Compaction, ModelTransport, WireProtocol};
pub(crate) mod automatic;
use automatic::{RequestFailure, Route};
mod chat;
mod chat_stream;
mod http;
mod providers;
pub(crate) use providers::glm_base;
mod streaming;
#[cfg(test)]
mod tests;
mod types;

pub use types::{AiRequestOptions, AiResponse, StreamCallbacks};

#[cfg(test)]
use streaming::emit_finalized_stream_callbacks;

#[derive(Clone)]
pub struct AiRequestHandler {
    client: reqwest::Client,
    read_timeout: Option<Duration>,
}

impl AiRequestHandler {
    pub fn new() -> Self {
        let read_timeout = configured_timeout(AI_READ_TIMEOUT_SECS_ENV, DEFAULT_READ_TIMEOUT_SECS);
        Self::new_with_read_timeout(read_timeout)
    }

    pub fn new_with_read_timeout(read_timeout: Duration) -> Self {
        let connect_timeout =
            configured_timeout(AI_CONNECT_TIMEOUT_SECS_ENV, DEFAULT_CONNECT_TIMEOUT_SECS);
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(connect_timeout)
            .read_timeout(read_timeout)
            .build()
            .unwrap_or_else(|err| {
                warn!("failed to build AI http client with timeouts: {err}");
                reqwest::Client::new()
            });
        Self {
            client,
            read_timeout: Some(read_timeout),
        }
    }

    pub fn from_client(client: reqwest::Client) -> Self {
        Self {
            client,
            read_timeout: None,
        }
    }

    pub fn read_timeout_seconds(&self) -> Option<u64> {
        self.read_timeout.map(|value| value.as_secs())
    }

    pub async fn handle_request(
        &self,
        base_url: &str,
        api_key: &str,
        input: Value,
        model: String,
        instructions: Option<String>,
        tools: Option<Vec<Value>>,
        temperature: Option<f64>,
        max_output_tokens: Option<i64>,
        callbacks: StreamCallbacks,
        provider: Option<String>,
        thinking_level: Option<String>,
    ) -> Result<AiResponse, String> {
        self.handle_request_with_options(
            base_url,
            api_key,
            input,
            model,
            instructions,
            tools,
            temperature,
            max_output_tokens,
            provider,
            thinking_level,
            AiRequestOptions {
                callbacks,
                ..Default::default()
            },
        )
        .await
    }

    pub async fn handle_request_with_options(
        &self,
        base_url: &str,
        api_key: &str,
        input: Value,
        model: String,
        instructions: Option<String>,
        tools: Option<Vec<Value>>,
        temperature: Option<f64>,
        max_output_tokens: Option<i64>,
        provider: Option<String>,
        thinking_level: Option<String>,
        options: AiRequestOptions,
    ) -> Result<AiResponse, String> {
        // Standalone prompts (including Memory) have no foreground turn to resume.
        let mut route = Route::new(
            provider.as_deref().unwrap_or_default(),
            base_url,
            &model,
            api_key,
            options.responses_compaction_threshold,
        );
        loop {
            let result = self
                .try_request(
                    base_url,
                    api_key,
                    input.clone(),
                    model.clone(),
                    instructions.clone(),
                    tools.clone(),
                    temperature,
                    max_output_tokens,
                    provider.as_ref().map(|_| route.provider.clone()),
                    thinking_level.clone(),
                    options.clone(),
                )
                .await;
            match result {
                Ok(response) => {
                    route.remember(&response, options.responses_compaction_threshold);
                    return Ok(response);
                }
                Err(error)
                    if route.advance(&error, options.responses_compaction_threshold.is_some()) =>
                {
                    continue
                }
                Err(error) => return Err(error.message()),
            }
        }
    }

    pub(crate) async fn try_request(
        &self,
        base_url: &str,
        api_key: &str,
        input: Value,
        model: String,
        instructions: Option<String>,
        tools: Option<Vec<Value>>,
        temperature: Option<f64>,
        max_output_tokens: Option<i64>,
        provider: Option<String>,
        thinking_level: Option<String>,
        mut options: AiRequestOptions,
    ) -> Result<AiResponse, RequestFailure> {
        let provider = effective_provider_for_request(base_url, provider);
        options.previous_response_id = None;
        if options.json_object && options.output_format.is_some() {
            return Err("select JSON object or JSON schema, not both"
                .to_owned()
                .into());
        }
        let transport = ModelTransport::resolve(provider.as_deref().unwrap_or_default());
        let effort = thinking_level.clone();
        let mut payload = build_request_payload(
            input,
            model,
            instructions,
            tools,
            temperature,
            max_output_tokens,
            provider,
            thinking_level,
            &options,
        );
        if options.json_object {
            payload["text"] = json!({"format":{"type":"json_object"}});
        }
        let (url, payload) = providers::prepare(base_url, payload, transport, effort.as_deref())?;
        self.send_payload(url, api_key, payload, options, transport)
            .await
    }

    async fn send_payload(
        &self,
        url: String,
        api_key: &str,
        payload: Value,
        options: AiRequestOptions,
        transport: ModelTransport,
    ) -> Result<AiResponse, RequestFailure> {
        let preparation_started_at = Instant::now();
        let callbacks = options.callbacks.clone();
        let payload_body = serialize_request_payload(&payload)?;
        let payload_bytes = payload_body.len();
        validate_request_payload_size(payload_bytes, options.request_body_limit_bytes)?;
        if let Some(cb) = options.on_before_send_model_request {
            cb(payload.clone());
        }
        let endpoint = transport.endpoint();
        info!(
            transport = endpoint,
            url = url.as_str(),
            payload_bytes,
            stream = options.stream,
            "dispatching ai provider request"
        );
        let request_started_at = Instant::now();
        let transport_phase = |phase,
                               provider_request_id: Option<&str>,
                               usage: Option<&Value>,
                               diagnostic: Option<Value>| {
            let elapsed_ms = request_started_at.elapsed().as_millis() as u64;
            let preparation_ms = (request_started_at - preparation_started_at).as_millis() as u64;
            info!(
                phase,
                elapsed_ms,
                preparation_ms,
                payload_bytes,
                provider_request_id,
                diagnostic = ?diagnostic,
                "model transport milestone"
            );
            if let Some(observer) = &options.on_transport_phase {
                let mut event = json!({
                    "phase": phase,
                    "elapsed_ms": elapsed_ms,
                    "preparation_ms": preparation_ms,
                    "payload_bytes": payload_bytes,
                    "provider_request_id": provider_request_id,
                });
                if let Some(usage) = usage {
                    let usage = crate::compat::extract_usage_snapshot(usage);
                    event["input_tokens"] = json!(usage.input_tokens);
                    event["cached_tokens"] = json!(usage.cached_tokens);
                    event["output_tokens"] = json!(usage.output_tokens);
                }
                if let Some(diagnostic) = diagnostic {
                    event["diagnostic"] = diagnostic;
                }
                observer(event);
            }
        };
        transport_phase("request_started", None, None, None);
        let response = send_json_request(
            &self.client,
            url.as_str(),
            api_key,
            transport,
            payload_body,
            options.abort_token.clone(),
            options.force_identity_encoding,
        )
        .await;
        let response = match response {
            Ok(response) => response,
            Err(error) => {
                transport_phase("request_failed", None, None, None);
                return Err(error.into());
            }
        };
        let provider_request_id = response
            .headers()
            .get("x-request-id")
            .or_else(|| response.headers().get("openai-request-id"))
            .and_then(|value| value.to_str().ok())
            .filter(|id| id.len() <= 256)
            .map(ToOwned::to_owned);
        let phase = |name, diagnostic| {
            transport_phase(name, provider_request_id.as_deref(), None, diagnostic);
        };
        phase("response_headers", None);
        let response_headers_ms = request_started_at.elapsed().as_millis();
        info!(
            transport = endpoint,
            url = url.as_str(),
            response_headers_ms,
            "ai provider response headers received"
        );
        if !response.status().is_success() {
            let error = provider_response_error(response, url.as_str(), endpoint).await;
            phase("request_failed", None);
            return Err(error);
        }

        let parsed = match transport.protocol {
            WireProtocol::AnthropicMessages | WireProtocol::GeminiGenerateContent => {
                providers::parse(
                    transport.protocol,
                    response,
                    callbacks,
                    options.abort_token,
                    self.read_timeout,
                    &phase,
                )
                .await
            }
            WireProtocol::ChatCompletions => {
                chat_stream::parse(
                    response,
                    callbacks,
                    options.abort_token,
                    self.read_timeout,
                    &phase,
                )
                .await
            }
            WireProtocol::Responses => {
                parse_stream_response(
                    response,
                    callbacks,
                    options.abort_token,
                    self.read_timeout,
                    &phase,
                )
                .await
            }
        };
        transport_phase(
            if parsed.is_ok() {
                "request_finished"
            } else {
                "request_failed"
            },
            provider_request_id.as_deref(),
            parsed
                .as_ref()
                .ok()
                .and_then(|response| response.usage.as_ref()),
            None,
        );
        log_parsed_response(
            &parsed,
            url.as_str(),
            options.stream,
            request_started_at,
            endpoint,
        );
        parsed.map_err(Into::into)
    }
}

impl Default for AiRequestHandler {
    fn default() -> Self {
        Self::new()
    }
}

async fn provider_response_error(
    response: reqwest::Response,
    url: &str,
    endpoint: &str,
) -> RequestFailure {
    let status = response.status();
    let retry_after_ms = retry_after_delay_ms(response.headers());
    let provider_request_id = response
        .headers()
        .get("x-request-id")
        .or_else(|| response.headers().get("openai-request-id"))
        .and_then(|value| value.to_str().ok())
        .unwrap_or("unavailable")
        .to_string();
    // A proxy may wrap an HTML error page inside JSON or truncate it
    // mid-escape. Keep it out of diagnostics, retry records and task results.
    let html = response
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| {
            v.split(';')
                .next()
                .is_some_and(|mime| mime.trim().eq_ignore_ascii_case("text/html"))
        });
    let mut body = read_error_response_text_limited(response).await;
    let page = html || {
        let text = body
            .to_ascii_lowercase()
            .replace(r"\u003c", "<")
            .replace("&lt;", "<");
        ["<!doctype html", "<html", "<head>", "<body>"]
            .iter()
            .any(|tag| text.contains(tag))
    };
    // Classify explicit denials before replacing the raw response, even
    // when a relay used a normally retryable status for a permanent error.
    use crate::error_policy::{permanent_provider_error, ProviderRejection};
    let evidence = if page {
        // A gateway can still return a structured denial alongside HTML.
        // Do not use arbitrary words inside the page as a rejection signal.
        serde_json::from_str::<Value>(&body)
            .ok()
            .map(|root| {
                let error = root.get("error").unwrap_or(&root);
                ["code", "type"]
                    .iter()
                    .filter_map(|key| error.get(key)?.as_str())
                    .collect::<Vec<_>>()
                    .join(" ")
            })
            .unwrap_or_default()
    } else {
        body.clone()
    };
    let rejection = permanent_provider_error(&format!("status {}: {evidence}", status.as_u16()));
    let masked = page || matches!(status.as_u16(), 520..=524) || rejection.is_some();
    if masked {
        body = match rejection {
            Some(ProviderRejection::Authentication) => "authentication_error",
            Some(ProviderRejection::Quota) => "insufficient_quota",
            None => "provider error page",
        }
        .to_string();
    }
    let body_preview = log_preview(body.as_str());
    warn!(
        transport = endpoint,
        url,
        status = status.as_u16(),
        retry_after_ms,
        provider_request_id = provider_request_id.as_str(),
        response_body = body_preview.as_str(),
        "ai provider request failed"
    );
    let retry_hint = retry_after_ms
        .map(|value| format!(" [retry_after_ms={value}]"))
        .unwrap_or_default();
    RequestFailure::Rejected {
        status: status.as_u16(),
        message: if masked {
            format!("status {}{retry_hint}: {body}", status.as_u16())
        } else {
            format!(
                "status {status}{retry_hint} [provider_request_id={provider_request_id}]: {body}"
            )
        },
        body,
    }
}

fn log_parsed_response(
    parsed: &Result<AiResponse, String>,
    url: &str,
    stream: bool,
    request_started_at: Instant,
    endpoint: &str,
) {
    match parsed {
        Ok(response) => info!(
            transport = endpoint,
            url,
            response_id = response.response_id.as_deref().unwrap_or(""),
            provider_request_id = response.provider_request_id.as_deref().unwrap_or(""),
            finish_reason = response.finish_reason.as_deref().unwrap_or(""),
            response_status = response.response_status.as_deref().unwrap_or(""),
            terminal_event_type = response.terminal_event_type.as_deref().unwrap_or(""),
            terminal_event_seen = response.terminal_event_seen,
            parsed_sse_event_count = response.parsed_stream_event_count,
            malformed_sse_event_count = response.malformed_stream_event_count,
            content_bytes = response.content.len(),
            reasoning_bytes = response.reasoning.as_deref().map(str::len).unwrap_or(0),
            tool_call_count = ai_response_tool_call_count(response),
            has_provider_error = response.provider_error.is_some(),
            has_usage = response.usage.is_some(),
            ai_provider_request_ms = request_started_at.elapsed().as_millis(),
            stream,
            "received ai provider response"
        ),
        Err(error) => warn!(
            transport = endpoint,
            url,
            error = error.as_str(),
            stream,
            "failed to parse ai provider response"
        ),
    }
}

fn build_request_payload(
    input: Value,
    model: String,
    instructions: Option<String>,
    tools: Option<Vec<Value>>,
    temperature: Option<f64>,
    max_output_tokens: Option<i64>,
    provider: Option<String>,
    thinking_level: Option<String>,
    options: &AiRequestOptions,
) -> Value {
    let transport = ModelTransport::resolve(provider.as_deref().unwrap_or_default());
    let mut payload = build_responses_request_payload(
        input,
        model,
        instructions,
        tools,
        temperature,
        max_output_tokens,
        provider,
        thinking_level,
        options,
    );
    if let Some(threshold) = options
        .responses_compaction_threshold
        .filter(|_| transport.compaction == Compaction::Upstream)
    {
        payload["context_management"] = serde_json::json!([{
            "type": "compaction",
            "compact_threshold": threshold,
        }]);
    }
    payload
}

fn configured_timeout(env_key: &str, default_seconds: u64) -> Duration {
    let configured = std::env::var(env_key).ok();
    let seconds = parse_timeout_seconds(configured.as_deref(), default_seconds);
    if configured
        .as_deref()
        .is_some_and(|value| value.trim().parse::<u64>().ok() != Some(seconds))
    {
        warn!(
            env_key,
            configured_value = configured.as_deref().unwrap_or_default(),
            default_seconds,
            "invalid AI timeout configuration; using default"
        );
    }
    Duration::from_secs(seconds)
}

fn parse_timeout_seconds(value: Option<&str>, default_seconds: u64) -> u64 {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .and_then(|value| value.parse::<u64>().ok())
        .filter(|value| (1..=MAX_CONFIGURED_TIMEOUT_SECS).contains(value))
        .unwrap_or(default_seconds)
}

fn effective_provider_for_request(base_url: &str, provider: Option<String>) -> Option<String> {
    let _ = base_url;
    provider
}

fn ai_response_tool_call_count(response: &AiResponse) -> usize {
    response
        .tool_calls
        .as_ref()
        .and_then(Value::as_array)
        .map(Vec::len)
        .unwrap_or_default()
}

/// For application tools whose arguments are always checked by the caller.
/// A provider may lack strict generation, but the local contract still applies.
pub fn locally_validated_tool(provider: &str, mut tool: Value) -> Value {
    if !ModelTransport::resolve(provider).supports_strict_tools() {
        if let Some(fields) = tool.as_object_mut() {
            fields.remove("strict");
        }
    }
    tool
}
