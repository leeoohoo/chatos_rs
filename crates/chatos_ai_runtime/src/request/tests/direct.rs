// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

mod device_limits;
mod negotiation;
mod protocols;

use super::*;
use crate::{
    user_text_item, AiRuntime, AiRuntimeOptions, AiSingleStepOutcome, AiSingleStepRequest,
    ContextualTurnRequest, ContextualTurnRunner, ModelRuntimeConfig,
};
use axum::{
    extract::State,
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
type Requests = Arc<Mutex<Vec<Value>>>;

fn config(url: &str, provider: &str) -> ModelRuntimeConfig {
    ModelRuntimeConfig {
        model_capability_revision: "test".into(),
        context_window_tokens: 8192,
        output_reserve_tokens: 1024,
        protocol_overhead_estimator_id: "test".into(),
        responses_compaction_threshold: Some(2200),
        ..ModelRuntimeConfig::openai_compatible(url, provider, "example", provider)
    }
}

async fn responses(
    State(log): State<Requests>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    if headers["authorization"] != "Bearer responses_compatible"
        || [
            "context_management",
            "prompt_cache_key",
            "prompt_cache_retention",
            "include",
            "cwd",
        ]
        .iter()
        .any(|k| body.get(k).is_some())
    {
        return StatusCode::BAD_REQUEST.into_response();
    }
    let text = if body["stream"] == false {
        "previous result: two files"
    } else {
        "answer"
    };
    log.lock().unwrap().push(body);
    Json(json!({"id":"resp_test","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":text}]}],
        "usage":{"input_tokens":100,"output_tokens":10}})).into_response()
}

async fn chat(
    State(log): State<Requests>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    if headers["authorization"] != "Bearer deepseek_chat"
        || body.get("input").is_some()
        || body.get("context_management").is_some()
        || body.get("include").is_some()
    {
        return StatusCode::BAD_REQUEST.into_response();
    }
    log.lock().unwrap().push(body.clone());
    if body["stream"] == false {
        return Json(
            json!({"choices":[{"message":{"content":"earlier context"},"finish_reason":"stop"}],
            "usage":{"prompt_tokens":42,"completion_tokens":3}}),
        )
        .into_response();
    }
    if body["messages"]
        .as_array()
        .unwrap()
        .iter()
        .any(|v| v["role"] == "tool")
    {
        return Json(json!({"choices":[{"message":{"content":"done"},"finish_reason":"stop"}]}))
            .into_response();
    }
    let packets = [
        json!({"choices":[{"delta":{"reasoning_content":"provider state"}}]}),
        json!({"choices":[{"delta":{"tool_calls":[
            {"index":1,"id":"b","function":{"name":"read","arguments":"{\"file\":\""}},
            {"index":0,"id":"a","function":{"name":"read","arguments":"{\"file\":\""}}]}}]}),
        json!({"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"a\"}"}},{"index":1,"function":{"arguments":"b\"}"}}]}}]}),
        json!({"choices":[{"delta":{},"finish_reason":"tool_calls"}]}),
        json!({"choices":[],"usage":{"prompt_tokens":36,"completion_tokens":14,"prompt_cache_hit_tokens":5}}),
    ];
    let mut stream = packets
        .iter()
        .map(|value| format!("data: {value}\n\n"))
        .collect::<String>();
    stream.push_str("data: [DONE]\n\n");
    ([("content-type", "text/event-stream")], stream).into_response()
}

#[tokio::test]
async fn desktop_keeps_the_full_input_until_it_crosses_the_input_budget() {
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(responses))
            .layer(axum::extract::DefaultBodyLimit::max(4 * 1024 * 1024))
            .with_state(log.clone()),
    )
    .await;
    let runtime = AiRuntime::default();
    for (budget, estimate) in [
        (28_672, 24_853),
        (28_672, 28_672),
        (922_000, 40_687),
        (28_672, 28_673),
        (922_000, 922_000),
        (922_000, 922_001),
    ] {
        let mut cfg = config(&url, "responses_compatible");
        cfg.provider_managed_limits = true;
        cfg.output_reserve_tokens = if budget == 922_000 { 128_000 } else { 4096 };
        cfg.context_window_tokens = budget + cfg.output_reserve_tokens;
        cfg.responses_compaction_threshold = None;
        let mut req = cfg.to_model_request(
            json!([user_text_item("history"),{"role":"assistant","content":""},user_text_item("current goal")]),
            vec![],
        );
        assert_eq!(req.responses_compaction_threshold, None);
        let base = crate::turn::budget::estimated_input_tokens(&req).unwrap();
        let original = "x".repeat(3 * (estimate - base));
        req.input[1]["content"] = json!(original);
        assert_eq!(
            crate::turn::budget::estimated_input_tokens(&req).unwrap(),
            estimate
        );
        let step = AiSingleStepRequest::new(req, AiRuntimeOptions::for_conversation("budget"));
        let AiSingleStepOutcome::Final(answer) = runtime.execute_once(step).await.unwrap() else {
            panic!("expected answer")
        };
        let requests = std::mem::take(&mut *log.lock().unwrap());
        if estimate <= budget {
            assert_eq!(requests.len(), 1);
            assert_eq!(answer.request_input_items[1]["content"], original);
            assert!(answer.usage.unwrap().get("compaction_usage").is_none());
        } else {
            assert!(requests.len() > 1);
            assert_eq!(
                answer.request_input_items[0]["_meta"]["chatos_compaction"],
                true
            );
        }
        assert_eq!(
            answer.request_input_items.last().unwrap()["content"],
            "current goal"
        );
    }
    server.abort();
}

#[tokio::test]
async fn compatible_responses_compacts_in_process_while_chat_tools_survive_checkpoint() {
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(responses))
            .route("/chat/completions", post(chat))
            .with_state(log.clone()),
    )
    .await;
    let runner = ContextualTurnRunner::new(AiRuntime::default(), None);
    let cfg = config(&url, "responses_compatible");
    let mut request = ContextualTurnRequest::from_model_config(
        &cfg,
        AiRuntimeOptions::for_conversation("A"),
        vec![
            json!({"role":"system","content":"preserve this rule"}),
            user_text_item("old turn"),
            json!({"role":"assistant","content":"x".repeat(9000)}),
            user_text_item("current request"),
        ],
    );
    request.model_request.thinking_level = Some("high".into());
    request.model_request.tools =
        vec![json!({"type":"function","name":"read","parameters":{"type":"object"}})];
    let chat_cfg = config(&url, "deepseek_chat");
    let mut direct = ContextualTurnRequest::from_model_config(
        &chat_cfg,
        AiRuntimeOptions::for_conversation("B"),
        vec![user_text_item("read two files")],
    );
    direct.model_request.tools = request.model_request.tools.clone();
    let (a, b) = tokio::join!(
        runner.execute_once(request, 1, "initial", 1),
        runner.execute_once(direct, 1, "initial", 1)
    );
    let AiSingleStepOutcome::Final(result) = a.unwrap() else {
        panic!("expected compacted answer")
    };
    assert_eq!(result.content, "answer");
    assert_eq!(result.usage.as_ref().unwrap()["input_tokens"], 200);
    assert_eq!(result.usage.unwrap()["compaction_usage"]["requests"], 1);
    assert_eq!(
        result.request_input_items[0]["content"],
        "preserve this rule"
    );
    assert_eq!(
        result.request_input_items[1]["_meta"]["chatos_compaction"],
        true
    );
    assert_eq!(
        result.request_input_items.last().unwrap()["content"],
        "current request"
    );
    {
        let records = log.lock().unwrap();
        let auxiliary = records.iter().find(|v| v["stream"] == false).unwrap();
        assert!(auxiliary.get("tools").is_none() && auxiliary.get("reasoning").is_none());
        let main = records
            .iter()
            .find(|v| v["stream"] == true && v.get("input").is_some())
            .unwrap();
        assert!(main["input"].to_string().contains("two files"));
        assert!(!main["input"].to_string().contains("_meta"));
        assert!(main["tools"].is_array());
    }
    let AiSingleStepOutcome::ToolCommand {
        response,
        tool_calls,
    } = b.unwrap()
    else {
        panic!("expected calls")
    };
    assert_eq!(tool_calls[0]["function"]["arguments"], r#"{"file":"a"}"#);
    assert_eq!(tool_calls[1]["id"], "b");
    let usage = crate::extract_usage_snapshot(response.usage.as_ref().unwrap());
    assert_eq!(
        (usage.input_tokens, usage.cached_tokens, usage.output_tokens),
        (36, 5, 14)
    );
    let saved = serde_json::to_vec(&response).unwrap();
    let restored: crate::AiRuntimeResult = serde_json::from_slice(&saved).unwrap();
    let mut history = crate::append_responses_history_items(
        Value::Array(restored.request_input_items),
        &restored.response_output_items,
        &[
            json!({"type":"function_call_output","call_id":"a","output":"one"}),
            json!({"type":"function_call_output","call_id":"b","output":"two"}),
        ],
    );
    history.as_array_mut().unwrap().splice(
        ..0,
        [
            user_text_item("old"),
            json!({"role":"assistant","content":"y".repeat(9000)}),
        ],
    );
    let next = chat_cfg.to_model_request(history, vec![json!({"type":"function","name":"read"})]);
    let result = AiRuntime::default()
        .execute_once(AiSingleStepRequest::new(
            next,
            AiRuntimeOptions::for_conversation("B"),
        ))
        .await
        .unwrap();
    let AiSingleStepOutcome::Final(result) = result else {
        panic!("expected final answer")
    };
    assert_eq!(result.content, "done");
    let records = log.lock().unwrap();
    let payload = records.last().unwrap();
    assert_eq!(payload["tools"][0]["function"]["name"], "read");
    assert_eq!(
        payload["messages"][2]["reasoning_content"],
        "provider state"
    );
    assert_eq!(payload["messages"][2]["tool_calls"][1]["id"], "b");
    assert_eq!(payload["messages"][3]["tool_call_id"], "a");
    assert_eq!(payload["messages"][4]["tool_call_id"], "b");
    assert_eq!(records.len(), 5);
    server.abort();
}

#[tokio::test]
async fn incomplete_or_malformed_tool_streams_never_release_a_call() {
    for finish in [None, Some("length"), Some("tool_calls")] {
        let body = json!({"choices":[{"delta":{"tool_calls":[{"index":0,"id":"unsafe","function":{"name":"write","arguments":"{"}}]},"finish_reason":finish}]});
        let (url, server) = start_request_test_server(
            Router::new().route("/chat/completions", post(move || async move { Json(body) })),
        )
        .await;
        let req = config(&url, "chat_compatible").to_model_request(json!("hello"), vec![]);
        let outcome = AiRuntime::default()
            .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
            .await
            .unwrap();
        assert!(matches!(
            outcome,
            AiSingleStepOutcome::Failed { .. } | AiSingleStepOutcome::Retry { .. }
        ));
        server.abort();
    }
}

#[tokio::test]
async fn oversized_current_input_never_consumes_output_reserve_or_dispatches() {
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(responses))
            .with_state(log.clone()),
    )
    .await;
    let req = config(&url, "responses_compatible")
        .to_model_request(json!([user_text_item("x".repeat(22000))]), vec![]);
    let outcome = AiRuntime::default()
        .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
        .await
        .unwrap();
    assert!(
        matches!(outcome,AiSingleStepOutcome::Failed{ref error} if error.contains("context budget"))
    );
    assert!(log.lock().unwrap().is_empty());
    server.abort();
}

#[tokio::test]
async fn unverified_responses_never_relies_on_ignored_compaction_fields() {
    async fn accepting(State(log): State<Requests>, Json(body): Json<Value>) -> Json<Value> {
        log.lock().unwrap().push(body);
        Json(
            json!({"status":"completed","output_text":"ok","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}]}),
        )
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(accepting))
            .with_state(log.clone()),
    )
    .await;
    for provider in [
        "deepseek_responses",
        "deepseek",
        "openai_compatible",
        "openai_responses",
        "gpt",
    ] {
        let mut req =
            config(&url, provider).to_model_request(json!([user_text_item("small")]), vec![]);
        req.thinking_level = Some("high".to_owned());
        let outcome = AiRuntime::default()
            .execute_once(AiSingleStepRequest::new(
                req,
                AiRuntimeOptions::for_conversation("chat"),
            ))
            .await
            .unwrap();
        assert!(matches!(outcome, AiSingleStepOutcome::Final(_)));
    }
    let calls = log.lock().unwrap();
    assert_eq!(calls.len(), 5);
    for small in &calls[..3] {
        assert!(small.get("context_management").is_none());
        assert!(small.get("include").is_none());
        assert!(small.get("prompt_cache_key").is_none());
        assert!(small.pointer("/reasoning/summary").is_none());
    }
    for upstream in &calls[3..] {
        assert_eq!(upstream["context_management"][0]["compact_threshold"], 2200);
        assert_eq!(upstream["prompt_cache_key"], "chatos:chat");
    }
    server.abort();
}

#[tokio::test]
async fn bad_summary_never_starts_the_main_inference() {
    async fn empty(State(log): State<Requests>, Json(body): Json<Value>) -> Json<Value> {
        log.lock().unwrap().push(body);
        Json(
            json!({"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[]}),
        )
    }
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/responses", post(empty))
            .with_state(log.clone()),
    )
    .await;
    let req=config(&url,"responses_compatible").to_model_request(json!([user_text_item("old"),{"role":"assistant","content":"z".repeat(9600)},user_text_item("current")]),vec![]);
    let outcome = AiRuntime::default()
        .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
        .await
        .unwrap();
    assert!(matches!(outcome, AiSingleStepOutcome::Failed { .. }));
    assert_eq!(log.lock().unwrap().len(), 1);
    assert_eq!(log.lock().unwrap()[0]["stream"], false);
    server.abort();
}

#[tokio::test]
async fn compaction_can_be_cancelled_without_releasing_a_result() {
    let started = Arc::new(tokio::sync::Notify::new());
    let notify = started.clone();
    let (url, server) = start_request_test_server(Router::new().route(
        "/responses",
        post(move || async move {
            notify.notify_one();
            std::future::pending::<String>().await
        }),
    ))
    .await;
    let req=config(&url,"responses_compatible").to_model_request(json!([user_text_item("old"),{"role":"assistant","content":"z".repeat(9600)},user_text_item("current")]),vec![]);
    let token = tokio_util::sync::CancellationToken::new();
    let options = AiRuntimeOptions::default().with_abort_token(Some(token.clone()));
    let pending = tokio::spawn(async move {
        AiRuntime::default()
            .execute_once(AiSingleStepRequest::new(req, options))
            .await
    });
    tokio::time::timeout(std::time::Duration::from_secs(3), started.notified())
        .await
        .unwrap();
    token.cancel();
    let outcome = tokio::time::timeout(std::time::Duration::from_secs(3), pending)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert!(matches!(outcome, AiSingleStepOutcome::Cancelled));
    server.abort();
}

#[tokio::test]
async fn consecutive_compactions_preserve_the_latest_parallel_batch_and_user_goal() {
    let log = Requests::default();
    let (url, server) = start_request_test_server(
        Router::new()
            .route("/chat/completions", post(chat))
            .with_state(log.clone()),
    )
    .await;
    let cfg = config(&url, "deepseek_chat");
    let mut history = vec![user_text_item("inspect the project")];
    for batch in 1..=3 {
        let latest = vec![
            json!({"type":"reasoning","content":[{"type":"reasoning_text","text":format!("state {batch}")}]}),
            json!({"type":"function_call","call_id":format!("a{batch}"),"name":"read","arguments":"{}"}),
            json!({"type":"function_call","call_id":format!("b{batch}"),"name":"read","arguments":"{}"}),
            json!({"type":"function_call_output","call_id":format!("b{batch}"),"output":"x".repeat(7400)}),
            json!({"type":"function_call_output","call_id":format!("a{batch}"),"output":"result"}),
            json!({"role":"developer","content":"keep working"}),
        ];
        history.extend(latest.clone());
        let req = cfg.to_model_request(Value::Array(history), vec![]);
        let outcome = AiRuntime::default()
            .execute_once(AiSingleStepRequest::new(req, AiRuntimeOptions::default()))
            .await
            .unwrap();
        let AiSingleStepOutcome::Final(result) = outcome else {
            panic!("expected a complete response at batch {batch}")
        };
        history = result.request_input_items;
        assert_eq!(history[0]["content"], "inspect the project");
        assert!(history.ends_with(&latest));
        let summaries = history
            .iter()
            .filter(|v| v.pointer("/_meta/chatos_compaction").is_some())
            .count();
        assert_eq!(summaries, usize::from(batch > 1));
        let records = log.lock().unwrap();
        let messages = records.last().unwrap()["messages"].as_array().unwrap();
        let assistant = messages.iter().find(|v| v["role"] == "assistant").unwrap();
        assert_eq!(assistant["reasoning_content"], format!("state {batch}"));
        assert_eq!(assistant["tool_calls"].as_array().unwrap().len(), 2);
        assert_eq!(messages.iter().filter(|v| v["role"] == "tool").count(), 2);
    }
    let records = log.lock().unwrap();
    assert_eq!(records.len(), 5);
    assert!(records[3]["messages"]
        .to_string()
        .contains("earlier context"));
    assert!(!records[3]["messages"].to_string().contains("state 2"));
    server.abort();
}
