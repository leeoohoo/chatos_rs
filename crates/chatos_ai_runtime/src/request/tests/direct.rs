// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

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
