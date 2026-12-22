// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn progress_summary_four_tasks_start_on_claim_update_in_place_and_deliver_full_synthesis() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let turn =
        create_callback_conversation(&storage, "progress", "验收财务项目并交付完整综合结论").await;
    let mut tasks = vec![
        summary_task("progress-a", "流程审查"),
        summary_task("progress-b", "权限审查"),
        summary_task("progress-c", "动态验证"),
        summary_task("progress-final", "综合验收"),
    ];
    for task in &mut tasks {
        task.input["graph_notification_policy"] = json!("progress_summary");
    }
    tasks[3].input["final_delivery"] = json!(true);
    storage
        .create_task_graph(
            &command("create-progress-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-progress".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: turn.turn_id.clone(),
                tasks,
                dependencies: ["progress-a", "progress-b", "progress-c"]
                    .into_iter()
                    .map(|id| LocalTaskDependency {
                        task_id: "progress-final".to_string(),
                        prerequisite_task_id: id.to_string(),
                    })
                    .collect(),
            },
            4_000,
        )
        .await
        .unwrap();
    assert_eq!(
        storage
            .get_conversation("user-1", &turn.conversation_id)
            .await
            .unwrap()
            .unwrap()
            .messages
            .len(),
        1
    );
    let queued = storage
        .start_next_task_run("user-1", "progress-run-a", "start-progress-a", 5_000)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(queued.owner_entity_id, "progress-a");
    assert_eq!(
        storage
            .get_conversation("user-1", &turn.conversation_id)
            .await
            .unwrap()
            .unwrap()
            .messages
            .len(),
        1
    );
    let claim = storage
        .claim_next_run(
            &command("claim-progress-a"),
            "user-1",
            "worker-1",
            "progress-token",
            5_001,
            15_000,
            "claim-progress-event",
        )
        .await
        .unwrap()
        .unwrap();
    let started = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(started.messages.len(), 2);
    let card_id = started.messages[1].message_id.clone();
    assert_eq!(started.messages[1].content, json!("已开始：流程审查"));
    assert_eq!(
        started.messages[1].metadata["task_runner_async"]["event"],
        "task.run.started"
    );
    assert_eq!(
        started.messages[1].metadata["task_runner_async"]["started_at_unix_ms"],
        5_001
    );
    // Replayed start and graph reconciliation neither duplicate nor invent starts.
    let mut connection = storage.pool.acquire().await.unwrap();
    assert!(
        !super::super::write_back_task_run_started(&mut connection, &claim.run, 5_002)
            .await
            .unwrap()
    );
    assert!(
        !super::super::write_back_graph(&mut connection, "graph-progress", 5_002)
            .await
            .unwrap()
    );
    drop(connection);
    storage
        .apply_transition(
            &command("finish-progress-a"),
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
                terminal_outcome: Some(json!({"content": "流程审查完整报告"})),
                event_id: "finish-progress-a-event".to_string(),
                event_type: "run_succeeded".to_string(),
                event_payload: json!({}),
                occurred_at_unix_ms: 5_003,
            },
        )
        .await
        .unwrap();
    let finished = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(finished.messages.len(), 2);
    assert_eq!(finished.messages[1].message_id, card_id);
    assert_eq!(finished.messages[1].content, json!("流程审查完整报告"));
    assert_eq!(
        finished.messages[1].metadata["task_runner_async"]["started_at_unix_ms"],
        5_001
    );
    let mut connection = storage.pool.acquire().await.unwrap();
    assert!(
        !super::super::write_back_task_run_started(&mut connection, &claim.run, 5_004)
            .await
            .unwrap()
    );
    drop(connection);
    finish_task_run(
        &storage,
        "progress-run-b",
        LocalAgentRunStatus::Succeeded,
        6_000,
    )
    .await;
    let partial = storage
        .get_task_graph("user-1", "graph-progress")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(partial.tasks[3].status, LocalTaskStatus::Pending);
    finish_task_run(
        &storage,
        "progress-run-c",
        LocalAgentRunStatus::Succeeded,
        7_000,
    )
    .await;
    let report = format!(
        "# 完整综合结论\n\n{}\n\n```python\nprint('verified')\n```\n\n最终尾部验收证据",
        "详细证据：虚构数据通过验证。\n".repeat(1500)
    );
    finish_task_run_with_outcome(
        &storage,
        "progress-run-final",
        LocalAgentRunStatus::Succeeded,
        8_000,
        json!({
            "content": format!("{report}\npassword=real-secret\nclaim_token: private-token"),
            "result_summary": "这只是短摘要", "reasoning": "private reasoning",
        }),
    )
    .await;
    let completed = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(completed.messages.len(), 6); // User + 4 progress messages + one full delivery.
    assert_eq!(completed.messages[4].content, report);
    assert_eq!(
        completed.messages[5].content["notification_policy"],
        "progress_summary"
    );
    let mut connection = storage.pool.acquire().await.unwrap();
    assert!(
        !super::super::write_back_graph(&mut connection, "graph-progress", 9_000)
            .await
            .unwrap()
    );
    drop(connection);
    let events = storage.list_events(0, 200, None).await.unwrap();
    let starts = events
        .iter()
        .filter(|event| {
            event.event_type == "task_callback_written_back"
                && event.payload["event"] == "task.run.started"
        })
        .collect::<Vec<_>>();
    assert_eq!(starts.len(), 4);
    assert_eq!(starts[3].payload["task_id"], "progress-final");
    assert!(starts[3].created_at_unix_ms > starts[2].created_at_unix_ms);
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "task_graph_written_back")
            .count(),
        1
    );
}

#[test]
fn full_delivery_preserves_markdown_code_and_safe_error_discussion_without_runtime_details() {
    let value = json!({"content": "# 测试\n\n503 timeout 为故障注入场景，不是服务失败。\n\n```python\n    print('ok')\n    password='secret-value'\n```\nreasoning: private\nrun_id: secret-id\nAuthorization: Bearer actual-secret\n结论保留", "reasoning": "hidden"});
    let detail = super::super::full_delivery_detail(&value, false).unwrap();
    assert!(detail.contains("# 测试\n\n503 timeout"));
    assert!(detail.contains("```python\n    print('ok')\n```"));
    assert!(detail.ends_with("结论保留"));
    assert!(!detail.contains("secret"));
    assert!(!detail.contains("hidden"));
}

#[test]
fn completed_result_detail_uses_the_report_without_keyword_filtering() {
    let report = "## 验证结果\n\n第一项通过。\n第二项通过。\n第三项通过。\n`cargo test` 通过。\n`git diff` 确认更新了 `src/task.rs`。";
    let outcome = json!({"content": report});
    let (_, detail) = super::super::user_visible_callback_detail(
        "检查任务",
        "task.completed",
        Some(&outcome),
        false,
    )
    .unwrap();
    assert_eq!(detail, report);
}

#[tokio::test]
async fn progress_summary_failed_synthesis_falls_back_then_retry_delivers_new_generation() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let turn = create_callback_conversation(
        &storage,
        "progress-retry",
        "Complete both areas and deliver the integrated result.",
    )
    .await;
    let mut tasks = vec![
        summary_task("retry-a", "Independent findings"),
        summary_task("retry-b", "Required foundation"),
        summary_task("retry-final", "Synthesis"),
    ];
    for task in &mut tasks {
        task.input["graph_notification_policy"] = json!("progress_summary");
    }
    tasks[2].input["final_delivery"] = json!(true);
    storage
        .create_task_graph(
            &command("create-progress-retry"),
            &CreateTaskGraphCommand {
                graph_id: "graph-progress-retry".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: turn.turn_id.clone(),
                tasks,
                dependencies: ["retry-a", "retry-b"]
                    .into_iter()
                    .map(|id| LocalTaskDependency {
                        task_id: "retry-final".to_string(),
                        prerequisite_task_id: id.to_string(),
                    })
                    .collect(),
            },
            4_000,
        )
        .await
        .unwrap();
    let available = format!(
        "# Available findings\n{}\nFULL_REPORT_END",
        "Verified independently.\n".repeat(1000)
    );
    finish_task_run_with_outcome(
        &storage,
        "retry-run-a",
        LocalAgentRunStatus::Succeeded,
        5_000,
        json!({"content": available}),
    )
    .await;
    finish_task_run_with_outcome(
        &storage,
        "retry-run-b",
        LocalAgentRunStatus::Failed,
        6_000,
        json!({"reason": "Missing required input.\npassword=real-secret"}),
    )
    .await;
    let failed = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    let delivery = failed
        .messages
        .iter()
        .find(|message| message.message_id == "task-graph:graph-progress-retry:1")
        .unwrap();
    let text = delivery.content["delivery_text"].as_str().unwrap();
    assert!(text.contains("partial results: 1 succeeded, 1 failed, and 1 blocked"));
    assert!(failed.messages.iter().any(|message| {
        message.metadata["task_runner_async"]["run_id"] == "retry-run-a"
            && message.content.as_str() == Some(available.as_str())
    }));
    assert!(!text.contains("real-secret"));
    assert!(failed.messages.iter().any(|message| message
        .content
        .as_str()
        .is_some_and(|text| text.contains("Missing required input"))));
    assert!(!failed
        .messages
        .iter()
        .any(
            |message| message.metadata["task_runner_async"]["event"] == "task.run.started"
                && message.metadata["task_runner_async"]["task_id"] == "retry-final"
        ));
    let graph = storage
        .get_task_graph("user-1", "graph-progress-retry")
        .await
        .unwrap()
        .unwrap();
    storage
        .retry_task(
            &command("retry-progress-foundation"),
            "user-1",
            "retry-b",
            graph.tasks[1].version,
            Some("Required input supplied."),
            None,
            7_000,
        )
        .await
        .unwrap();
    finish_task_run(
        &storage,
        "retry-run-b-second",
        LocalAgentRunStatus::Succeeded,
        8_000,
    )
    .await;
    sqlx::query(
        "UPDATE local_agent_runs SET updated_at_unix_ms = 50000 WHERE run_id = 'retry-run-b'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    finish_task_run_with_outcome(
        &storage,
        "retry-run-final",
        LocalAgentRunStatus::Succeeded,
        9_000,
        json!({"content": "# Complete synthesis\nAll evidence reviewed."}),
    )
    .await;
    let recovered = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    let delivery = recovered
        .messages
        .iter()
        .find(|message| message.message_id == "task-graph:graph-progress-retry:2")
        .unwrap();
    assert!(recovered
        .messages
        .iter()
        .any(
            |message| message.metadata["task_runner_async"]["run_id"] == "retry-run-final"
                && message.content == "# Complete synthesis\nAll evidence reviewed."
        ));
    assert_eq!(delivery.content["tasks"][1]["run_id"], "retry-run-b-second");
    let run_cards = recovered
        .messages
        .iter()
        .filter(|message| message.metadata["task_runner_async"]["task_id"] == "retry-b")
        .collect::<Vec<_>>();
    assert_eq!(run_cards.len(), 2);
    assert_eq!(
        run_cards[0].metadata["task_runner_async"]["status"],
        "failed"
    );
    assert_eq!(
        run_cards[1].metadata["task_runner_async"]["status"],
        "succeeded"
    );
    assert_ne!(run_cards[0].message_id, run_cards[1].message_id);
    let mut connection = storage.pool.acquire().await.unwrap();
    assert!(
        !super::super::write_back_graph(&mut connection, "graph-progress-retry", 10_000)
            .await
            .unwrap()
    );
}
