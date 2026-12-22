// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn active_graph_projects_blocked_descendants_without_replaying_siblings() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    let turn = create_callback_conversation(&storage, "branches", "Check all branches").await;
    let mut tasks: Vec<_> = ["a", "b", "c", "d", "e"]
        .into_iter()
        .map(|id| summary_task(id, id))
        .collect();
    for task in &mut tasks {
        task.input["graph_notification_policy"] = json!("progress_summary");
    }
    storage
        .create_task_graph(
            &command("branches"),
            &CreateTaskGraphCommand {
                graph_id: "branches".into(),
                owner_user_id: "user-1".into(),
                source_entity_type: "conversation_turn".into(),
                source_entity_id: turn.turn_id,
                tasks,
                dependencies: vec![
                    LocalTaskDependency {
                        task_id: "c".into(),
                        prerequisite_task_id: "b".into(),
                    },
                    LocalTaskDependency {
                        task_id: "d".into(),
                        prerequisite_task_id: "c".into(),
                    },
                ],
            },
            4000,
        )
        .await
        .unwrap();
    finish_task_run(&storage, "first", LocalAgentRunStatus::Succeeded, 5000).await;
    // A previous card needing repair must be left alone until final reconciliation.
    sqlx::query("UPDATE local_conversation_messages SET content_json = $1 WHERE payload_field(metadata_json, '$.task_runner_async.task_id') = 'a'")
        .bind(json!("legacy").to_string()).execute(&storage.pool).await.unwrap();
    finish_task_run(&storage, "second", LocalAgentRunStatus::Failed, 6000).await;
    let active = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(active.messages[1].content, json!("legacy"));
    for id in ["c", "d"] {
        assert_eq!(
            active
                .messages
                .iter()
                .filter(|message| {
                    let card = &message.metadata["task_runner_async"];
                    card["task_id"] == id && card["event"] == "task.blocked"
                })
                .count(),
            1
        );
    }
    finish_task_run(&storage, "last", LocalAgentRunStatus::Succeeded, 7000).await;
    let finished = storage
        .get_conversation("user-1", &turn.conversation_id)
        .await
        .unwrap()
        .unwrap();
    assert_ne!(finished.messages[1].content, json!("legacy"));
    assert_eq!(finished.messages.len(), 7);
}
