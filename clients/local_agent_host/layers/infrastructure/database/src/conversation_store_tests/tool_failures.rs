// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn expired_legacy_contact_run_projects_recovery_without_input_agent_id() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let mut contact = conversation("legacy-plugin-installer");
    contact.title = "插件安装助手".to_string();
    contact.resource = Some(LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Contact,
        resource_id: "plugin-installer".to_string(),
    });
    storage
        .create_conversation(&idempotency("create-legacy-contact"), &contact, 1_000)
        .await
        .unwrap();
    storage
        .configure_memory_projection("user-1", "chatos", 1_500)
        .await
        .unwrap();
    let initial = turn("legacy-plugin-installer", 1, "legacy-contact-recovery");
    storage
        .start_conversation_turn(
            &idempotency("start-legacy-contact"),
            &initial,
            &run(&initial, 2_000),
            "legacy-contact-started",
            2_000,
        )
        .await
        .unwrap();
    let claim = storage
        .claim_next_run(
            &idempotency("claim-legacy-contact"),
            "user-1",
            "worker-1",
            "legacy-contact-token",
            3_000,
            4_000,
            "legacy-contact-claimed",
        )
        .await
        .unwrap()
        .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
         side_effecting, status, result_json, error_text, version, claim_token, \
         claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) VALUES('legacy-contact-invocation', $1, 'legacy-contact-batch', \
         'legacy-contact-call', 'plugin_installer_install_npm', '{}', TRUE, \
         'needs_review', NULL, 'result unknown', 1, NULL, NULL, 3000, 3000)",
    )
    .bind(&claim.run.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 4_001)
            .await
            .expect("recover legacy Contact Run"),
        1
    );
    let recovered = storage
        .get_run(&initial.run_id)
        .await
        .unwrap()
        .expect("recovered Run");
    assert_eq!(recovered.status, LocalAgentRunStatus::NeedsReview);
    let turn = storage
        .get_conversation("user-1", "legacy-plugin-installer")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(turn.turns[0].status, LocalConversationTurnStatus::Failed);
    let payload: String =
        sqlx::query_scalar("SELECT payload_json FROM local_memory_outbox WHERE record_id LIKE $1")
            .bind(format!("assistant:{}:diagnostic:%", initial.run_id))
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    let payload: Value = serde_json::from_str(&payload).unwrap();
    assert_eq!(payload["metadata"]["agent_id"], "plugin-installer");
    assert_eq!(payload["metadata"]["agent_name"], "插件安装助手");
    assert_eq!(payload["metadata"]["thread_kind"], "agent_conversation");
}

async fn failed_turn_with_durable_tool() -> (PostgresClientStorage, StartConversationTurnCommand) {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create(&storage, "conversation-tool-recovery").await;
    let initial = turn("conversation-tool-recovery", 1, "tool-recovery");
    start(&storage, &initial, 2_000).await.expect("start Turn");
    let checkpoint = json!({"response":{"response_output_items":[{
        "type":"function_call",
        "call_id":"call-stage",
        "name":"stage_edit_batch",
        "arguments":"{}"
    }]}});
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'failed', iteration = 2, version = 4, \
        checkpoint_json = convert_to($1,'UTF8'), continuation_input_json = $2, terminal_outcome_json = $3 \
         WHERE run_id = $4",
    )
    .bind(serde_json::to_string(&checkpoint).unwrap())
    .bind(
        serde_json::to_string(&json!({
            "type":"guidance",
            "guidance":[{"message":"try again", "attachments":[]}]
        }))
        .unwrap(),
    )
    .bind(
        serde_json::to_string(&json!({
            "error":"status 400 Bad Request: No tool output found for function call call-stage",
            "detail":{"phase":"model_step"}
        }))
        .unwrap(),
    )
    .bind(&initial.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'failed' WHERE turn_id = $1")
        .bind(&initial.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
         side_effecting, status, result_json, error_text, version, claim_token, \
         claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) VALUES('invocation-stage', $1, 'batch-stage', 'call-stage', \
         'stage_edit_batch', '{}', TRUE, 'succeeded', $2, NULL, 3, NULL, NULL, 2500, 2600)",
    )
    .bind(&initial.run_id)
    .bind(r#"{"changed":true,"path":"plan.md"}"#)
    .execute(&storage.pool)
    .await
    .unwrap();

    (storage, initial)
}

#[tokio::test]
async fn superseded_tool_failure_cannot_reopen_or_block_a_new_turn() {
    let (storage, initial) = failed_turn_with_durable_tool().await;
    let newer = turn(&initial.conversation_id, 2, "newer");
    start(&storage, &newer, 2_800).await.unwrap();
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_000)
            .await
            .unwrap(),
        0
    );
    let claim = storage
        .claim_next_run(
            &idempotency("new-claim"),
            "user-1",
            "worker",
            "token",
            3_100,
            60_000,
            "claimed-new",
        )
        .await
        .unwrap()
        .expect("new turn remains claimable");
    assert_eq!(claim.run.run_id, newer.run_id);
    assert_eq!(
        storage
            .get_run(&initial.run_id)
            .await
            .unwrap()
            .unwrap()
            .status,
        LocalAgentRunStatus::Failed
    );
}

#[tokio::test]
async fn mismatched_resume_does_not_block_owner_initialization() {
    let (storage, initial) = failed_turn_with_durable_tool().await;
    sqlx::query("UPDATE local_agent_runs SET continuation_input_json = $1 WHERE run_id = $2")
        .bind(
            json!({
                "reason": "ask_user_submitted",
                "input": {"source": "ask_user", "tool_call_id": "absent"}
            })
            .to_string(),
        )
        .bind(&initial.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_000)
            .await
            .unwrap(),
        0
    );
    let run = storage.get_run(&initial.run_id).await.unwrap().unwrap();
    assert_eq!(run.status, LocalAgentRunStatus::Failed);
    assert!(run.terminal_outcome.is_some());
}

#[tokio::test]
async fn live_tool_failure_is_repaired_before_recording_the_transition_receipt() {
    let (storage, initial) = failed_turn_with_durable_tool().await;
    let run = storage.get_run(&initial.run_id).await.unwrap().unwrap();
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'model_running', claim_token = 'live', \
                 claim_until_unix_ms = 60000, terminal_outcome_json = NULL WHERE run_id = $1",
    )
    .bind(&initial.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'running' WHERE turn_id = $1")
        .bind(&initial.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    let failure = RunTransition {
        run_id: initial.run_id,
        claim_token: "live".into(),
        expected_version: run.version,
        expected_status: LocalAgentRunStatus::ModelRunning,
        next_status: LocalAgentRunStatus::Failed,
        next_model_attempt: 1,
        next_attempt_at_unix_ms: None,
        pending_tool_batch: None,
        tool_batch: None,
        checkpoint: None,
        clear_continuation_input: false,
        terminal_outcome: Some(json!({
            "reason_code":"missing_tool_output",
            "error":"供应商未收到工具结果",
            "detail":{"phase":"model_step"}
        })),
        event_id: "live-error".into(),
        event_type: "run_failed".into(),
        event_payload: json!({}),
        occurred_at_unix_ms: 3_000,
    };
    let command = idempotency("live-failure");
    let repaired = storage.apply_transition(&command, &failure).await.unwrap();
    assert_eq!(repaired.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(
        repaired.continuation_input.as_ref().unwrap()["invocations"][0]["call_id"],
        "call-stage"
    );
    assert_eq!(
        storage.apply_transition(&command, &failure).await.unwrap(),
        repaired
    );
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 4_000)
            .await
            .unwrap(),
        0
    );
}

#[tokio::test]
async fn idle_claim_does_not_repair_historical_failures() {
    let (storage, initial) = failed_turn_with_durable_tool().await;
    let claim = storage
        .claim_next_run(
            &idempotency("idle-claim"),
            "user-1",
            "worker",
            "token",
            3_100,
            60_000,
            "claimed-idle",
        )
        .await
        .unwrap();
    assert!(claim.is_none());
    assert_eq!(
        storage
            .get_run(&initial.run_id)
            .await
            .unwrap()
            .unwrap()
            .status,
        LocalAgentRunStatus::Failed
    );
}

#[tokio::test]
async fn missing_tool_output_failure_keeps_guidance_after_recovered_invocation() {
    let (storage, initial) = failed_turn_with_durable_tool().await;
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_000)
            .await
            .expect("recover missing output"),
        1
    );
    let recovered = storage
        .get_run(&initial.run_id)
        .await
        .unwrap()
        .expect("recovered Run");
    assert_eq!(recovered.status, LocalAgentRunStatus::ContinuationReady);
    assert!(recovered.terminal_outcome.is_none());
    let continuation = recovered.continuation_input.expect("tool continuation");
    assert_eq!(continuation["type"], "tool_results");
    assert_eq!(continuation["invocations"][0]["call_id"], "call-stage");
    assert_eq!(continuation["guidance"][0]["message"], "try again");
    let detail = storage
        .get_conversation("user-1", "conversation-tool-recovery")
        .await
        .unwrap()
        .expect("conversation");
    assert_eq!(detail.turns[0].status, LocalConversationTurnStatus::Running);
    let invocation_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_tool_invocations WHERE run_id = $1")
            .bind(&initial.run_id)
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(invocation_count, 1, "recovery must not duplicate the tool");
}

#[tokio::test]
async fn recovery_respects_other_failure_codes_and_does_not_repeat_identical_input() {
    let (storage, initial) = failed_turn_with_durable_tool().await;
    let run = storage.get_run(&initial.run_id).await.unwrap().unwrap();
    let outcome = run.terminal_outcome.unwrap();
    let mut unrelated = outcome.clone();
    unrelated["reason_code"] = json!("different_failure");
    let set_failure = async |value: Value| {
        sqlx::query(
            "UPDATE local_agent_runs SET status = 'failed', terminal_outcome_json = $1 WHERE run_id = $2",
        )
        .bind(value.to_string())
        .bind(&initial.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();
        sqlx::query("UPDATE local_conversation_turns SET status = 'failed' WHERE turn_id = $1")
            .bind(&initial.turn_id)
            .execute(&storage.pool)
            .await
            .unwrap();
    };
    set_failure(unrelated).await;
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_000)
            .await
            .unwrap(),
        0
    );
    set_failure(outcome.clone()).await;
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 4_000)
            .await
            .unwrap(),
        1
    );
    set_failure(outcome).await;
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 5_000)
            .await
            .unwrap(),
        0
    );
    let run = storage.get_run(&initial.run_id).await.unwrap().unwrap();
    assert_eq!(run.status, LocalAgentRunStatus::Failed);
}
