// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn automatic_negotiation_keeps_responses_and_compacts_on_the_rejected_turn() {
    async fn endpoint(State(log): State<Requests>, Json(body): Json<Value>) -> Response {
        log.lock().unwrap().push(body.clone());
        if body.get("context_management").is_some() {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "error":{"param":"context_management","code":"unsupported_parameter"}
                })),
            )
                .into_response();
        }
        let text = if body["stream"] == false {
            "earlier result"
        } else {
            "done"
        };
        Json(
            json!({"status":"completed","output":[{"type":"message","role":"assistant",
            "content":[{"type":"output_text","text":text}]}],
            "usage":{"input_tokens":101,"output_tokens":7}}),
        )
        .into_response()
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(endpoint))
            .with_state(log.clone()),
    )
    .await;
    // Explicitly configured, non-device requests still negotiate this feature.
    let cfg = config(&url, "auto_responses");
    let items = json!([user_text_item("old"), {"role":"assistant","content":"x".repeat(9000)},user_text_item("new")]);
    let req = cfg.to_model_request(items, vec![]);
    let outcome = AiRuntime::default()
        .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
        .await
        .unwrap();
    let AiSingleStepOutcome::Final(answer) = outcome else {
        panic!("fallback failed")
    };
    assert_eq!(answer.content, "done");
    assert_eq!(answer.usage.unwrap()["input_tokens"], 202);
    assert!(answer.request_input_items[0]["_meta"]["chatos_compaction"] == true);
    let next = cfg.to_model_request(json!([user_text_item("next")]), vec![]);
    assert!(matches!(
        AiRuntime::default()
            .execute_once(AiSingleStepRequest::new(next, AiRuntimeOptions::default()))
            .await
            .unwrap(),
        AiSingleStepOutcome::Final(_)
    ));
    let requests = log.lock().unwrap();
    assert_eq!(requests.len(), 4);
    assert_eq!(
        requests[0]["context_management"][0]["compact_threshold"],
        2200
    );
    assert_eq!(requests[1]["stream"], false);
    assert!(requests[2]["input"].to_string().contains("earlier result"));
    for wire in &requests[1..] {
        assert!(wire.get("context_management").is_none());
        assert!(wire.get("input").is_some() && wire.get("messages").is_none());
    }
    server.abort();
}

#[tokio::test]
async fn automatic_negotiation_changes_only_the_unsupported_endpoint_and_isolates_credentials() {
    async fn endpoint(State(log): State<Requests>, Json(body): Json<Value>) -> Response {
        log.lock().unwrap().push(body.clone());
        if body.get("input").is_some() {
            return (StatusCode::NOT_FOUND, "Not Found").into_response();
        }
        Json(json!({"choices":[{"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}]})).into_response()
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(endpoint))
            .route("/chat/completions", post(endpoint))
            .with_state(log.clone()),
    )
    .await;
    let mut cfg = config(&url, "auto_responses");
    cfg.provider_managed_limits = true;
    for (model, key) in [
        ("test-a", "one"),
        ("test-a", "one"),
        ("test-b", "one"),
        ("test-a", "two"),
    ] {
        cfg.model = model.into();
        cfg.api_key = key.into();
        let req = cfg.to_model_request(json!([user_text_item("inspect")]), vec![]);
        let outcome = AiRuntime::default()
            .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
            .await
            .unwrap();
        assert!(matches!(outcome, AiSingleStepOutcome::Final(_)));
    }
    let requests = log.lock().unwrap();
    assert_eq!(
        requests
            .iter()
            .map(|v| v.get("input").is_some())
            .collect::<Vec<_>>(),
        [true, false, false, true, false, true, false]
    );
    for wire in &*requests {
        for key in [
            "context_management",
            "prompt_cache_key",
            "temperature",
            "max_tokens",
            "max_output_tokens",
            "reasoning",
            "reasoning_effort",
        ] {
            assert!(wire.get(key).is_none());
        }
    }
    server.abort();
}

#[test]
fn vendor_responses_presets_filter_fields_and_respect_proxy_prefixes() {
    use crate::request::{automatic::Route, providers, ModelTransport};
    assert_eq!(
        Route::new(
            "kimi_responses",
            "https://api.moonshot.cn/v1",
            "kimi-k2.5",
            "key",
            None
        )
        .provider,
        "kimi_chat"
    );
    let kimi = Route::new(
        "kimi_responses",
        "https://api.moonshot.cn/v1",
        "kimi-k3.1-pro",
        "key",
        None,
    );
    assert_eq!(kimi.provider, "kimi_responses");
    let body = json!({
        "model":"kimi-k3.1-pro", "store":false, "temperature":0.1, "input":[user_text_item("test")],
        "context_management":[], "include":["reasoning.encrypted_content"], "reasoning":{"effort":"max"}
    });
    let (url, wire) = providers::prepare(
        "https://api.moonshot.cn/v1",
        body.clone(),
        ModelTransport::resolve(&kimi.provider),
        Some("max"),
    )
    .unwrap();
    assert_eq!(url, "https://api.moonshot.cn/v1/responses");
    for field in ["include", "temperature", "store", "context_management"] {
        assert!(wire.get(field).is_none());
    }
    assert_eq!(wire["reasoning"]["effort"], "max");
    for (base, expected) in [
        (
            "https://open.bigmodel.cn/api/paas/v4",
            "https://open.bigmodel.cn/api/v1/responses",
        ),
        (
            "https://open.bigmodel.cn/api/v1",
            "https://open.bigmodel.cn/api/v1/responses",
        ),
        (
            "https://proxy.example/api/paas/v4",
            "https://proxy.example/api/paas/v4/responses",
        ),
    ] {
        let (url, wire) = providers::prepare(
            base,
            body.clone(),
            ModelTransport::resolve("glm_responses"),
            Some("high"),
        )
        .unwrap();
        assert_eq!(url, expected);
        assert_eq!(wire["reasoning"]["effort"], "high");
        assert!(wire.get("context_management").is_none());
        assert_eq!(wire["store"], false);
    }
    let (url, _) = providers::prepare(
        "https://open.bigmodel.cn/api/v1",
        body,
        ModelTransport::resolve("glm_chat"),
        None,
    )
    .unwrap();
    assert_eq!(url, "https://open.bigmodel.cn/api/paas/v4/chat/completions");
}

#[tokio::test]
async fn claude_threshold_compaction_streams_and_resumes_without_exposing_the_summary() {
    async fn endpoint(
        State(log): State<Requests>,
        headers: HeaderMap,
        Json(body): Json<Value>,
    ) -> Response {
        assert_eq!(headers["anthropic-beta"], "compact-2026-01-12");
        assert_eq!(headers["x-api-key"], "anthropic_messages");
        assert_eq!(
            body["context_management"],
            json!({"edits":[{"type":"compact_20260112","trigger":{"type":"input_tokens","value":150000}}]})
        );
        let mut log = log.lock().unwrap();
        log.push(body);
        if log.len() == 2 {
            return Json(
                json!({"type":"message","id":"m2","stop_reason":"end_turn","content":[
                    {"type":"compaction","content":null},{"type":"text","text":"done"}
                ]}),
            )
            .into_response();
        }
        let events = [
            json!({"type":"message_start","message":{"id":"m1","usage":{"input_tokens":23}}}),
            json!({"type":"content_block_start","index":0,"content_block":{"type":"compaction","content":null}}),
            json!({"type":"content_block_delta","index":0,"delta":{"type":"compaction_delta","content":"private summary"}}),
            json!({"type":"content_block_stop","index":0}),
            json!({"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"c1","name":"read","input":{}}}),
            json!({"type":"content_block_stop","index":1}),
            json!({"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":3,"iterations":[
                {"type":"compaction","input_tokens":151000,"output_tokens":70},{"type":"message","input_tokens":23,"output_tokens":3}
            ]}}),
            json!({"type":"message_stop"}),
        ];
        (
            [("content-type", "text/event-stream")],
            events
                .iter()
                .map(|v| format!("data: {v}\n\n"))
                .collect::<String>(),
        )
            .into_response()
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/messages", post(endpoint))
            .with_state(log.clone()),
    )
    .await;
    let mut cfg = config(&url, "anthropic_messages");
    cfg.context_window_tokens = 200000;
    cfg.responses_compaction_threshold = Some(150000);
    cfg.model = "claude-sonnet-4-6".into();
    let request = |items| {
        AiSingleStepRequest::new(
            cfg.to_model_request(
                items,
                vec![json!({"type":"function","name":"read","parameters":{"type":"object"}})],
            ),
            AiRuntimeOptions::default(),
        )
    };
    let runtime = AiRuntime::default();
    let AiSingleStepOutcome::ToolCommand { response, .. } = runtime
        .execute_once(request(json!([user_text_item("old")])))
        .await
        .unwrap()
    else {
        panic!("expected a tool call after compaction")
    };
    assert!(response.content.is_empty());
    let usage = response.usage.unwrap();
    assert_eq!(usage["input_tokens"], 151023);
    assert_eq!(usage["output_tokens"], 73);
    assert!(
        !crate::stateless_history::memory_response_output(&response.response_output_items)
            .iter()
            .any(|v| v["type"] == "compaction")
    );
    let history = crate::append_responses_history_items(
        Value::Array(response.request_input_items),
        &response.response_output_items,
        &[json!({"type":"function_call_output","call_id":"c1","output":"ok"})],
    );
    assert_eq!(history[0]["type"], "compaction");
    let AiSingleStepOutcome::Final(answer) = runtime.execute_once(request(history)).await.unwrap()
    else {
        panic!("expected continuation")
    };
    assert_eq!(answer.content, "done");
    assert_eq!(answer.response_output_items.len(), 1);
    let log = log.lock().unwrap();
    assert_eq!(log.len(), 2);
    let messages = &log[1]["messages"];
    assert_eq!(messages[0]["role"], "assistant");
    assert_eq!(
        messages[0]["content"][0],
        json!({"type":"compaction","content":"private summary"})
    );
    assert_eq!(messages[0]["content"][1]["type"], "tool_use");
    assert_eq!(messages[1]["content"][0]["type"], "tool_result");
    server.abort();
}

#[tokio::test]
async fn unknown_window_sends_full_history_and_only_compacts_on_a_real_rejection() {
    async fn endpoint(State(log): State<Requests>, Json(body): Json<Value>) -> Response {
        log.lock().unwrap().push(body.clone());
        let model = body["model"].as_str().unwrap();
        let full = body["input"].as_array().unwrap().len() == 3;
        if body["stream"] == true && (model == "always-full" || model == "over" && full) {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({"error":{"code":"context_length_exceeded"}})),
            )
                .into_response();
        }
        Json(
            json!({"status":"completed","output":[{"type":"message","role":"assistant",
          "content":[{"type":"output_text","text":"brief"}]}]}),
        )
        .into_response()
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(endpoint))
            .with_state(log.clone()),
    )
    .await;
    for (model, expected_calls) in [
        ("gpt-6.1-sol", 1),
        ("custom", 1),
        ("over", 3),
        ("always-full", 3),
    ] {
        let mut cfg = config(&url, "auto_responses");
        cfg.provider_managed_limits = true;
        cfg.model = model.into();
        cfg.context_window_tokens = 0;
        cfg.output_reserve_tokens = 0;
        cfg.responses_compaction_threshold = None;
        cfg.validate_model_capability().unwrap();
        let history = "对话".repeat(40_000);
        let input = json!([user_text_item("old"),{"role":"assistant","content":history},user_text_item("goal")]);
        let tools = vec![json!({"type":"function","name":"read","parameters":{"type":"object"}})];
        let req = cfg.to_model_request(input, tools);
        let result = AiRuntime::default()
            .execute_once(AiSingleStepRequest::new(
                req,
                AiRuntimeOptions::for_conversation("private-id"),
            ))
            .await
            .unwrap();
        let sent = std::mem::take(&mut *log.lock().unwrap());
        assert_eq!(sent.len(), expected_calls, "{model}: {result:?}");
        assert_eq!(sent[0]["input"][1]["content"], history);
        assert_eq!(sent[0]["tools"][0]["name"], "read");
        for wire in &sent {
            for field in [
                "context_window_tokens",
                "output_reserve_tokens",
                "context_management",
                "max_output_tokens",
                "max_tokens",
                "max_completion_tokens",
                "temperature",
                "top_p",
                "reasoning",
                "prompt_cache_key",
                "prompt_cache_retention",
                "tool_choice",
            ] {
                assert!(wire.get(field).is_none(), "unexpected {field}");
            }
        }
        if expected_calls > 1 {
            assert_eq!(sent[1]["stream"], false);
            assert!(sent[1].get("tools").is_none());
            assert!(sent[2]["input"][0]["content"]
                .as_str()
                .unwrap()
                .contains("brief"));
            assert_eq!(sent[2]["input"][1]["content"], "goal");
        }
        if model == "always-full" {
            assert!(matches!(result, AiSingleStepOutcome::Failed { .. }));
        } else {
            assert!(matches!(result, AiSingleStepOutcome::Final(_)));
        }
    }
    server.abort();
}
