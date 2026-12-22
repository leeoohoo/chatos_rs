// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn new_task_result_reopens_a_failed_main_chat_for_program_owned_recovery() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let turn = create_callback_conversation(&storage, "auto-recovery", "Complete the work").await;
    // create_callback_conversation closes its source Run for callback-only tests; restore a
    // real completed Main Chat state for this recovery scenario.
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'queued', version = 1, terminal_outcome_json = NULL \
         WHERE run_id = $1",
    )
    .bind(&turn.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'running' WHERE turn_id = $1")
        .bind(&turn.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    complete_main_chat_run(&storage, &turn).await;
    let checkpoint = json!({"response": {
        "request_input_items": [{"type":"message","role":"user","content":"start"}],
        "response_output_items": [{
            "type":"function_call", "call_id":"call-wait",
            "name":"wait_for_task_completion", "arguments":"{}"
        }]
    }});
    sqlx::query("UPDATE local_agent_runs SET checkpoint_json = $1 WHERE run_id = $2")
        .bind(checkpoint.to_string().into_bytes())
        .bind(&turn.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, side_effecting, \
         status, result_json, error_text, version, created_at_unix_ms, updated_at_unix_ms) VALUES('invocation-wait', $1, 'batch-wait', 'call-wait', \
         'wait_for_task_completion', '{}', FALSE, 'succeeded', $2, NULL, 3, 2200, 2300)",
    )
    .bind(&turn.run_id)
    .bind(r#"{"accepted":true,"mode":"background"}"#)
    .execute(&storage.pool)
    .await
    .unwrap();
    storage
        .create_task_graph(
            &command("create-auto-recovery-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-auto-recovery".into(),
                owner_user_id: "user-1".into(),
                source_entity_type: "conversation_turn".into(),
                source_entity_id: turn.turn_id.clone(),
                tasks: vec![
                    summary_task("auto-recovery-task", "Recoverable work"),
                    summary_task("user-action-task", "Credential-gated work"),
                ],
                dependencies: vec![],
            },
            4_000,
        )
        .await
        .unwrap();
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'failed', version = version + 1, \
         terminal_outcome_json = $1 WHERE run_id = $2",
    )
    .bind(r#"{"error":"Previous recovery request failed"}"#)
    .bind(&turn.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'failed' WHERE turn_id = $1")
        .bind(&turn.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();

    finish_task_run_with_reported_outcome(
        &storage,
        "auto-recovery-task-run",
        LocalAgentRunStatus::Succeeded,
        5_000,
        json!({"reason":"The first safe method did not produce the required output"}),
        Some(json!({
            "reported":true,
            "result_status":"blocked",
            "reason":"The confirmed dependency no longer exposes the required API",
            "blocker":{
                "classification":"replan_required",
                "evidence":"The confirmed dependency no longer exposes the required API",
                "affected_task_ids":["user-action-task"]
            }
        })),
    )
    .await;
    finish_task_run_with_reported_outcome(
        &storage,
        "user-action-task-run",
        LocalAgentRunStatus::Succeeded,
        6_000,
        json!({"reason":"An approved credential is required"}),
        Some(json!({
            "reported":true,
            "result_status":"blocked",
            "reason":"An approved credential is required",
            "blocker":{
                "classification":"user_action_required",
                "evidence":"No approved credential reference is available",
                "user_question":"Which approved credential reference should this Task use?"
            }
        })),
    )
    .await;

    let source = storage.get_run(&turn.run_id).await.unwrap().unwrap();
    assert_eq!(source.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(
        source.input["task_graph_recovery"]["graph_id"],
        "graph-auto-recovery"
    );
    let recovery = &source.input["task_graph_recovery"];
    assert_eq!(recovery["original_request_excerpt"], "Complete the work");
    assert_eq!(recovery["request_truncated"], false);
    let tasks = recovery["tasks"].as_array().expect("recovery tasks");
    let replanned = tasks
        .iter()
        .find(|task| task["task_id"] == "auto-recovery-task")
        .expect("replan Task");
    assert_eq!(replanned["blocker"]["classification"], "replan_required");
    assert!(replanned["blocker"].get("affected_task_ids").is_none());
    assert_eq!(replanned["retry_allowed"], true);
    let user_action = tasks
        .iter()
        .find(|task| task["task_id"] == "user-action-task")
        .expect("user action Task");
    assert_eq!(
        user_action["blocker"]["classification"],
        "user_action_required"
    );
    assert_eq!(user_action["retry_allowed"], false);
    assert_eq!(
        source.continuation_input.as_ref().unwrap()["type"],
        "tool_results"
    );
    let continuation = source.continuation_input.as_ref().unwrap();
    assert_eq!(continuation["invocations"][0]["call_id"], "call-wait");
    assert_eq!(
        continuation["invocations"][0]["result"]["mode"],
        "background"
    );
    assert_eq!(continuation["guidance"][0]["role"], "system");
    assert!(continuation["guidance"][0]["message"]
        .as_str()
        .is_some_and(|message| message.contains("task_graph_recovery")));
    let invocation_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_tool_invocations WHERE run_id = $1")
            .bind(&turn.run_id)
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(invocation_count, 1, "recovery must not rerun the wait tool");
    let conversation = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        conversation.turns[0].status,
        LocalConversationTurnStatus::Failed
    );
    let claim = storage
        .claim_next_run(
            &command("claim-auto-recovery"),
            "user-1",
            "worker-main",
            "token-auto-recovery",
            5_100,
            15_100,
            "claim-auto-recovery-event",
        )
        .await
        .unwrap()
        .expect("claim Main Chat recovery");
    assert_eq!(claim.run.run_id, turn.run_id);
    assert_eq!(claim.run.status, LocalAgentRunStatus::ModelRunning);
    let conversation_version_after_reopen = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap()
        .conversation
        .version;
    assert_eq!(
        storage
            .get_conversation("user-1", &turn.conversation_id)
            .await
            .unwrap()
            .unwrap()
            .turns[0]
            .status,
        LocalConversationTurnStatus::Running
    );
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'continuation_ready', version = version + 1, \
         claim_token = NULL, claim_until_unix_ms = NULL WHERE run_id = $1",
    )
    .bind(&turn.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    let second_claim = storage
        .claim_next_run(
            &command("claim-auto-recovery-continuation"),
            "user-1",
            "worker-main",
            "token-auto-recovery-continuation",
            5_200,
            15_200,
            "claim-auto-recovery-continuation-event",
        )
        .await
        .unwrap()
        .expect("claim the next recovery iteration after a tool result");
    assert_eq!(second_claim.run.run_id, turn.run_id);
    assert_eq!(second_claim.run.status, LocalAgentRunStatus::ModelRunning);
    assert_eq!(
        storage
            .get_conversation("user-1", &turn.conversation_id)
            .await
            .unwrap()
            .unwrap()
            .conversation
            .version,
        conversation_version_after_reopen,
        "subsequent recovery iterations must not reopen the same Turn again"
    );
    let events = storage.list_events(0, 100, None).await.unwrap();
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "task_graph_recovery_scheduled")
            .count(),
        1
    );
}

#[tokio::test]
async fn blocked_write_task_finishing_before_handoff_is_returned_to_main_chat() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let turn =
        create_callback_conversation(&storage, "blocked-write", "Clean project artifacts").await;
    sqlx::query("UPDATE local_agent_runs SET status = 'waiting_tool_result' WHERE run_id = $1")
        .bind(&turn.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'running' WHERE turn_id = $1")
        .bind(&turn.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    let mut task = summary_task("blocked-write-task", "Clean the project artifacts");
    task.input["tool_options"] = json!({
        "requires_execution": true,
        "enabled_builtin_kinds": ["TerminalController"],
        "plugin_hints": []
    });
    task.input["owned_paths"] = json!(["artifacts"]);
    task.input["expected_outputs"] = json!(["Report changes"]);
    task.input["acceptance_criteria"] = json!(["x".repeat(20_000)]);
    storage
        .create_task_graph(
            &command("create-blocked-write-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-blocked-write".into(),
                owner_user_id: "user-1".into(),
                source_entity_type: "conversation_turn".into(),
                source_entity_id: turn.turn_id.clone(),
                tasks: vec![task],
                dependencies: vec![],
            },
            2_010,
        )
        .await
        .unwrap();
    finish_task_run_with_reported_outcome(
        &storage,
        "blocked-write-task-run",
        LocalAgentRunStatus::Succeeded,
        2_020,
        json!({"content": "Project write blocked before any file was changed"}),
        Some(json!({
            "reported":true,
            "result_status":"blocked",
            "reason":"Project writes were denied",
            "blocker":{"classification":"user_action_required","evidence":"Write was denied"}
        })),
    )
    .await;
    let waiting = storage.get_run(&turn.run_id).await.unwrap().unwrap();
    assert_eq!(waiting.status, LocalAgentRunStatus::WaitingToolResult);
    assert!(waiting.input.get("task_graph_recovery").is_none());

    sqlx::query("UPDATE local_agent_runs SET status = 'queued' WHERE run_id = $1")
        .bind(&turn.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    complete_main_chat_run(&storage, &turn).await;
    let source = storage.get_run(&turn.run_id).await.unwrap().unwrap();
    let task = &source.input["task_graph_recovery"]["tasks"][0];
    assert_eq!(source.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(task["enabled_builtin_kinds"], json!(["TerminalController"]));
    assert_eq!(task["owned_paths"], json!(["artifacts"]));
    assert_eq!(task["expected_outputs"], json!(["Report changes"]));
    assert_eq!(task["additional_input_omitted"], true);
    assert!(task.get("acceptance_criteria").is_none());
    assert_eq!(task["blocker"]["classification"], "user_action_required");
    assert_eq!(task["retry_allowed"], false);
}
