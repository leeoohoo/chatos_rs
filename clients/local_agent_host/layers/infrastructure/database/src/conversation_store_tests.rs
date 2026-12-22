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

async fn create(storage: &PostgresClientStorage, conversation_id: &str) -> LocalConversationDetail {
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
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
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
        "SELECT COUNT(*) FROM local_memory_outbox WHERE record_id = $1 AND status = 'pending'",
    )
    .bind(&command.message_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(projected, 1);
}

async fn start(
    storage: &PostgresClientStorage,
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
    storage: &PostgresClientStorage,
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
    let storage = PostgresClientStorage::connect_isolated()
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
    let storage = PostgresClientStorage::connect_isolated()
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
    let storage = PostgresClientStorage::connect_isolated()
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
    let storage = PostgresClientStorage::connect_isolated()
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
async fn resume_turn_is_atomic_idempotent_and_rejects_stale_versions() {
    let storage = PostgresClientStorage::connect_isolated()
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
    let storage = PostgresClientStorage::connect_isolated()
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

#[path = "tests/conversation_history_tests.rs"]
mod conversation_history_tests;

#[path = "conversation_store_tests/guidance.rs"]
mod guidance;
#[path = "conversation_store_tests/reconciliation.rs"]
mod reconciliation;
#[path = "conversation_store_tests/tool_failures.rs"]
mod tool_failures;
