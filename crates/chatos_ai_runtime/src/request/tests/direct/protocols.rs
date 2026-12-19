// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn deepseek_responses_keeps_plain_reasoning_and_rejects_opaque_history() {
    async fn accept(State(log): State<Requests>, Json(body): Json<Value>) -> Json<Value> {
        log.lock().unwrap().push(body);
        Json(
            json!({"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}]}),
        )
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(accept))
            .with_state(log.clone()),
    )
    .await;
    let cfg = config(&url, "deepseek_responses").with_thinking_level(Some("low".into()));
    let reasoning =
        json!({"type":"reasoning","content":[{"type":"reasoning_text","text":"provider state"}]});
    for item in [
        reasoning.clone(),
        json!({"type":"compaction","encrypted_content":"sealed"}),
        json!({"type":"reasoning","encrypted_content":"sealed"}),
    ] {
        let req = cfg.to_model_request(
            json!([
                user_text_item("read a file"), item,
                {"type":"function_call","name":"read","arguments":"{}","call_id":"a"},
                {"type":"function_call_output","call_id":"a","output":"result"}
            ]),
            vec![],
        );
        let outcome = AiRuntime::default()
            .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
            .await
            .unwrap();
        if item == reasoning {
            assert!(matches!(outcome, AiSingleStepOutcome::Final(_)));
        } else {
            assert!(matches!(outcome, AiSingleStepOutcome::Failed { .. }));
        }
    }
    let records = log.lock().unwrap();
    assert_eq!(records.len(), 1);
    assert_eq!(records[0]["reasoning"]["effort"], "low");
    assert_eq!(records[0]["input"][1], reasoning);
    assert!(records[0].get("store").is_none());
    assert!(records[0].get("context_management").is_none());
    server.abort();
}

#[tokio::test]
async fn chat_rejects_a_missing_parallel_tool_even_with_a_valid_finish_reason() {
    let (url, server) = start_request_test_server(Router::new().route(
        "/chat/completions",
        post(|| async {
            Json(json!({"choices":[{"delta":{"tool_calls":[
                {"index":1,"id":"b","type":"function","function":{"name":"read","arguments":"{}"}}
            ]},"finish_reason":"tool_calls"}]}))
        }),
    ))
    .await;
    let req = config(&url, "kimi_chat").to_model_request(json!("read"), vec![]);
    let outcome = AiRuntime::default()
        .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
        .await
        .unwrap();
    assert!(matches!(outcome, AiSingleStepOutcome::Failed { .. }));
    server.abort();
}

#[tokio::test]
async fn retry_restores_compacted_input_without_regenerating_or_double_charging() {
    async fn request(State(log): State<Requests>, Json(body): Json<Value>) -> Response {
        let mut calls = log.lock().unwrap();
        calls.push(body.clone());
        if calls.len() == 2 {
            return StatusCode::SERVICE_UNAVAILABLE.into_response();
        }
        let text = if body["stream"] == false {
            "earlier result"
        } else {
            "done"
        };
        Json(json!({"id":"r","status":"completed","usage":{"input_tokens":10,"output_tokens":2},
        "output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":text}]}]})).into_response()
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(request))
            .with_state(log.clone()),
    )
    .await;
    let cfg = config(&url, "responses_compatible");
    let initial=cfg.to_model_request(json!([user_text_item("old"),{"role":"assistant","content":"x".repeat(9000)},user_text_item("now")]),vec![]);
    let first = AiRuntime::default()
        .execute_once(AiSingleStepRequest::new(
            initial,
            AiRuntimeOptions::default(),
        ))
        .await
        .unwrap();
    let saved = serde_json::to_vec(&first).unwrap();
    let AiSingleStepOutcome::Retry {
        retry_input_items: Some(items),
        next_model_attempt,
        ..
    } = serde_json::from_slice(&saved).unwrap()
    else {
        panic!("missing retry checkpoint")
    };
    let mut step = AiSingleStepRequest::new(
        cfg.to_model_request(Value::Array(items), vec![]),
        AiRuntimeOptions::default(),
    );
    step.model_attempt = next_model_attempt;
    let AiSingleStepOutcome::Final(result) = AiRuntime::default().execute_once(step).await.unwrap()
    else {
        panic!("retry failed")
    };
    let usage = result.usage.unwrap();
    assert_eq!(usage["input_tokens"], 20);
    assert_eq!(usage["compaction_usage"]["requests"], 1);
    assert!(!result.request_input_items[0]
        .to_string()
        .contains("pending_usage"));
    let calls = log.lock().unwrap();
    assert_eq!(calls.len(), 3);
    assert_eq!(calls[1], calls[2]);
    server.abort();
}

#[tokio::test]
async fn native_streams_require_a_complete_terminal_before_tool_execution() {
    for (provider, path, event) in [
        (
            "anthropic_messages",
            "/messages",
            json!({"type":"message_start","message":{"id":"x"}}),
        ),
        (
            "anthropic_messages",
            "/messages",
            json!({"type":"message","id":"x","content":[{"type":"tool_use","name":"write","id":"x","input":{}}],"stop_reason":"max_tokens"}),
        ),
        (
            "gemini_generate_content",
            "/models/example:streamGenerateContent",
            json!({"candidates":[{"content":{"parts":[{"functionCall":{"name":"write","args":{}}}]}}]}),
        ),
        (
            "gemini_generate_content",
            "/models/example:streamGenerateContent",
            json!({"candidates":[{"finishReason":"SAFETY","content":{"parts":[{"functionCall":{"name":"write","args":{}}}]}}]}),
        ),
        (
            "gemini_generate_content",
            "/models/example:streamGenerateContent",
            json!({"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"name":"write","willContinue":true,"args":{}}}]}}]}),
        ),
    ] {
        let (url, server) = start_request_test_server(
            Router::new().route(path, post(move || async move { Json(event) })),
        )
        .await;
        let req = config(&url, provider).to_model_request(json!("hello"), vec![]);
        let out = AiRuntime::default()
            .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
            .await
            .unwrap();
        assert!(matches!(
            out,
            AiSingleStepOutcome::Failed { .. } | AiSingleStepOutcome::Retry { .. }
        ));
        server.abort();
    }
}

#[test]
fn native_requests_filter_optional_fields_and_preserve_images_and_schemas() {
    use chatos_service_runtime::model_transport::ModelTransport;
    let source = json!({"input":[{"role":"user","content":[{"type":"input_image","image_url":"data:image/png;base64,YQ=="}]}],
        "model":"demo","instructions":"policy","stream":false,"max_output_tokens":2048,
        "prompt_cache_key":"private","context_management":[],"text":{"format":{"type":"json_schema","name":"example","schema":{"type":"object"}}}});
    for profile in ["anthropic_messages", "gemini_generate_content"] {
        let (_, body) = crate::request::providers::prepare(
            "https://example.test",
            source.clone(),
            ModelTransport::resolve(profile),
            None,
        )
        .unwrap();
        for key in [
            "input",
            "prompt_cache_key",
            "context_management",
            "text",
            "store",
            "include",
        ] {
            assert!(body.get(key).is_none());
        }
        if profile == "anthropic_messages" {
            assert_eq!(
                body["messages"][0]["content"][0]["source"]["media_type"],
                "image/png"
            );
            assert_eq!(body["output_config"]["format"]["schema"]["type"], "object");
        } else {
            assert_eq!(
                body["contents"][0]["parts"][0]["inlineData"]["mimeType"],
                "image/png"
            );
            assert_eq!(
                body["generationConfig"]["responseJsonSchema"]["type"],
                "object"
            );
        }
    }
}

#[test]
fn chat_encodes_images_and_filters_responses_only_fields() {
    let source = json!({"input":[{"role":"user","content":[{"type":"input_text","text":"look"},{"type":"input_image","image_url":"data:image/png;base64,QQ=="}]}],
    "model":"kimi-k3","instructions":"rule","stream":true,"max_output_tokens":400,"temperature":0.2,"prompt_cache_key":"private","include":["reasoning.encrypted_content"]});
    let chat = crate::request::providers::chat_payload(&source, "kimi", Some("xhigh")).unwrap();
    assert_eq!(chat["messages"][0]["role"], "system");
    assert_eq!(
        chat["messages"][1]["content"][1]["image_url"]["url"],
        "data:image/png;base64,QQ=="
    );
    assert_eq!(chat["reasoning_effort"], "max");
    assert_eq!(chat["max_tokens"], 400);
    for key in ["include", "prompt_cache_key", "temperature", "thinking"] {
        assert!(chat.get(key).is_none());
    }
    let glm = crate::request::providers::chat_payload(&source, "glm", Some("none")).unwrap();
    assert_eq!(glm["thinking"]["type"], "disabled");
}
