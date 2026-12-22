// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn replacement_holds_old_work_until_graph_creation_commits_both_changes() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "replace-followup").await;
    storage
        .resolve_task_followup(
            &idempotency("mark-replace"),
            &review(
                "run-original",
                "replace-followup",
                &[
                    ("root", TaskFollowupAction::Replace),
                    ("child", TaskFollowupAction::Replace),
                    ("spare", TaskFollowupAction::Replace),
                ],
            ),
            11_000,
        )
        .await
        .unwrap();

    let held = storage
        .get_task_graph("user-1", "graph-original")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        held.tasks
            .iter()
            .find(|task| task.task_id == "root")
            .unwrap()
            .status,
        LocalTaskStatus::Running
    );
    assert!(held
        .tasks
        .iter()
        .all(|task| task.input["followup_review_state"] == "held"));

    let mut replacement = graph("replacement", "turn-original", &["corrected"]);
    replacement.tasks[0].input["supersedes_task_ids"] = json!(["root", "child", "spare"]);
    replacement.tasks[0].input["followup_message_id"] = json!("replace-followup");
    storage
        .create_task_graph(&idempotency("create-replacement"), &replacement, 12_000)
        .await
        .unwrap();

    let old = storage
        .get_task_graph("user-1", "graph-original")
        .await
        .unwrap()
        .unwrap();
    assert!(old
        .tasks
        .iter()
        .all(|task| task.status == LocalTaskStatus::Cancelled));
    assert!(old
        .tasks
        .iter()
        .all(|task| { task.replacement_task_ids.iter().any(|id| id == "corrected") }));
    let created = storage
        .get_task_graph("user-1", "replacement")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(created.tasks[0].status, LocalTaskStatus::Ready);
}

#[tokio::test]
async fn replacement_stops_only_selected_tasks_and_checks_the_review_message() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "selected-review").await;
    storage
        .resolve_task_followup(
            &idempotency("select-two"),
            &review(
                "run-original",
                "selected-review",
                &[
                    ("root", TaskFollowupAction::Replace),
                    ("spare", TaskFollowupAction::Replace),
                ],
            ),
            11_000,
        )
        .await
        .unwrap();

    let unrelated = graph("unrelated", "turn-original", &["unrelated"]);
    storage
        .create_task_graph(&idempotency("unrelated"), &unrelated, 12_000)
        .await
        .unwrap();
    let mut replacement = graph("replacement", "turn-original", &["new-spare"]);
    replacement.tasks[0].input["supersedes_task_ids"] = json!(["spare"]);
    replacement.tasks[0].input["followup_message_id"] = json!("stale-review");
    let error = storage
        .create_task_graph(&idempotency("stale"), &replacement, 13_000)
        .await
        .unwrap_err();
    assert!(
        error
            .to_string()
            .contains("without a current replacement decision"),
        "{error}"
    );
    replacement.tasks[0].input["followup_message_id"] = json!("selected-review");
    storage
        .create_task_graph(&idempotency("replace-spare"), &replacement, 14_000)
        .await
        .unwrap();

    let old = storage
        .get_task_graph("user-1", "graph-original")
        .await
        .unwrap()
        .unwrap();
    let root = old
        .tasks
        .iter()
        .find(|task| task.task_id == "root")
        .unwrap();
    assert_eq!(root.status, LocalTaskStatus::Running);
    assert_eq!(root.input["followup_review_state"], "held");
    assert!(root.replacement_task_ids.is_empty());
    let spare = old
        .tasks
        .iter()
        .find(|task| task.task_id == "spare")
        .unwrap();
    assert_eq!(spare.status, LocalTaskStatus::Cancelled);
    assert_eq!(spare.replacement_task_ids, ["new-spare"]);
}

#[tokio::test]
async fn failed_replacement_insert_rolls_back_old_task_cancellation() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "replace-followup").await;
    storage
        .resolve_task_followup(
            &idempotency("mark-replace"),
            &review(
                "run-original",
                "replace-followup",
                &[
                    ("root", TaskFollowupAction::Replace),
                    ("child", TaskFollowupAction::Replace),
                    ("spare", TaskFollowupAction::Replace),
                ],
            ),
            11_000,
        )
        .await
        .unwrap();

    let mut invalid = graph("graph-original", "turn-original", &["corrected"]);
    invalid.tasks[0].input["supersedes_task_ids"] = json!(["root", "child", "spare"]);
    invalid.tasks[0].input["followup_message_id"] = json!("replace-followup");
    assert!(storage
        .create_task_graph(&idempotency("duplicate-replacement"), &invalid, 12_000)
        .await
        .is_err());

    let old = storage
        .get_task_graph("user-1", "graph-original")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        old.tasks
            .iter()
            .find(|task| task.task_id == "root")
            .unwrap()
            .status,
        LocalTaskStatus::Running
    );
    assert!(old
        .tasks
        .iter()
        .all(|task| task.input["followup_review_state"] == "held"));
}
