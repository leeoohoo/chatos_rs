// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn expired_claim_reason_is_visible_and_legacy_backfill_is_owner_scoped_and_idempotent() {
    for policy in ["all_tasks", "progress_summary", "graph_summary"] {
        let storage = PostgresClientStorage::connect_isolated().await.unwrap();
        let turn = create_callback_conversation(&storage, policy, "复核虚构财务文字").await;
        let mut task = summary_task("interrupted-task", "财务复核");
        task.input["graph_notification_policy"] = json!(policy);
        storage
            .create_task_graph(
                &command("create-interrupted-graph"),
                &CreateTaskGraphCommand {
                    graph_id: "interrupted-graph".into(),
                    owner_user_id: "user-1".into(),
                    source_entity_type: "conversation_turn".into(),
                    source_entity_id: turn.turn_id,
                    tasks: vec![task],
                    dependencies: vec![],
                },
                4_000,
            )
            .await
            .unwrap();
        storage
            .start_next_task_run("user-1", "interrupted-run", "start-interrupted-run", 5_000)
            .await
            .unwrap()
            .unwrap();
        storage
            .claim_next_run(
                &command("claim-interrupted-run"),
                "user-1",
                "worker",
                "claim",
                5_001,
                6_000,
                "claim-interrupted-event",
            )
            .await
            .unwrap()
            .unwrap();
        sqlx::query(
            "UPDATE local_agent_runs SET status = 'needs_review', version = version + 1, \
             claim_token = NULL, claim_until_unix_ms = NULL, terminal_outcome_json = $1, \
             updated_at_unix_ms = 6_001 WHERE run_id = 'interrupted-run'",
        )
        .bind(
            json!({
                "status": "needs_review",
                "reason_code": "execution_interrupted",
                "error": "Execution was interrupted and the result of the current step could not be confirmed. Review the execution record before retrying to avoid repeating an operation."
            })
            .to_string(),
        )
        .execute(&storage.pool)
        .await
        .unwrap();
        let mut connection = storage.pool.acquire().await.unwrap();
        PostgresClientStorage::insert_event(
            &mut connection,
            "legacy-expired-interrupted-run",
            "interrupted-run",
            "claim_expired_needs_review",
            &json!({"reason": "legacy model claim recovery"}),
            6_001,
        )
        .await
        .unwrap();
        drop(connection);
        assert_eq!(
            storage
                .recover_expired_claims("user-1", 6_001)
                .await
                .unwrap(),
            1
        );
        let history = storage
            .get_conversation("user-1", &turn.conversation_id)
            .await
            .unwrap()
            .unwrap();
        assert!(
            history
                .messages
                .iter()
                .any(|message| message.content.to_string().contains("任务执行意外中断")),
            "{policy}"
        );
        let graph = storage
            .get_task_graph("user-1", "interrupted-graph")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(graph.tasks[0].status, LocalTaskStatus::Blocked);
        let version = graph.tasks[0].version;
        // Simulate the old format: no outcome, but a durable expired-claim event exists.
        sqlx::query("UPDATE local_agent_runs SET terminal_outcome_json = NULL WHERE run_id = 'interrupted-run'").execute(&storage.pool).await.unwrap();
        assert_eq!(
            storage
                .recover_expired_claims("user-2", 7_000)
                .await
                .unwrap(),
            0
        );
        assert!(storage
            .get_run("interrupted-run")
            .await
            .unwrap()
            .unwrap()
            .terminal_outcome
            .is_none());
        assert_eq!(
            storage
                .recover_expired_claims("user-1", 7_000)
                .await
                .unwrap(),
            1
        );
        let repaired = storage.get_run("interrupted-run").await.unwrap().unwrap();
        assert_eq!(repaired.status, LocalAgentRunStatus::NeedsReview);
        assert_eq!(repaired.updated_at_unix_ms, 6_001);
        assert_eq!(
            repaired.terminal_outcome.as_ref().unwrap()["reason_code"],
            "execution_interrupted"
        );
        assert_eq!(
            storage
                .recover_expired_claims("user-1", 8_000)
                .await
                .unwrap(),
            0
        );
        let after = storage
            .get_task_graph("user-1", "interrupted-graph")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(after.tasks[0].version, version);
        assert!(after.tasks[0].active_run_id.is_none());
        let final_history = storage
            .get_conversation("user-1", &turn.conversation_id)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(final_history.messages.len(), history.messages.len());
        // Without the recovery event, an unknown needs_review is not relabelled.
        sqlx::query("UPDATE local_agent_runs SET terminal_outcome_json = NULL WHERE run_id = 'interrupted-run'").execute(&storage.pool).await.unwrap();
        sqlx::query(
            "DELETE FROM local_agent_events WHERE event_type = 'claim_expired_needs_review'",
        )
        .execute(&storage.pool)
        .await
        .unwrap();
        assert_eq!(
            storage
                .recover_expired_claims("user-1", 9_000)
                .await
                .unwrap(),
            0
        );
        assert!(storage
            .get_run("interrupted-run")
            .await
            .unwrap()
            .unwrap()
            .terminal_outcome
            .is_none());
        let cancelled = storage
            .cancel_task(
                &command("cancel-interrupted"),
                "user-1",
                "interrupted-task",
                Some(version),
                "不再继续这项任务",
                &[],
                "cancel-interrupted-event",
                10_000,
            )
            .await
            .unwrap();
        assert_eq!(cancelled.tasks[0].status, LocalTaskStatus::Cancelled);
        let cancelled_history = storage
            .get_conversation("user-1", &turn.conversation_id)
            .await
            .unwrap()
            .unwrap();
        if policy != "graph_summary" {
            let callback = cancelled_history
                .messages
                .iter()
                .find(|message| {
                    message.metadata.pointer("/task_runner_async/event")
                        == Some(&json!("task.cancelled"))
                })
                .unwrap();
            assert_eq!(
                callback
                    .metadata
                    .pointer("/task_runner_async/finished_at_unix_ms"),
                Some(&json!(10_000))
            );
            assert!(!callback.content.to_string().contains("需要检查执行结果"));
        }
        assert_eq!(
            storage
                .get_run("interrupted-run")
                .await
                .unwrap()
                .unwrap()
                .status,
            LocalAgentRunStatus::NeedsReview
        );
    }
}

#[tokio::test]
async fn historical_diagnostic_repair_preserves_successful_retry_and_existing_callback_ids() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let turn = create_callback_conversation(&storage, "legacy-callback", "复核虚构财务文字").await;
    storage
        .create_task_graph(
            &command("create-legacy-callback"),
            &CreateTaskGraphCommand {
                graph_id: "legacy-callback-graph".into(),
                owner_user_id: "user-1".into(),
                source_entity_type: "conversation_turn".into(),
                source_entity_id: turn.turn_id,
                tasks: vec![summary_task("legacy-callback-task", "财务复核")],
                dependencies: vec![],
            },
            4_000,
        )
        .await
        .unwrap();
    storage
        .start_next_task_run(
            "user-1",
            "legacy-interrupted",
            "start-legacy-interrupted",
            5_000,
        )
        .await
        .unwrap()
        .unwrap();
    storage
        .claim_next_run(
            &command("claim-legacy-interrupted"),
            "user-1",
            "worker",
            "claim",
            5_001,
            6_000,
            "claim-legacy-event",
        )
        .await
        .unwrap()
        .unwrap();
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'needs_review', version = version + 1, \
         claim_token = NULL, claim_until_unix_ms = NULL, terminal_outcome_json = $1, \
         updated_at_unix_ms = 6_001 WHERE run_id = 'legacy-interrupted'",
    )
    .bind(
        json!({
            "status": "needs_review",
            "reason_code": "execution_interrupted",
            "error": "Execution was interrupted and the result of the current step could not be confirmed. Review the execution record before retrying to avoid repeating an operation."
        })
        .to_string(),
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    PostgresClientStorage::insert_event(
        &mut connection,
        "legacy-expired-callback-run",
        "legacy-interrupted",
        "claim_expired_needs_review",
        &json!({"reason": "legacy model claim recovery"}),
        6_001,
    )
    .await
    .unwrap();
    drop(connection);
    storage
        .recover_expired_claims("user-1", 6_001)
        .await
        .unwrap();
    let graph = storage
        .get_task_graph("user-1", "legacy-callback-graph")
        .await
        .unwrap()
        .unwrap();
    storage
        .retry_task(
            &command("retry-legacy"),
            "user-1",
            "legacy-callback-task",
            graph.tasks[0].version,
            None,
            None,
            7_000,
        )
        .await
        .unwrap();
    finish_task_run(
        &storage,
        "successful-retry",
        LocalAgentRunStatus::Succeeded,
        8_000,
    )
    .await;
    let run = storage.get_run("successful-retry").await.unwrap().unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    PostgresClientStorage::insert_event(
        &mut connection,
        &format!(
            "task-callback:legacy-callback-task:successful-retry:task.completed:{}",
            run.version
        ),
        "successful-retry",
        "task_callback_written_back",
        &json!({"event": "task.completed"}),
        8_002,
    )
    .await
    .unwrap();
    let callback_count_before: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_agent_events WHERE event_type = 'task_callback_written_back'",
    )
    .fetch_one(&mut *connection)
    .await
    .unwrap();
    // Simulate an older message display and its version-only event ID, with no Run change.
    sqlx::query("UPDATE local_conversation_messages SET content_json = $1 WHERE payload_field(metadata_json, '$.task_runner_async.run_id') = 'successful-retry'")
        .bind(json!("旧的完成提示").to_string()).execute(&mut *connection).await.unwrap();
    assert!(
        super::super::write_back_terminal_task_run(&mut connection, &run, 8_003)
            .await
            .unwrap()
    );
    assert!(
        !super::super::write_back_terminal_task_run(&mut connection, &run, 8_004)
            .await
            .unwrap()
    );
    // Restoring the same content a second time must emit a new mutation event,
    // while replaying an unchanged message must not emit anything.
    sqlx::query("UPDATE local_conversation_messages SET content_json = $1 WHERE payload_field(metadata_json, '$.task_runner_async.run_id') = 'successful-retry'")
        .bind(json!("旧的完成提示").to_string()).execute(&mut *connection).await.unwrap();
    assert!(
        super::super::write_back_terminal_task_run(&mut connection, &run, 8_005)
            .await
            .unwrap()
    );
    assert!(
        !super::super::write_back_terminal_task_run(&mut connection, &run, 8_006)
            .await
            .unwrap()
    );
    let callback_count_after: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_agent_events WHERE event_type = 'task_callback_written_back'",
    )
    .fetch_one(&mut *connection)
    .await
    .unwrap();
    assert_eq!(callback_count_after, callback_count_before + 2);
    drop(connection);
    let before = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    let task_before = storage
        .get_task_graph("user-1", "legacy-callback-graph")
        .await
        .unwrap()
        .unwrap();
    sqlx::query("UPDATE local_agent_runs SET terminal_outcome_json = NULL WHERE run_id = 'legacy-interrupted'").execute(&storage.pool).await.unwrap();
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 9_000)
            .await
            .unwrap(),
        1
    );
    let after = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(after.messages, before.messages, "Repairing an old interrupted Run cannot rewrite current or historical callbacks after a successful retry");
    let task_after = storage
        .get_task_graph("user-1", "legacy-callback-graph")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(task_after.tasks, task_before.tasks);
    assert_eq!(task_after.tasks[0].status, LocalTaskStatus::Succeeded);
    assert_eq!(
        storage
            .recover_expired_claims("user-1", 10_000)
            .await
            .unwrap(),
        0
    );
}
