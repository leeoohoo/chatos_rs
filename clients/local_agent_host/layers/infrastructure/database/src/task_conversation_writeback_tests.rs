// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::{
    IdempotentCommand, LocalAgentRunStore, LocalAgentTaskStore, LocalConversationStore,
    RunTransition, SqliteClientStorage,
};
use chatos_local_agent_protocol::{
    CreateConversationCommand, CreateTaskGraphCommand, LocalAgentRunRecord, LocalAgentRunStatus,
    LocalConversationResourceBinding, LocalConversationResourceKind, LocalConversationTurnStatus,
    LocalTaskDependency, LocalTaskGraphStatus, LocalTaskSpec, LocalTaskStatus,
    StartConversationTurnCommand,
};
use serde_json::{json, Value};

fn command(command_id: &str) -> IdempotentCommand {
    IdempotentCommand {
        command_id: command_id.to_string(),
        request_fingerprint: command_id.to_string(),
        persist_receipt: true,
    }
}

fn conversation_run(turn: &StartConversationTurnCommand) -> LocalAgentRunRecord {
    LocalAgentRunRecord {
        run_id: turn.run_id.clone(),
        owner_user_id: "user-1".to_string(),
        owner_entity_type: "conversation_turn".to_string(),
        owner_entity_id: turn.turn_id.clone(),
        profile_key: "main_chat".to_string(),
        model_config_ref: turn.model_config_ref.clone(),
        model_config_revision: turn.model_config_revision.clone(),
        capability_policy_revision: turn.capability_policy_revision.clone(),
        input: json!({
            "conversation_id": turn.conversation_id,
            "agent_id": "jiguli",
            "message": turn.message,
            "attachments": []
        }),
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
        created_at_unix_ms: 2_000,
        updated_at_unix_ms: 2_000,
    }
}

#[test]
fn completed_callback_preserves_the_original_objective_fallback() {
    let content = super::callback_content(
        "Inspect project",
        "Inspect the bound project and explain how to run it.",
        "task.completed",
        None,
        true,
    );

    assert_eq!(
        content,
        "Inspect the bound project and explain how to run it."
    );
}

#[test]
fn short_choice_keeps_the_task_language_for_progress_callbacks() {
    assert!(!super::callback_prefers_english(
        &json!({"text": "A"}),
        "初始化并实现全新 IAM 工程基础",
        "创建项目工程",
    ));
    assert!(super::callback_prefers_english(
        &json!({"text": "A"}),
        "Initialize IAM foundation",
        "Create the project",
    ));
}

#[test]
fn completed_callback_keeps_managed_artifact_markdown_link_clickable() {
    let artifact_link = "[下载《收工提醒实施计划》](chatos-plugin-artifacts/agent-7766819f-98e3-45c7-9c2f-1754e080c9fa/pa_ae358dcf1e4140a3bbc01e78c61d4ce1/%E6%94%B6%E5%B7%A5%E6%8F%90%E9%86%92-V1-%E5%9B%9B%E4%BB%BB%E5%8A%A1%E5%AE%9E%E6%96%BD%E8%AE%A1%E5%88%92-solution-dc645096.md)";
    let content = super::callback_content(
        "Deliver plan",
        "Deliver the confirmed plan.",
        "task.completed",
        Some(&json!({
            "content": format!("## 已交付\n\n{artifact_link}\n\n### 交付摘要\n\n- 已保留两项需求和四个任务。")
        })),
        false,
    );

    assert!(
        content.contains(artifact_link),
        "the callback must not truncate a managed artifact URL inside Markdown"
    );
}

#[test]
fn completed_callback_keeps_the_artifact_link_in_the_original_report() {
    let artifact_link = "[下载 IAM 完整实施方案](chatos-plugin-artifacts/agent-iam/pa_solution/IAM-%E5%AE%8C%E6%95%B4%E5%AE%9E%E6%96%BD%E6%96%B9%E6%A1%88.md)";
    let content = super::callback_content(
        "Deliver IAM solution",
        "Deliver the complete IAM solution as a file.",
        "task.completed",
        Some(&json!({
            "content": format!(
                "## 正式实施方案已交付\n\n- **文件名**：IAM-完整实施方案.md\n- **格式**：Solution Studio 原生 Markdown\n- **版本**：v2.0\n- **日期**：2026-10-15\n- **打开 / 下载**：{artifact_link}\n\n文件正文已完整包含方案与研发任务。"
            )
        })),
        false,
    );

    assert!(
        content.contains(artifact_link),
        "managed delivery must retain the link in the original report: {content}"
    );
    assert!(
        content.contains("]("),
        "the managed Markdown destination must remain intact"
    );
}

#[test]
fn failed_task_display_distinguishes_execution_from_unverified_acceptance() {
    let unverified = json!({"task_acceptance": {"status": "failed", "reason": "Download not checked", "acceptance_checks": [
        {"criterion_index": 0, "status": "passed", "evidence": "Created draft"},
        {"criterion_index": 1, "status": "not_verified", "evidence": "Download not checked"}
    ]}});
    let rejected = json!({"task_acceptance": {"status": "failed", "reason": "Export missing", "acceptance_checks": [
        {"criterion_index": 0, "status": "failed", "evidence": "Export missing"}
    ]}});
    assert_eq!(
        super::task_display_status("failed", Some("succeeded"), Some(&unverified)),
        "evidence_incomplete"
    );
    assert_eq!(
        super::task_display_status("failed", Some("succeeded"), Some(&rejected)),
        "acceptance_failed"
    );
    assert_eq!(
        super::task_display_status("failed", Some("failed"), Some(&unverified)),
        "execution_failed"
    );
    assert_eq!(
        super::task_display_status("blocked", Some("succeeded"), Some(&unverified)),
        "blocked"
    );
    assert_eq!(
        super::task_display_status("succeeded", Some("succeeded"), None),
        "completed"
    );
    assert_eq!(
        super::task_display_status("succeeded", Some("succeeded"), Some(&unverified)),
        "evidence_incomplete"
    );
    assert_eq!(
        super::task_display_status("succeeded", Some("succeeded"), Some(&rejected)),
        "acceptance_failed"
    );
    let content = super::callback_content_with_status(
        "Research",
        "Research the source",
        "task.failed",
        Some(&json!({"reason": "Publication date not verified"})),
        true,
        "evidence_incomplete",
    );
    assert!(content.starts_with("I completed part of this, but couldn't verify everything yet."));
    let summary = super::graph_summary_text(
        LocalTaskGraphStatus::Failed,
        &[
            json!({"title":"Research", "status":"failed", "display_status":"evidence_incomplete", "summary":"Publication date not verified"}),
        ],
        true,
    );
    assert!(
        summary.starts_with("The work has partial results; some items still need verification.")
    );
    assert!(summary.contains("Research [partially complete; not fully verified]"));
    let completed_summary = super::graph_summary_text(
        LocalTaskGraphStatus::Succeeded,
        &[
            json!({"title":"Acceptance", "status":"succeeded", "display_status":"acceptance_failed", "summary":"Export did not land on disk"}),
        ],
        false,
    );
    assert!(completed_summary.starts_with("全部任务均已执行完成，但验收发现了未满足的要求。"));
    assert!(completed_summary.contains("Acceptance [未通过验收]"));
}

#[test]
fn completed_task_acceptance_display_preserves_result_and_check_precedence() {
    for (result_status, checks, expected) in [
        ("blocked", vec!["failed", "not_verified"], "result_blocked"),
        (
            "failed",
            vec!["passed", "not_verified"],
            "evidence_incomplete",
        ),
        (
            "failed",
            vec!["not_verified", "failed"],
            "acceptance_failed",
        ),
        ("failed", vec!["passed"], "acceptance_failed"),
        ("failed", vec![], "acceptance_failed"),
        ("succeeded", vec!["passed"], "completed"),
    ] {
        let outcome = json!({"task_acceptance": {
            "result_status": result_status,
            // The new field must take precedence over the compatibility field.
            "status": "succeeded",
            "reason": "Acceptance result",
            "acceptance_checks": checks.iter().enumerate().map(|(index, status)| {
                json!({"criterion_index": index, "status": status, "evidence": "Check result"})
            }).collect::<Vec<_>>()
        }});
        assert_eq!(
            super::task_display_status("succeeded", Some("succeeded"), Some(&outcome)),
            expected,
            "result_status={result_status}, checks={checks:?}"
        );
    }
}

#[test]
fn blocked_delivery_summary_never_falls_back_to_unknown() {
    let summary = super::graph_summary_text(
        LocalTaskGraphStatus::Failed,
        &[
            json!({
                "title": "Create plan",
                "status": "succeeded",
                "display_status": "result_blocked",
                "summary": "The saved revision did not change"
            }),
            json!({
                "title": "Implement plan",
                "status": "blocked",
                "display_status": "dependency_blocked"
            }),
        ],
        false,
    );
    assert!(summary.starts_with("任务组因前置任务交付阻塞而停止，依赖任务没有启动。"));
    assert!(summary.contains("[执行结束，交付阻塞]"));
    assert!(summary.contains("[未启动，前置任务未满足]"));
    assert!(!summary.contains("unknown"));
}

#[path = "tests/incremental_writeback_tests.rs"]
mod incremental_writeback_tests;

#[tokio::test]
async fn progress_summary_four_tasks_start_on_claim_update_in_place_and_deliver_full_synthesis() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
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
        !super::write_back_task_run_started(&mut connection, &claim.run, 5_002)
            .await
            .unwrap()
    );
    assert!(
        !super::write_back_graph(&mut connection, "graph-progress", 5_002)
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
        !super::write_back_task_run_started(&mut connection, &claim.run, 5_004)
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
        !super::write_back_graph(&mut connection, "graph-progress", 9_000)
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
    let detail = super::full_delivery_detail(&value, false).unwrap();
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
    let (_, detail) = super::user_visible_callback_detail(
        "检查任务", "task.completed", Some(&outcome), false,
    ).unwrap();
    assert_eq!(detail, report);
}

#[tokio::test]
async fn progress_summary_failed_synthesis_falls_back_then_retry_delivers_new_generation() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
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
    sqlx::query("UPDATE local_agent_runs SET updated_at_unix_ms = 50000 WHERE run_id = 'retry-run-b'")
        .execute(&storage.pool).await.unwrap();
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
    assert!(recovered.messages.iter().any(|message|
        message.metadata["task_runner_async"]["run_id"] == "retry-run-final"
            && message.content == "# Complete synthesis\nAll evidence reviewed."));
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
        !super::write_back_graph(&mut connection, "graph-progress-retry", 10_000)
            .await
            .unwrap()
    );
}

#[tokio::test]
async fn progress_summary_cancelled_queued_graph_does_not_invent_start_callbacks() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let turn =
        create_callback_conversation(&storage, "progress-cancel", "Stop this work if cancelled.")
            .await;
    let mut tasks = vec![
        summary_task("cancel-progress-root", "Draft"),
        summary_task("cancel-progress-final", "Synthesis"),
    ];
    for task in &mut tasks {
        task.input["graph_notification_policy"] = json!("progress_summary");
    }
    tasks[1].input["final_delivery"] = json!(true);
    storage
        .create_task_graph(
            &command("create-progress-cancel"),
            &CreateTaskGraphCommand {
                graph_id: "graph-progress-cancel".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: turn.turn_id.clone(),
                tasks,
                dependencies: vec![LocalTaskDependency {
                    task_id: "cancel-progress-final".to_string(),
                    prerequisite_task_id: "cancel-progress-root".to_string(),
                }],
            },
            4_000,
        )
        .await
        .unwrap();
    storage
        .start_next_task_run("user-1", "cancel-queued-run", "queue-cancel", 4_500)
        .await
        .unwrap();
    let graph = storage
        .get_task_graph("user-1", "graph-progress-cancel")
        .await
        .unwrap()
        .unwrap();
    let version = graph
        .tasks
        .iter()
        .find(|task| task.task_id == "cancel-progress-root")
        .unwrap()
        .version;
    storage
        .cancel_task(
            &command("cancel-progress-root"),
            "user-1",
            "cancel-progress-root",
            Some(version),
            "User cancelled.",
            &[],
            "cancel-progress-event",
            5_000,
        )
        .await
        .unwrap();
    let messages = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap()
        .messages;
    assert!(messages
        .iter()
        .all(|message| message.metadata["task_runner_async"]["started_at_unix_ms"].is_null()));
    assert!(messages
        .iter()
        .any(|message| message.metadata["task_runner_async"]["event"] == "task.cancelled"));
    assert!(messages.last().unwrap().content["delivery_text"]
        .as_str()
        .unwrap()
        .contains("work was stopped"));
    let events = storage.list_events(0, 100, None).await.unwrap();
    assert!(events
        .iter()
        .all(|event| event.payload["event"] != "task.run.started"));
}

#[test]
fn callback_detail_hides_runtime_secrets_but_keeps_error_facts() {
    assert_eq!(
        super::sanitize_visible_detail(
            "authorization: Bearer secret-token\nreasoning: private",
            true
        ),
        None
    );
    assert_eq!(
        super::sanitize_visible_detail(
            "Completed the inspection.\npassword=real-secret-value\nNo files changed.",
            true
        ),
        Some("Completed the inspection.\nNo files changed.".to_string())
    );
    assert_eq!(
        super::sanitize_visible_detail(
            "Completed the inspection.\nSend Bearer actual-secret-token to the API.",
            true
        ),
        Some("Completed the inspection.".to_string())
    );
    assert_eq!(
        super::sanitize_visible_detail("任务 `123e4567-e89b-12d3-a456-426614174000` 已完成", false),
        Some("任务 已完成".to_string())
    );
    assert_eq!(
        super::sanitize_visible_detail("upstream returned status 503", true),
        Some("upstream returned status 503".to_string())
    );
    assert_eq!(
        super::callback_content(
            "Inspect project",
            "Inspect the project",
            "task.failed",
            Some(&json!({"error": "upstream returned status 503"})),
            true,
        ),
        "I couldn't complete this.\n\nupstream returned status 503"
    );
    assert_eq!(
        super::callback_content(
            "Inspect project",
            "Inspect the project",
            "task.failed",
            Some(&json!({"error": "upstream connect error after 3 retries"})),
            true,
        ),
        "I couldn't complete this.\n\nupstream connect error after 3 retries"
    );
    assert_eq!(
        super::callback_content(
            "Inspect project",
            "Inspect the project",
            "task.blocked",
            Some(&json!({"error": "task_runner_run_phase failed"})),
            true,
        ),
        "I can't continue yet.\n\ntask_runner_run_phase failed"
    );
}

#[test]
fn completed_callback_keeps_documented_authentication_placeholders() {
    let outcome = json!({
        "content": "## 扫码报工当前流程\n\n确认结论：扫码入口按二维码类型分流。\n\nAPI 客户端从 storage 读取 `wms_access_token` 并附带 `Authorization: Bearer ...`，401 会清除 token。"
    });

    let content = super::callback_content(
        "梳理扫码报工逻辑",
        "检查扫码报工逻辑",
        "task.completed",
        Some(&outcome),
        false,
    );

    assert!(content.contains("扫码报工当前流程"));
    assert!(content.contains("确认结论：扫码入口按二维码类型分流。"));
    assert_ne!(content, "请求失败，请稍后重试。");
}

#[test]
fn completed_callback_keeps_success_report_that_discusses_runtime_errors() {
    let outcome = json!({
        "content": "已跑通 IAM 本地全链路，所有验收项通过。\n\n- 修复：未知路由由错误的 500 改为 RFC 9457 404。\n- 验证：timeout、service unavailable、connection refused、upstream connect error 与 task_runner_run_phase failed 场景均有覆盖。"
    });

    let content = super::callback_content(
        "跑通 IAM 本地全链路（不提交）",
        "验证 IAM 本地全链路",
        "task.completed",
        Some(&outcome),
        false,
    );

    assert!(content.contains("已跑通 IAM 本地全链路"));
    assert!(content.contains("错误的 500 改为 RFC 9457 404"));
    assert!(content.contains("upstream connect error"));
    assert!(content.contains("task_runner_run_phase failed"));
    assert_ne!(content, "服务暂时不可用，请稍后重试。");
    assert_ne!(content, "任务暂时无法启动，请稍后重试。");
}

#[tokio::test]
async fn succeeded_writeback_sends_the_full_report_to_chat_and_memory() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    storage
        .configure_memory_projection("user-1", "chatos", 1_000)
        .await
        .unwrap();
    let report = format!(
        "# 本地全链路验收\n\n已完成。\n\n| 场景 | 结果 |\n| --- | --- |\n| 500 | 404 |\n| timeout | recovered |\n\n{}\n\n```sh\ncargo test\n```\n\n[来源](https://example.com/report)",
        "验证证据和计费条件。".repeat(65),
    );
    let turn = create_callback_conversation(
        &storage,
        "successful-error-discussion",
        "跑通 IAM 本地全链路（不提交）",
    )
    .await;
    storage
        .create_task_graph(
            &command("create-successful-error-discussion-graph"),
            &CreateTaskGraphCommand {
                graph_id: "successful-error-discussion-graph".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: turn.turn_id.clone(),
                tasks: vec![summary_task(
                    "successful-error-discussion-task",
                    "跑通 IAM 本地全链路（不提交）",
                )],
                dependencies: Vec::new(),
            },
            4_000,
        )
        .await
        .unwrap();
    finish_task_run_with_outcome(
        &storage,
        "successful-error-discussion-run",
        LocalAgentRunStatus::Succeeded,
        5_000,
        json!({
            "report": report,
            "content": "另有简短说明。",
            "result_summary": "短摘要。",
            "reasoning": "internal reasoning must not be displayed",
        }),
    )
    .await;

    let conversation = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    let callback = conversation
        .messages
        .iter()
        .find(|message| {
            message.metadata["task_runner_async"]["task_id"] == "successful-error-discussion-task"
        })
        .expect("completed Task callback");
    assert_eq!(callback.content.as_str(), Some(report.as_str()));
    assert_eq!(
        callback.metadata["task_runner_async"]["event"],
        "task.completed"
    );
    assert_eq!(
        callback.metadata["task_runner_async"]["status"],
        "succeeded"
    );
    let (thread_id, status, payload): (String, String, String) = sqlx::query_as(
        "SELECT thread_id, status, payload_json FROM local_memory_outbox WHERE record_id = ?",
    )
    .bind(&callback.message_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    let payload: Value = serde_json::from_str(&payload).unwrap();
    assert_eq!(thread_id, "client-agent:agent:jiguli");
    assert_eq!(status, "pending");
    assert_eq!(payload["content"].as_str(), Some(report.as_str()));
    assert_eq!(payload["metadata"]["conversation_id"], turn.conversation_id);
}

async fn finish_task_run(
    storage: &SqliteClientStorage,
    run_id: &str,
    status: LocalAgentRunStatus,
    now_unix_ms: i64,
) {
    finish_task_run_with_outcome(
        storage,
        run_id,
        status,
        now_unix_ms,
        json!({
            "content": format!("Result from {run_id}"),
            "reasoning": "internal reasoning must not be displayed",
        }),
    )
    .await;
}

async fn finish_task_run_with_outcome(
    storage: &SqliteClientStorage,
    run_id: &str,
    status: LocalAgentRunStatus,
    now_unix_ms: i64,
    outcome: Value,
) {
    finish_task_run_with_reported_outcome(storage, run_id, status, now_unix_ms, outcome, None)
        .await;
}

async fn finish_task_run_with_reported_outcome(
    storage: &SqliteClientStorage,
    run_id: &str,
    status: LocalAgentRunStatus,
    now_unix_ms: i64,
    outcome: Value,
    reported_outcome: Option<Value>,
) {
    storage
        .start_next_task_run("user-1", run_id, &format!("start-{run_id}"), now_unix_ms)
        .await
        .expect("start Task Run")
        .expect("runnable Task");
    let claim = storage
        .claim_next_run(
            &command(&format!("claim-{run_id}")),
            "user-1",
            "worker-1",
            &format!("token-{run_id}"),
            now_unix_ms + 1,
            now_unix_ms + 10_000,
            &format!("claim-event-{run_id}"),
        )
        .await
        .expect("claim Task Run")
        .expect("Task Run claim");
    if let Some(reported_outcome) = reported_outcome {
        sqlx::query(
            "INSERT INTO local_agent_tool_invocations(\
             invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
             side_effecting, requires_approval, approval_status, status, result_json, error_text, \
             version, created_at_unix_ms, updated_at_unix_ms) \
             VALUES(?, ?, ?, ?, ?, ?, 0, 0, 'not_required', 'succeeded', ?, NULL, 2, ?, ?)",
        )
        .bind(format!("outcome-{run_id}"))
        .bind(&claim.run.run_id)
        .bind(format!("batch-{run_id}"))
        .bind(format!("call-{run_id}"))
        .bind("task_run_process_report_outcome")
        .bind(reported_outcome.to_string())
        .bind(reported_outcome.to_string())
        .bind(now_unix_ms + 1)
        .bind(now_unix_ms + 1)
        .execute(&storage.pool)
        .await
        .expect("store reported Task outcome");
    }
    storage
        .apply_transition(
            &command(&format!("finish-{run_id}")),
            &RunTransition {
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: status,
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: None,
                clear_continuation_input: true,
                terminal_outcome: Some(outcome),
                event_id: format!("finish-event-{run_id}"),
                event_type: format!("run_{}", status.as_str()),
                event_payload: json!({"status": status}),
                occurred_at_unix_ms: now_unix_ms + 2,
            },
        )
        .await
        .expect("finish Task Run");
}

async fn create_callback_conversation(
    storage: &SqliteClientStorage,
    suffix: &str,
    message: &str,
) -> StartConversationTurnCommand {
    let conversation_id = format!("conversation-{suffix}");
    let turn = StartConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: conversation_id.clone(),
        expected_conversation_version: 1,
        conversation_if_missing: None,
        turn_id: format!("turn-{suffix}"),
        message_id: format!("message-{suffix}"),
        run_id: format!("conversation-run-{suffix}"),
        message: message.to_string(),
        message_metadata: json!({}),
        attachments: Vec::new(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        max_iterations: 8,
    };
    storage
        .create_conversation(
            &command(&format!("create-{suffix}-conversation")),
            &CreateConversationCommand {
                conversation_id,
                owner_user_id: "user-1".to_string(),
                title: suffix.to_string(),
                resource: None,
            },
            1_000,
        )
        .await
        .expect("create callback Conversation");
    storage
        .start_conversation_turn(
            &command(&format!("start-{suffix}-turn")),
            &turn,
            &conversation_run(&turn),
            &format!("start-{suffix}-event"),
            2_000,
        )
        .await
        .expect("start callback Turn");
    storage
        .cancel_run(
            &command(&format!("cancel-{suffix}-main")),
            &turn.run_id,
            Some(1),
            "main response completed elsewhere",
            &format!("cancel-{suffix}-main-event"),
            3_000,
        )
        .await
        .expect("close callback source Turn");
    turn
}

async fn complete_main_chat_run(
    storage: &SqliteClientStorage,
    turn: &StartConversationTurnCommand,
) {
    let claim = storage
        .claim_next_run(
            &command(&format!("claim-{}", turn.run_id)),
            "user-1",
            "worker-main",
            &format!("token-{}", turn.run_id),
            2_100,
            12_100,
            &format!("claim-event-{}", turn.run_id),
        )
        .await
        .unwrap()
        .expect("claim Main Chat");
    finish_main_chat_run(storage, claim, 2_200).await;
}

async fn finish_main_chat_run(
    storage: &SqliteClientStorage,
    claim: chatos_local_agent_protocol::LocalAgentRunClaim,
    now: i64,
) {
    let run_id = claim.run.run_id;
    storage
        .apply_transition(
            &command(&format!("finish-{run_id}")),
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
                checkpoint: Some(json!({
                    "response": {
                        "request_input_items": [{"type":"message","role":"user","content":"start"}],
                        "response_output_items": [{"type":"message","role":"assistant","content":"Tasks started"}]
                    }
                })),
                clear_continuation_input: true,
                terminal_outcome: Some(json!({"content":"Tasks started"})),
                event_id: format!("finish-event-{run_id}"),
                event_type: "run_succeeded".into(),
                event_payload: json!({"status":"succeeded"}),
                occurred_at_unix_ms: now,
            },
        )
        .await
        .unwrap();
}

#[tokio::test]
async fn new_task_result_reopens_a_failed_main_chat_for_program_owned_recovery() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let turn = create_callback_conversation(&storage, "auto-recovery", "Complete the work").await;
    // create_callback_conversation closes its source Run for callback-only tests; restore a
    // real completed Main Chat state for this recovery scenario.
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'queued', version = 1, terminal_outcome_json = NULL \
         WHERE run_id = ?",
    )
    .bind(&turn.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'running' WHERE turn_id = ?")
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
    sqlx::query("UPDATE local_agent_runs SET checkpoint_json = ? WHERE run_id = ?")
        .bind(checkpoint.to_string())
        .bind(&turn.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, side_effecting, \
         status, result_json, error_text, version, created_at_unix_ms, updated_at_unix_ms) \
         VALUES('invocation-wait', ?, 'batch-wait', 'call-wait', \
         'wait_for_task_completion', '{}', 0, 'succeeded', ?, NULL, 3, 2200, 2300)",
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
         terminal_outcome_json = ? WHERE run_id = ?",
    )
    .bind(r#"{"error":"Previous recovery request failed"}"#)
    .bind(&turn.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'failed' WHERE turn_id = ?")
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
    assert_eq!(continuation["invocations"][0]["result"]["mode"], "background");
    assert_eq!(continuation["guidance"][0]["role"], "system");
    assert!(continuation["guidance"][0]["message"]
        .as_str()
        .is_some_and(|message| message.contains("task_graph_recovery")));
    let invocation_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_tool_invocations WHERE run_id = ?")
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
         claim_token = NULL, claim_until_unix_ms = NULL WHERE run_id = ?",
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
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let turn = create_callback_conversation(&storage, "blocked-write", "Clean project artifacts")
        .await;
    sqlx::query("UPDATE local_agent_runs SET status = 'waiting_tool_result' WHERE run_id = ?")
        .bind(&turn.run_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'running' WHERE turn_id = ?")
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

    sqlx::query("UPDATE local_agent_runs SET status = 'queued' WHERE run_id = ?")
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
    assert_eq!(task["blocker"]["classification"], "user_action_required");
    assert_eq!(task["retry_allowed"], false);
}

#[tokio::test]
async fn new_user_turn_supersedes_old_recovery_and_owns_its_retry() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let source =
        create_callback_conversation(&storage, "recovery-priority", "Complete the work").await;
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'queued', version = 1, terminal_outcome_json = NULL \
         WHERE run_id = ?",
    )
    .bind(&source.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'running' WHERE turn_id = ?")
        .bind(&source.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    complete_main_chat_run(&storage, &source).await;
    storage
        .create_task_graph(
            &command("create-recovery-priority-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-recovery-priority".into(),
                owner_user_id: "user-1".into(),
                source_entity_type: "conversation_turn".into(),
                source_entity_id: source.turn_id.clone(),
                tasks: vec![summary_task("recovery-priority-task", "Recoverable work")],
                dependencies: vec![],
            },
            4_000,
        )
        .await
        .unwrap();
    finish_task_run_with_outcome(
        &storage,
        "recovery-priority-task-run",
        LocalAgentRunStatus::Failed,
        5_000,
        json!({"reason":"Try a different safe method"}),
    )
    .await;
    sqlx::query("UPDATE local_conversation_turns SET status = 'failed' WHERE turn_id = ?")
        .bind(&source.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();

    let conversation = storage
        .get_conversation("user-1", &source.conversation_id)
        .await
        .unwrap()
        .unwrap();
    let next = StartConversationTurnCommand {
        owner_user_id: "user-1".into(),
        conversation_id: source.conversation_id.clone(),
        expected_conversation_version: conversation.conversation.version,
        conversation_if_missing: None,
        turn_id: "turn-recovery-priority-next".into(),
        message_id: "message-recovery-priority-next".into(),
        run_id: "conversation-run-recovery-priority-next".into(),
        message: "Use this newer instruction".into(),
        message_metadata: json!({}),
        attachments: Vec::new(),
        model_config_ref: "model-1".into(),
        model_config_revision: "revision-1".into(),
        capability_policy_revision: "policy-1".into(),
        max_iterations: 8,
    };
    storage
        .start_conversation_turn(
            &command("start-recovery-priority-next"),
            &next,
            &conversation_run(&next),
            "start-recovery-priority-next-event",
            5_100,
        )
        .await
        .expect("new user Turn takes priority");

    let old_run = storage.get_run(&source.run_id).await.unwrap().unwrap();
    assert_eq!(old_run.status, LocalAgentRunStatus::Failed);
    assert!(old_run.continuation_input.is_none());
    assert!(storage
        .list_events(0, 100, None)
        .await
        .unwrap()
        .iter()
        .any(|event| event.run_id == source.run_id
            && event.event_type == "task_graph_recovery_superseded"));
    let claim = storage
        .claim_next_run(
            &command("claim-recovery-priority-next"),
            "user-1",
            "worker-main",
            "token-recovery-priority-next",
            5_200,
            15_200,
            "claim-recovery-priority-next-event",
        )
        .await
        .unwrap()
        .expect("claim newer user Turn");
    assert_eq!(claim.run.run_id, next.run_id);

    let graph = storage
        .get_task_graph("user-1", "graph-recovery-priority")
        .await
        .unwrap()
        .unwrap();
    let failed = &graph.tasks[0];
    assert!(storage
        .retry_task(
            &command("retry-via-inactive-coordinator"),
            "user-1",
            &failed.task_id,
            failed.version,
            Some("Use the corrected method"),
            Some(&source.run_id),
            5_220,
        )
        .await
        .is_err());
    storage
        .retry_task(
            &command("retry-via-current-coordinator"),
            "user-1",
            &failed.task_id,
            failed.version,
            Some("Use the corrected method"),
            Some(&next.run_id),
            5_230,
        )
        .await
        .expect("retry with the live Main Chat");
    finish_main_chat_run(&storage, claim, 5_240).await;
    finish_task_run_with_outcome(
        &storage,
        "recovery-priority-retry-run",
        LocalAgentRunStatus::Failed,
        5_300,
        json!({"reason":"The retry returned a new failure"}),
    )
    .await;
    let next_run = storage.get_run(&next.run_id).await.unwrap().unwrap();
    assert_eq!(next_run.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(
        next_run.input["task_graph_recovery"]["tasks"][0]["task_id"],
        failed.task_id
    );
    assert_eq!(
        storage.get_run(&source.run_id).await.unwrap().unwrap().status,
        LocalAgentRunStatus::Failed
    );
}

#[tokio::test]
async fn upgrading_a_queued_graph_recovery_keeps_the_original_turn_closed() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let turn = create_callback_conversation(&storage, "retire-legacy-recovery", "Inspect").await;
    sqlx::query("UPDATE local_conversation_turns SET status = 'succeeded' WHERE turn_id = ?")
        .bind(&turn.turn_id)
        .execute(&storage.pool).await.unwrap();
    let old_recovery = json!({"type": "task_graph_recovery", "graph_id": "previous"});
    sqlx::query("UPDATE local_agent_runs SET status = 'continuation_ready',
        input_json = json_set(input_json, '$.task_graph_recovery', json(?)),
        continuation_input_json = ?, terminal_outcome_json = ? WHERE run_id = ?")
        .bind(old_recovery.to_string())
        .bind(old_recovery.to_string())
        .bind(json!({"content": "Original reply"}).to_string())
        .bind(&turn.run_id)
        .execute(&storage.pool).await.unwrap();
    sqlx::query("DELETE FROM client_schema_migrations WHERE version >= 59")
        .execute(&storage.pool).await.unwrap();

    storage.migrate().await.unwrap();

    let run = storage.get_run(&turn.run_id).await.unwrap().unwrap();
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(run.terminal_outcome.unwrap()["content"], "Original reply");
    assert!(run.input.get("task_graph_recovery").is_none());
    assert!(run.continuation_input.is_none());
    assert!(storage.claim_next_run(
        &command("claim-after-legacy-recovery-upgrade"), "user-1", "worker",
        "claim", 6_000, 8_000, "claim-legacy"
    ).await.unwrap().is_none());
}

#[tokio::test]
async fn needs_review_task_never_auto_reopens_main_chat() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let turn = create_callback_conversation(&storage, "review-recovery", "Complete the work").await;
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'queued', version = 1, terminal_outcome_json = NULL \
         WHERE run_id = ?",
    )
    .bind(&turn.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("UPDATE local_conversation_turns SET status = 'running' WHERE turn_id = ?")
        .bind(&turn.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    complete_main_chat_run(&storage, &turn).await;
    storage
        .create_task_graph(
            &command("create-review-recovery-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-review-recovery".into(),
                owner_user_id: "user-1".into(),
                source_entity_type: "conversation_turn".into(),
                source_entity_id: turn.turn_id.clone(),
                tasks: vec![summary_task("review-recovery-task", "Ambiguous write")],
                dependencies: vec![],
            },
            4_000,
        )
        .await
        .unwrap();

    finish_task_run_with_outcome(
        &storage,
        "review-recovery-task-run",
        LocalAgentRunStatus::NeedsReview,
        5_000,
        json!({"reason":"The write may have completed before the worker disconnected"}),
    )
    .await;

    let source = storage.get_run(&turn.run_id).await.unwrap().unwrap();
    assert_eq!(source.status, LocalAgentRunStatus::Succeeded);
    assert!(source.input.get("task_graph_recovery").is_none());
    assert!(storage
        .list_events(0, 100, None)
        .await
        .unwrap()
        .iter()
        .all(|event| event.event_type != "task_graph_recovery_scheduled"));
}

fn summary_task(task_id: &str, title: &str) -> LocalTaskSpec {
    LocalTaskSpec {
        task_id: task_id.to_string(),
        title: title.to_string(),
        profile_key: "task_execution".to_string(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        input: json!({
            "prompt": format!("Complete {title}"),
            "objective": format!("Complete {title}")
        }),
        max_iterations: 8,
    }
}

#[tokio::test]
async fn expired_claim_reason_is_visible_and_legacy_backfill_is_owner_scoped_and_idempotent() {
    for policy in ["all_tasks", "progress_summary", "graph_summary"] {
        let storage = SqliteClientStorage::connect_memory().await.unwrap();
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
             claim_token = NULL, claim_until_unix_ms = NULL, terminal_outcome_json = ?, \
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
        SqliteClientStorage::insert_event(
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
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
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
         claim_token = NULL, claim_until_unix_ms = NULL, terminal_outcome_json = ?, \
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
    SqliteClientStorage::insert_event(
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
    SqliteClientStorage::insert_event(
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
    sqlx::query("UPDATE local_conversation_messages SET content_json = ? WHERE json_extract(metadata_json, '$.task_runner_async.run_id') = 'successful-retry'")
        .bind(json!("旧的完成提示").to_string()).execute(&mut *connection).await.unwrap();
    assert!(
        super::write_back_terminal_task_run(&mut connection, &run, 8_003)
            .await
            .unwrap()
    );
    assert!(
        !super::write_back_terminal_task_run(&mut connection, &run, 8_004)
            .await
            .unwrap()
    );
    // Restoring the same content a second time must emit a new mutation event,
    // while replaying an unchanged message must not emit anything.
    sqlx::query("UPDATE local_conversation_messages SET content_json = ? WHERE json_extract(metadata_json, '$.task_runner_async.run_id') = 'successful-retry'")
        .bind(json!("旧的完成提示").to_string()).execute(&mut *connection).await.unwrap();
    assert!(
        super::write_back_terminal_task_run(&mut connection, &run, 8_005)
            .await
            .unwrap()
    );
    assert!(
        !super::write_back_terminal_task_run(&mut connection, &run, 8_006)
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

#[tokio::test]
async fn main_chat_handoff_reply_is_persisted_before_task_started_callback() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    storage
        .create_conversation(
            &command("create-order-conversation"),
            &CreateConversationCommand {
                conversation_id: "conversation-order".to_string(),
                owner_user_id: "user-1".to_string(),
                title: "Ordering".to_string(),
                resource: None,
            },
            1_000,
        )
        .await
        .expect("create Conversation");
    let turn = StartConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: "conversation-order".to_string(),
        expected_conversation_version: 1,
        conversation_if_missing: None,
        turn_id: "turn-order".to_string(),
        message_id: "message-order".to_string(),
        run_id: "conversation-run-order".to_string(),
        message: "Do the task".to_string(),
        message_metadata: json!({}),
        attachments: Vec::new(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        max_iterations: 8,
    };
    storage
        .start_conversation_turn(
            &command("start-order-turn"),
            &turn,
            &conversation_run(&turn),
            "start-order-event",
            2_000,
        )
        .await
        .expect("start Turn");
    let main_claim = storage
        .claim_next_run(
            &command("claim-order-main"),
            "user-1",
            "worker-main",
            "token-main",
            2_100,
            20_000,
            "claim-order-main-event",
        )
        .await
        .expect("claim Main Chat")
        .expect("Main Chat claim");
    storage
        .create_task_graph(
            &command("create-order-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-order".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: "turn-order".to_string(),
                tasks: vec![LocalTaskSpec {
                    task_id: "task-order".to_string(),
                    title: "Ordered Task".to_string(),
                    profile_key: "task_execution".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: json!({"prompt": "work"}),
                    max_iterations: 8,
                }],
                dependencies: Vec::new(),
            },
            2_200,
        )
        .await
        .expect("create Task Graph");
    storage
        .start_next_task_run("user-1", "task-run-order", "task-run-order-event", 2_300)
        .await
        .expect("start Task Run")
        .expect("Task Run");
    let before_handoff = storage
        .get_conversation("user-1", "conversation-order")
        .await
        .expect("load Conversation")
        .expect("Conversation");
    assert_eq!(before_handoff.messages.len(), 1);

    storage
        .apply_transition(
            &command("finish-order-main"),
            &RunTransition {
                run_id: main_claim.run.run_id,
                claim_token: main_claim.claim_token,
                expected_version: main_claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::Succeeded,
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: None,
                clear_continuation_input: true,
                terminal_outcome: Some(json!({"content": "I've started working on it."})),
                event_id: "finish-order-main-event".to_string(),
                event_type: "run_succeeded".to_string(),
                event_payload: json!({"status": "succeeded"}),
                occurred_at_unix_ms: 2_400,
            },
        )
        .await
        .expect("finish Main Chat");
    storage
        .claim_next_run(
            &command("claim-order-task"),
            "user-1",
            "worker-task",
            "token-task",
            2_500,
            20_000,
            "claim-order-task-event",
        )
        .await
        .expect("claim Task")
        .expect("Task claim");

    let conversation = storage
        .get_conversation("user-1", "conversation-order")
        .await
        .expect("load Conversation")
        .expect("Conversation");
    assert_eq!(conversation.messages.len(), 3);
    assert_eq!(
        conversation.messages[1].content["content"],
        "I've started working on it."
    );
    assert_eq!(
        conversation.messages[2].metadata["task_runner_async"]["event"],
        "task.run.started"
    );
}

#[tokio::test]
async fn task_runs_write_back_original_task_callback_protocol() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    storage
        .create_conversation(
            &command("create-conversation"),
            &CreateConversationCommand {
                conversation_id: "conversation-1".to_string(),
                owner_user_id: "user-1".to_string(),
                title: "Local conversation".to_string(),
                resource: None,
            },
            1_000,
        )
        .await
        .expect("create Conversation");
    let turn = StartConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: "conversation-1".to_string(),
        expected_conversation_version: 1,
        conversation_if_missing: None,
        turn_id: "turn-1".to_string(),
        message_id: "message-1".to_string(),
        run_id: "conversation-run-1".to_string(),
        message: "Do the task".to_string(),
        message_metadata: json!({}),
        attachments: Vec::new(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        max_iterations: 8,
    };
    storage
        .start_conversation_turn(
            &command("start-turn"),
            &turn,
            &conversation_run(&turn),
            "start-turn-event",
            2_000,
        )
        .await
        .expect("start Turn");
    storage
        .cancel_run(
            &command("cancel-conversation-run"),
            &turn.run_id,
            Some(1),
            "main response completed elsewhere",
            "cancel-conversation-event",
            3_000,
        )
        .await
        .expect("close source Turn");
    storage
        .create_task_graph(
            &command("create-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-1".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: "turn-1".to_string(),
                tasks: vec![LocalTaskSpec {
                    task_id: "task-1".to_string(),
                    title: "Inspect project".to_string(),
                    profile_key: "task_execution".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: json!({
                        "prompt": "inspect",
                        "objective": "Inspect the bound project and explain how to run it.",
                        "schedule": {"mode": "contact_async"}
                    }),
                    max_iterations: 8,
                }],
                dependencies: Vec::new(),
            },
            4_000,
        )
        .await
        .expect("create Task Graph");

    finish_task_run(
        &storage,
        "task-run-failed",
        LocalAgentRunStatus::Failed,
        5_000,
    )
    .await;
    let failed_version = storage
        .get_task_graph("user-1", "graph-1")
        .await
        .expect("load failed Task Graph")
        .expect("failed Task Graph")
        .tasks[0]
        .version;
    storage
        .retry_task(
            &command("retry-task"),
            "user-1",
            "task-1",
            failed_version,
            None,
            None,
            6_000,
        )
        .await
        .expect("retry Task");
    finish_task_run(
        &storage,
        "task-run-succeeded",
        LocalAgentRunStatus::Succeeded,
        7_000,
    )
    .await;

    storage
        .create_task_graph(
            &command("create-cancelled-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-cancelled".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: "turn-1".to_string(),
                tasks: vec![LocalTaskSpec {
                    task_id: "task-cancelled".to_string(),
                    title: "Cancelled task".to_string(),
                    profile_key: "task_execution".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: json!({"prompt": "cancel"}),
                    max_iterations: 8,
                }],
                dependencies: Vec::new(),
            },
            8_000,
        )
        .await
        .expect("create cancellable Task Graph");
    storage
        .cancel_task(
            &command("cancel-task"),
            "user-1",
            "task-cancelled",
            Some(1),
            "no longer needed",
            &[],
            "unused-run-event",
            9_000,
        )
        .await
        .expect("cancel pending Task");

    storage
        .create_task_graph(
            &command("create-replaced-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-replaced".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: "turn-1".to_string(),
                tasks: vec![LocalTaskSpec {
                    task_id: "task-replaced".to_string(),
                    title: "Superseded task".to_string(),
                    profile_key: "task_execution".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: json!({"prompt": "old plan"}),
                    max_iterations: 8,
                }],
                dependencies: Vec::new(),
            },
            10_000,
        )
        .await
        .expect("create superseded Task Graph");
    storage
        .cancel_task(
            &command("cancel-replaced-task"),
            "user-1",
            "task-replaced",
            Some(1),
            "superseded by the replacement plan",
            &["task-1".to_string()],
            "unused-replacement-run-event",
            11_000,
        )
        .await
        .expect("cancel superseded Task");

    let conversation = storage
        .get_conversation("user-1", "conversation-1")
        .await
        .expect("load Conversation")
        .expect("Conversation");
    assert_eq!(conversation.conversation.version, 8);
    assert_eq!(
        conversation.turns[0].status,
        LocalConversationTurnStatus::Cancelled
    );
    assert_eq!(conversation.messages.len(), 4);
    assert!(conversation
        .messages
        .iter()
        .all(|message| !message.message_id.contains("task-replaced")));
    assert_eq!(
        conversation.messages[1].message_id,
        "task_runner_callback::message-1::task-1::task-run-failed"
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["event"],
        "task.failed"
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["run_id"],
        "task-run-failed"
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["task_objective"],
        "Inspect the bound project and explain how to run it."
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["task_status"],
        "failed"
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["schedule_mode"],
        "contact_async"
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["fallback_locale"],
        "en-US"
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["detail_source"],
        "content"
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["error_message"],
        "Result from task-run-failed"
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["started_at_unix_ms"],
        5_001
    );
    assert_eq!(
        conversation.messages[1].metadata["task_runner_async"]["finished_at_unix_ms"],
        5_002
    );
    assert_eq!(
        conversation.messages[1].content,
        "I couldn't complete this.\n\nResult from task-run-failed"
    );
    assert!(!conversation.messages[1]
        .content
        .as_str()
        .expect("callback text")
        .contains("internal reasoning"));
    assert_eq!(
        conversation.messages[2].message_id,
        "task_runner_callback::message-1::task-1::task-run-succeeded"
    );
    assert_eq!(
        conversation.messages[2].metadata["task_runner_async"]["event"],
        "task.completed"
    );
    assert_eq!(
        conversation.messages[2].content,
        "Result from task-run-succeeded"
    );
    assert_eq!(
        conversation.messages[3].message_id,
        "task_runner_callback::message-1::task-cancelled::cancelled"
    );
    assert_eq!(
        conversation.messages[3].metadata["task_runner_async"]["event"],
        "task.cancelled"
    );
    assert!(conversation.messages.iter().skip(1).all(|message| {
        message.metadata["kind"] == "task_execution_callback"
            && message.metadata["task_runner_async"]["source_session_id"] == "conversation-1"
            && message.metadata["task_runner_async"]["source_turn_id"] == "turn-1"
            && message.metadata["task_runner_async"]["source_user_message_id"] == "message-1"
    }));
    let writebacks: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_task_graph_writebacks WHERE graph_id = 'graph-1'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("count writebacks");
    assert_eq!(writebacks, 0);
    let cancelled_writebacks: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_task_graph_writebacks \
             WHERE graph_id = 'graph-cancelled'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("count cancelled writebacks");
    assert_eq!(cancelled_writebacks, 0);
    let events = storage
        .list_events(0, 100, None)
        .await
        .expect("list callback events");
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "task_callback_written_back")
            .count(),
        5
    );
}

#[tokio::test]
async fn late_replacement_link_retracts_the_internal_cancellation_callback() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    storage
        .create_conversation(
            &command("create-late-replacement-conversation"),
            &CreateConversationCommand {
                conversation_id: "conversation-late-replacement".to_string(),
                owner_user_id: "user-1".to_string(),
                title: "Late replacement".to_string(),
                resource: None,
            },
            1_000,
        )
        .await
        .expect("create Conversation");
    let turn = StartConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: "conversation-late-replacement".to_string(),
        expected_conversation_version: 1,
        conversation_if_missing: None,
        turn_id: "turn-late-replacement".to_string(),
        message_id: "message-late-replacement".to_string(),
        run_id: "conversation-run-late-replacement".to_string(),
        message: "Deliver the confirmed plan".to_string(),
        message_metadata: json!({}),
        attachments: Vec::new(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        max_iterations: 8,
    };
    storage
        .start_conversation_turn(
            &command("start-late-replacement-turn"),
            &turn,
            &conversation_run(&turn),
            "start-late-replacement-event",
            2_000,
        )
        .await
        .expect("start Turn");
    storage
        .cancel_run(
            &command("close-late-replacement-main"),
            &turn.run_id,
            Some(1),
            "main response completed elsewhere",
            "close-late-replacement-event",
            3_000,
        )
        .await
        .expect("close source Turn");
    storage
        .create_task_graph(
            &command("create-late-replacement-old"),
            &CreateTaskGraphCommand {
                graph_id: "graph-late-replacement-old".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: turn.turn_id.clone(),
                tasks: vec![LocalTaskSpec {
                    task_id: "task-late-replacement-old".to_string(),
                    title: "Duplicate planning task".to_string(),
                    profile_key: "task_execution".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: json!({"prompt": "plan again"}),
                    max_iterations: 8,
                }],
                dependencies: Vec::new(),
            },
            4_000,
        )
        .await
        .expect("create old Task");
    storage
        .cancel_task(
            &command("cancel-late-replacement-old"),
            "user-1",
            "task-late-replacement-old",
            Some(1),
            "replace duplicate planning work",
            &[],
            "cancel-late-replacement-event",
            5_000,
        )
        .await
        .expect("cancel old Task");
    let before = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .expect("load Conversation")
        .expect("Conversation");
    assert!(before.messages.iter().any(|message| {
        message.metadata["task_runner_async"]["event"] == "task.cancelled"
            && message.metadata["task_runner_async"]["task_id"] == "task-late-replacement-old"
    }));

    storage
        .create_task_graph(
            &command("create-late-replacement-new"),
            &CreateTaskGraphCommand {
                graph_id: "graph-late-replacement-new".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: turn.turn_id.clone(),
                tasks: vec![LocalTaskSpec {
                    task_id: "task-late-replacement-new".to_string(),
                    title: "Execute confirmed plan".to_string(),
                    profile_key: "task_execution".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: json!({
                        "prompt": "deliver files",
                        "source_conversation_id": turn.conversation_id.clone(),
                        "supersedes_task_ids": ["task-late-replacement-old"]
                    }),
                    max_iterations: 8,
                }],
                dependencies: Vec::new(),
            },
            6_000,
        )
        .await
        .expect("create replacement Task");

    let after = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .expect("load Conversation")
        .expect("Conversation");
    assert!(after.messages.iter().all(|message| {
        message.metadata["task_runner_async"]["task_id"] != "task-late-replacement-old"
            || message.metadata["task_runner_async"]["event"] != "task.cancelled"
    }));
    assert!(after.conversation.version > before.conversation.version);
    let old = storage
        .get_task_graph("user-1", "graph-late-replacement-old")
        .await
        .expect("load old Task Graph")
        .expect("old Task Graph");
    assert_eq!(
        old.tasks[0].replacement_task_ids,
        vec!["task-late-replacement-new"]
    );
}

#[tokio::test]
async fn multi_task_graph_writes_each_delivery_then_a_status_summary() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    storage
        .configure_memory_projection("user-1", "chatos", 500)
        .await
        .expect("configure Memory projection");
    storage
        .create_conversation(
            &command("create-summary-conversation"),
            &CreateConversationCommand {
                conversation_id: "conversation-summary".to_string(),
                owner_user_id: "user-1".to_string(),
                title: "Summary".to_string(),
                resource: Some(LocalConversationResourceBinding {
                    kind: LocalConversationResourceKind::Project,
                    resource_id: "project-1".to_string(),
                }),
            },
            1_000,
        )
        .await
        .expect("create Conversation");
    let turn = StartConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: "conversation-summary".to_string(),
        expected_conversation_version: 1,
        conversation_if_missing: None,
        turn_id: "turn-summary".to_string(),
        message_id: "message-summary".to_string(),
        run_id: "conversation-run-summary".to_string(),
        message: "完成两个工作流并汇总结果".to_string(),
        message_metadata: json!({}),
        attachments: Vec::new(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        max_iterations: 8,
    };
    storage
        .start_conversation_turn(
            &command("start-summary-turn"),
            &turn,
            &conversation_run(&turn),
            "start-summary-event",
            2_000,
        )
        .await
        .expect("start Turn");
    sqlx::query(
        "UPDATE local_agent_runs SET input_json = json_remove(input_json, '$.agent_id') \
         WHERE run_id = ?",
    )
    .bind(&turn.run_id)
    .execute(&storage.pool)
    .await
    .expect("simulate legacy main-chat Run without Agent identity");
    storage
        .cancel_run(
            &command("cancel-summary-main"),
            &turn.run_id,
            Some(1),
            "main response completed elsewhere",
            "cancel-summary-main-event",
            3_000,
        )
        .await
        .expect("close source Turn");
    let task = |task_id: &str, title: &str| LocalTaskSpec {
        task_id: task_id.to_string(),
        title: title.to_string(),
        profile_key: "task_execution".to_string(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        input: json!({
            "prompt": format!("Complete {title}"),
            "objective": format!("Complete {title}")
        }),
        max_iterations: 8,
    };
    storage
        .create_task_graph(
            &command("create-summary-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-summary".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: "turn-summary".to_string(),
                tasks: vec![
                    task("summary-task-a", "macOS implementation"),
                    task("summary-task-b", "Verification"),
                ],
                dependencies: Vec::new(),
            },
            4_000,
        )
        .await
        .expect("create summary graph");

    finish_task_run(
        &storage,
        "summary-run-a",
        LocalAgentRunStatus::Succeeded,
        5_000,
    )
    .await;
    let interim = storage
        .get_conversation("user-1", "conversation-summary")
        .await
        .expect("load interim Conversation")
        .expect("interim Conversation");
    assert_eq!(interim.messages.len(), 2);
    assert_eq!(interim.messages[1].content, "Result from summary-run-a");

    finish_task_run(
        &storage,
        "summary-run-b",
        LocalAgentRunStatus::Succeeded,
        6_000,
    )
    .await;
    let completed = storage
        .get_conversation("user-1", "conversation-summary")
        .await
        .expect("load completed Conversation")
        .expect("completed Conversation");
    assert_eq!(completed.messages.len(), 4);
    assert_eq!(completed.messages[2].content, "Result from summary-run-b");
    let summary = &completed.messages[3];
    assert_eq!(summary.message_id, "task-graph:graph-summary:1");
    assert_eq!(summary.metadata["kind"], "task_graph_terminal");
    assert_eq!(summary.metadata["notification_policy"], "graph_summary");
    assert_eq!(summary.content["type"], "task_graph_terminal");
    assert_eq!(summary.content["notification_policy"], "graph_summary");
    assert_eq!(summary.content["tasks"].as_array().map(Vec::len), Some(2));
    let summary_text = summary.content["summary"].as_str().expect("summary text");
    assert!(summary_text.contains("全部 2 个任务均已完成"));
    assert!(summary_text.contains("Result from summary-run-a"));
    assert!(summary_text.contains("Result from summary-run-b"));
    assert!(!summary_text.contains("internal reasoning"));
    let writebacks: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_task_graph_writebacks WHERE graph_id = 'graph-summary'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("count graph summaries");
    assert_eq!(writebacks, 1);
    let projected: (String, String, String, String) = sqlx::query_as(
        "SELECT source_id,thread_id,status,payload_json FROM local_memory_outbox \
         WHERE record_id='task-graph:graph-summary:1'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("project terminal graph message to Memory outbox");
    assert_eq!(projected.0, "chatos");
    assert_eq!(projected.1, "client-agent:agent:jiguli");
    assert_eq!(projected.2, "pending");
    let projected_payload: Value = serde_json::from_str(&projected.3).unwrap();
    assert_eq!(
        projected_payload["metadata"]["conversation_id"],
        "conversation-summary"
    );
    assert_eq!(projected_payload["metadata"]["agent_id"], "jiguli");
    assert_eq!(projected_payload["metadata"]["thread_kind"], "main_chat");
    assert!(projected_payload["metadata"]["thread_project_aggregation_id"].is_null());
    assert_eq!(
        projected_payload["metadata"]["run_id"],
        "conversation-run-summary"
    );
    assert_eq!(projected_payload["metadata"]["ui_structured_content"], true);
    assert!(projected_payload.get("summary_status").is_none());
    let events = storage
        .list_events(0, 100, None)
        .await
        .expect("list summary events");
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "task_callback_written_back")
            .count(),
        2
    );
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "task_graph_written_back")
            .count(),
        1
    );

    let mut milestone = task("milestone-task", "Milestone implementation");
    milestone.input["graph_notification_policy"] = json!("milestones");
    milestone.input["notification_milestone"] = json!(true);
    let mut quiet = task("quiet-task", "Internal verification");
    quiet.input["graph_notification_policy"] = json!("milestones");
    quiet.input["notification_milestone"] = json!(false);
    storage
        .create_task_graph(
            &command("create-milestone-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-milestones".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: "turn-summary".to_string(),
                tasks: vec![milestone, quiet],
                dependencies: Vec::new(),
            },
            7_000,
        )
        .await
        .expect("create milestone graph");
    finish_task_run(
        &storage,
        "milestone-run",
        LocalAgentRunStatus::Succeeded,
        8_000,
    )
    .await;
    finish_task_run(&storage, "quiet-run", LocalAgentRunStatus::Succeeded, 9_000).await;
    let milestone_conversation = storage
        .get_conversation("user-1", "conversation-summary")
        .await
        .expect("load milestone Conversation")
        .expect("milestone Conversation");
    assert_eq!(milestone_conversation.messages.len(), 7);
    let milestone_delivery = milestone_conversation.messages.iter()
        .find(|message| message.metadata["task_runner_async"]["run_id"] == "milestone-run")
        .expect("milestone delivery");
    assert_eq!(milestone_delivery.metadata["task_runner_async"]["event"], "task.completed");
    let quiet_delivery = milestone_conversation.messages.iter()
        .find(|message| message.metadata["task_runner_async"]["run_id"] == "quiet-run")
        .expect("quiet Task still delivers its final response");
    assert_eq!(quiet_delivery.content, "Result from quiet-run");
    let summary = milestone_conversation.messages.last().unwrap();
    assert_eq!(summary.metadata["notification_policy"], "milestones");
    assert!(summary.content["tasks"].as_array().unwrap().iter()
        .all(|task| task["delivery"].is_null()));
    let events = storage
        .list_events(0, 200, None)
        .await
        .expect("list milestone events");
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "task_callback_written_back")
            .count(),
        5
    );
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "task_graph_written_back")
            .count(),
        2
    );
}

#[tokio::test]
async fn failed_branch_reports_partial_success_and_blocked_dependents_then_retry_generation() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    let turn = create_callback_conversation(
        &storage,
        "partial-summary",
        "Complete the independent work and report the combined result.",
    )
    .await;
    storage
        .create_task_graph(
            &command("create-partial-summary-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-partial-summary".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: turn.turn_id.clone(),
                tasks: vec![
                    summary_task("partial-a-success", "Independent deliverable"),
                    summary_task("partial-b-failure", "Required foundation"),
                    summary_task("partial-c-blocked", "Dependent integration"),
                ],
                dependencies: vec![LocalTaskDependency {
                    task_id: "partial-c-blocked".to_string(),
                    prerequisite_task_id: "partial-b-failure".to_string(),
                }],
            },
            4_000,
        )
        .await
        .expect("create partial summary graph");

    finish_task_run(
        &storage,
        "partial-run-success",
        LocalAgentRunStatus::Succeeded,
        5_000,
    )
    .await;
    finish_task_run(
        &storage,
        "partial-run-failure",
        LocalAgentRunStatus::Failed,
        6_000,
    )
    .await;

    let failed_graph = storage
        .get_task_graph("user-1", "graph-partial-summary")
        .await
        .expect("load partial graph")
        .expect("partial graph");
    assert_eq!(failed_graph.status, LocalTaskGraphStatus::Failed);
    assert_eq!(failed_graph.tasks[0].status, LocalTaskStatus::Succeeded);
    assert_eq!(failed_graph.tasks[1].status, LocalTaskStatus::Failed);
    assert_eq!(failed_graph.tasks[2].status, LocalTaskStatus::Blocked);

    let conversation = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .expect("load partial Conversation")
        .expect("partial Conversation");
    assert_eq!(conversation.messages.len(), 4);
    let summary = &conversation.messages[3];
    assert_eq!(summary.message_id, "task-graph:graph-partial-summary:1");
    let text = summary.content["summary"].as_str().expect("summary text");
    assert!(text
        .contains("The work finished with partial results: 1 succeeded, 1 failed, and 1 blocked."));
    assert!(
        text.contains("- Independent deliverable [completed]:"),
        "{text}"
    );
    assert!(text.contains("- Required foundation [execution failed]:"));
    assert!(text.contains("- Dependent integration [not started; prerequisite not satisfied]"));
    assert!(!text.contains('：'));

    let failed_version = failed_graph.tasks[1].version;
    storage
        .retry_task(
            &command("retry-partial-failure"),
            "user-1",
            "partial-b-failure",
            failed_version,
            Some("Retry the required foundation."),
            None,
            7_000,
        )
        .await
        .expect("retry failed branch");
    finish_task_run(
        &storage,
        "partial-run-retry",
        LocalAgentRunStatus::Succeeded,
        8_000,
    )
    .await;
    finish_task_run(
        &storage,
        "partial-run-dependent",
        LocalAgentRunStatus::Succeeded,
        9_000,
    )
    .await;

    let recovered = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .expect("load recovered Conversation")
        .expect("recovered Conversation");
    let summary = recovered.messages.iter()
        .find(|message| message.message_id == "task-graph:graph-partial-summary:2")
        .expect("recovered summary");
    assert!(summary.content["summary"].as_str().unwrap().contains("All 3 tasks completed successfully."));
    let writebacks: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_task_graph_writebacks \
         WHERE graph_id = 'graph-partial-summary'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("count partial summary generations");
    assert_eq!(writebacks, 2);
}

#[tokio::test]
async fn graph_summary_surfaces_active_blocker_then_writes_one_terminal_summary() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    let turn = create_callback_conversation(
        &storage,
        "active-blocker",
        "Complete both workstreams and tell me if input is required.",
    )
    .await;
    storage
        .create_task_graph(
            &command("create-active-blocker-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-active-blocker".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: turn.turn_id.clone(),
                tasks: vec![
                    summary_task("blocker-a-needs-review", "Credential-gated work"),
                    summary_task("blocker-b-independent", "Independent work"),
                ],
                dependencies: Vec::new(),
            },
            4_000,
        )
        .await
        .expect("create active blocker graph");

    finish_task_run(
        &storage,
        "blocker-run-needs-review",
        LocalAgentRunStatus::NeedsReview,
        5_000,
    )
    .await;
    let active = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .expect("load blocker Conversation")
        .expect("blocker Conversation");
    assert_eq!(active.messages.len(), 2);
    assert_eq!(
        active.messages[1].metadata["task_runner_async"]["event"],
        "task.blocked"
    );
    assert_eq!(
        active.messages[1].metadata["task_runner_async"]["task_id"],
        "blocker-a-needs-review"
    );

    finish_task_run(
        &storage,
        "blocker-run-independent",
        LocalAgentRunStatus::Succeeded,
        6_000,
    )
    .await;
    let terminal = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .expect("load blocker terminal Conversation")
        .expect("blocker terminal Conversation");
    assert_eq!(terminal.messages.len(), 4);
    assert_eq!(
        terminal.messages[3].message_id,
        "task-graph:graph-active-blocker:1"
    );
    assert!(terminal.messages[3].content["summary"]
        .as_str()
        .expect("blocker summary")
        .contains("1 succeeded, 0 failed, and 1 blocked"));
}

#[tokio::test]
async fn cancelling_multi_task_graph_writes_only_one_cancelled_summary() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    let turn = create_callback_conversation(
        &storage,
        "cancelled-summary",
        "Prepare the deliverable, but stop if I cancel it.",
    )
    .await;
    storage
        .create_task_graph(
            &command("create-cancelled-summary-graph"),
            &CreateTaskGraphCommand {
                graph_id: "graph-cancelled-summary".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation_turn".to_string(),
                source_entity_id: turn.turn_id.clone(),
                tasks: vec![
                    summary_task("cancel-a-root", "Draft deliverable"),
                    summary_task("cancel-b-dependent", "Review deliverable"),
                ],
                dependencies: vec![LocalTaskDependency {
                    task_id: "cancel-b-dependent".to_string(),
                    prerequisite_task_id: "cancel-a-root".to_string(),
                }],
            },
            4_000,
        )
        .await
        .expect("create cancellable summary graph");
    let cancelled = storage
        .cancel_task(
            &command("cancel-summary-root"),
            "user-1",
            "cancel-a-root",
            Some(1),
            "The user no longer needs this work.",
            &[],
            "cancel-summary-root-event",
            5_000,
        )
        .await
        .expect("cancel summary root");
    assert_eq!(cancelled.status, LocalTaskGraphStatus::Cancelled);
    assert!(cancelled
        .tasks
        .iter()
        .all(|task| task.status == LocalTaskStatus::Cancelled));

    let conversation = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .expect("load cancelled Conversation")
        .expect("cancelled Conversation");
    assert_eq!(conversation.messages.len(), 2);
    assert_eq!(
        conversation.messages[1].message_id,
        "task-graph:graph-cancelled-summary:1"
    );
    let text = conversation.messages[1].content["summary"]
        .as_str()
        .expect("cancelled summary");
    assert!(text.contains("The work was stopped: 0 succeeded and 2 cancelled."));
    assert!(conversation
        .messages
        .iter()
        .all(|message| { message.metadata["kind"] != "task_execution_callback" }));

    let events = storage
        .list_events(0, 100, None)
        .await
        .expect("list cancellation events");
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "task_graph_written_back")
            .count(),
        1
    );
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "task_callback_written_back")
            .count(),
        0
    );
}
