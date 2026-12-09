// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::time::Duration;

use futures::{Stream, StreamExt};
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use tracing::warn;

use super::{AiResponse, StreamCallbacks};
use crate::stream::consume_sse_stream_with_progress_timeout;
use crate::stream_parse::{
    apply_responses_stream_event, finalize_responses_stream_state, FinalizedStreamState,
    StreamState,
};

const EMPTY_STREAM_RESPONSE_PARSE_ERROR: &str =
    "stream response parse failed: no valid SSE events parsed from provider";

pub(super) async fn parse_stream_response(
    response: reqwest::Response,
    callbacks: StreamCallbacks,
    abort_token: Option<CancellationToken>,
    progress_timeout: Option<Duration>,
    phase: &(impl Fn(&'static str) + Sync),
) -> Result<AiResponse, String> {
    let provider_http_status = response.status().as_u16();
    let provider_request_id = response
        .headers()
        .get("x-request-id")
        .or_else(|| response.headers().get("openai-request-id"))
        .and_then(|value| value.to_str().ok())
        .map(ToOwned::to_owned);
    let response_stream = response
        .bytes_stream()
        .map(|chunk| chunk.map_err(super::http::format_reqwest_error));
    let diagnostic_request_id = provider_request_id.clone();
    parse_stream_chunks(
        response_stream,
        callbacks,
        abort_token,
        progress_timeout,
        provider_http_status,
        provider_request_id,
        phase,
    )
    .await
    .map_err(|error| {
        let request_id = diagnostic_request_id.as_deref().unwrap_or("unavailable");
        format!("{error} [http_status={provider_http_status}, provider_request_id={request_id}]")
    })
}

async fn parse_stream_chunks<S, E>(
    response_stream: S,
    callbacks: StreamCallbacks,
    abort_token: Option<CancellationToken>,
    progress_timeout: Option<Duration>,
    provider_http_status: u16,
    provider_request_id: Option<String>,
    phase: &(impl Fn(&'static str) + Sync),
) -> Result<AiResponse, String>
where
    S: Stream<Item = Result<bytes::Bytes, E>> + Unpin,
    E: ToString,
{
    let mut state = StreamState::default();
    let mut sent_any_thinking = false;
    let mut received_event = false;
    let mut received_output = false;
    let mut received_compaction = false;

    let stream_result = consume_sse_stream_with_progress_timeout(
        response_stream,
        abort_token,
        progress_timeout,
        |event| {
            let event_type = event.get("type").and_then(Value::as_str).unwrap_or("");
            if !received_event
                && (event_type.starts_with("response.")
                    || event_type == "error"
                    || event.get("output").is_some())
            {
                phase("first_response_event");
                received_event = true;
            }
            if !received_compaction && contains_compaction_item(&event, event_type) {
                phase("compaction_received");
                received_compaction = true;
            }
            let terminal_seen = state.terminal_event_seen;
            let payload = apply_responses_stream_event(&mut state, &event);
            if !received_output
                && (!state.full_content.is_empty() || !state.tool_calls_map.is_empty())
            {
                phase("first_model_output");
                received_output = true;
            }
            if !terminal_seen && state.terminal_event_seen {
                phase("response_terminal");
            }
            if let Some(chunk) = payload.chunk {
                if let Some(cb) = &callbacks.on_chunk {
                    cb(chunk);
                }
            }
            if let Some(thinking) = payload.thinking {
                sent_any_thinking = true;
                if let Some(cb) = &callbacks.on_thinking {
                    cb(thinking);
                }
            }
        },
    )
    .await;

    let stream_stats = match stream_result {
        Ok(stats) => stats,
        Err(error) => {
            if error.message == "aborted" {
                return Err(error.message);
            }
            if !stream_state_is_safely_completed(&state) {
                return Err(format!(
                    "stream response body failed after {} valid events (malformed_events={}, buffered_tail_bytes={}): {}",
                    error.stats.parsed_event_count,
                    error.stats.malformed_event_count,
                    error.stats.buffered_tail_bytes,
                    error.message
                ));
            }
            warn!(
                transport = "responses",
                parsed_event_count = error.stats.parsed_event_count,
                malformed_event_count = error.stats.malformed_event_count,
                buffered_tail_bytes = error.stats.buffered_tail_bytes,
                error = error.message.as_str(),
                "recovered completed AI response after trailing stream body failure"
            );
            error.stats
        }
    };

    if stream_stats.malformed_event_count > 0 && !stream_state_is_safely_completed(&state) {
        return Err(format!(
            "stream response parse failed: {} malformed SSE event(s) after {} valid event(s)",
            stream_stats.malformed_event_count, stream_stats.parsed_event_count
        ));
    }

    if parsed_stream_response_is_empty(stream_stats.parsed_event_count, &state) {
        return Err(EMPTY_STREAM_RESPONSE_PARSE_ERROR.to_string());
    }

    if !state.terminal_event_seen {
        return Err(format!(
            "incomplete Responses SSE stream: ended after {} valid event(s) without response.completed, response.incomplete, or response.failed",
            stream_stats.parsed_event_count
        ));
    }

    let finalized = finalize_responses_stream_state(&mut state);

    emit_finalized_stream_callbacks(
        &finalized,
        state.sent_any_chunk,
        sent_any_thinking,
        &callbacks,
    );

    Ok(AiResponse {
        content: finalized.content,
        reasoning: finalized.reasoning,
        tool_calls: finalized.tool_calls,
        finish_reason: finalized.finish_reason,
        provider_error: finalized.provider_error,
        usage: finalized.usage,
        response_id: finalized.response_id,
        response_output_items: finalized.response_output_items,
        response_status: finalized.response_status,
        incomplete_details: finalized.incomplete_details,
        terminal_event_type: finalized.terminal_event_type,
        terminal_event_seen: finalized.terminal_event_seen,
        provider_request_id,
        provider_http_status: Some(provider_http_status),
        parsed_stream_event_count: stream_stats.parsed_event_count,
        malformed_stream_event_count: stream_stats.malformed_event_count,
    })
}

fn contains_compaction_item(event: &Value, event_type: &str) -> bool {
    let is_compaction =
        |item: &Value| item.get("type").and_then(Value::as_str) == Some("compaction");
    (event_type == "response.output_item.done"
        && event
            .get("item")
            .or_else(|| event.get("output_item"))
            .is_some_and(is_compaction))
        || event
            .pointer("/response/output")
            .or_else(|| event.get("output"))
            .and_then(Value::as_array)
            .is_some_and(|items| items.iter().any(is_compaction))
}

fn stream_state_is_safely_completed(state: &StreamState) -> bool {
    if state.provider_error.is_some() {
        return false;
    }
    state.terminal_event_type.as_deref() == Some("response.completed")
        && state.response_obj.as_ref().is_some_and(|response| {
            response
                .get("status")
                .and_then(Value::as_str)
                .is_some_and(|status| status.eq_ignore_ascii_case("completed"))
                && response_function_calls_are_complete(response)
        })
}

fn response_function_calls_are_complete(response: &Value) -> bool {
    response
        .get("output")
        .and_then(Value::as_array)
        .is_none_or(|items| {
            items.iter().all(|item| {
                item.get("type").and_then(Value::as_str) != Some("function_call")
                    || complete_function_call(
                        item.get("call_id")
                            .or_else(|| item.get("id"))
                            .and_then(Value::as_str),
                        item.get("name").and_then(Value::as_str),
                        item.get("arguments"),
                    )
            })
        })
}

fn complete_function_call(
    call_id: Option<&str>,
    name: Option<&str>,
    arguments: Option<&Value>,
) -> bool {
    let has_call_id = call_id
        .map(str::trim)
        .is_some_and(|value| !value.is_empty());
    let has_name = name.map(str::trim).is_some_and(|value| !value.is_empty());
    let valid_arguments = arguments.is_some_and(|value| match value {
        Value::Object(_) => true,
        Value::String(text) => serde_json::from_str::<Value>(text)
            .ok()
            .is_some_and(|parsed| parsed.is_object()),
        _ => false,
    });
    has_call_id && has_name && valid_arguments
}

pub(super) fn emit_finalized_stream_callbacks(
    finalized: &FinalizedStreamState,
    sent_any_chunk: bool,
    sent_any_thinking: bool,
    callbacks: &StreamCallbacks,
) {
    if !sent_any_chunk && !finalized.content.is_empty() {
        if let Some(cb) = &callbacks.on_chunk {
            cb(finalized.content.clone());
        }
    }

    if sent_any_thinking {
        return;
    }
    if let Some(reasoning) = finalized.reasoning.as_deref().map(str::trim) {
        if !reasoning.is_empty() {
            if let Some(cb) = &callbacks.on_thinking {
                cb(reasoning.to_string());
            }
        }
    }
}

fn parsed_stream_response_is_empty(parsed_event_count: usize, state: &StreamState) -> bool {
    parsed_event_count == 0
        && state.full_content.trim().is_empty()
        && state.reasoning.trim().is_empty()
        && state.tool_calls_map.is_empty()
        && state.response_obj.is_none()
        && state.provider_error.is_none()
}

#[cfg(test)]
mod tests {
    use bytes::Bytes;
    use futures::stream;
    use serde_json::{json, Value};

    use super::{parse_stream_chunks, StreamCallbacks};

    #[tokio::test]
    async fn stream_milestones_distinguish_response_activity_from_model_output() {
        let chunks = [
            json!({"type":"response.created","response":{"id":"resp_trace"}}),
            json!({"type":"response.output_item.done","item":{"type":"compaction","encrypted_content":"opaque"}}),
            json!({"type":"response.output_text.delta","delta":"hello"}),
            json!({"type":"response.output_text.delta","delta":" world"}),
            json!({"type":"response.completed","response":{"id":"resp_trace","status":"completed","output":[{"type":"compaction","encrypted_content":"opaque"}]}}),
        ]
        .map(|event| Ok::<Bytes, String>(Bytes::from(format!("data: {event}\n\n"))));
        let phases = std::sync::Mutex::new(Vec::new());
        parse_stream_chunks(
            stream::iter(chunks),
            StreamCallbacks::default(),
            None,
            None,
            200,
            None,
            &|phase| phases.lock().unwrap().push(phase),
        )
        .await
        .unwrap();
        assert_eq!(
            phases.into_inner().unwrap(),
            [
                "first_response_event",
                "compaction_received",
                "first_model_output",
                "response_terminal"
            ]
        );
    }

    #[tokio::test]
    async fn completed_responses_event_survives_trailing_body_error() {
        let completed = json!({
            "type": "response.completed",
            "response": {
                "id": "resp_complete",
                "status": "completed",
                "output_text": "finished safely",
                "output": []
            }
        });
        let chunks = vec![
            Ok::<Bytes, String>(Bytes::from(format!("data: {completed}\n\n"))),
            Err("AI transport error (kind=body): operation timed out".to_string()),
        ];

        let response = parse_stream_chunks(
            stream::iter(chunks),
            StreamCallbacks::default(),
            None,
            None,
            200,
            None,
            &|_| {},
        )
        .await
        .expect("completed response should be recovered");

        assert_eq!(response.content, "finished safely");
        assert_eq!(response.finish_reason.as_deref(), Some("completed"));
        assert_eq!(response.response_id.as_deref(), Some("resp_complete"));
    }

    #[tokio::test]
    async fn incomplete_tool_arguments_are_not_recovered_after_body_error() {
        let completed = json!({
            "type": "response.completed",
            "response": {
                "id": "resp_incomplete",
                "status": "completed",
                "output": [{
                    "type": "function_call",
                    "call_id": "call_1",
                    "name": "create_task",
                    "arguments": "{\"title\":"
                }]
            }
        });
        let chunks = vec![
            Ok::<Bytes, String>(Bytes::from(format!("data: {completed}\n\n"))),
            Err("AI transport error (kind=body): unexpected eof".to_string()),
        ];

        let error = parse_stream_chunks(
            stream::iter(chunks),
            StreamCallbacks::default(),
            None,
            None,
            200,
            None,
            &|_| {},
        )
        .await
        .expect_err("incomplete tool arguments must remain a failure");

        assert!(error.contains("stream response body failed"));
    }

    #[tokio::test]
    async fn malformed_sse_packets_are_reported_instead_of_silently_dropped() {
        let chunks = vec![Ok::<Bytes, String>(Bytes::from(concat!(
            "data: {bad json}\n\n",
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n"
        )))];

        let error = parse_stream_chunks(
            stream::iter(chunks),
            StreamCallbacks::default(),
            None,
            None,
            200,
            None,
            &|_| {},
        )
        .await
        .expect_err("malformed packet should be diagnostic");

        assert!(error.contains("1 malformed SSE event"));
        assert!(error.contains("1 valid event"));
    }

    #[tokio::test]
    async fn trailing_plain_json_non_stream_response_still_parses() {
        let chunks = vec![Ok::<Bytes, String>(Bytes::from(
            json!({
                "id": "resp_json",
                "status": "completed",
                "output_text": "plain response",
                "output": []
            })
            .to_string(),
        ))];

        let response = parse_stream_chunks(
            stream::iter(chunks),
            StreamCallbacks::default(),
            None,
            None,
            200,
            None,
            &|_| {},
        )
        .await
        .expect("plain JSON response should parse");

        assert_eq!(response.content, "plain response");
        assert_eq!(response.finish_reason.as_deref(), Some("completed"));
    }

    #[tokio::test]
    async fn responses_incomplete_terminal_event_preserves_reason() {
        let incomplete = json!({
            "type": "response.incomplete",
            "response": {
                "id": "resp_incomplete",
                "status": "incomplete",
                "incomplete_details": {"reason": "max_output_tokens"},
                "output": []
            }
        });
        let chunks = vec![Ok::<Bytes, String>(Bytes::from(format!(
            "data: {incomplete}\n\n"
        )))];

        let response = parse_stream_chunks(
            stream::iter(chunks),
            StreamCallbacks::default(),
            None,
            None,
            200,
            Some("req_123".to_string()),
            &|_| {},
        )
        .await
        .expect("incomplete is a parsed provider terminal response");

        assert_eq!(response.response_status.as_deref(), Some("incomplete"));
        assert_eq!(
            response
                .incomplete_details
                .as_ref()
                .and_then(|value| value.get("reason"))
                .and_then(Value::as_str),
            Some("max_output_tokens")
        );
        assert_eq!(
            response.terminal_event_type.as_deref(),
            Some("response.incomplete")
        );
        assert!(response.terminal_event_seen);
        assert_eq!(response.provider_request_id.as_deref(), Some("req_123"));
    }

    #[tokio::test]
    async fn responses_created_without_terminal_event_is_rejected() {
        let created = json!({
            "type": "response.created",
            "response": {
                "id": "resp_created_only",
                "status": "in_progress",
                "output": []
            }
        });
        let chunks = vec![Ok::<Bytes, String>(Bytes::from(format!(
            "data: {created}\n\n"
        )))];

        let error = parse_stream_chunks(
            stream::iter(chunks),
            StreamCallbacks::default(),
            None,
            None,
            200,
            None,
            &|_| {},
        )
        .await
        .expect_err("a Responses stream must have a terminal event");

        assert!(error.contains("without response.completed"));
    }
}
