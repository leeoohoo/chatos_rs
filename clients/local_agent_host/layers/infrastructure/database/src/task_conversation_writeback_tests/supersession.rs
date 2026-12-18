// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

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
        storage
            .get_run(&source.run_id)
            .await
            .unwrap()
            .unwrap()
            .status,
        LocalAgentRunStatus::Failed
    );
}

#[tokio::test]
async fn upgrading_a_queued_graph_recovery_keeps_the_original_turn_closed() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let turn = create_callback_conversation(&storage, "retire-legacy-recovery", "Inspect").await;
    sqlx::query("UPDATE local_conversation_turns SET status = 'succeeded' WHERE turn_id = ?")
        .bind(&turn.turn_id)
        .execute(&storage.pool)
        .await
        .unwrap();
    let old_recovery = json!({"type": "task_graph_recovery", "graph_id": "previous"});
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'continuation_ready',
        input_json = json_set(input_json, '$.task_graph_recovery', json(?)),
        continuation_input_json = ?, terminal_outcome_json = ? WHERE run_id = ?",
    )
    .bind(old_recovery.to_string())
    .bind(old_recovery.to_string())
    .bind(json!({"content": "Original reply"}).to_string())
    .bind(&turn.run_id)
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM client_schema_migrations WHERE version >= 59")
        .execute(&storage.pool)
        .await
        .unwrap();

    storage.migrate().await.unwrap();

    let run = storage.get_run(&turn.run_id).await.unwrap().unwrap();
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(run.terminal_outcome.unwrap()["content"], "Original reply");
    assert!(run.input.get("task_graph_recovery").is_none());
    assert!(run.continuation_input.is_none());
    assert!(storage
        .claim_next_run(
            &command("claim-after-legacy-recovery-upgrade"),
            "user-1",
            "worker",
            "claim",
            6_000,
            8_000,
            "claim-legacy"
        )
        .await
        .unwrap()
        .is_none());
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
