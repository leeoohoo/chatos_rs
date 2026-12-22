// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn failed_branch_reports_partial_success_and_blocked_dependents_then_retry_generation() {
    let storage = PostgresClientStorage::connect_isolated()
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
    let summary = recovered
        .messages
        .iter()
        .find(|message| message.message_id == "task-graph:graph-partial-summary:2")
        .expect("recovered summary");
    assert!(summary.content["summary"]
        .as_str()
        .unwrap()
        .contains("All 3 tasks completed successfully."));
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
    let storage = PostgresClientStorage::connect_isolated()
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
    let storage = PostgresClientStorage::connect_isolated()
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
