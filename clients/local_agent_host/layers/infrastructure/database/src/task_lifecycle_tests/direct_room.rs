// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_ports::{DirectRoomPauseStore, LocalAgentToolStore};
use chatos_local_agent_protocol::{LocalAgentToolBatch, LocalAgentToolCall, LocalAgentToolOutcome};

async fn pause(store: &PostgresClientStorage, id: &str, paused: Option<bool>) -> (bool, bool) {
    store
        .direct_room_pause(&command(id), "user-1", "private-room", paused, 500)
        .await
        .unwrap()
}

#[tokio::test]
async fn direct_room_pause_survives_reopen_and_drains_without_replaying_writes() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("host.pgstore");
    let store = PostgresClientStorage::connect_local(&path).await.unwrap();
    create_source_turn(
        &store,
        "source",
        "turn",
        Some(LocalConversationResourceBinding {
            kind: LocalConversationResourceKind::Project,
            resource_id: "project-a".into(),
        }),
        100,
    )
    .await;
    let mut direct = writer_graph("private", "message", "writer", &["src/file"]);
    direct.source_entity_type = "agent_direct_message".into();
    let input = &mut direct.tasks[0].input;
    input["agent_direct_message_id"] = json!("message");
    input["agent_direct_room_id"] = json!("private-room");
    input["source_conversation_id"] = json!("source");
    input["project_id"] = json!("project-a");
    assert_eq!(
        pause(&store, "pause-first", Some(true)).await,
        (true, false)
    );
    store
        .create_task_graph(&command("graph"), &direct, 200)
        .await
        .unwrap();
    assert!(store
        .start_next_task_run("user-1", "early", "early", 210)
        .await
        .unwrap()
        .is_none());
    assert_eq!(
        store
            .ready_host_work_count("user-1", 211, None, &[], None)
            .await
            .unwrap(),
        0
    );
    assert_eq!(
        store
            .direct_room_pause(&command("other"), "other", "private-room", None, 215)
            .await
            .unwrap(),
        (false, false)
    );
    pause(&store, "resume-first", Some(false)).await;
    store
        .start_next_task_run("user-1", "same-run", "started", 300)
        .await
        .unwrap()
        .unwrap();
    pause(&store, "pause-model", Some(true)).await;
    assert!(store
        .claim_next_run(
            &command("no-model"),
            "user-1",
            "worker",
            "no-model",
            310,
            9000,
            "no-model"
        )
        .await
        .unwrap()
        .is_none());
    pause(&store, "resume-model", Some(false)).await;
    let claim = store
        .claim_next_run(
            &command("model"),
            "user-1",
            "worker",
            "model",
            320,
            9000,
            "model",
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(claim.run.run_id, "same-run");
    assert_eq!(pause(&store, "hold-model", Some(true)).await, (true, true));
    let batch = LocalAgentToolBatch {
        batch_id: "batch".into(),
        calls: ["first", "next"]
            .iter()
            .map(|id| LocalAgentToolCall {
                call_id: (*id).into(),
                tool_name: format!("external-{id}"),
                arguments: json!({}),
                side_effecting: true,
                requires_approval: false,
            })
            .collect(),
    };
    store
        .apply_transition(
            &command("batch"),
            &RunTransition {
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::WaitingToolResult,
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: Some(json!({"batch_id":"batch"})),
                tool_batch: Some(batch),
                checkpoint: Some(json!({"saved":true})),
                clear_continuation_input: true,
                terminal_outcome: None,
                event_id: "tools".into(),
                event_type: "tools".into(),
                event_payload: json!({}),
                occurred_at_unix_ms: 330,
            },
        )
        .await
        .unwrap();
    assert_eq!(pause(&store, "check", None).await, (true, false));
    assert!(store
        .claim_next_tool(
            &command("held"),
            "user-1",
            "worker",
            "held",
            340,
            9000,
            "held",
            None,
            &[],
            None
        )
        .await
        .unwrap()
        .is_none());
    pause(&store, "resume-tools", Some(false)).await;
    let tool = store
        .claim_next_tool(
            &command("first"),
            "user-1",
            "worker",
            "first",
            350,
            9000,
            "first",
            Some(&["external-first".into()]),
            &[],
            None,
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(pause(&store, "hold-tools", Some(true)).await, (true, true));
    store
        .commit_tool(
            &command("done"),
            "user-1",
            &tool.invocation.invocation_id,
            &tool.claim_token,
            tool.invocation.version,
            &LocalAgentToolOutcome::Succeeded {
                output: json!({"effect":"completed"}),
            },
            "done",
            "batch-done",
            360,
        )
        .await
        .unwrap();
    drop(store);
    let reopened = PostgresClientStorage::connect_local(&path).await.unwrap();
    assert_eq!(pause(&reopened, "after-restart", None).await, (true, false));
    assert_eq!(
        reopened
            .ready_host_work_count("user-1", 400, None, &[], None)
            .await
            .unwrap(),
        0
    );
    assert!(reopened
        .claim_next_tool(
            &command("blocked"),
            "user-1",
            "worker",
            "block",
            410,
            9000,
            "block",
            None,
            &[],
            None
        )
        .await
        .unwrap()
        .is_none());
    pause(&reopened, "resume-after", Some(false)).await;
    let next = reopened
        .claim_next_tool(
            &command("next"),
            "user-1",
            "worker",
            "next",
            420,
            9000,
            "next",
            None,
            &[],
            None,
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(next.invocation.call_id, "next");
    assert_eq!(next.invocation.run_id, "same-run");
}
