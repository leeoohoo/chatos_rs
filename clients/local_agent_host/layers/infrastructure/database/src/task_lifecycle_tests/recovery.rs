// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn future_contact_async_task_waits_until_its_run_at_deadline() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let mut scheduled = graph();
    scheduled.graph_id = "graph-scheduled".to_string();
    scheduled.tasks.truncate(1);
    scheduled.dependencies.clear();
    scheduled.tasks[0].input["schedule"] = json!({
        "mode": "contact_async",
        "run_at": "1970-01-01T00:00:05Z",
        "run_at_unix_ms": 5_000,
    });
    storage
        .create_task_graph(&command("create-scheduled-graph"), &scheduled, 1_000)
        .await
        .expect("create scheduled graph");

    assert!(storage
        .start_next_task_run("user-1", "run-too-early", "event-too-early", 4_999)
        .await
        .expect("check early schedule")
        .is_none());
    let run = storage
        .start_next_task_run("user-1", "run-on-time", "event-on-time", 5_000)
        .await
        .expect("start due schedule")
        .expect("scheduled Task is due");
    assert_eq!(run.owner_entity_id, "task-a");
}

#[tokio::test]
async fn blocked_internal_result_blocks_task_and_dependents_after_run_finishes() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let mut task_graph = graph();
    task_graph.tasks[0].input["acceptance_report_version"] = json!(1);
    task_graph.tasks[0].input["acceptance_criteria"] = json!(["Inspect protected host"]);
    storage
        .create_task_graph(&command("create-reported-graph"), &task_graph, 1_000)
        .await
        .expect("create graph");
    storage
        .start_next_task_run(
            "user-1",
            "run-reported-blocked",
            "event-start-reported",
            2_000,
        )
        .await
        .expect("start task")
        .expect("ready task");
    let claim = storage
        .claim_next_run(
            &command("claim-reported"),
            "user-1",
            "worker-1",
            "token-reported",
            2_001,
            12_000,
            "event-claim-reported",
        )
        .await
        .expect("claim")
        .expect("run claim");
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
             invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
             side_effecting, requires_approval, approval_status, status, result_json, error_text, \
             version, created_at_unix_ms, updated_at_unix_ms) VALUES('outcome-1', $1, 'batch-1', 'call-1', $2, $3, FALSE, FALSE, 'not_required', \
             'succeeded', '{\"reported\":true}', NULL, 2, 2002, 2002)",
    )
    .bind(&claim.run.run_id)
    .bind(TASK_OUTCOME_REPORT_TOOL)
    .bind(r#"{"result_status":"blocked","reason":"Waiting for a required credential.","final_response":"Blocked pending credentials.","acceptance_checks":[{"criterion_index":0,"status":"blocked","evidence":"User must supply the required credential"}]}"#)
    .execute(&storage.pool)
    .await
    .expect("store reported outcome");
    let run_id = claim.run.run_id.clone();
    storage
        .apply_transition(
            &command("finish-reported"),
            &RunTransition {
                run_id: run_id.clone(),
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
                terminal_outcome: Some(json!({"content": "Model response"})),
                event_id: "event-finish-reported".to_string(),
                event_type: "run_succeeded".to_string(),
                event_payload: json!({"status": "succeeded"}),
                occurred_at_unix_ms: 2_003,
            },
        )
        .await
        .expect("finish run");

    let graph = storage
        .get_task_graph("user-1", "graph-lifecycle")
        .await
        .expect("get graph")
        .expect("graph");
    assert_eq!(graph.tasks[0].status, LocalTaskStatus::Blocked);
    assert_eq!(graph.tasks[0].result_status.as_deref(), Some("blocked"));
    assert_eq!(
        graph.tasks[0].result_reason.as_deref(),
        Some("Waiting for a required credential.")
    );
    assert!(graph.tasks[1..]
        .iter()
        .all(|task| task.status == LocalTaskStatus::Blocked));
    let events = storage
        .list_events(0, 100, Some(&run_id))
        .await
        .expect("list reconciliation events");
    let reconciliation = events
        .iter()
        .find(|event| event.event_type == "task_state_reconciled")
        .expect("task reconciliation event");
    assert_eq!(reconciliation.payload["status"], "blocked");
    assert_eq!(reconciliation.payload["result_status"], "blocked");

    assert_eq!(
        graph.tasks[0].terminal_run_id.as_deref(),
        Some(run_id.as_str())
    );
    assert_eq!(
        graph.tasks[0].terminal_run_status.as_deref(),
        Some("succeeded")
    );
    let page = storage
        .list_runs(
            "user-1",
            chatos_local_agent_protocol::LocalAgentRunListScope::Terminal,
            None,
            None,
            None,
            None,
            10,
        )
        .await
        .expect("list terminal runs with current task state");
    let summary = &page.runs[0];
    assert_eq!(summary.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(summary.task_status, Some(LocalTaskStatus::Blocked));
    assert_eq!(
        summary.current_task_run_id.as_deref(),
        Some(run_id.as_str())
    );
}

#[tokio::test]
async fn plain_final_response_unlocks_a_dependent_task() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let mut graph = graph();
    graph.tasks[0].input["acceptance_report_version"] = json!(1);
    storage
        .create_task_graph(&command("create-missing-result-graph"), &graph, 1_000)
        .await
        .expect("create graph");

    finish_next_with_outcome(
        &storage,
        "run-missing-result",
        LocalAgentRunStatus::Succeeded,
        json!({"content": "Run completed without its required result report"}),
        None,
        2_000,
    )
    .await;

    let graph = storage
        .get_task_graph("user-1", "graph-lifecycle")
        .await
        .expect("get graph")
        .expect("graph");
    assert_eq!(graph.tasks[0].status, LocalTaskStatus::Succeeded);
    assert_eq!(graph.tasks[1].status, LocalTaskStatus::Ready);
}

#[tokio::test]
async fn expired_model_claim_requeues_without_blocking_its_task() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(&command("create-expired-graph"), &graph(), 1_000)
        .await
        .expect("create graph");
    let run = storage
        .start_next_task_run(
            "user-1",
            "run-expired-task",
            "event-start-expired-task",
            2_000,
        )
        .await
        .expect("start task")
        .expect("ready task");
    storage
        .claim_next_run(
            &command("claim-expired-task"),
            "user-1",
            "worker-1",
            "claim-expired-task",
            2_001,
            3_000,
            "event-claim-expired-task",
        )
        .await
        .expect("claim task run")
        .expect("claimed task run");

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_001)
            .await
            .expect("recover expired task run"),
        1
    );

    let recovered_run = storage
        .get_run(&run.run_id)
        .await
        .expect("get run")
        .expect("run");
    assert_eq!(recovered_run.status, LocalAgentRunStatus::ModelReady);
    assert_eq!(recovered_run.iteration, 0);
    assert!(recovered_run.terminal_outcome.is_none());
    let recovered_graph = storage
        .get_task_graph("user-1", "graph-lifecycle")
        .await
        .expect("get graph")
        .expect("graph");
    assert_eq!(recovered_graph.tasks[0].status, LocalTaskStatus::Running);
    assert_eq!(
        recovered_graph.tasks[0].active_run_id.as_deref(),
        Some(run.run_id.as_str())
    );
    assert!(recovered_graph.tasks[1..]
        .iter()
        .all(|task| task.status == LocalTaskStatus::Pending));
}

#[tokio::test]
async fn startup_repairs_a_legacy_needs_review_run_with_a_running_task() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(&command("create-stranded-graph"), &graph(), 1_000)
        .await
        .expect("create graph");
    let run = storage
        .start_next_task_run(
            "user-1",
            "run-stranded-task",
            "event-start-stranded-task",
            2_000,
        )
        .await
        .expect("start task")
        .expect("ready task");
    storage
        .claim_next_run(
            &command("claim-stranded-task"),
            "user-1",
            "worker-1",
            "claim-stranded-task",
            2_001,
            3_000,
            "event-claim-stranded-task",
        )
        .await
        .expect("claim task run")
        .expect("claimed task run");
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'needs_review', version = version + 1, \
         claim_token = NULL, claim_until_unix_ms = NULL WHERE run_id = $1",
    )
    .bind(&run.run_id)
    .execute(&storage.pool)
    .await
    .expect("simulate legacy recovery");

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_001)
            .await
            .expect("repair stranded task run"),
        1
    );

    let recovered_graph = storage
        .get_task_graph("user-1", "graph-lifecycle")
        .await
        .expect("get graph")
        .expect("graph");
    assert_eq!(recovered_graph.tasks[0].status, LocalTaskStatus::Blocked);
    assert!(recovered_graph.tasks[0].active_run_id.is_none());
}

#[tokio::test]
async fn agent_project_tasks_share_workspace_without_a_blanket_terminal_lock() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    create_source_turn(
        &storage,
        "project-chat",
        "source-turn",
        Some(LocalConversationResourceBinding {
            kind: LocalConversationResourceKind::Project,
            resource_id: "wms".into(),
        }),
        100,
    )
    .await;
    let direct = |suffix: &str| {
        let key = suffix.repeat(64);
        let mut graph = writer_graph(
            &format!("agent-direct-graph-{key}"),
            &format!("message-{suffix}"),
            &format!("agent-direct-task-{key}"),
            &[],
        );
        graph.source_entity_type = "agent_direct_message".into();
        graph.tasks[0].input = json!({
            "agent_direct_room_id":"room", "agent_direct_message_id":graph.source_entity_id,
            "agent_id":"agent", "project_id":"wms", "source_conversation_id":"project-chat",
            "objective":"Verify", "prompt":"Verify", "acceptance_report_version":1,
            "tool_options": {
                "requires_execution":true,
                "enabled_builtin_kinds":["CodeMaintainerRead","CodeMaintainerWrite","TerminalController"],
                "plugin_hints":[], "plugin_release_snapshots":[], "external_mcp_config_ids":[]
            }
        });
        graph.validate_direct_project_task().unwrap();
        graph
    };
    let first = direct("a");
    let second = direct("b");
    let mut remote = direct("c");
    remote.tasks[0].input["remote_connection_id"] = json!("remote");
    remote.tasks[0].input["tool_options"]["enabled_builtin_kinds"]
        .as_array_mut()
        .unwrap()
        .push(json!("RemoteConnectionController"));
    remote.validate_direct_project_task().unwrap();
    let main = writer_graph("main", "source-turn", "main-writer", &["src"]);
    let check = |suffix| {
        let mut graph = direct(suffix);
        graph.tasks[0].input["remote_connection_id"] = json!("remote");
        graph.tasks[0].input["tool_options"]["enabled_builtin_kinds"] = json!([
            "CodeMaintainerRead",
            "TerminalController",
            "RemoteConnectionController"
        ]);
        graph.validate_direct_project_task().unwrap();
        graph
    };
    let check_a = check("d");
    let check_b = check("e");
    for graph in [&first, &second, &main, &remote, &check_a, &check_b] {
        storage
            .create_task_graph(&command(&graph.graph_id), graph, 200)
            .await
            .unwrap();
    }
    storage
        .start_next_task_run_for_graph("user-1", &first.graph_id, "run-a", "e-a", 300)
        .await
        .unwrap()
        .expect("first agent task");
    // Same message and effective input, even under another task ID or
    // display title, must not start a second execution.
    let mut duplicate = direct("f");
    duplicate.source_entity_id = first.source_entity_id.clone();
    duplicate.tasks[0].input = first.tasks[0].input.clone();
    duplicate.tasks[0].title = "Another label".into();
    duplicate.validate_direct_project_task().unwrap();
    assert!(matches!(
        storage
            .create_task_graph(&command("duplicate"), &duplicate, 301)
            .await,
        Err(ClientStorageError::Conflict(_))
    ));
    duplicate.tasks[0].input["objective"] = json!("Independent verification\0with pasted output");
    let independent = storage
        .create_task_graph(&command("another-step"), &duplicate, 301)
        .await
        .unwrap();
    assert_eq!(independent.tasks[0].input, duplicate.tasks[0].input);
    let candidates = [
        second.tasks[0].task_id.clone(),
        main.tasks[0].task_id.clone(),
        remote.tasks[0].task_id.clone(),
        check_a.tasks[0].task_id.clone(),
    ];
    let original = storage
        .task_write_lock_blockers("user-1", &candidates, 301)
        .await
        .unwrap();
    assert_eq!(
        original.len(),
        candidates.len(),
        "an unisolated executor keeps the original locks"
    );
    let storage = storage.with_isolated_project_terminals(true);
    let blocked = storage
        .task_write_lock_blockers("user-1", &candidates, 302)
        .await
        .unwrap();
    assert!(!blocked.contains_key(&candidates[0]));
    assert_eq!(blocked[&candidates[1]].task_id, first.tasks[0].task_id);
    assert_eq!(blocked[&candidates[2]].task_id, first.tasks[0].task_id);
    assert!(!blocked.contains_key(&candidates[3]));
    storage
        .start_next_task_run_for_graph("user-1", &check_a.graph_id, "run-d", "e-d", 303)
        .await
        .unwrap()
        .expect("remote with isolated project read can start");
    assert!(
        storage
            .start_next_task_run_for_graph("user-1", &check_b.graph_id, "run-e", "e-e", 303)
            .await
            .unwrap()
            .is_none(),
        "remote operations remain serialized"
    );
    storage
        .start_next_task_run_for_graph("user-1", &second.graph_id, "run-b", "e-b", 303)
        .await
        .unwrap()
        .expect("another local agent task may start while the first runs");
    assert!(storage
        .start_next_task_run_for_graph("user-1", &main.graph_id, "run-c", "e-c", 304)
        .await
        .unwrap()
        .is_none());
}

#[tokio::test]
async fn private_agent_task_uses_the_same_project_write_lock_as_main_chat() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create_source_turn(
        &storage,
        "private-task-project-conversation",
        "private-task-project-turn",
        Some(LocalConversationResourceBinding {
            kind: LocalConversationResourceKind::Project,
            resource_id: "project-a".into(),
        }),
        100,
    )
    .await;
    let main = writer_graph(
        "private-task-main-graph",
        "private-task-project-turn",
        "private-task-main-writer",
        &["src"],
    );
    let mut direct = writer_graph(
        "private-graph",
        "private-message",
        "private-writer",
        &["src/file.swift"],
    );
    direct.source_entity_type = "agent_direct_message".into();
    direct.tasks[0].input["agent_direct_message_id"] = json!("private-message");
    direct.tasks[0].input["agent_direct_room_id"] = json!("private-room");
    direct.tasks[0].input["source_conversation_id"] = json!("private-task-project-conversation");
    direct.tasks[0].input["project_id"] = json!("project-b");
    assert!(storage
        .create_task_graph(&command("bad-private-graph"), &direct, 200)
        .await
        .is_err());
    direct.tasks[0].input["project_id"] = json!("project-a");
    storage
        .create_task_graph(&command("create-private-graph"), &direct, 200)
        .await
        .expect("matching private graph");
    storage
        .create_task_graph(&command("create-main-graph"), &main, 201)
        .await
        .expect("main graph");
    let main_run = storage
        .start_next_task_run_for_graph("user-1", &main.graph_id, "main-run", "main-event", 300)
        .await
        .expect("start main task")
        .expect("main task Run");
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            &direct.graph_id,
            "private-run",
            "private-event",
            301,
        )
        .await
        .expect("check private task admission")
        .is_none());

    storage
        .cancel_run(
            &command("cancel-main-writer"),
            &main_run.run_id,
            Some(main_run.version),
            "release project write lock",
            "cancel-main-writer-event",
            302,
        )
        .await
        .expect("finish main Task");
    finish_next(&storage, "private-run", LocalAgentRunStatus::Succeeded, 303).await;
    let delivered = storage
        .get_task_graph("user-1", &direct.graph_id)
        .await
        .expect("get private graph")
        .expect("private graph");
    assert_eq!(delivered.tasks[0].status, LocalTaskStatus::Succeeded);
}

#[tokio::test]
async fn private_agent_task_without_project_requires_its_own_room_and_terminal_only() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create_source_turn(
        &storage,
        "contact-conversation",
        "start-contact",
        Some(LocalConversationResourceBinding {
            kind: LocalConversationResourceKind::Contact,
            resource_id: "agent-direct-room-1".into(),
        }),
        100,
    )
    .await;
    let direct = |suffix: &str| {
        let key = suffix.repeat(64);
        let mut task = writer_graph(
            &format!("agent-direct-graph-{key}"),
            &format!("message-{suffix}"),
            &format!("agent-direct-task-{key}"),
            &[],
        );
        task.source_entity_type = "agent_direct_message".into();
        task.tasks[0].input = json!({
            "agent_direct_room_id": "room-1", "agent_direct_message_id": task.source_entity_id,
            "agent_id": "agent-1", "source_conversation_id": "contact-conversation",
            "objective": "Check task binding", "prompt": "Check task binding",
            "tool_options": {
                "requires_execution": true, "enabled_builtin_kinds": ["TerminalController"],
                "external_mcp_config_ids": [], "plugin_hints": [], "plugin_release_snapshots": []
            }
        });
        task
    };
    let first = direct("a");
    first.validate_direct_project_task().expect("private task");
    for kinds in [
        json!([]),
        json!(["CodeMaintainerRead"]),
        json!(["TerminalController", "CodeMaintainerWrite"]),
    ] {
        let mut invalid = first.clone();
        invalid.tasks[0].input["tool_options"]["enabled_builtin_kinds"] = kinds;
        assert!(invalid.validate_direct_project_task().is_err());
    }
    for (key, value) in [
        ("project_id", json!(null)),
        ("project_id", json!("different-project")),
        ("project_name", json!("orphan")),
        ("agent_direct_room_id", json!("another-room")),
        ("source_conversation_id", json!("another-contact")),
        ("agent_direct_message_id", json!("another-message")),
    ] {
        let mut invalid = first.clone();
        invalid.tasks[0].input[key] = value;
        assert!(storage
            .create_task_graph(&command(&format!("bad-{key}")), &invalid, 150)
            .await
            .is_err());
    }
    let next = direct("b");
    storage
        .create_task_graph(&command("first"), &first, 200)
        .await
        .expect("first");
    storage
        .create_task_graph(&command("next"), &next, 201)
        .await
        .expect("next");
    storage
        .start_next_task_run_for_graph("user-1", &first.graph_id, "run-a", "event-a", 300)
        .await
        .expect("start")
        .expect("first run");
    assert!(
        storage
            .start_next_task_run_for_graph("user-1", &next.graph_id, "run-b", "event-b", 301)
            .await
            .expect("check lock")
            .is_none(),
        "concurrent terminal tasks in one private room share a write lock"
    );

    let current = storage
        .get_task_graph("user-1", &first.graph_id)
        .await
        .unwrap()
        .unwrap();
    let queued = storage
        .get_task_graph("user-1", &next.graph_id)
        .await
        .unwrap()
        .unwrap();
    let a = &current.tasks[0];
    let b = &queued.tasks[0];
    let mut replacement = direct("c");
    replacement.tasks[0].input["supersedes_task_ids"] = json!([a.task_id, b.task_id]);
    assert!(replacement.validate_direct_project_task().is_err());
    replacement.tasks[0].input["direct_replacement_versions"] = json!([a.version, b.version + 1]);
    assert!(storage
        .create_task_graph(&command("stale"), &replacement, 302)
        .await
        .is_err());
    // Rejecting the second task must also roll back cancellation of the first run.
    assert_eq!(
        storage
            .get_task_graph("user-1", &first.graph_id)
            .await
            .unwrap()
            .unwrap(),
        current
    );
    replacement.tasks[0].input["direct_replacement_versions"] = json!([a.version, b.version]);
    let mut wrong = replacement.clone();
    wrong.tasks[0].input["agent_id"] = json!("other");
    assert!(storage
        .create_task_graph(&command("other"), &wrong, 303)
        .await
        .is_err());
    storage
        .create_task_graph(&command("replace"), &replacement, 304)
        .await
        .unwrap();
    for old in [&first, &next] {
        let cancelled = storage
            .get_task_graph("user-1", &old.graph_id)
            .await
            .unwrap()
            .unwrap();
        let task = &cancelled.tasks[0];
        assert_eq!(task.status, LocalTaskStatus::Cancelled);
        assert!(task.active_run_id.is_none());
        assert_eq!(
            task.replacement_task_ids,
            vec![replacement.tasks[0].task_id.clone()]
        );
        assert!(storage
            .retry_task(
                &command("retry-old"),
                "user-1",
                &task.task_id,
                task.version,
                None,
                None,
                305
            )
            .await
            .is_err());
        assert!(storage
            .restart_task(
                &command("restart-old"),
                "user-1",
                &task.task_id,
                task.version,
                "retry",
                "old",
                306
            )
            .await
            .is_err());
    }
    assert_eq!(
        storage.get_run("run-a").await.unwrap().unwrap().status,
        LocalAgentRunStatus::Cancelled
    );
    let ready = storage
        .start_next_task_run("user-1", "run-c", "event-c", 307)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(ready.owner_entity_id, replacement.tasks[0].task_id);
}

#[tokio::test]
async fn delegated_task_plain_reply_unlocks_dependents_without_grading_text() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let mut graph = graph();
    graph.tasks[0].input["agent_direct_room_id"] = json!("room");
    graph.tasks[0].input["acceptance_report_version"] = json!(1);
    storage
        .create_task_graph(&command("create-unverified"), &graph, 1_000)
        .await
        .unwrap();
    finish_next_with_outcome(
        &storage,
        "run-unverified",
        LocalAgentRunStatus::Succeeded,
        json!({"content":"The service is still listening."}),
        None,
        2_000,
    )
    .await;
    let result = storage
        .get_task_graph("user-1", "graph-lifecycle")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(result.tasks[0].status, LocalTaskStatus::Succeeded);
    assert_eq!(result.tasks[1].status, LocalTaskStatus::Ready);
}

#[tokio::test]
async fn delegated_task_honors_the_reported_status_independently_of_evidence() {
    for (response, status, task, dependent) in [
        (
            json!(null),
            "succeeded",
            LocalTaskStatus::Succeeded,
            LocalTaskStatus::Ready,
        ),
        (
            json!("Verified shutdown."),
            "succeeded",
            LocalTaskStatus::Succeeded,
            LocalTaskStatus::Ready,
        ),
        (
            json!("Wait for authorization."),
            "blocked",
            LocalTaskStatus::Blocked,
            LocalTaskStatus::Blocked,
        ),
        (
            json!("Did not finish."),
            "failed",
            LocalTaskStatus::Failed,
            LocalTaskStatus::Blocked,
        ),
    ] {
        let storage = PostgresClientStorage::connect_isolated().await.unwrap();
        let mut graph = graph();
        graph.tasks[0].input["agent_direct_room_id"] = json!("room");
        graph.tasks[0].input["acceptance_report_version"] = json!(1);
        storage
            .create_task_graph(&command("create-delegated"), &graph, 1_000)
            .await
            .unwrap();
        finish_next_with_outcome(
            &storage,
            "run-delegated",
            LocalAgentRunStatus::Succeeded,
            json!({"task_acceptance":{"final_response":response}}),
            Some(status),
            2_000,
        )
        .await;
        let result = storage
            .get_task_graph("user-1", "graph-lifecycle")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result.tasks[0].status, task);
        assert_eq!(result.tasks[1].status, dependent);
    }
}
