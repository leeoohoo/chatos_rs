// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn transient_failure_is_returned_as_queue_retry() {
    let ai = test_ai(
        vec![error(
            StatusCode::SERVICE_UNAVAILABLE,
            "service unavailable",
        )],
        3,
    )
    .await;
    let state =
        test_state(spec(vec!["input".to_string()], 512), contract()).expect("pipeline state");
    let (outcome, _, result) = state.execute_one(&ai, 1).await.expect("model step");

    assert!(matches!(
        outcome,
        AiSingleStepOutcome::Retry {
            next_model_attempt: 2,
            ..
        }
    ));
    assert!(result.is_none());
}

#[tokio::test]
async fn empty_upstream_stream_is_returned_as_queue_retry() {
    let ai = test_ai(
        vec![TestResponse {
            status: StatusCode::OK,
            body: String::new(),
        }],
        3,
    )
    .await;
    let state =
        test_state(spec(vec!["input".to_string()], 512), contract()).expect("pipeline state");
    let (outcome, _, result) = state.execute_one(&ai, 1).await.expect("model step");

    assert!(
        matches!(
            &outcome,
            AiSingleStepOutcome::Retry {
                next_model_attempt: 2,
                ..
            }
        ),
        "unexpected empty-stream outcome: {outcome:?}"
    );
    assert!(result.is_none());
}

#[tokio::test]
async fn repeated_empty_upstream_stream_splits_large_input_after_one_retry() {
    let ai = test_ai(
        vec![TestResponse {
            status: StatusCode::OK,
            body: String::new(),
        }],
        5,
    )
    .await;
    let state = test_state(spec(vec!["x".repeat(1_800)], 512), contract()).expect("pipeline state");
    let (outcome, state, result) = state.execute_one(&ai, 2).await.expect("model step");

    assert!(
        matches!(outcome, AiSingleStepOutcome::Continue { ref reason, .. } if reason == "summary_transient_split")
    );
    assert_eq!(state.effective_token_limit, 256);
    assert!(state.chunk_count > 1);
    assert!(result.is_none());
}

#[tokio::test]
async fn empty_stream_keeps_splitting_past_context_overflow_retry_cap() {
    let ai = test_ai(
        vec![TestResponse {
            status: StatusCode::OK,
            body: String::new(),
        }],
        5,
    )
    .await;
    let mut state =
        test_state(spec(vec!["x".repeat(1_800)], 512), contract()).expect("pipeline state");
    state.transient_split_count = MAX_OVERFLOW_RETRIES;

    let (outcome, state, result) = state.execute_one(&ai, 2).await.expect("model step");

    assert!(
        matches!(outcome, AiSingleStepOutcome::Continue { ref reason, .. } if reason == "summary_transient_split")
    );
    assert_eq!(state.effective_token_limit, 256);
    assert_eq!(state.transient_split_count, MAX_OVERFLOW_RETRIES + 1);
    assert!(result.is_none());
}

#[tokio::test]
async fn exhausted_transient_retries_split_large_input_before_failing_job() {
    let ai = test_ai(
        vec![error(
            StatusCode::SERVICE_UNAVAILABLE,
            "stream closed before response.completed",
        )],
        2,
    )
    .await;
    let state = test_state(spec(vec!["x".repeat(1_800)], 512), contract()).expect("pipeline state");
    let (outcome, state, result) = state.execute_one(&ai, 3).await.expect("model step");

    assert!(
        matches!(outcome, AiSingleStepOutcome::Continue { ref reason, .. } if reason == "summary_transient_split")
    );
    assert_eq!(state.effective_token_limit, 256);
    assert!(state.chunk_count > 1);
    assert!(result.is_none());
}

#[tokio::test]
async fn exhausted_transient_retries_do_not_split_small_input() {
    let ai = test_ai(
        vec![error(
            StatusCode::SERVICE_UNAVAILABLE,
            "service unavailable",
        )],
        2,
    )
    .await;
    let state =
        test_state(spec(vec!["input".to_string()], 512), contract()).expect("pipeline state");
    let (outcome, _, result) = state.execute_one(&ai, 3).await.expect("model step");

    assert!(matches!(outcome, AiSingleStepOutcome::Failed { .. }));
    assert!(result.is_none());
}
