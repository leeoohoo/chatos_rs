// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn cross_graph_write_locks_skip_conflicts_and_release_after_cancellation() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create_source_turn(&storage, "conversation-locks", "turn-locks", None, 100).await;
    storage
        .create_task_graph(
            &command("create-writer-a"),
            &writer_graph(
                "graph-writer-a",
                "turn-locks",
                "writer-a",
                &["clients/macos"],
            ),
            1_000,
        )
        .await
        .expect("create first writer");
    storage
        .create_task_graph(
            &command("create-writer-b"),
            &writer_graph(
                "graph-writer-b",
                "turn-locks",
                "writer-b",
                &["clients/macos/Sources"],
            ),
            1_100,
        )
        .await
        .expect("create overlapping writer");
    storage
        .create_task_graph(
            &command("create-writer-c"),
            &writer_graph(
                "graph-writer-c",
                "turn-locks",
                "writer-c",
                &["clients/windows-react"],
            ),
            1_200,
        )
        .await
        .expect("create disjoint writer");

    let first = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-writer-a",
            "run-writer-a",
            "event-writer-a",
            2_000,
        )
        .await
        .expect("start first writer")
        .expect("first writer run");
    assert_eq!(first.owner_entity_id, "writer-a");
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-writer-b",
            "run-writer-b-blocked",
            "event-writer-b-blocked",
            2_100,
        )
        .await
        .expect("check overlapping writer")
        .is_none());

    let disjoint = storage
        .start_next_task_run("user-1", "run-writer-c", "event-writer-c", 2_200)
        .await
        .expect("start later disjoint writer")
        .expect("disjoint writer must bypass the blocked queue head");
    assert_eq!(disjoint.owner_entity_id, "writer-c");

    storage
        .cancel_run(
            &command("cancel-writer-a"),
            &first.run_id,
            Some(first.version),
            "release write ownership",
            "event-cancel-writer-a",
            2_300,
        )
        .await
        .expect("cancel first writer");
    let unblocked = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-writer-b",
            "run-writer-b",
            "event-writer-b",
            2_400,
        )
        .await
        .expect("start writer after lock release")
        .expect("overlapping writer should start after terminal reconciliation");
    assert_eq!(unblocked.owner_entity_id, "writer-b");
}

#[tokio::test]
async fn isolated_terminal_diagnostic_starts_automatically_while_same_project_writer_is_held() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let conversation = "conversation-project-diagnosis";
    let turn = "turn-project-diagnosis";
    create_source_turn(
        &storage,
        conversation,
        turn,
        Some(LocalConversationResourceBinding {
            kind: LocalConversationResourceKind::Project,
            resource_id: "project-diagnosis".to_string(),
        }),
        100,
    )
    .await;
    let writer = writer_graph("graph-paused-writer", turn, "paused-writer", &["web"]);
    storage
        .create_task_graph(&command("create-paused-writer"), &writer, 1_000)
        .await
        .expect("writer");
    storage
        .start_next_task_run_for_graph(
            "user-1",
            &writer.graph_id,
            "run-paused-writer",
            "event-paused-writer",
            1_100,
        )
        .await
        .expect("start writer")
        .expect("writer Run");
    sqlx::query(
        "INSERT INTO local_task_followup_reviews \
         (task_id, conversation_id, main_chat_run_id, review_message_id, state, updated_at_unix_ms) \
         VALUES ('paused-writer', $1, 'main-run-turn-project-diagnosis', 'message-turn-project-diagnosis', 'held', 1150)",
    )
    .bind(conversation)
    .execute(&storage.pool)
    .await
    .expect("pause writer");

    let mut diagnosis = builtin_graph("graph-diagnose", turn, "diagnose", "TerminalController");
    diagnosis.tasks[0].input["source_conversation_id"] = json!(conversation);
    diagnosis.tasks[0].input["tool_options"] = json!({
        "requires_execution": true,
        "enabled_builtin_kinds": ["CodeMaintainerRead", "TerminalController", "AskUser"],
        "plugin_hints": [{"plugin_key": "browser", "component_key": "browser-cdp"}],
        "plugin_release_snapshots": [{
            "plugin_key": "browser", "component_key": "browser-cdp",
            "allows_parallel_task_execution": true
        }]
    });
    storage
        .create_task_graph(&command("create-diagnose"), &diagnosis, 1_200)
        .await
        .expect("diagnostic");
    let second = writer_graph("graph-second-writer", turn, "second-writer", &["web"]);
    storage
        .create_task_graph(&command("create-second-writer"), &second, 1_300)
        .await
        .expect("second writer");
    let mut different_conversation = diagnosis.clone();
    different_conversation.graph_id = "graph-wrong-conversation".to_string();
    different_conversation.tasks[0].task_id = "wrong-conversation".to_string();
    different_conversation.tasks[0].input["source_conversation_id"] = json!("other-conversation");
    storage
        .create_task_graph(
            &command("create-wrong-conversation"),
            &different_conversation,
            1_400,
        )
        .await
        .expect("mismatched conversation diagnostic");

    // The same old durable records should start normally after only the trusted host config changes.
    let ids = [
        "diagnose".to_string(),
        "second-writer".to_string(),
        "wrong-conversation".to_string(),
    ];
    assert_eq!(
        storage
            .task_write_lock_blockers("user-1", &ids, 1_450)
            .await
            .unwrap()
            .len(),
        3
    );
    let storage = storage.with_isolated_project_terminals(true);
    let blockers = storage
        .task_write_lock_blockers("user-1", &ids, 1_500)
        .await
        .unwrap();
    assert_eq!(blockers.len(), 2);
    assert_eq!(blockers["second-writer"].task_id, "paused-writer");
    assert!(blockers["second-writer"].paused);
    assert_eq!(blockers["wrong-conversation"].task_id, "paused-writer");
    let started = storage
        .start_next_task_run("user-1", "run-auto-diagnose", "event-auto-diagnose", 1_600)
        .await
        .expect("scheduler tick")
        .expect("diagnostic starts without user action");
    assert_eq!(started.owner_entity_id, "diagnose");
    assert_eq!(
        started.input["tool_options"],
        diagnosis.tasks[0].input["tool_options"]
    );
}

#[tokio::test]
async fn terminal_runtime_lock_blocks_writers_but_not_readers_and_releases() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    create_source_turn(
        &storage,
        "conversation-terminal-locks",
        "turn-terminal-locks",
        None,
        100,
    )
    .await;
    storage
        .create_task_graph(
            &command("create-terminal"),
            &builtin_graph(
                "graph-terminal",
                "turn-terminal-locks",
                "terminal",
                "TerminalController",
            ),
            1_000,
        )
        .await
        .expect("create terminal Task");
    storage
        .create_task_graph(
            &command("create-writer-after-terminal"),
            &writer_graph(
                "graph-writer-after-terminal",
                "turn-terminal-locks",
                "writer-after-terminal",
                &["clients/windows-react"],
            ),
            1_100,
        )
        .await
        .expect("create writer Task");
    storage
        .create_task_graph(
            &command("create-reader-after-terminal"),
            &builtin_graph(
                "graph-reader-after-terminal",
                "turn-terminal-locks",
                "reader-after-terminal",
                "CodeMaintainerRead",
            ),
            1_200,
        )
        .await
        .expect("create reader Task");

    let mut diagnostic = builtin_graph(
        "graph-diagnose-with-terminal",
        "turn-terminal-locks",
        "diagnose-with-terminal",
        "TerminalController",
    );
    diagnostic.tasks[0].input["tool_options"] = json!({
        "enabled_builtin_kinds": ["CodeMaintainerRead", "TerminalController", "AskUser"],
        "requires_execution": true,
        "plugin_hints": [{"plugin_key": "browser", "component_key": "browser-cdp"}],
        "plugin_release_snapshots": [{
            "plugin_key": "browser", "component_key": "browser-cdp",
            "allows_parallel_task_execution": true
        }]
    });
    storage
        .create_task_graph(&command("create-diagnostic"), &diagnostic, 1_300)
        .await
        .expect("create diagnostic with terminal");
    let terminal = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-terminal",
            "run-terminal",
            "event-terminal",
            2_000,
        )
        .await
        .expect("start terminal Task")
        .expect("terminal Run");
    sqlx::query(
        "INSERT INTO local_task_followup_reviews \
         (task_id, conversation_id, main_chat_run_id, review_message_id, state, reason, updated_at_unix_ms) \
         VALUES ('terminal', 'conversation-terminal-locks', 'main-run-turn-terminal-locks', \
                 'message-turn-terminal-locks', 'held', 'Pause', 2050)",
    )
    .execute(&storage.pool)
    .await
    .expect("hold terminal Task");
    let candidates = [
        "writer-after-terminal".to_string(),
        "reader-after-terminal".to_string(),
        "diagnose-with-terminal".to_string(),
    ];
    let blockers = storage
        .task_write_lock_blockers("user-1", &candidates, 2_100)
        .await
        .expect("project lock projection");
    assert_eq!(blockers.len(), 2);
    assert!(blockers["diagnose-with-terminal"].can_start_without_terminal);
    assert_eq!(
        blockers["writer-after-terminal"],
        LocalTaskWriteLockBlocker {
            task_id: "terminal".to_string(),
            title: "terminal".to_string(),
            paused: true,
            can_start_without_terminal: false,
        }
    );
    assert!(storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-writer-after-terminal",
            "run-writer-blocked",
            "event-writer-blocked",
            2_100,
        )
        .await
        .expect("check writer while terminal is active")
        .is_none());

    let reader = storage
        .start_next_task_run(
            "user-1",
            "run-reader-after-terminal",
            "event-reader-after-terminal",
            2_200,
        )
        .await
        .expect("start reader behind blocked writer")
        .expect("reader should bypass blocked writer");
    assert_eq!(reader.owner_entity_id, "reader-after-terminal");

    let start = StartTaskWithoutTerminalCommand {
        owner_user_id: "user-1".to_string(),
        task_id: "diagnose-with-terminal".to_string(),
        expected_version: 1,
    };
    let narrowed = storage
        .remove_task_terminal(&command("remove-terminal"), &start, 2_240)
        .await
        .expect("remove terminal from unstarted diagnostic");
    assert_eq!(
        narrowed.tasks[0].input["tool_options"]["enabled_builtin_kinds"],
        json!(["CodeMaintainerRead", "AskUser"])
    );
    assert_eq!(
        narrowed.tasks[0].input["tool_options"]["plugin_hints"],
        diagnostic.tasks[0].input["tool_options"]["plugin_hints"]
    );
    assert_eq!(
        storage
            .remove_task_terminal(&command("remove-terminal"), &start, 2_241)
            .await
            .unwrap(),
        narrowed,
    );
    assert!(storage
        .remove_task_terminal(&command("remove-stale-terminal"), &start, 2_242)
        .await
        .is_err());
    let run = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-diagnose-with-terminal",
            "run-diagnose-without-terminal",
            "event-diagnose-without-terminal",
            2_250,
        )
        .await
        .expect("dispatch narrowed diagnostic")
        .expect("the held terminal Task must not prevent the diagnostic from starting");
    assert_eq!(
        run.input["tool_options"]["enabled_builtin_kinds"],
        json!(["CodeMaintainerRead", "AskUser"])
    );
    let still_blocked = storage
        .task_write_lock_blockers("user-1", &candidates, 2_251)
        .await
        .expect("write lock is still enforced");
    assert!(still_blocked["writer-after-terminal"].paused);

    storage
        .cancel_run(
            &command("cancel-terminal"),
            &terminal.run_id,
            Some(terminal.version),
            "release conservative terminal lock",
            "event-cancel-terminal",
            2_300,
        )
        .await
        .expect("cancel terminal Run");
    assert!(storage
        .task_write_lock_blockers("user-1", &candidates, 2_300)
        .await
        .expect("project lock projection after cancellation")
        .is_empty());
    let writer = storage
        .start_next_task_run_for_graph(
            "user-1",
            "graph-writer-after-terminal",
            "run-writer-after-terminal",
            "event-writer-after-terminal",
            2_400,
        )
        .await
        .expect("start writer after terminal lock release")
        .expect("writer should be unblocked");
    assert_eq!(writer.owner_entity_id, "writer-after-terminal");
}
