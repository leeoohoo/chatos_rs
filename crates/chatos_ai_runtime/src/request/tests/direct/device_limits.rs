// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn device_tool_continuation_crosses_estimated_window_without_losing_the_result() {
    async fn provider(State(log): State<Requests>, Json(body): Json<Value>) -> Json<Value> {
        log.lock().unwrap().push(body);
        Json(json!({"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}))
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/chat/completions", post(provider))
            .with_state(log.clone()),
    )
    .await;
    let runner = ContextualTurnRunner::new(AiRuntime::default(), None);
    let mut cfg = config(&url, "chat_compatible");
    cfg.provider_managed_limits = true;
    cfg.context_window_tokens = 32_768;
    cfg.output_reserve_tokens = 4_096;
    cfg.responses_compaction_threshold = Some(28_672);
    cfg.model = "gpt-6.1-sol".into();
    for (estimated, output_limit) in [(32_017, None), (48_000, None), (32_017, Some(12_000))] {
        cfg.max_output_tokens = output_limit;
        cfg.validate_model_capability().unwrap();
        let mut items = vec![
            json!({"role":"system","content":"tool guidance"}),
            json!({"role":"user","content":"prior summary","_meta":{"chatos_compaction":true}}),
            user_text_item("activate skill"),
            json!({"type":"function_call","name":"agent_skill_activate","arguments":"{}","call_id":"r"}),
            json!({"type":"function_call_output","call_id":"r","output":"x".repeat(21_774)}),
        ];
        let tools = vec![
            json!({"type":"function","name":"agent_skill_activate","parameters":{"type":"object"}}),
        ];
        let measure = |items: &[Value]| {
            crate::turn::budget::estimated_input_tokens(
                &cfg.to_model_request(json!(items), tools.clone()),
            )
            .unwrap()
        };
        let extra = (estimated - measure(&items)) * 3;
        items[0]["content"] = json!(format!("tool guidance{}", "a".repeat(extra)));
        assert_eq!(measure(&items), estimated);
        let mut step = ContextualTurnRequest::from_model_config(
            &cfg,
            AiRuntimeOptions::for_conversation("tool"),
            items.clone(),
        );
        step.model_request.tools = tools;
        let AiSingleStepOutcome::Final(result) = runner
            .execute_once(step, 2, "tool_result", 1)
            .await
            .unwrap()
        else {
            panic!("valid provider request was blocked")
        };
        assert_eq!(result.request_input_items, items);
        let requests = log.lock().unwrap();
        let wire = requests.last().unwrap();
        let tool = wire["messages"].as_array().unwrap().last().unwrap();
        assert_eq!(tool["tool_call_id"], "r");
        assert_eq!(tool["content"], items[4]["output"]);
        assert_eq!(wire.get("max_tokens").and_then(Value::as_i64), output_limit);
        if output_limit.is_none() {
            assert!(wire.get("max_tokens").is_none());
        }
        for key in [
            "max_output_tokens",
            "max_completion_tokens",
            "context_management",
            "temperature",
            "context_window_tokens",
            "output_reserve_tokens",
        ] {
            assert!(wire.get(key).is_none(), "unexpected {key}");
        }
    }
    assert_eq!(log.lock().unwrap().len(), 3);
    server.abort();
}

#[tokio::test]
async fn device_honors_real_provider_context_rejection_without_replaying_tools() {
    async fn reject(State(log): State<Requests>, Json(body): Json<Value>) -> Response {
        log.lock().unwrap().push(body);
        (StatusCode::BAD_REQUEST, Json(json!({"error":{"code":"context_length_exceeded","message":"maximum context length"}}))).into_response()
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/chat/completions", post(reject))
            .with_state(log.clone()),
    )
    .await;
    let mut cfg = config(&url, "chat_compatible");
    cfg.provider_managed_limits = true;
    let req = cfg.to_model_request(json!([user_text_item("x".repeat(50_000))]), vec![]);
    let outcome = AiRuntime::default()
        .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
        .await
        .unwrap();
    assert!(matches!(outcome, AiSingleStepOutcome::Failed { ref error }
        if crate::is_context_length_exceeded_error(error) && error.contains("status 400")));
    assert_eq!(log.lock().unwrap().len(), 1);
    server.abort();
}

#[tokio::test]
async fn device_keeps_full_input_when_auxiliary_summary_is_longer() {
    async fn provider(State(log): State<Requests>, Json(body): Json<Value>) -> Json<Value> {
        let text = if body["stream"] == true {
            "done".to_owned()
        } else {
            "x".repeat(20_000)
        };
        log.lock().unwrap().push(body);
        Json(
            json!({"status":"completed","output":[{"type":"message","role":"assistant",
            "content":[{"type":"output_text","text":text}]}],"usage":{"input_tokens":55,"output_tokens":10}}),
        )
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(provider))
            .with_state(log.clone()),
    )
    .await;
    let mut cfg = config(&url, "responses_compatible");
    cfg.provider_managed_limits = true;
    cfg.context_window_tokens = 3_500;
    cfg.output_reserve_tokens = 0;
    let items = vec![
        user_text_item("old"),
        json!({"role":"assistant","content":"z".repeat(9600)}),
        user_text_item("live"),
    ];
    let req = cfg.to_model_request(json!(items), vec![]);
    let AiSingleStepOutcome::Final(result) = AiRuntime::default()
        .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
        .await
        .unwrap()
    else {
        panic!("failed to continue with original input")
    };
    assert_eq!(result.request_input_items, items);
    let usage = result.usage.unwrap();
    assert_eq!(usage["compaction_usage"]["skipped"], true);
    assert_eq!(usage["input_tokens"], 110);
    let log = log.lock().unwrap();
    assert_eq!(log.len(), 2);
    assert_eq!(log[1]["input"][1]["content"], items[1]["content"]);
    assert!(log
        .iter()
        .all(|body| body.get("max_output_tokens").is_none()));
    server.abort();
}
