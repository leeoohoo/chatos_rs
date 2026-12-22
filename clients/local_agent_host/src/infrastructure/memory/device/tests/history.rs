// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{Device, MemoryRecordWriter, PostgresClientStorage, SaveRecordInput};
use chatos_local_agent_protocol::{
    ClaimNextRunCommand, CommitStepCommand, CreateConversationCommand,
    GetConversationHistoryCommand, HostCommand, HostRequestEnvelope, HostResult,
    LocalAgentStepOutcome, LocalConversationAttachmentSpec, LocalConversationHistoryPage,
    LocalConversationResourceBinding, LocalConversationResourceKind, StartConversationTurnCommand,
    LOCAL_AGENT_PROTOCOL_VERSION,
};
use chatos_local_agent_runtime::LocalAgentRuntime;
use serde_json::json;
use std::sync::Arc;

fn request(command: HostCommand) -> HostRequestEnvelope {
    HostRequestEnvelope {
        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
        command_id: uuid::Uuid::new_v4().to_string(),
        command,
    }
}

fn history(before_cursor: Option<String>) -> HostRequestEnvelope {
    request(HostCommand::GetConversationHistory(
        GetConversationHistoryCommand {
            owner_user_id: "account".into(),
            conversation_id: "chat".into(),
            before_cursor,
            limit: 1,
            local_turn_ids: None,
        },
    ))
}

async fn page(runtime: &LocalAgentRuntime, cursor: Option<String>) -> LocalConversationHistoryPage {
    let HostResult::ConversationHistory { page } =
        runtime.try_handle(history(cursor)).await.unwrap()
    else {
        panic!("expected conversation history")
    };
    *page
}

async fn complete_turn(runtime: &LocalAgentRuntime, n: u32, version: u64) {
    let start = StartConversationTurnCommand {
        owner_user_id: "account".into(),
        conversation_id: "chat".into(),
        expected_conversation_version: version,
        conversation_if_missing: (n == 1).then(|| CreateConversationCommand {
            owner_user_id: "account".into(),
            conversation_id: "chat".into(),
            title: "Chat".into(),
            resource: Some(LocalConversationResourceBinding {
                kind: LocalConversationResourceKind::Contact,
                resource_id: "jiguli".into(),
            }),
        }),
        turn_id: format!("turn-{n}"),
        message_id: format!("message-{n}"),
        run_id: format!("run-{n}"),
        message: "hello".into(),
        message_metadata: json!({"agent_id":"jiguli", "agent_name":"Test"}),
        attachments: vec![LocalConversationAttachmentSpec {
            attachment_id: format!("attachment-{n}"),
            display_name: "brief.pdf".into(),
            media_type: "application/pdf".into(),
            byte_size: 42,
            sha256: "a".repeat(64),
            authorized_local_ref: format!("local-attachment:authority-{n}"),
            metadata: json!({}),
        }],
        model_config_ref: "model".into(),
        model_config_revision: "revision".into(),
        capability_policy_revision: "policy".into(),
        max_iterations: 4,
    };
    runtime
        .try_handle(request(HostCommand::StartConversationTurn(start)))
        .await
        .unwrap();
    let claim = ClaimNextRunCommand {
        owner_user_id: "account".into(),
        worker_id: "worker".into(),
        lease_duration_ms: 10_000,
    };
    let HostResult::Claim { claim: Some(claim) } = runtime
        .try_handle(request(HostCommand::ClaimNextRun(claim)))
        .await
        .unwrap()
    else {
        panic!("expected a model step")
    };
    runtime
        .try_handle(request(HostCommand::CommitStep(CommitStepCommand {
            owner_user_id: "account".into(),
            run_id: claim.run.run_id,
            claim_token: claim.claim_token,
            expected_version: claim.run.version,
            outcome: LocalAgentStepOutcome::Succeed {
                output: json!({"content":"answer"}),
            },
        })))
        .await
        .unwrap();
}

#[tokio::test]
async fn device_history_pages_complete_turns_before_and_after_text_projection() {
    let store = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let device = Arc::new(Device(
        store.device_memory("account", "chatos").await.unwrap(),
    ));
    let runtime = LocalAgentRuntime::new(store).with_conversation_transcript_source(device.clone());
    runtime.initialize("account").await.unwrap();
    complete_turn(&runtime, 1, 1).await;
    complete_turn(&runtime, 2, page(&runtime, None).await.conversation.version).await;

    // Both turns predate device memory. Later only the new one has a text copy.
    let latest = page(&runtime, None).await;
    let cursor = latest.next_before_cursor.clone().expect("older local turn");
    for (role, id, text) in [
        ("user", "message-2", "hello"),
        ("assistant", "run-2:assistant:1", "answer"),
    ] {
        device
            .save_record(
                SaveRecordInput::message("client-agent:agent:jiguli", role, text)
                    .with_message_id(id)
                    .with_created_at("2026-12-18T12:00:00Z")
                    .with_conversation_turn_id("turn-2")
                    .with_metadata(json!({"tenant_id":"account","agent_id":"jiguli",
                    "conversation_id":"chat","thread_kind":"main_chat","run_id":"run-2"})),
            )
            .await
            .unwrap();
    }
    assert_eq!(latest, page(&runtime, None).await);
    let older = page(&runtime, Some(cursor)).await;
    assert!(older.next_before_cursor.is_none());
    for (n, page) in [(2, latest), (1, older)] {
        assert_eq!(page.turns.len(), 1);
        assert_eq!(page.turns[0].turn_id, format!("turn-{n}"));
        assert_eq!(page.messages.len(), 2);
        let replies = page.visible_replies.unwrap();
        assert_eq!(replies.len(), 1);
        assert_eq!(replies[0].message_id, format!("assistant:run-{n}"));
        assert_eq!(page.attachments.len(), 1);
        assert_eq!(
            page.attachments[0].authorized_local_ref,
            format!("local-attachment:authority-{n}")
        );
    }
    assert!(runtime
        .try_handle(history(Some("invalid".into())))
        .await
        .is_err());
}
