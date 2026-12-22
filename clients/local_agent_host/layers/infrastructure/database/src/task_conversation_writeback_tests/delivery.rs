// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn progress_summary_cancelled_queued_graph_does_not_invent_start_callbacks() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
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
        super::super::sanitize_visible_detail(
            "authorization: Bearer secret-token\nreasoning: private",
            true
        ),
        None
    );
    assert_eq!(
        super::super::sanitize_visible_detail(
            "Completed the inspection.\npassword=real-secret-value\nNo files changed.",
            true
        ),
        Some("Completed the inspection.\nNo files changed.".to_string())
    );
    assert_eq!(
        super::super::sanitize_visible_detail(
            "Completed the inspection.\nSend Bearer actual-secret-token to the API.",
            true
        ),
        Some("Completed the inspection.".to_string())
    );
    assert_eq!(
        super::super::sanitize_visible_detail(
            "任务 `123e4567-e89b-12d3-a456-426614174000` 已完成",
            false
        ),
        Some("任务 已完成".to_string())
    );
    assert_eq!(
        super::super::sanitize_visible_detail("upstream returned status 503", true),
        Some("upstream returned status 503".to_string())
    );
    assert_eq!(
        super::super::callback_content(
            "Inspect project",
            "Inspect the project",
            "task.failed",
            Some(&json!({"error": "upstream returned status 503"})),
            true,
        ),
        "I couldn't complete this.\n\nupstream returned status 503"
    );
    assert_eq!(
        super::super::callback_content(
            "Inspect project",
            "Inspect the project",
            "task.failed",
            Some(&json!({"error": "upstream connect error after 3 retries"})),
            true,
        ),
        "I couldn't complete this.\n\nupstream connect error after 3 retries"
    );
    assert_eq!(
        super::super::callback_content(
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

    let content = super::super::callback_content(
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

    let content = super::super::callback_content(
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
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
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
        "SELECT thread_id, status, payload_json FROM local_memory_outbox WHERE record_id = $1",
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
