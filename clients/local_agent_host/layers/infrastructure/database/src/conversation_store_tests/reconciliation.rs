// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn terminal_runs_reconcile_turns_and_assistant_messages() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create(&storage, "conversation-success").await;
    let success_turn = turn("conversation-success", 1, "success");
    start(&storage, &success_turn, 2_000)
        .await
        .expect("start success Turn");
    let claim = storage
        .claim_next_run(
            &idempotency("claim-success"),
            "user-1",
            "worker-1",
            "token-success",
            3_000,
            13_000,
            "event-claim-success",
        )
        .await
        .expect("claim")
        .expect("claimed Run");
    storage
        .apply_transition(
            &idempotency("complete-success"),
            &chatos_local_agent_ports::RunTransition {
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::Succeeded,
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: None,
                clear_continuation_input: true,
                terminal_outcome: Some(json!({"answer": "done"})),
                event_id: "event-success".to_string(),
                event_type: "run_succeeded".to_string(),
                event_payload: json!({"answer": "done"}),
                occurred_at_unix_ms: 4_000,
            },
        )
        .await
        .expect("complete Run");
    let succeeded = storage
        .get_conversation("user-1", "conversation-success")
        .await
        .expect("get success conversation")
        .expect("success conversation");
    assert_eq!(succeeded.conversation.version, 3);
    assert_eq!(
        succeeded.turns[0].status,
        LocalConversationTurnStatus::Succeeded
    );
    assert_eq!(succeeded.messages.len(), 2);
    assert_eq!(
        succeeded.messages[1].role,
        LocalConversationMessageRole::Assistant
    );
    assert_eq!(succeeded.messages[1].content, json!({"answer": "done"}));

    create(&storage, "conversation-cancel").await;
    let cancel_turn = turn("conversation-cancel", 1, "cancel");
    let started = start(&storage, &cancel_turn, 5_000)
        .await
        .expect("start cancelled Turn");
    storage
        .cancel_run(
            &idempotency("cancel-run"),
            &started.run.run_id,
            Some(started.run.version),
            "user cancelled",
            "event-cancel",
            6_000,
        )
        .await
        .expect("cancel Run");
    let cancelled = storage
        .get_conversation("user-1", "conversation-cancel")
        .await
        .expect("get cancelled conversation")
        .expect("cancelled conversation");
    assert_eq!(cancelled.conversation.version, 3);
    assert_eq!(
        cancelled.turns[0].status,
        LocalConversationTurnStatus::Cancelled
    );
    assert_eq!(cancelled.messages.len(), 1);

    create(&storage, "conversation-failure").await;
    let failure_turn = turn("conversation-failure", 1, "failure");
    start(&storage, &failure_turn, 7_000)
        .await
        .expect("start failed Turn");
    let claim = storage
        .claim_next_run(
            &idempotency("claim-failure"),
            "user-1",
            "worker-1",
            "token-failure",
            8_000,
            18_000,
            "event-claim-failure",
        )
        .await
        .expect("claim")
        .expect("claimed Run");
    storage
        .apply_transition(
            &idempotency("complete-failure"),
            &chatos_local_agent_ports::RunTransition {
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::Failed,
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: None,
                clear_continuation_input: true,
                terminal_outcome: Some(json!({"error": "provider rejected request"})),
                event_id: "event-failure".to_string(),
                event_type: "run_failed".to_string(),
                event_payload: json!({"error": "provider rejected request"}),
                occurred_at_unix_ms: 9_000,
            },
        )
        .await
        .expect("fail Run");
    let failed = storage
        .get_conversation("user-1", "conversation-failure")
        .await
        .expect("get failed conversation")
        .expect("failed conversation");
    assert_eq!(failed.conversation.version, 3);
    assert_eq!(failed.turns[0].status, LocalConversationTurnStatus::Failed);
    assert_eq!(failed.messages.len(), 2);
    assert_eq!(
        failed.messages[1].role,
        LocalConversationMessageRole::Assistant
    );
    assert_eq!(
        failed.messages[1].content,
        json!({"error": "provider rejected request"})
    );
    assert_eq!(
        failed.messages[1].metadata,
        json!({"run_id": "run-failure", "terminal_status": "failed"})
    );
}

#[tokio::test]
async fn expired_main_chat_model_claim_keeps_turn_running_and_requeues() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create(&storage, "conversation-interrupted").await;
    let interrupted_turn = turn("conversation-interrupted", 1, "interrupted");
    start(&storage, &interrupted_turn, 2_000)
        .await
        .expect("start interrupted Turn");
    storage
        .claim_next_run(
            &idempotency("claim-interrupted"),
            "user-1",
            "worker-1",
            "token-interrupted",
            3_000,
            4_000,
            "event-claim-interrupted",
        )
        .await
        .expect("claim")
        .expect("claimed Run");

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 4_001)
            .await
            .expect("recover interrupted claim"),
        1
    );
    let recovered_run = storage
        .get_run(&interrupted_turn.run_id)
        .await
        .expect("get recovered Run")
        .expect("recovered Run");
    assert_eq!(recovered_run.status, LocalAgentRunStatus::ModelReady);
    assert_eq!(recovered_run.iteration, 0);

    let recovered = storage
        .get_conversation("user-1", "conversation-interrupted")
        .await
        .expect("get recovered conversation")
        .expect("recovered conversation");
    assert_eq!(
        recovered.turns[0].status,
        LocalConversationTurnStatus::Running
    );
    assert_eq!(recovered.messages.len(), 1);
}

#[tokio::test]
async fn startup_recovery_repairs_stranded_main_chat_turn() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create(&storage, "conversation-stranded").await;
    let stranded_turn = turn("conversation-stranded", 1, "stranded");
    start(&storage, &stranded_turn, 2_000)
        .await
        .expect("start stranded Turn");
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'needs_review', terminal_outcome_json = $1, \
         version = version + 1, updated_at_unix_ms = $2 WHERE run_id = $3",
    )
    .bind(
        json!({
            "status": "needs_review",
            "reason_code": "execution_interrupted",
            "error": "result unknown"
        })
        .to_string(),
    )
    .bind(3_000_i64)
    .bind(&stranded_turn.run_id)
    .execute(&storage.pool)
    .await
    .expect("strand Run");

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 4_000)
            .await
            .expect("repair stranded Turn"),
        1
    );
    let repaired = storage
        .get_conversation("user-1", "conversation-stranded")
        .await
        .expect("get repaired conversation")
        .expect("repaired conversation");
    assert_eq!(
        repaired.turns[0].status,
        LocalConversationTurnStatus::Failed
    );
    assert_eq!(repaired.messages.len(), 2);
    assert_eq!(repaired.messages[1].content["error"], "result unknown");

    let reviewed_run = storage
        .get_run(&stranded_turn.run_id)
        .await
        .expect("get reviewed Run")
        .expect("reviewed Run");
    let cancelled = storage
        .cancel_conversation_turn(
            &idempotency("cancel-reviewed-turn"),
            &CancelConversationTurnCommand {
                owner_user_id: "user-1".to_string(),
                conversation_id: "conversation-stranded".to_string(),
                expected_conversation_version: repaired.conversation.version,
                turn_id: stranded_turn.turn_id.clone(),
                expected_run_version: Some(reviewed_run.version),
                reason: "discard stale interrupted response".to_string(),
            },
            "event-cancel-reviewed-turn",
            5_000,
        )
        .await
        .expect("cancel reviewed Turn");
    assert_eq!(cancelled.run.status, LocalAgentRunStatus::Cancelled);
    let after_cancel = storage
        .get_conversation("user-1", "conversation-stranded")
        .await
        .expect("get cancelled conversation")
        .expect("cancelled conversation");
    assert_eq!(
        after_cancel.turns[0].status,
        LocalConversationTurnStatus::Failed
    );
    assert_eq!(after_cancel.messages.len(), 2);
}
