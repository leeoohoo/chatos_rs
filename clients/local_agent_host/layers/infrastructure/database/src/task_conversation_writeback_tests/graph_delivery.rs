// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn late_replacement_link_retracts_the_internal_cancellation_callback() {
    let storage = PostgresClientStorage::connect_isolated()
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
    let storage = PostgresClientStorage::connect_isolated()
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
        "UPDATE local_agent_runs SET input_json = (input_json::jsonb - 'agent_id')::text \
         WHERE run_id = $1",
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
    let milestone_delivery = milestone_conversation
        .messages
        .iter()
        .find(|message| message.metadata["task_runner_async"]["run_id"] == "milestone-run")
        .expect("milestone delivery");
    assert_eq!(
        milestone_delivery.metadata["task_runner_async"]["event"],
        "task.completed"
    );
    let quiet_delivery = milestone_conversation
        .messages
        .iter()
        .find(|message| message.metadata["task_runner_async"]["run_id"] == "quiet-run")
        .expect("quiet Task still delivers its final response");
    assert_eq!(quiet_delivery.content, "Result from quiet-run");
    let summary = milestone_conversation.messages.last().unwrap();
    assert_eq!(summary.metadata["notification_policy"], "milestones");
    assert!(summary.content["tasks"]
        .as_array()
        .unwrap()
        .iter()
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
