// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_ports::{DirectRoomPauseStore, LocalAgentToolStore, LocalDeliveryStore};
use chatos_local_agent_protocol::{
    BatchDirectActivityCommand, DirectActivityTarget, LocalAgentToolBatch, LocalAgentToolCall,
    LocalAgentToolOutcome,
};

async fn activity(store: &PostgresClientStorage) -> (bool, bool) {
    let rows = store
        .batch_direct_activity(&BatchDirectActivityCommand {
            owner_user_id: "user-1".into(),
            agent_id: "agent".into(),
            targets: vec![DirectActivityTarget {
                room_id: "private-room".into(),
                message_id: "message".into(),
                graph_id: "private".into(),
                task_id: "writer".into(),
            }],
        })
        .await
        .unwrap();
    assert_eq!(rows.len(), 1);
    (rows[0].held, rows[0].operation_in_flight)
}

async fn pause(store: &PostgresClientStorage, id: &str, paused: Option<bool>) -> (bool, bool) {
    store
        .direct_room_pause(&command(id), "user-1", "private-room", paused, 500)
        .await
        .unwrap()
}

#[tokio::test]
async fn direct_room_pause_survives_reopen_and_drains_without_replaying_writes() {
    exercise_paused_batch(false).await;
}

#[tokio::test]
async fn delivery_redirect_retires_pending_tool_and_binds_prior_effects() {
    exercise_paused_batch(true).await;
}

async fn exercise_paused_batch(redirect: bool) {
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
    input["agent_id"] = json!("agent");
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
    assert_eq!(activity(&store).await, (false, true));
    assert_eq!(pause(&store, "hold-model", Some(true)).await, (true, true));
    assert_eq!(activity(&store).await, (true, true));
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
    assert_eq!(activity(&store).await, (true, false));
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
    assert_eq!(activity(&store).await, (true, true));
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
    assert_eq!(activity(&reopened).await, (true, false));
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
    if redirect {
        use chatos_local_agent_ports::LocalDeliveryStore;
        use chatos_local_agent_protocol::{ChangeMode, DeliveryTarget, RequestTaskChangeCommand};
        let mut target = DeliveryTarget {
            owner_user_id: "user-1".into(),
            task_id: direct.tasks[0].task_id.clone(),
            source_message_id: "message".into(),
            room_id: Some("private-room".into()),
            conversation_id: None,
            operation_id: None,
        };
        let before = reopened.get_delivery_target(&target).await.unwrap();
        target.operation_id = Some("replace".into());
        let mut q = RequestTaskChangeCommand {
            target,
            expected_task_version: before.task_version,
            expected_requirement_version: 1,
            expected_review_id: 0,
            pause_generation: Some(0),
            mode: ChangeMode::Dispatch,
            content: "preview only".into(),
        };
        assert!(reopened
            .request_task_change(&q, &command("stale"), 415)
            .await
            .is_err());
        q.pause_generation = before.pause_generation;
        let receipt = reopened
            .request_task_change(&q, &command("redirect"), 416)
            .await
            .unwrap();
        assert_eq!(receipt.state, "queued");
        assert_eq!(
            receipt,
            reopened
                .request_task_change(&q, &command("redirect-retry"), 417)
                .await
                .unwrap()
        );
        let old = reopened
            .claim_next_tool(
                &command("old"),
                "user-1",
                "worker",
                "old",
                418,
                9000,
                "old",
                None,
                &[],
                None,
            )
            .await
            .unwrap();
        assert!(old.is_none());
        let new = reopened
            .start_next_task_run("user-1", "new-run", "new-start", 420)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(new.input["completed_effects"].as_array().unwrap().len(), 1);
        assert!(new.input["delivery_revisions"][0]
            .as_str()
            .unwrap()
            .contains("preview only"));
        assert_eq!(new.input["requirement_version"], 2);
        assert_eq!(
            pause(&reopened, "pause-again", Some(true)).await,
            (true, false)
        );
        let generation = reopened
            .get_delivery_target(&DeliveryTarget {
                operation_id: None,
                ..q.target.clone()
            })
            .await
            .unwrap()
            .pause_generation;
        assert_ne!(generation, before.pause_generation);
        assert!(reopened
            .claim_next_run(
                &command("held-again"),
                "user-1",
                "worker",
                "again",
                430,
                9000,
                "again"
            )
            .await
            .unwrap()
            .is_none());
        return;
    }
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
