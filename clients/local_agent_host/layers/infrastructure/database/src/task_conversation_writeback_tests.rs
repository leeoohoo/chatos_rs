// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::{
    IdempotentCommand, LocalAgentRunStore, LocalAgentTaskStore, LocalConversationStore,
    PostgresClientStorage, RunTransition,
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

async fn finish_task_run(
    storage: &PostgresClientStorage,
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
    storage: &PostgresClientStorage,
    run_id: &str,
    status: LocalAgentRunStatus,
    now_unix_ms: i64,
    outcome: Value,
) {
    finish_task_run_with_reported_outcome(storage, run_id, status, now_unix_ms, outcome, None)
        .await;
}

async fn finish_task_run_with_reported_outcome(
    storage: &PostgresClientStorage,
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
             version, created_at_unix_ms, updated_at_unix_ms) VALUES($1, $2, $3, $4, $5, $6, FALSE, FALSE, 'not_required', 'succeeded', $7, NULL, 2, $8, $9)",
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
    storage: &PostgresClientStorage,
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
    storage: &PostgresClientStorage,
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
    storage: &PostgresClientStorage,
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

#[path = "task_conversation_writeback_tests/delivery.rs"]
mod delivery;
#[path = "task_conversation_writeback_tests/diagnostics.rs"]
mod diagnostics;
#[path = "task_conversation_writeback_tests/graph_delivery.rs"]
mod graph_delivery;
#[path = "task_conversation_writeback_tests/handoff.rs"]
mod handoff;
#[path = "task_conversation_writeback_tests/partial_results.rs"]
mod partial_results;
#[path = "task_conversation_writeback_tests/progress.rs"]
mod progress;
#[path = "task_conversation_writeback_tests/recovery.rs"]
mod recovery;
#[path = "task_conversation_writeback_tests/supersession.rs"]
mod supersession;
