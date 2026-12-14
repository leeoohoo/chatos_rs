// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_ports::{LocalAgentRunStore, RunTransition};
use chatos_local_agent_protocol::{
    CancelConversationTurnCommand, GuideConversationTurnCommand, LocalAgentRunStatus,
    LocalConversationAttachmentSpec, LocalConversationResourceBinding,
    LocalConversationResourceKind, ResumeConversationTurnCommand,
};
use serde_json::{json, Value};
use sqlx::Acquire;

#[path = "requirement_plan_tests.rs"]
mod requirement_plan_tests;
#[path = "task_followup_tests.rs"]
mod task_followup_tests;

fn idempotency(command_id: &str) -> IdempotentCommand {
    IdempotentCommand {
        command_id: command_id.to_string(),
        request_fingerprint: command_id.to_string(),
        persist_receipt: true,
    }
}

fn conversation(conversation_id: &str) -> CreateConversationCommand {
    CreateConversationCommand {
        conversation_id: conversation_id.to_string(),
        owner_user_id: "user-1".to_string(),
        title: "Local conversation".to_string(),
        resource: None,
    }
}

fn turn(
    conversation_id: &str,
    expected_conversation_version: u64,
    suffix: &str,
) -> StartConversationTurnCommand {
    StartConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: conversation_id.to_string(),
        expected_conversation_version,
        conversation_if_missing: None,
        turn_id: format!("turn-{suffix}"),
        message_id: format!("message-{suffix}"),
        run_id: format!("run-{suffix}"),
        message: format!("hello {suffix}"),
        message_metadata: json!({"source": "test"}),
        attachments: Vec::new(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        max_iterations: 8,
    }
}

fn run(turn: &StartConversationTurnCommand, now: i64) -> LocalAgentRunRecord {
    LocalAgentRunRecord {
        run_id: turn.run_id.clone(),
        owner_user_id: "user-1".to_string(),
        owner_entity_type: "conversation_turn".to_string(),
        owner_entity_id: turn.turn_id.clone(),
        profile_key: "main_chat".to_string(),
        model_config_ref: turn.model_config_ref.clone(),
        model_config_revision: turn.model_config_revision.clone(),
        capability_policy_revision: turn.capability_policy_revision.clone(),
        input: json!({"message": turn.message}),
        status: LocalAgentRunStatus::Queued,
        iteration: 0,
        model_attempt: 1,
        max_iterations: turn.max_iterations,
        version: 1,
        claim_token: None,
        claim_until_unix_ms: None,
        next_attempt_at_unix_ms: None,
        pending_tool_batch: None,
        checkpoint: Value::Null,
        continuation_input: None,
        terminal_outcome: None,
        created_at_unix_ms: now,
        updated_at_unix_ms: now,
    }
}

async fn create(storage: &SqliteClientStorage, conversation_id: &str) -> LocalConversationDetail {
    storage
        .create_conversation(
            &idempotency(&format!("create-{conversation_id}")),
            &conversation(conversation_id),
            1_000,
        )
        .await
        .expect("create conversation")
}

#[tokio::test]
async fn starting_turn_projects_user_message_in_the_same_transaction() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    create(&storage, "conversation-start-projection").await;
    storage
        .configure_memory_projection("user-1", "chatos", 1_500)
        .await
        .unwrap();
    let command = turn("conversation-start-projection", 1, "start-projection");
    let mut record = run(&command, 2_000);
    record.input["agent_id"] = json!("agent-1");
    storage
        .start_conversation_turn(
            &idempotency("start-projection"),
            &command,
            &record,
            "event-start-projection",
            2_000,
        )
        .await
        .unwrap();

    let projected: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_memory_outbox WHERE record_id = ? AND status = 'pending'",
    )
    .bind(&command.message_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(projected, 1);
}

async fn start(
    storage: &SqliteClientStorage,
    turn: &StartConversationTurnCommand,
    now: i64,
) -> Result<LocalConversationTurnStart, ClientStorageError> {
    storage
        .start_conversation_turn(
            &idempotency(&format!("start-{}", turn.turn_id)),
            turn,
            &run(turn, now),
            &format!("event-{}", turn.turn_id),
            now,
        )
        .await
}

async fn wait_for_user(
    storage: &SqliteClientStorage,
    run_id: &str,
    suffix: &str,
    now: i64,
) -> LocalAgentRunRecord {
    let claim = storage
        .claim_next_run(
            &idempotency(&format!("claim-{suffix}")),
            "user-1",
            "worker-1",
            &format!("token-{suffix}"),
            now,
            now + 10_000,
            &format!("event-claim-{suffix}"),
        )
        .await
        .expect("claim")
        .expect("claimed Run");
    assert_eq!(claim.run.run_id, run_id);
    storage
        .apply_transition(
            &idempotency(&format!("wait-{suffix}")),
            &RunTransition {
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::WaitingUser,
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: Some(json!({"prompt": "continue?"})),
                clear_continuation_input: true,
                terminal_outcome: None,
                event_id: format!("event-wait-{suffix}"),
                event_type: "run_waiting_user".to_string(),
                event_payload: json!({"prompt": "continue?"}),
                occurred_at_unix_ms: now + 1_000,
            },
        )
        .await
        .expect("wait for user")
}

#[tokio::test]
async fn first_turn_atomically_creates_a_missing_conversation() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    let mut first = turn("conversation-atomic", 1, "atomic");
    first.conversation_if_missing = Some(conversation("conversation-atomic"));

    let started = start(&storage, &first, 2_000)
        .await
        .expect("atomically create conversation and start Turn");

    assert_eq!(started.conversation.conversation_id, "conversation-atomic");
    assert_eq!(started.conversation.version, 2);
    assert_eq!(started.turn.conversation_id, "conversation-atomic");
    let stored = storage
        .get_conversation("user-1", "conversation-atomic")
        .await
        .expect("get conversation")
        .expect("conversation exists");
    assert_eq!(stored.turns.len(), 1);
}

#[tokio::test]
async fn legacy_unbound_conversation_can_be_bound_once_without_overwriting_resources() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    let legacy = create(&storage, "agent-team-v2-room-agent").await;
    assert_eq!(legacy.conversation.resource, None);

    let resource = LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Contact,
        resource_id: "agent".to_string(),
    };
    let mut bound = conversation("agent-team-v2-room-agent");
    bound.resource = Some(resource.clone());
    let migrated = storage
        .create_conversation(&idempotency("bind-agent-team"), &bound, 2_000)
        .await
        .expect("bind legacy conversation");
    assert_eq!(migrated.conversation.resource, Some(resource.clone()));
    assert_eq!(migrated.conversation.version, 2);

    let replay = storage
        .create_conversation(&idempotency("bind-agent-team"), &bound, 3_000)
        .await
        .expect("replay binding");
    assert_eq!(replay, migrated);

    let mut wrong = bound;
    wrong.resource = Some(LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Contact,
        resource_id: "another-agent".to_string(),
    });
    assert!(matches!(
        storage
            .create_conversation(&idempotency("bind-agent-team-wrong"), &wrong, 4_000)
            .await,
        Err(ClientStorageError::Conflict(_))
    ));

    let occupied_resource = LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Project,
        resource_id: "occupied-project".to_string(),
    };
    let mut occupied = conversation("occupied-project");
    occupied.resource = Some(occupied_resource.clone());
    storage
        .create_conversation(&idempotency("create-occupied-project"), &occupied, 5_000)
        .await
        .expect("create resource owner");
    create(&storage, "legacy-project-conflict").await;
    let mut conflicting = conversation("legacy-project-conflict");
    conflicting.resource = Some(occupied_resource);
    assert!(matches!(
        storage
            .create_conversation(
                &idempotency("bind-legacy-project-conflict"),
                &conflicting,
                6_000,
            )
            .await,
        Err(ClientStorageError::Conflict(_))
    ));
    assert_eq!(
        storage
            .get_conversation("user-1", "legacy-project-conflict")
            .await
            .expect("read legacy conflict")
            .expect("legacy conversation")
            .conversation
            .resource,
        None
    );
}

#[tokio::test]
async fn contact_resource_can_back_direct_and_team_conversations() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    let resource = LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Contact,
        resource_id: "agent-1".to_string(),
    };

    let mut direct = conversation("agent-direct-v2-room-1");
    direct.resource = Some(resource.clone());
    storage
        .create_conversation(&idempotency("create-agent-direct"), &direct, 1_000)
        .await
        .expect("create direct conversation");

    let mut team = conversation("agent-team-v2-team-1-agent-1");
    team.resource = Some(resource.clone());
    storage
        .create_conversation(&idempotency("create-agent-team"), &team, 2_000)
        .await
        .expect("create team conversation");

    for conversation_id in [direct.conversation_id, team.conversation_id] {
        let stored = storage
            .get_conversation("user-1", &conversation_id)
            .await
            .expect("read conversation")
            .expect("conversation exists");
        assert_eq!(stored.conversation.resource, Some(resource.clone()));
    }
}

#[tokio::test]
async fn turn_start_is_atomic_and_rejects_stale_or_concurrent_writes() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    create(&storage, "conversation-1").await;

    let stale = turn("conversation-1", 2, "stale");
    assert!(matches!(
        start(&storage, &stale, 2_000).await,
        Err(ClientStorageError::Conflict(_))
    ));
    assert!(storage
        .get_run(&stale.run_id)
        .await
        .expect("get stale Run")
        .is_none());
    let after_stale = storage
        .get_conversation("user-1", "conversation-1")
        .await
        .expect("get conversation")
        .expect("conversation");
    assert!(after_stale.turns.is_empty());
    assert!(after_stale.messages.is_empty());

    let mut first = turn("conversation-1", 1, "first");
    first.attachments.push(LocalConversationAttachmentSpec {
        attachment_id: "attachment-first".to_string(),
        display_name: "brief.pdf".to_string(),
        media_type: "application/pdf".to_string(),
        byte_size: 42,
        sha256: "a".repeat(64),
        authorized_local_ref: "local-attachment:authority-first".to_string(),
        metadata: json!({"page_count": 1}),
    });
    let started = start(&storage, &first, 3_000).await.expect("start first");
    assert_eq!(started.conversation.version, 2);
    assert_eq!(started.turn.status, LocalConversationTurnStatus::Running);
    assert_eq!(started.message.ordinal, 1);
    assert_eq!(started.attachments.len(), 1);
    assert_eq!(started.attachments[0].ordinal, 1);
    assert_eq!(started.attachments[0].byte_size, 42);
    assert_eq!(started.run.status, LocalAgentRunStatus::Queued);

    let concurrent = turn("conversation-1", 2, "concurrent");
    assert!(matches!(
        start(&storage, &concurrent, 4_000).await,
        Err(ClientStorageError::Conflict(_))
    ));
    assert!(storage
        .get_run(&concurrent.run_id)
        .await
        .expect("get concurrent Run")
        .is_none());
}

#[tokio::test]
async fn terminal_runs_reconcile_turns_and_assistant_messages() {
    let storage = SqliteClientStorage::connect_memory()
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
    let storage = SqliteClientStorage::connect_memory()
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
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    create(&storage, "conversation-stranded").await;
    let stranded_turn = turn("conversation-stranded", 1, "stranded");
    start(&storage, &stranded_turn, 2_000)
        .await
        .expect("start stranded Turn");
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'needs_review', terminal_outcome_json = ?, \
         version = version + 1, updated_at_unix_ms = ? WHERE run_id = ?",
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

#[tokio::test]
async fn resume_turn_is_atomic_idempotent_and_rejects_stale_versions() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    create(&storage, "conversation-resume").await;
    let initial = turn("conversation-resume", 1, "resume");
    start(&storage, &initial, 2_000).await.expect("start Turn");
    let waiting = wait_for_user(&storage, &initial.run_id, "resume", 3_000).await;

    let mut command = ResumeConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: "conversation-resume".to_string(),
        expected_conversation_version: 2,
        turn_id: initial.turn_id.clone(),
        expected_run_version: waiting.version,
        expected_run_status: LocalAgentRunStatus::WaitingUser,
        message_id: "message-resume-answer".to_string(),
        message: "continue locally".to_string(),
        message_metadata: json!({"source": "ask_user"}),
        attachments: vec![LocalConversationAttachmentSpec {
            attachment_id: "attachment-resume-answer".to_string(),
            display_name: "answer.txt".to_string(),
            media_type: "text/plain".to_string(),
            byte_size: 5,
            sha256: "b".repeat(64),
            authorized_local_ref: "local-attachment:answer".to_string(),
            metadata: json!({}),
        }],
        reason: "user replied".to_string(),
    };
    let continuation = json!({
        "type": "resume",
        "reason": "user replied",
        "input": {"message": "continue locally", "attachments": command.attachments}
    });

    command.expected_conversation_version = 3;
    assert!(matches!(
        storage
            .resume_conversation_turn(
                &idempotency("resume-stale-conversation"),
                &command,
                &continuation,
                "event-resume-stale",
                5_000,
            )
            .await,
        Err(ClientStorageError::Conflict(_))
    ));
    command.expected_conversation_version = 2;
    command.expected_run_version += 1;
    assert!(matches!(
        storage
            .resume_conversation_turn(
                &idempotency("resume-stale-run"),
                &command,
                &continuation,
                "event-resume-stale-run",
                5_000,
            )
            .await,
        Err(ClientStorageError::Conflict(_))
    ));
    let unchanged = storage
        .get_conversation("user-1", "conversation-resume")
        .await
        .expect("get unchanged conversation")
        .expect("conversation");
    assert_eq!(unchanged.conversation.version, 2);
    assert_eq!(unchanged.messages.len(), 1);
    assert_eq!(unchanged.attachments.len(), 0);

    command.expected_run_version = waiting.version;
    let receipt = idempotency("resume-conversation-turn");
    let resumed = storage
        .resume_conversation_turn(&receipt, &command, &continuation, "event-resume", 6_000)
        .await
        .expect("resume Turn");
    assert_eq!(resumed.conversation.version, 3);
    assert_eq!(resumed.run.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(resumed.run.continuation_input, Some(continuation.clone()));
    assert_eq!(resumed.message.as_ref().expect("message").ordinal, 2);
    assert_eq!(resumed.attachments.len(), 1);

    let replay = storage
        .resume_conversation_turn(&receipt, &command, &continuation, "ignored-event", 7_000)
        .await
        .expect("replay resume");
    assert_eq!(replay, resumed);
    let after_replay = storage
        .get_conversation("user-1", "conversation-resume")
        .await
        .expect("get replayed conversation")
        .expect("conversation");
    assert_eq!(after_replay.messages.len(), 2);
    assert_eq!(after_replay.attachments.len(), 1);
}

#[tokio::test]
async fn cancel_turn_reconciles_the_owned_run_without_assistant_message() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    create(&storage, "conversation-stop").await;
    let initial = turn("conversation-stop", 1, "stop");
    let started = start(&storage, &initial, 2_000).await.expect("start Turn");
    let command = CancelConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: "conversation-stop".to_string(),
        expected_conversation_version: 2,
        turn_id: initial.turn_id,
        expected_run_version: Some(started.run.version),
        reason: "user stopped".to_string(),
    };
    let receipt = idempotency("cancel-conversation-turn");
    let cancelled = storage
        .cancel_conversation_turn(&receipt, &command, "event-stop", 3_000)
        .await
        .expect("cancel Turn");
    assert_eq!(cancelled.conversation.version, 3);
    assert_eq!(cancelled.run.status, LocalAgentRunStatus::Cancelled);
    assert_eq!(
        cancelled.turn.status,
        LocalConversationTurnStatus::Cancelled
    );
    assert!(cancelled.message.is_none());
    assert!(cancelled.attachments.is_empty());

    let replay = storage
        .cancel_conversation_turn(&receipt, &command, "ignored-event", 4_000)
        .await
        .expect("replay cancel");
    assert_eq!(replay, cancelled);
    let detail = storage
        .get_conversation("user-1", "conversation-stop")
        .await
        .expect("get cancelled conversation")
        .expect("conversation");
    assert_eq!(detail.messages.len(), 1);
}

#[tokio::test]
async fn history_pages_are_bounded_chronological_and_cursor_stable() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    create(&storage, "conversation-history").await;
    let mut expected_version = 1;
    for (index, suffix) in ["one", "two", "three"].into_iter().enumerate() {
        let mut next = turn("conversation-history", expected_version, suffix);
        if suffix == "two" {
            next.attachments.push(LocalConversationAttachmentSpec {
                attachment_id: "attachment-history-two".to_string(),
                display_name: "two.txt".to_string(),
                media_type: "text/plain".to_string(),
                byte_size: 3,
                sha256: "c".repeat(64),
                authorized_local_ref: "local-attachment:history-two".to_string(),
                metadata: json!({}),
            });
        }
        let started = start(&storage, &next, 10_000 + index as i64)
            .await
            .expect("start history Turn");
        expected_version += 1;
        storage
            .cancel_run(
                &idempotency(&format!("cancel-history-{suffix}")),
                &started.run.run_id,
                Some(started.run.version),
                "finish fixture",
                &format!("event-cancel-history-{suffix}"),
                20_000 + index as i64,
            )
            .await
            .expect("cancel history Run");
        expected_version += 1;
    }

    let latest = storage
        .get_conversation_history("user-1", "conversation-history", None, 2)
        .await
        .expect("latest history page");
    assert_eq!(
        latest
            .messages
            .iter()
            .map(|message| message.ordinal)
            .collect::<Vec<_>>(),
        vec![2, 3]
    );
    assert_eq!(latest.next_before_cursor.as_deref(), Some("2"));
    assert_eq!(latest.turns.len(), 2);
    assert_eq!(latest.attachments.len(), 1);
    assert_eq!(latest.attachments[0].message_id, "message-two");

    let older = storage
        .get_conversation_history(
            "user-1",
            "conversation-history",
            latest
                .next_before_cursor
                .as_deref()
                .map(str::parse)
                .transpose()
                .unwrap(),
            2,
        )
        .await
        .expect("older history page");
    assert_eq!(older.messages.len(), 1);
    assert_eq!(older.messages[0].ordinal, 1);
    assert_eq!(older.next_before_cursor, None);
    assert!(older.attachments.is_empty());
}

#[tokio::test]
async fn history_pages_never_split_a_turn_from_its_user_message() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    create(&storage, "conversation-complete-turn-history").await;

    let mut first = turn("conversation-complete-turn-history", 1, "first");
    first.attachments.push(LocalConversationAttachmentSpec {
        attachment_id: "attachment-complete-turn-first".to_string(),
        display_name: "original-request.txt".to_string(),
        media_type: "text/plain".to_string(),
        byte_size: 16,
        sha256: "d".repeat(64),
        authorized_local_ref: "local-attachment:complete-turn-first".to_string(),
        metadata: json!({}),
    });
    let first_started = start(&storage, &first, 10_000)
        .await
        .expect("start first Turn");
    storage
        .cancel_run(
            &idempotency("cancel-complete-turn-first"),
            &first_started.run.run_id,
            Some(first_started.run.version),
            "finish fixture",
            "event-cancel-complete-turn-first",
            11_000,
        )
        .await
        .expect("cancel first Run");

    let mut connection = storage.pool.acquire().await.expect("connection");
    for ordinal in 2_i64..=4 {
        sqlx::query(
            "INSERT INTO local_conversation_messages(\
             message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json, \
             created_at_unix_ms) VALUES(?, ?, ?, ?, 'assistant', ?, '{}', ?)",
        )
        .bind(format!("assistant-complete-turn-{ordinal}"))
        .bind("conversation-complete-turn-history")
        .bind(&first.turn_id)
        .bind(ordinal)
        .bind(serde_json::to_string(&json!({"text": format!("reply {ordinal}")})).unwrap())
        .bind(11_000 + ordinal)
        .execute(&mut *connection)
        .await
        .expect("insert assistant fixture");
    }
    drop(connection);

    let second = turn("conversation-complete-turn-history", 3, "second");
    let second_started = start(&storage, &second, 12_000)
        .await
        .expect("start second Turn");
    storage
        .cancel_run(
            &idempotency("cancel-complete-turn-second"),
            &second_started.run.run_id,
            Some(second_started.run.version),
            "finish fixture",
            "event-cancel-complete-turn-second",
            13_000,
        )
        .await
        .expect("cancel second Run");
    let mut connection = storage.pool.acquire().await.expect("connection");
    sqlx::query(
        "INSERT INTO local_conversation_messages(\
         message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json, \
         created_at_unix_ms) VALUES(?, ?, ?, 6, 'assistant', ?, '{}', ?)",
    )
    .bind("assistant-complete-turn-second")
    .bind("conversation-complete-turn-history")
    .bind(&second.turn_id)
    .bind(serde_json::to_string(&json!({"text": "second reply"})).unwrap())
    .bind(13_001_i64)
    .execute(&mut *connection)
    .await
    .expect("insert second assistant fixture");
    drop(connection);

    let latest = storage
        .get_conversation_history("user-1", "conversation-complete-turn-history", None, 2)
        .await
        .expect("latest page");
    assert_eq!(
        latest
            .messages
            .iter()
            .map(|message| message.ordinal)
            .collect::<Vec<_>>(),
        vec![5, 6]
    );
    assert_eq!(latest.next_before_cursor.as_deref(), Some("5"));

    let older = storage
        .get_conversation_history(
            "user-1",
            "conversation-complete-turn-history",
            latest
                .next_before_cursor
                .as_deref()
                .map(str::parse)
                .transpose()
                .unwrap(),
            2,
        )
        .await
        .expect("older page");
    assert_eq!(
        older
            .messages
            .iter()
            .map(|message| message.ordinal)
            .collect::<Vec<_>>(),
        vec![1, 2, 3, 4]
    );
    assert_eq!(older.next_before_cursor, None);
    assert_eq!(older.turns.len(), 1);
    let returned_turn = &older.turns[0];
    assert!(older.messages.iter().any(|message| {
        message.message_id == returned_turn.user_message_id
            && message.role == LocalConversationMessageRole::User
    }));
    assert_eq!(older.attachments.len(), 1);
    assert_eq!(
        older.attachments[0].message_id,
        returned_turn.user_message_id
    );

    let mut all_message_ids = latest
        .messages
        .iter()
        .chain(older.messages.iter())
        .map(|message| message.message_id.as_str())
        .collect::<Vec<_>>();
    all_message_ids.sort_unstable();
    all_message_ids.dedup();
    assert_eq!(all_message_ids.len(), 6);
}

#[tokio::test]
async fn history_pages_keep_ten_thousand_messages_bounded_and_cursor_stable() {
    const MESSAGE_COUNT: usize = 10_000;
    const PAGE_SIZE: u32 = 100;
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    create(&storage, "conversation-history-10k").await;

    let mut connection = storage.pool.acquire().await.expect("connection");
    let mut transaction = connection.begin().await.expect("transaction");
    for index in 0..MESSAGE_COUNT {
        let ordinal = i64::try_from(index + 1).expect("ordinal");
        let run_id = format!("run-history-10k-{index}");
        let turn_id = format!("turn-history-10k-{index}");
        let message_id = format!("message-history-10k-{index}");
        let timestamp = 10_000_i64 + ordinal;
        sqlx::query(
            "INSERT INTO local_agent_runs(\
             run_id, owner_user_id, owner_entity_type, owner_entity_id, profile_key,\
             model_config_ref, model_config_revision, capability_policy_revision, input_json, status,\
             iteration, model_attempt, max_iterations, version, terminal_outcome_json, checkpoint_json,\
             created_at_unix_ms, updated_at_unix_ms\
             ) VALUES(?, 'user-1', 'conversation_turn', ?, 'main_chat',\
             'model-1', 'revision-1', 'policy-1', '{}', 'succeeded',\
             0, 1, 8, 1, 'null', 'null', ?, ?)",
        )
        .bind(&run_id)
        .bind(&turn_id)
        .bind(timestamp)
        .bind(timestamp)
        .execute(&mut *transaction)
        .await
        .expect("insert run");
        sqlx::query(
            "INSERT INTO local_conversation_turns(\
             turn_id, conversation_id, user_message_id, run_id, status,\
             created_at_unix_ms, updated_at_unix_ms\
             ) VALUES(?, 'conversation-history-10k', ?, ?, 'succeeded', ?, ?)",
        )
        .bind(&turn_id)
        .bind(&message_id)
        .bind(&run_id)
        .bind(timestamp)
        .bind(timestamp)
        .execute(&mut *transaction)
        .await
        .expect("insert turn");
        sqlx::query(
            "INSERT INTO local_conversation_messages(\
             message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json,\
             created_at_unix_ms\
             ) VALUES(?, 'conversation-history-10k', ?, ?, 'user', ?, '{}', ?)",
        )
        .bind(&message_id)
        .bind(&turn_id)
        .bind(ordinal)
        .bind(serde_json::to_string(&json!({"text": format!("message {index}")})).unwrap())
        .bind(timestamp)
        .execute(&mut *transaction)
        .await
        .expect("insert message");
    }
    transaction.commit().await.expect("commit history fixture");
    drop(connection);

    let mut before_cursor = None;
    let mut total_messages = 0;
    let mut pages = 0;
    let mut previous_oldest = MESSAGE_COUNT + 1;
    loop {
        let page = storage
            .get_conversation_history(
                "user-1",
                "conversation-history-10k",
                before_cursor
                    .as_deref()
                    .map(str::parse)
                    .transpose()
                    .unwrap(),
                PAGE_SIZE,
            )
            .await
            .expect("history page");
        assert!(page.messages.len() <= PAGE_SIZE as usize);
        let oldest = page
            .messages
            .first()
            .expect("page must contain messages")
            .ordinal as usize;
        assert!(oldest < previous_oldest);
        assert!(page
            .messages
            .windows(2)
            .all(|messages| messages[0].ordinal < messages[1].ordinal));
        total_messages += page.messages.len();
        pages += 1;
        previous_oldest = oldest;
        before_cursor = page.next_before_cursor;
        if before_cursor.is_none() {
            break;
        }
    }

    assert_eq!(total_messages, MESSAGE_COUNT);
    assert_eq!(pages, MESSAGE_COUNT / PAGE_SIZE as usize);
}

#[tokio::test]
async fn guidance_interrupts_an_active_claim_and_is_delivered_once() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    create(&storage, "conversation-guidance").await;
    let initial = turn("conversation-guidance", 1, "guidance");
    start(&storage, &initial, 2_000).await.expect("start Turn");
    let claim = storage
        .claim_next_run(
            &idempotency("claim-before-guidance"),
            "user-1",
            "worker-1",
            "token-before-guidance",
            3_000,
            13_000,
            "event-claim-before-guidance",
        )
        .await
        .expect("claim")
        .expect("claimed Run");
    let command = GuideConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: "conversation-guidance".to_string(),
        expected_conversation_version: 2,
        turn_id: initial.turn_id.clone(),
        expected_run_version: Some(claim.run.version),
        message_id: "message-guidance-follow-up".to_string(),
        message: "also inspect the tests".to_string(),
        message_metadata: json!({"source": "guidance"}),
        attachments: Vec::new(),
    };
    let receipt = idempotency("guide-conversation-turn");
    let guided = storage
        .guide_conversation_turn(&receipt, &command, "event-guidance", 4_000)
        .await
        .expect("queue guidance");
    assert_eq!(guided.conversation.version, 3);
    assert_eq!(guided.run.status, LocalAgentRunStatus::ContinuationReady);
    assert!(guided.run.claim_token.is_none());
    assert_eq!(guided.message.as_ref().expect("message").ordinal, 2);

    let replay = storage
        .guide_conversation_turn(&receipt, &command, "ignored-event", 5_000)
        .await
        .expect("replay guidance");
    assert_eq!(replay, guided);
    let late = storage
        .apply_transition(
            &idempotency("late-guidance-commit"),
            &RunTransition {
                run_id: claim.run.run_id.clone(),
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
                terminal_outcome: Some(json!({"answer": "stale"})),
                event_id: "event-late-guidance".to_string(),
                event_type: "run_succeeded".to_string(),
                event_payload: json!({"answer": "stale"}),
                occurred_at_unix_ms: 5_000,
            },
        )
        .await;
    assert!(matches!(late, Err(ClientStorageError::Conflict(_))));

    let guided_claim = storage
        .claim_next_run(
            &idempotency("claim-after-guidance"),
            "user-1",
            "worker-1",
            "token-after-guidance",
            6_000,
            16_000,
            "event-claim-after-guidance",
        )
        .await
        .expect("claim guidance")
        .expect("guidance Run");
    assert_eq!(
        guided_claim.run.continuation_input.as_ref().expect("input")["type"],
        "guidance"
    );
    assert_eq!(
        guided_claim.run.continuation_input.as_ref().expect("input")["guidance"][0]["message"],
        "also inspect the tests"
    );
}

#[tokio::test]
async fn legacy_open_survey_with_finished_source_is_read_as_expired() {
    use chatos_local_agent_ports::LocalRequirementSurveyStore;
    use chatos_local_agent_protocol::LocalRequirementSurveyStatus;

    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    create(&storage, "conversation-expired-survey").await;
    let initial = turn("conversation-expired-survey", 1, "expired-survey");
    start(&storage, &initial, 2_000).await.unwrap();
    sqlx::query("UPDATE local_agent_runs SET status = 'succeeded' WHERE run_id = ?")
        .bind(&initial.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
         owner_user_id, survey_id, project_resource_id, source_conversation_id, source_run_id, \
         title, questions_json, status, version, created_at_unix_ms, updated_at_unix_ms) \
         VALUES('user-1', 'survey-expired', 'project-1', ?, ?, 'Legacy form', '[]', 'open', 1, 2000, 2000)",
    )
    .bind(&initial.conversation_id)
    .bind(&initial.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();

    let expired = storage
        .get_requirement_survey("user-1", "survey-expired")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(expired.status, LocalRequirementSurveyStatus::Expired);
    assert!(expired.answers.is_none());
    assert!(storage
        .list_requirement_surveys(
            "user-1", None, None, Some(LocalRequirementSurveyStatus::Open), false, 10,
        )
        .await
        .unwrap()
        .is_empty());
    assert_eq!(
        storage
            .list_requirement_surveys(
                "user-1", None, None, Some(LocalRequirementSurveyStatus::Expired), false, 10,
            )
            .await
            .unwrap(),
        vec![expired]
    );
}

#[tokio::test]
async fn guidance_rejects_an_iteration_exhausted_run_without_appending_the_message() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    create(&storage, "conversation-exhausted-guidance").await;
    let initial = turn("conversation-exhausted-guidance", 1, "exhausted-guidance");
    start(&storage, &initial, 2_000).await.unwrap();
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'continuation_ready', \
         iteration = max_iterations WHERE run_id = ?",
    )
    .bind(&initial.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();

    let error = storage
        .guide_conversation_turn(
            &idempotency("guide-exhausted-run"),
            &GuideConversationTurnCommand {
                owner_user_id: "user-1".into(),
                conversation_id: initial.conversation_id.clone(),
                expected_conversation_version: 2,
                turn_id: initial.turn_id,
                expected_run_version: None,
                message_id: "message-must-not-be-appended".into(),
                message: "start this as a new turn".into(),
                message_metadata: json!({}),
                attachments: Vec::new(),
            },
            "event-guide-exhausted-run",
            3_000,
        )
        .await
        .expect_err("exhausted Run must reject guidance");
    assert!(matches!(error, ClientStorageError::Conflict(_)));
    let detail = storage
        .get_conversation("user-1", &initial.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(detail.conversation.version, 2);
    assert_eq!(detail.messages.len(), 1);
}

#[tokio::test]
async fn recovery_closes_legacy_iteration_exhausted_conversation_runs() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    create(&storage, "conversation-exhausted-recovery").await;
    let initial = turn("conversation-exhausted-recovery", 1, "exhausted-recovery");
    start(&storage, &initial, 2_000).await.unwrap();
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'continuation_ready', \
         iteration = max_iterations, continuation_input_json = ? WHERE run_id = ?",
    )
    .bind(serde_json::to_string(&json!({"type":"tool_results"})).unwrap())
    .bind(&initial.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_000)
            .await
            .unwrap(),
        1
    );
    let recovered = storage.get_run(&initial.run_id).await.unwrap().unwrap();
    assert_eq!(recovered.status, LocalAgentRunStatus::NeedsReview);
    assert_eq!(
        recovered.terminal_outcome.as_ref().unwrap()["reason_code"],
        "iteration_exhausted"
    );
    let detail = storage
        .get_conversation("user-1", &initial.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(detail.turns[0].status, LocalConversationTurnStatus::Failed);
}

#[tokio::test]
async fn large_tool_result_continuation_does_not_block_guidance() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    create(&storage, "conversation-large-tool-guidance").await;
    let initial = turn("conversation-large-tool-guidance", 1, "large-tool-guidance");
    start(&storage, &initial, 2_000).await.unwrap();
    let claim = storage
        .claim_next_run(
            &idempotency("claim-large-tool-guidance"),
            "user-1",
            "worker-1",
            "token-large-tool-guidance",
            3_000,
            13_000,
            "event-claim-large-tool-guidance",
        )
        .await
        .unwrap()
        .unwrap();
    let continuation = json!({
        "type":"tool_results",
        "invocations":[{"result_json":{"image":"x".repeat(700_000)}}]
    });
    sqlx::query("UPDATE local_agent_runs SET continuation_input_json = ? WHERE run_id = ?")
        .bind(serde_json::to_string(&continuation).unwrap())
        .bind(&initial.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();

    let guided = storage
        .guide_conversation_turn(
            &idempotency("guide-after-large-tool-result"),
            &GuideConversationTurnCommand {
                owner_user_id: "user-1".to_string(),
                conversation_id: initial.conversation_id.clone(),
                expected_conversation_version: 2,
                turn_id: initial.turn_id,
                expected_run_version: Some(claim.run.version),
                message_id: "message-after-large-tool-result".to_string(),
                message: "also check the pending inventory tab".to_string(),
                message_metadata: json!({}),
                attachments: Vec::new(),
            },
            "event-guide-after-large-tool-result",
            4_000,
        )
        .await
        .expect("large tool results must not consume the guidance budget");
    assert_eq!(guided.run.status, LocalAgentRunStatus::ContinuationReady);
}

#[tokio::test]
async fn reviewed_turn_resumes_and_can_fail_again_then_finish_without_stale_terminal_state() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    create(&storage, "conversation-recover").await;
    storage
        .configure_memory_projection("user-1", "chatos", 1_500)
        .await
        .unwrap();
    let initial = turn("conversation-recover", 1, "recover");
    let mut record = run(&initial, 2_000);
    record.input["agent_id"] = json!("agent-1");
    storage
        .start_conversation_turn(
            &idempotency("recover-start"),
            &initial,
            &record,
            "recover-started",
            2_000,
        )
        .await
        .unwrap();
    for attempt in 0..3 {
        let now = 3_000 + attempt * 10_000;
        let claim = storage
            .claim_next_run(
                &idempotency(&format!("recover-claim-{attempt}")),
                "user-1",
                "worker-1",
                &format!("recover-token-{attempt}"),
                now,
                now + 10_000,
                &format!("recover-claimed-{attempt}"),
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(claim.run.run_id, initial.run_id);
        let succeeded = attempt == 2;
        let result = storage
            .apply_transition(
                &idempotency(&format!("recover-commit-{attempt}")),
                &RunTransition {
                    run_id: claim.run.run_id,
                    claim_token: claim.claim_token,
                    expected_version: claim.run.version,
                    expected_status: LocalAgentRunStatus::ModelRunning,
                    next_status: if succeeded {
                        LocalAgentRunStatus::Succeeded
                    } else {
                        LocalAgentRunStatus::NeedsReview
                    },
                    next_model_attempt: 1,
                    next_attempt_at_unix_ms: None,
                    pending_tool_batch: None,
                    tool_batch: None,
                    checkpoint: Some(json!({"saved_progress": attempt})),
                    clear_continuation_input: true,
                    terminal_outcome: Some(if succeeded {
                        json!({"content":"recovered result"})
                    } else {
                        json!({"error":"summary wait interrupted"})
                    }),
                    event_id: format!("recover-result-{attempt}"),
                    event_type: "run_result".into(),
                    event_payload: json!({"attempt":attempt}),
                    occurred_at_unix_ms: now + 1,
                },
            )
            .await
            .unwrap();
        let detail = storage
            .get_conversation("user-1", "conversation-recover")
            .await
            .unwrap()
            .unwrap();
        if succeeded {
            assert_eq!(
                detail.turns[0].status,
                LocalConversationTurnStatus::Succeeded
            );
            let outputs: Vec<_> = detail
                .messages
                .iter()
                .filter(|m| m.message_id == format!("assistant:{}", initial.run_id))
                .collect();
            assert_eq!(outputs.len(), 1);
            assert_eq!(outputs[0].content["content"], "recovered result");
            break;
        }
        assert_eq!(detail.turns[0].status, LocalConversationTurnStatus::Failed);
        let command = ResumeConversationTurnCommand {
            owner_user_id: "user-1".into(),
            conversation_id: "conversation-recover".into(),
            expected_conversation_version: detail.conversation.version,
            turn_id: initial.turn_id.clone(),
            expected_run_version: result.version,
            expected_run_status: LocalAgentRunStatus::NeedsReview,
            message_id: format!("recover-message-{attempt}"),
            message: "continue".into(),
            message_metadata: json!({}),
            attachments: vec![],
            reason: "Human retry".into(),
        };
        let receipt = idempotency(&format!("recover-resume-{attempt}"));
        let resumed = storage
            .resume_conversation_turn(
                &receipt,
                &command,
                &json!({"type":"resume"}),
                &format!("recover-resumed-{attempt}"),
                now + 2,
            )
            .await
            .unwrap();
        assert_eq!(resumed.turn.status, LocalConversationTurnStatus::Running);
        assert_eq!(resumed.run.status, LocalAgentRunStatus::ContinuationReady);
        assert!(resumed.run.terminal_outcome.is_none());
        assert_eq!(resumed.run.checkpoint, json!({"saved_progress":attempt}));
        let replay = storage
            .resume_conversation_turn(
                &receipt,
                &command,
                &json!({"type":"resume"}),
                "unused",
                now + 3,
            )
            .await
            .unwrap();
        assert_eq!(replay, resumed);
    }
}

#[tokio::test]
async fn expired_legacy_contact_run_projects_recovery_without_input_agent_id() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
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
         claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) \
         VALUES('legacy-contact-invocation', ?, 'legacy-contact-batch', \
         'legacy-contact-call', 'plugin_installer_install_npm', '{}', 1, \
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
        sqlx::query_scalar("SELECT payload_json FROM local_memory_outbox WHERE record_id LIKE ?")
            .bind(format!("assistant:{}:diagnostic:%", initial.run_id))
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    let payload: Value = serde_json::from_str(&payload).unwrap();
    assert_eq!(payload["metadata"]["agent_id"], "plugin-installer");
    assert_eq!(payload["metadata"]["agent_name"], "插件安装助手");
    assert_eq!(payload["metadata"]["thread_kind"], "agent_conversation");
}

#[tokio::test]
async fn missing_tool_output_failure_keeps_guidance_after_recovered_invocation() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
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
        checkpoint_json = ?, continuation_input_json = ?, terminal_outcome_json = ? \
         WHERE run_id = ?",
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
    sqlx::query("UPDATE local_conversation_turns SET status = 'failed' WHERE turn_id = ?")
        .bind(&initial.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
         side_effecting, status, result_json, error_text, version, claim_token, \
         claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) \
         VALUES('invocation-stage', ?, 'batch-stage', 'call-stage', \
         'stage_edit_batch', '{}', 1, 'succeeded', ?, NULL, 3, NULL, NULL, 2500, 2600)",
    )
    .bind(&initial.run_id)
    .bind(r#"{"changed":true,"path":"plan.md"}"#)
    .execute(&storage.pool)
    .await
    .unwrap();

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
        sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_tool_invocations WHERE run_id = ?")
            .bind(&initial.run_id)
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(invocation_count, 1, "recovery must not duplicate the tool");
}
