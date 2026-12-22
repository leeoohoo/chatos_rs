// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn plugin_and_external_mcp_runtime_locks_serialize_native_writers() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create_source_turn(
        &storage,
        "conversation-dynamic-locks",
        "turn-dynamic-locks",
        None,
        100,
    )
    .await;
    storage
        .create_task_graph(
            &command("create-plugin"),
            &dynamic_platform_graph(
                "graph-plugin",
                "turn-dynamic-locks",
                "plugin-task",
                &["document"],
                &[],
            ),
            1_000,
        )
        .await
        .expect("create Plugin Task");
    storage
        .create_task_graph(
            &command("create-external"),
            &dynamic_platform_graph(
                "graph-external",
                "turn-dynamic-locks",
                "external-task",
                &[],
                &["external-1"],
            ),
            1_100,
        )
        .await
        .expect("create External MCP Task");
    storage
        .create_task_graph(
            &command("create-reader-after-plugin"),
            &builtin_graph(
                "graph-reader-after-plugin",
                "turn-dynamic-locks",
                "reader-after-plugin",
                "CodeMaintainerRead",
            ),
            1_200,
        )
        .await
        .expect("create reader Task");

    let plugin = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-plugin",
            "run-plugin",
            "event-plugin",
            2_000,
        )
        .await
        .expect("start Plugin Task")
        .expect("Plugin Run");
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-external",
            "run-external-blocked",
            "event-external-blocked",
            2_100,
        )
        .await
        .expect("check External MCP Task while Plugin is active")
        .is_none());

    let reader = storage
        .start_next_task_run(
            "user-1",
            "run-reader-after-plugin",
            "event-reader-after-plugin",
            2_200,
        )
        .await
        .expect("start reader behind blocked native writer")
        .expect("reader should bypass blocked native writer");
    assert_eq!(reader.owner_entity_id, "reader-after-plugin");

    storage
        .cancel_run(
            &command("cancel-plugin"),
            &plugin.run_id,
            Some(plugin.version),
            "release conservative Plugin lock",
            "event-cancel-plugin",
            2_300,
        )
        .await
        .expect("cancel Plugin Run");
    let external = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-external",
            "run-external",
            "event-external",
            2_400,
        )
        .await
        .expect("start External MCP Task after lock release")
        .expect("External MCP Task should be unblocked");
    assert_eq!(external.owner_entity_id, "external-task");
}

#[tokio::test]
async fn different_plugin_runtime_locks_run_concurrently_while_same_plugin_waits() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create_source_turn(
        &storage,
        "conversation-plugin-concurrency",
        "turn-plugin-concurrency",
        None,
        100,
    )
    .await;
    for (graph_id, task_id, plugin_key, created_at) in [
        ("graph-document-a", "document-a", "document", 1_000),
        ("graph-browser", "browser", "browser", 1_100),
        ("graph-document-b", "document-b", "document", 1_200),
    ] {
        storage
            .create_task_graph(
                &command(&format!("create-{task_id}")),
                &dynamic_platform_graph(
                    graph_id,
                    "turn-plugin-concurrency",
                    task_id,
                    &[plugin_key],
                    &[],
                ),
                created_at,
            )
            .await
            .expect("create Plugin Task");
    }

    let document = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-document-a",
            "run-document-a",
            "event-document-a",
            2_000,
        )
        .await
        .expect("start first Document Task")
        .expect("first Document Run");
    let browser = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-browser",
            "run-browser",
            "event-browser",
            2_100,
        )
        .await
        .expect("start Browser Task")
        .expect("Browser should not share the Document runtime lock");
    assert_eq!(browser.owner_entity_id, "browser");

    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-document-b",
            "run-document-b-blocked",
            "event-document-b-blocked",
            2_200,
        )
        .await
        .expect("check second Document Task")
        .is_none());

    storage
        .cancel_run(
            &command("cancel-document-a"),
            &document.run_id,
            Some(document.version),
            "release Document runtime lock",
            "event-cancel-document-a",
            2_300,
        )
        .await
        .expect("cancel first Document Run");
    let second_document = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-document-b",
            "run-document-b",
            "event-document-b",
            2_400,
        )
        .await
        .expect("start second Document Task")
        .expect("second Document Task should start after the matching lock is released");
    assert_eq!(second_document.owner_entity_id, "document-b");
}

#[tokio::test]
async fn write_locks_are_isolated_by_conversation_and_use_project_scope_keys() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create_source_turn(&storage, "conversation-a", "turn-a", None, 100).await;
    create_source_turn(&storage, "conversation-b", "turn-b", None, 200).await;
    for (graph_id, turn_id, task_id, created_at) in [
        (
            "graph-conversation-a",
            "turn-a",
            "writer-conversation-a",
            1_000,
        ),
        (
            "graph-conversation-b",
            "turn-b",
            "writer-conversation-b",
            1_100,
        ),
    ] {
        storage
            .create_task_graph(
                &command(&format!("create-{graph_id}")),
                &writer_graph(graph_id, turn_id, task_id, &["shared/path"]),
                created_at,
            )
            .await
            .expect("create conversation writer");
    }
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-conversation-a",
            "run-conversation-a",
            "event-conversation-a",
            2_000,
        )
        .await
        .expect("start first conversation writer")
        .is_some());
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-conversation-b",
            "run-conversation-b",
            "event-conversation-b",
            2_100,
        )
        .await
        .expect("start second conversation writer")
        .is_some());

    let project = |resource_id: &str| LocalConversationResourceBinding {
        kind: LocalConversationResourceKind::Project,
        resource_id: resource_id.to_string(),
    };
    create_source_turn(
        &storage,
        "project-conversation-a",
        "project-turn-a",
        Some(project("project-1")),
        300,
    )
    .await;
    let mut project_conversation_graph = writer_graph(
        "graph-project-a",
        "project-turn-a",
        "writer-project-a",
        &["shared/path"],
    );
    project_conversation_graph.source_entity_type = "conversation".to_string();
    project_conversation_graph.source_entity_id = "project-conversation-a".to_string();
    storage
        .create_task_graph(
            &command("create-project-writer-a"),
            &project_conversation_graph,
            1_200,
        )
        .await
        .expect("create first project writer");
    storage
        .create_task_graph(
            &command("create-project-writer-b"),
            &writer_graph(
                "graph-project-b",
                "project-turn-a",
                "writer-project-b",
                &["shared/path/child"],
            ),
            1_300,
        )
        .await
        .expect("create second project writer");
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-project-a",
            "run-project-a",
            "event-project-a",
            2_200,
        )
        .await
        .expect("start first project writer")
        .is_some());
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-project-b",
            "run-project-b-blocked",
            "event-project-b-blocked",
            2_300,
        )
        .await
        .expect("check second project writer")
        .is_none());
}

#[tokio::test]
async fn expired_writer_model_claim_requeues_and_keeps_its_cross_graph_lock() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create_source_turn(
        &storage,
        "conversation-recovery",
        "turn-recovery",
        None,
        100,
    )
    .await;
    for (graph_id, task_id, created_at) in [
        ("graph-expiring-writer", "expiring-writer", 1_000),
        ("graph-waiting-writer", "waiting-writer", 1_100),
    ] {
        storage
            .create_task_graph(
                &command(&format!("create-{graph_id}")),
                &writer_graph(graph_id, "turn-recovery", task_id, &["clients/macos"]),
                created_at,
            )
            .await
            .expect("create recovery writer");
    }
    storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-expiring-writer",
            "run-expiring-writer",
            "event-expiring-writer",
            2_000,
        )
        .await
        .expect("start expiring writer")
        .expect("expiring writer run");
    let claim = storage
        .claim_next_run(
            &command("claim-expiring-writer"),
            "user-1",
            "worker-1",
            "token-expiring-writer",
            2_001,
            3_000,
            "event-claim-expiring-writer",
        )
        .await
        .expect("claim expiring writer")
        .expect("writer claim");
    assert_eq!(claim.run.run_id, "run-expiring-writer");
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-waiting-writer",
            "run-waiting-blocked",
            "event-waiting-blocked",
            2_500,
        )
        .await
        .expect("check waiting writer")
        .is_none());

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 3_001)
            .await
            .expect("recover expired writer"),
        1
    );
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-waiting-writer",
            "run-waiting-writer",
            "event-waiting-writer",
            3_100,
        )
        .await
        .expect("check waiting writer after recovery")
        .is_none());
    let recovered = storage
        .get_run("run-expiring-writer")
        .await
        .expect("get recovered writer")
        .expect("recovered writer");
    assert_eq!(recovered.status, LocalAgentRunStatus::ModelReady);
}
