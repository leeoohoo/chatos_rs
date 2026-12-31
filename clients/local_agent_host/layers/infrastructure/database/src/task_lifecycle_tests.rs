// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use crate::{
    IdempotentCommand, LocalAgentRunStore, LocalAgentTaskStore, LocalConversationStore,
    PostgresClientStorage, RunTransition,
};
use chatos_local_agent_protocol::{
    CreateConversationCommand, CreateTaskGraphCommand, LocalConversationResourceBinding,
    LocalConversationResourceKind, LocalTaskDependency, LocalTaskGraphStatus, LocalTaskSpec,
    LocalTaskStatus, StartConversationTurnCommand, StartTaskWithoutTerminalCommand,
};
use serde_json::json;

#[test]
fn prerequisite_result_uses_one_hundred_sixty_thousand_character_inline_limit() {
    let nineteen_thousand = "解".repeat(19_961);
    assert_eq!(
        bounded_visible_text(&nineteen_thousand, Some("run-source")).as_deref(),
        Some(nineteen_thousand.as_str())
    );

    let oversized = "x".repeat(INLINE_PREREQUISITE_RESULT_MAX_CHARS + 1);
    let descriptor = bounded_visible_text(&oversized, Some("run-source")).expect("reference");
    let descriptor: serde_json::Value = serde_json::from_str(&descriptor).expect("descriptor");
    assert_eq!(descriptor["type"], "task_result_reference");
    assert_eq!(descriptor["source_run_id"], "run-source");
    assert_eq!(descriptor["read_tool"], "tool_result_read");
    assert_eq!(
        descriptor["total_chars"],
        INLINE_PREREQUISITE_RESULT_MAX_CHARS + 1
    );
    assert_eq!(descriptor["sha256"].as_str().unwrap().len(), 64);
}

fn command(id: &str) -> IdempotentCommand {
    IdempotentCommand {
        command_id: id.to_string(),
        request_fingerprint: id.to_string(),
        persist_receipt: true,
    }
}

fn graph() -> CreateTaskGraphCommand {
    let task = |task_id: &str| LocalTaskSpec {
        task_id: task_id.to_string(),
        title: task_id.to_string(),
        profile_key: "task_execution".to_string(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        input: json!({
            "task": task_id,
            "objective": format!("Complete {task_id}"),
            "prompt": format!("Task Objective:\nComplete {task_id}")
        }),
        max_iterations: 4,
    };
    CreateTaskGraphCommand {
        graph_id: "graph-lifecycle".to_string(),
        owner_user_id: "user-1".to_string(),
        source_entity_type: "conversation".to_string(),
        source_entity_id: "conversation-1".to_string(),
        tasks: vec![
            task("task-a"),
            task("task-b"),
            task("task-c"),
            task("task-d"),
        ],
        dependencies: vec![
            LocalTaskDependency {
                task_id: "task-b".to_string(),
                prerequisite_task_id: "task-a".to_string(),
            },
            LocalTaskDependency {
                task_id: "task-c".to_string(),
                prerequisite_task_id: "task-b".to_string(),
            },
            LocalTaskDependency {
                task_id: "task-d".to_string(),
                prerequisite_task_id: "task-c".to_string(),
            },
        ],
    }
}

fn writer_graph(
    graph_id: &str,
    source_turn_id: &str,
    task_id: &str,
    owned_paths: &[&str],
) -> CreateTaskGraphCommand {
    CreateTaskGraphCommand {
        graph_id: graph_id.to_string(),
        owner_user_id: "user-1".to_string(),
        source_entity_type: "conversation_turn".to_string(),
        source_entity_id: source_turn_id.to_string(),
        tasks: vec![LocalTaskSpec {
            task_id: task_id.to_string(),
            title: task_id.to_string(),
            profile_key: "task_execution".to_string(),
            model_config_ref: "model-1".to_string(),
            model_config_revision: "revision-1".to_string(),
            capability_policy_revision: "policy-1".to_string(),
            input: json!({
                "objective": format!("Complete {task_id}"),
                "prompt": format!("Task Objective:\nComplete {task_id}"),
                "owned_paths": owned_paths,
                "tool_options": {
                    "enabled_builtin_kinds": ["CodeMaintainerWrite"]
                }
            }),
            max_iterations: 4,
        }],
        dependencies: Vec::new(),
    }
}

fn builtin_graph(
    graph_id: &str,
    source_turn_id: &str,
    task_id: &str,
    builtin_kind: &str,
) -> CreateTaskGraphCommand {
    CreateTaskGraphCommand {
        graph_id: graph_id.to_string(),
        owner_user_id: "user-1".to_string(),
        source_entity_type: "conversation_turn".to_string(),
        source_entity_id: source_turn_id.to_string(),
        tasks: vec![LocalTaskSpec {
            task_id: task_id.to_string(),
            title: task_id.to_string(),
            profile_key: "task_execution".to_string(),
            model_config_ref: "model-1".to_string(),
            model_config_revision: "revision-1".to_string(),
            capability_policy_revision: "policy-1".to_string(),
            input: json!({
                "objective": format!("Complete {task_id}"),
                "prompt": format!("Task Objective:\nComplete {task_id}"),
                "tool_options": {
                    "enabled_builtin_kinds": [builtin_kind]
                }
            }),
            max_iterations: 4,
        }],
        dependencies: Vec::new(),
    }
}

#[tokio::test]
async fn task_run_prompt_discloses_frozen_owned_paths_before_any_write() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create_source_turn(
        &storage,
        "conversation-write-boundary",
        "turn-write-boundary",
        None,
        100,
    )
    .await;
    storage
        .create_task_graph(
            &command("create-write-boundary"),
            &writer_graph(
                "graph-write-boundary",
                "turn-write-boundary",
                "writer",
                &["apps/web/src/features/identity", "apps/web/tests/identity"],
            ),
            1_000,
        )
        .await
        .expect("create writer");

    let run = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-write-boundary",
            "run-write-boundary",
            "event-write-boundary",
            2_000,
        )
        .await
        .expect("start writer")
        .expect("writer run");
    let prompt = run.input["prompt"].as_str().expect("Task prompt");

    assert!(prompt.contains("[Task Write Boundary]"));
    assert!(prompt.contains("`apps/web/src/features/identity`"));
    assert!(prompt.contains("`apps/web/tests/identity`"));
    assert!(prompt.contains("do not guess sibling directories"));
}

fn dynamic_platform_graph(
    graph_id: &str,
    source_turn_id: &str,
    task_id: &str,
    plugin_keys: &[&str],
    external_mcp_ids: &[&str],
) -> CreateTaskGraphCommand {
    CreateTaskGraphCommand {
        graph_id: graph_id.to_string(),
        owner_user_id: "user-1".to_string(),
        source_entity_type: "conversation_turn".to_string(),
        source_entity_id: source_turn_id.to_string(),
        tasks: vec![LocalTaskSpec {
            task_id: task_id.to_string(),
            title: task_id.to_string(),
            profile_key: "task_execution".to_string(),
            model_config_ref: "model-1".to_string(),
            model_config_revision: "revision-1".to_string(),
            capability_policy_revision: "policy-1".to_string(),
            input: json!({
                "objective": format!("Complete {task_id}"),
                "prompt": format!("Task Objective:\nComplete {task_id}"),
                "tool_options": {
                    "enabled_builtin_kinds": [],
                    "plugin_hints": plugin_keys.iter().map(|key| {
                        json!({"plugin_key": key, "component_key": format!("{key}-mcp")})
                    }).collect::<Vec<_>>(),
                    "external_mcp_config_ids": external_mcp_ids
                }
            }),
            max_iterations: 4,
        }],
        dependencies: Vec::new(),
    }
}

async fn create_source_turn(
    storage: &PostgresClientStorage,
    conversation_id: &str,
    turn_id: &str,
    resource: Option<LocalConversationResourceBinding>,
    now: i64,
) {
    storage
        .create_conversation(
            &command(&format!("create-{conversation_id}")),
            &CreateConversationCommand {
                conversation_id: conversation_id.to_string(),
                owner_user_id: "user-1".to_string(),
                title: conversation_id.to_string(),
                resource,
            },
            now,
        )
        .await
        .expect("create source conversation");
    let run_id = format!("main-run-{turn_id}");
    let turn = StartConversationTurnCommand {
        owner_user_id: "user-1".to_string(),
        conversation_id: conversation_id.to_string(),
        expected_conversation_version: 1,
        conversation_if_missing: None,
        turn_id: turn_id.to_string(),
        message_id: format!("message-{turn_id}"),
        run_id: run_id.clone(),
        message: "Start work".to_string(),
        message_metadata: json!({}),
        attachments: Vec::new(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        max_iterations: 4,
    };
    storage
        .start_conversation_turn(
            &command(&format!("start-{turn_id}")),
            &turn,
            &LocalAgentRunRecord {
                run_id,
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation_turn".to_string(),
                owner_entity_id: turn_id.to_string(),
                profile_key: "main_chat".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"message": "Start work"}),
                status: LocalAgentRunStatus::Queued,
                iteration: 0,
                model_attempt: 1,
                max_iterations: 4,
                version: 1,
                claim_token: None,
                claim_until_unix_ms: None,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                checkpoint: Value::Null,
                continuation_input: None,
                terminal_outcome: None,
                created_at_unix_ms: now + 1,
                updated_at_unix_ms: now + 1,
            },
            &format!("event-start-{turn_id}"),
            now + 1,
        )
        .await
        .expect("create source turn");
    storage
        .cancel_run(
            &command(&format!("cancel-main-{turn_id}")),
            &format!("main-run-{turn_id}"),
            Some(1),
            "fixture only needs the durable conversation Turn mapping",
            &format!("event-cancel-main-{turn_id}"),
            now + 2,
        )
        .await
        .expect("finish source turn fixture");
}

async fn finish_next(
    storage: &PostgresClientStorage,
    run_id: &str,
    status: LocalAgentRunStatus,
    now: i64,
) {
    finish_next_with_outcome(
        storage,
        run_id,
        status,
        json!({"status": status}),
        None,
        now,
    )
    .await;
}

async fn finish_next_with_outcome(
    storage: &PostgresClientStorage,
    run_id: &str,
    status: LocalAgentRunStatus,
    terminal_outcome: Value,
    reported_result_status: Option<&str>,
    now: i64,
) {
    storage
        .start_next_task_run("user-1", run_id, &format!("event-start-{run_id}"), now)
        .await
        .expect("start task")
        .expect("ready task");
    let claim = storage
        .claim_next_run(
            &command(&format!("claim-{run_id}")),
            "user-1",
            "worker-1",
            &format!("token-{run_id}"),
            now + 1,
            now + 10_000,
            &format!("event-claim-{run_id}"),
        )
        .await
        .expect("claim run")
        .expect("run claim");
    if let Some(result_status) = reported_result_status {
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
        .bind(TASK_OUTCOME_REPORT_TOOL)
        .bind(
            serde_json::to_string(&json!({
                "result_status": result_status,
                "reason": "test fixture result gate"
            }))
            .expect("serialize outcome arguments"),
        )
        .bind(
            serde_json::to_string(&json!({
                "reported": true,
                "result_status": result_status,
                "final_response": terminal_outcome["task_acceptance"]["final_response"],
                "reason": "test fixture result gate"
            }))
            .expect("serialize outcome result"),
        )
        .bind(now + 1)
        .bind(now + 1)
        .execute(&storage.pool)
        .await
        .expect("store reported outcome");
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
                terminal_outcome: Some(terminal_outcome),
                event_id: format!("event-finish-{run_id}"),
                event_type: format!("run_{}", status.as_str()),
                event_payload: json!({"status": status}),
                occurred_at_unix_ms: now + 2,
            },
        )
        .await
        .expect("finish run");
}

#[path = "task_lifecycle_tests/dependencies.rs"]
mod dependencies;
#[path = "task_lifecycle_tests/recovery.rs"]
mod recovery;
#[path = "task_lifecycle_tests/runtime_locks.rs"]
mod runtime_locks;
#[path = "task_lifecycle_tests/write_locks.rs"]
mod write_locks;

#[path = "task_lifecycle_tests/direct_room.rs"]
mod direct_room;
