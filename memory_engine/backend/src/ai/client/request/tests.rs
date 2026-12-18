// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

fn assert_pure_generation_request(body: &Value) {
    for key in ["tools", "tool_choice", "functions", "function_call"] {
        assert!(body.get(key).is_none(), "unexpected tool field: {key}");
    }
}

#[test]
fn responses_request_is_text_generation_only() {
    let body = build_responses_body(
        "model",
        "system",
        "user",
        Some(800),
        0.2,
        false,
        false,
        false,
        None,
    );

    assert_pure_generation_request(&body);
    assert_eq!(body["stream"], true);
    assert_eq!(body["instructions"], "system");
    assert_eq!(body["max_output_tokens"], 800);
    assert!(body.get("context_management").is_none());
}

#[test]
fn responses_request_preserves_managed_output_target_above_four_thousand() {
    let body = build_responses_body(
        "model",
        "system",
        "user",
        Some(8_000),
        0.2,
        false,
        true,
        false,
        None,
    );

    assert_eq!(body["max_output_tokens"], 8_000);
}

#[test]
fn responses_request_enforces_structured_output_format() {
    let format = serde_json::json!({
        "type":"json_schema",
        "name":"memory_payload_v1",
        "strict":true,
        "schema":{"type":"object"}
    });
    let body = build_responses_body(
        "model",
        "system",
        "user",
        Some(8_000),
        0.0,
        false,
        true,
        false,
        Some(&format),
    );

    assert_eq!(body["text"]["format"], format);
}

#[test]
fn byte_buffer_preserves_multibyte_text_split_across_chunks() {
    let event = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"你好世界\"}\n\n";
    let bytes = event.as_bytes();
    let split_inside_multibyte_char = event.find('好').expect("test fixture has char") + 1;

    let mut buffer = Vec::new();
    buffer.extend_from_slice(&bytes[..split_inside_multibyte_char]);
    assert!(find_sse_event_delimiter(buffer.as_slice()).is_none());

    buffer.extend_from_slice(&bytes[split_inside_multibyte_char..]);
    let (index, delimiter_len) =
        find_sse_event_delimiter(buffer.as_slice()).expect("complete event delimiter");
    let raw_event = decode_sse_event_bytes(buffer[..index].to_vec()).expect("valid utf-8");
    buffer.drain(..index + delimiter_len);

    let mut output = GeneratedMemoryPayload {
        text: String::new(),
        usage: None,
    };
    let mut saw_stream_text = false;
    let terminal = process_sse_event(raw_event.as_str(), &mut output, &mut saw_stream_text)
        .expect("valid sse event");

    assert!(!terminal);
    assert_eq!(output.text, "你好世界");
    assert!(buffer.is_empty());
}

#[test]
fn byte_buffer_accepts_crlf_event_delimiter() {
    let event = b"data: {\"type\":\"response.output_text.delta\",\"delta\":\"hello\"}\r\n\r\n";
    let (index, delimiter_len) =
        find_sse_event_delimiter(event.as_slice()).expect("crlf delimiter");
    let raw_event = decode_sse_event_bytes(event[..index].to_vec()).expect("valid utf-8");

    let mut output = GeneratedMemoryPayload {
        text: String::new(),
        usage: None,
    };
    let mut saw_stream_text = false;
    process_sse_event(raw_event.as_str(), &mut output, &mut saw_stream_text)
        .expect("valid sse event");

    assert_eq!(delimiter_len, 4);
    assert_eq!(output.text, "hello");
}

#[test]
fn completed_event_preserves_reported_usage_and_missing_usage_stays_unknown() {
    let mut output = GeneratedMemoryPayload {
        text: "answer".into(),
        usage: None,
    };
    let mut saw_stream_text = true;
    let no_usage = r#"data: {"type":"response.completed","response":{"usage":null}}"#;
    assert!(process_sse_event(no_usage, &mut output, &mut saw_stream_text).unwrap());
    assert!(output.usage.is_none());

    let completed = r#"data: {"type":"response.completed","response":{"usage":{"input_tokens":400,"input_tokens_details":{"cached_tokens":120},"output_tokens":40}}}"#;
    assert!(process_sse_event(completed, &mut output, &mut saw_stream_text).unwrap());
    assert_eq!(output.text, "answer");
    assert_eq!(
        output.usage,
        Some(chatos_ai_runtime::UsageSnapshot {
            input_tokens: 400,
            cached_tokens: 120,
            output_tokens: 40,
        })
    );
}

#[tokio::test]
async fn memory_uses_the_configured_chat_endpoint_without_agent_compaction() {
    use axum::{routing::post, Json, Router};
    async fn chat(Json(body): Json<Value>) -> Json<Value> {
        assert_eq!(body["response_format"]["type"], "json_object");
        assert!(body["messages"][0]["content"]
            .as_str()
            .unwrap()
            .contains("required"));
        assert!(body.get("context_management").is_none());
        assert!(body.get("tools").is_none());
        Json(
            json!({"choices":[{"message":{"content":"{\"answer\":true}"},"finish_reason":"stop"}],
            "usage":{"prompt_tokens":8,"completion_tokens":2}}),
        )
    }
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut client = AiClient::for_test(format!("http://{}", listener.local_addr().unwrap()), 0);
    client.budget.provider = "deepseek_chat".into();
    let server = tokio::spawn(async move {
        axum::serve(
            listener,
            Router::new().route("/chat/completions", post(chat)),
        )
        .await
        .unwrap()
    });
    let format = json!({"type":"json_schema","name":"memory","strict":true,"schema":{"type":"object","required":["answer"]}});
    let output = send_text_request(
        &client,
        "test",
        "user",
        "input",
        Some(512),
        0.3,
        Some(&format),
    )
    .await
    .unwrap();
    assert_eq!(output.text, "{\"answer\":true}");
    assert_eq!(output.usage.unwrap().input_tokens, 8);
    server.abort();
}
