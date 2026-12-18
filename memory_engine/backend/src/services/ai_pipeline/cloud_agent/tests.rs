// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::super::CHUNK_TEST_CAPACITY;
use std::collections::VecDeque;
use std::sync::Arc;

use axum::body::Body;
use axum::extract::State;
use axum::http::{header, Response, StatusCode};
use axum::routing::post;
use axum::Router;
use tokio::sync::Mutex;

use super::*;

#[derive(Clone)]
struct TestResponse {
    status: StatusCode,
    body: String,
}

async fn model_response(
    State(responses): State<Arc<Mutex<VecDeque<TestResponse>>>>,
) -> Response<Body> {
    let response = responses
        .lock()
        .await
        .pop_front()
        .expect("test model response is configured");
    Response::builder()
        .status(response.status)
        .header(header::CONTENT_TYPE, "text/event-stream")
        .body(Body::from(response.body))
        .expect("test response")
}

async fn test_ai(responses: Vec<TestResponse>, max_retries: usize) -> AiClient {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind test model server");
    let address = listener.local_addr().expect("test model address");
    let state = Arc::new(Mutex::new(VecDeque::from(responses)));
    tokio::spawn(async move {
        axum::serve(
            listener,
            Router::new()
                .route("/responses", post(model_response))
                .with_state(state),
        )
        .await
        .expect("test model server");
    });
    AiClient::for_test(format!("http://{address}"), max_retries)
}

fn success(text: &str) -> TestResponse {
    payload_response(serde_json::json!({
        "schema_version":"memory_payload_v1",
        "scope":{
            "kind":"thread",
            "subject_id":"agent:test",
            "project_partition_key":"__none__"
        },
        "current_goal":null,
        "completed":[],
        "decisions":[],
        "open_items":[{
            "fact_id":"model-local",
            "fact_key":"memory.test",
            "value":text,
            "status":"active",
            "supersedes":[],
            "source_refs":["source-1"],
            "observed_at":null,
            "confidence":"model_inference"
        }],
        "blockers":[],
        "artifacts":[],
        "constraints":[],
        "stable_preferences":[],
        "uncertainties":[]
    }))
}

fn empty_success() -> TestResponse {
    payload_response(serde_json::json!({
        "schema_version":"memory_payload_v1",
        "scope":{
            "kind":"thread",
            "subject_id":"agent:test",
            "project_partition_key":"__none__"
        },
        "current_goal":null,
        "completed":[],
        "decisions":[],
        "open_items":[],
        "blockers":[],
        "artifacts":[],
        "constraints":[],
        "stable_preferences":[],
        "uncertainties":[]
    }))
}

fn payload_response(payload: serde_json::Value) -> TestResponse {
    let payload = payload.to_string();
    TestResponse {
        status: StatusCode::OK,
        body: format!(
            "data: {{\"type\":\"response.output_text.delta\",\"delta\":{text}}}\n\ndata: {{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",\"output\":[]}}}}\n\n",
            text = serde_json::to_string(&payload).expect("encode response text")
        ),
    }
}

fn error(status: StatusCode, message: &str) -> TestResponse {
    TestResponse {
        status,
        body: serde_json::json!({"error": {"message": message}}).to_string(),
    }
}

fn spec(items: Vec<String>, token_limit: i64) -> CloudSummaryPipelineSpec {
    CloudSummaryPipelineSpec {
        pipeline_revision: "test-pipeline-v1".to_string(),
        prompt_title: "test".to_string(),
        managed_prompt: Some("prompt".to_string()),
        leaf_directive: "leaf".to_string(),
        merge_directive: "merge".to_string(),
        token_limit,
        split_oversized_items: true,
        log_label: "test".to_string(),
        items: items
            .into_iter()
            .map(|item| format!("[source_ref=source-1]\n{item}"))
            .collect(),
        resume: Value::Null,
    }
}

fn test_state(
    spec: CloudSummaryPipelineSpec,
    contract: crate::models::structured_payload::MemoryPayloadContract,
) -> Result<CloudSummaryPipelineState, String> {
    CloudSummaryPipelineState::new(
        spec,
        contract,
        crate::services::model_budget::test_budget(100_000),
    )
}

fn contract() -> crate::models::structured_payload::MemoryPayloadContract {
    crate::models::structured_payload::MemoryPayloadContract {
        generation_id: "generation-1".to_string(),
        scope_kind: "thread".to_string(),
        subject_id: "agent:test".to_string(),
        project_partition_key: Some("__none__".to_string()),
        source_refs: vec!["source-1".to_string()],
        supersession_candidates: Vec::new(),
        allow_empty_facts: false,
        omit_current_goal: false,
    }
}

mod retries;

#[tokio::test]
async fn single_chunk_finishes_in_one_model_step() {
    let ai = test_ai(vec![success("final summary")], 2).await;
    let state =
        test_state(spec(vec!["short input".to_string()], 512), contract()).expect("pipeline state");
    let (outcome, state, result) = state.execute_one(&ai, 1).await.expect("model step");

    assert!(matches!(outcome, AiSingleStepOutcome::Final(_)));
    assert_eq!(
        result.expect("summary result").text,
        "memory.test: final summary"
    );
    assert_eq!(state.chunk_count, 1);
}

#[tokio::test]
async fn multiple_leaf_steps_are_merged_before_final() {
    let ai = test_ai(
        vec![
            success("partial-a"),
            success("partial-b"),
            success("merged"),
        ],
        2,
    )
    .await;
    let items = vec!["a".repeat(1_500), "b".repeat(1_500)];
    let mut state = test_state(spec(items, 512), contract()).expect("pipeline state");

    for expected_reason in ["summary_pipeline_progress", "summary_merge_round"] {
        let (outcome, next, result) = state.execute_one(&ai, 1).await.expect("model step");
        assert!(
            matches!(outcome, AiSingleStepOutcome::Continue { ref reason, .. } if reason == expected_reason)
        );
        assert!(result.is_none());
        state = next;
    }
    let (outcome, state, result) = state.execute_one(&ai, 1).await.expect("merge step");
    assert!(matches!(outcome, AiSingleStepOutcome::Final(_)));
    assert_eq!(result.expect("merged result").text, "memory.test: merged");
    assert_eq!(state.merge_round, 1);
}

#[tokio::test]
async fn one_oversized_tool_output_completes_all_chunks_and_merge_rounds() {
    let responses = (0..128)
        .map(|index| success(format!("summary-{index}").as_str()))
        .collect::<Vec<_>>();
    let ai = test_ai(responses, 2).await;
    let oversized = format!(
        "[tool_result]\n{}",
        serde_json::json!({
            "call_id": "call-oversized",
            "detail": "large output ".repeat(1_200),
            "conclusion": "unique conclusion"
        })
    );
    let mut state = test_state(spec(vec![oversized], 512), contract()).expect("pipeline state");
    assert!(state.groups.len() > 1);

    for _ in 0..128 {
        let (outcome, next, result) = state.execute_one(&ai, 1).await.expect("model step");
        state = next;
        match outcome {
            AiSingleStepOutcome::Final(_) => {
                assert!(result.expect("oversized result").text.contains("summary-"));
                assert!(state.merge_round > 0);
                return;
            }
            AiSingleStepOutcome::Continue { .. } => {}
            other => panic!("oversized pipeline did not complete: {other:?}"),
        }
    }
    panic!("oversized pipeline exceeded the bounded test step budget");
}

#[tokio::test]
async fn trivial_input_can_complete_with_no_durable_facts() {
    let ai = test_ai(vec![empty_success()], 2).await;
    let mut payload_contract = contract();
    payload_contract.allow_empty_facts = true;
    let state = test_state(
        spec(vec!["[role=system]\ntest".to_string()], 512),
        payload_contract,
    )
    .expect("pipeline state");

    let (outcome, _, result) = state.execute_one(&ai, 1).await.expect("model step");

    assert!(matches!(outcome, AiSingleStepOutcome::Final(_)));
    let result = result.expect("no-op summary result");
    assert!(result.text.is_empty());
    assert_eq!(
        crate::models::structured_payload::durable_fact_count(&result.structured_payload),
        Ok(0)
    );
}

#[tokio::test]
async fn malformed_or_forbidden_empty_payload_uses_bounded_model_retry() {
    let ai = test_ai(vec![empty_success()], 2).await;
    let state =
        test_state(spec(vec!["input".to_string()], 512), contract()).expect("pipeline state");

    let (outcome, _, result) = state.execute_one(&ai, 1).await.expect("model step");

    assert!(matches!(
        outcome,
        AiSingleStepOutcome::Retry {
            ref retry_kind,
            next_model_attempt: 2,
            ..
        } if retry_kind == "memory_payload_validation"
    ));
    assert!(result.is_none());
}

#[tokio::test]
async fn malformed_payload_fails_after_validation_retry_budget_is_exhausted() {
    let ai = test_ai(vec![empty_success()], 2).await;
    let state =
        test_state(spec(vec!["input".to_string()], 512), contract()).expect("pipeline state");

    let (outcome, _, result) = state.execute_one(&ai, 3).await.expect("model step");

    assert!(matches!(
        outcome,
        AiSingleStepOutcome::Failed { ref error }
            if error.contains("validation exhausted 2 retries")
    ));
    assert!(result.is_none());
}

#[tokio::test]
async fn context_overflow_halves_limit_and_persists_continuation() {
    let ai = test_ai(
        vec![error(StatusCode::BAD_REQUEST, "context_length_exceeded")],
        2,
    )
    .await;
    let state = test_state(spec(vec!["x".repeat(600)], 512), contract()).expect("pipeline state");
    let (outcome, state, result) = state.execute_one(&ai, 1).await.expect("model step");

    assert!(
        matches!(outcome, AiSingleStepOutcome::Continue { ref reason, .. } if reason == "summary_context_overflow")
    );
    assert_eq!(state.effective_token_limit, 256);
    assert_eq!(state.overflow_retry_count, 1);
    assert!(result.is_none());
}

#[test]
fn merge_without_progress_fails_without_another_model_request() {
    let mut state =
        test_state(spec(vec!["input".to_string()], 512), contract()).expect("pipeline state");
    state.phase = PipelinePhase::Merge;
    state.groups = vec![vec!["a".to_string(), "b".to_string()]];
    state.cursor = 1;
    state.next = vec!["a".repeat(600), "b".repeat(600)];
    state.groups = vec![vec!["a".into()], vec!["b".into()]];
    state.cursor = state.groups.len();

    let (outcome, _, result) = state
        .continue_or_finish("test")
        .expect("terminal pipeline result");
    assert!(
        matches!(outcome, AiSingleStepOutcome::Failed { ref error } if error.contains("made no progress"))
    );
    assert!(result.is_none());
}

#[test]
fn state_survives_serde_roundtrip() {
    let state = test_state(
        spec(vec!["a".repeat(300), "b".repeat(300)], CHUNK_TEST_CAPACITY),
        contract(),
    )
    .expect("pipeline state");
    let encoded = serde_json::to_value(&state).expect("encode state");
    let decoded =
        serde_json::from_value::<CloudSummaryPipelineState>(encoded).expect("decode state");
    assert_eq!(decoded, state);

    let mut legacy = serde_json::to_value(&state).expect("encode legacy state");
    legacy
        .as_object_mut()
        .expect("state object")
        .remove("transient_split_count");
    let decoded_legacy =
        serde_json::from_value::<CloudSummaryPipelineState>(legacy).expect("decode legacy state");
    assert_eq!(decoded_legacy, state);
}

#[test]
fn every_oversized_leaf_chunk_keeps_a_frozen_source_ref() {
    let state = test_state(
        spec(vec!["超大工具输出".repeat(400)], CHUNK_TEST_CAPACITY),
        contract(),
    )
    .expect("pipeline state");

    assert!(state.groups.len() > 1);
    for group in &state.groups {
        assert!(group.iter().all(|item| item.contains("source-1")));
        let group_contract = state
            .payload_contract_for_group(group)
            .expect("every chunk remains attributable");
        assert_eq!(group_contract.source_refs, vec!["source-1"]);
    }
}

#[test]
fn group_contract_keeps_only_visible_supersession_candidates() {
    let mut payload_contract = contract();
    payload_contract.supersession_candidates =
        vec!["fact-visible".to_string(), "fact-hidden".to_string()];
    let state =
        test_state(spec(vec!["input".to_string()], 512), payload_contract).expect("pipeline state");
    let group = vec!["[id=source-1]\n{\"supersedes\":[\"fact-visible\"]}".to_string()];

    let contract = state
        .payload_contract_for_group(group.as_slice())
        .expect("group contract");

    assert_eq!(contract.supersession_candidates, vec!["fact-visible"]);
}
