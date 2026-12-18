// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_protocol::{
    LocalAgentToolExecutionRoute, LocalAgentToolOutcome, LocalAgentToolStatus,
};

#[tokio::test]
async fn saved_side_effecting_tool_result_is_reclaimed_as_a_result() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("client.sqlite");
    let storage = SqliteClientStorage::connect_file(&path).await.unwrap();
    let mut initial = run(1_000);
    initial.status = LocalAgentRunStatus::WaitingToolResult;
    storage
        .create_run(&command("create", "create"), &initial, "created")
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(invocation_id, run_id, batch_id, call_id, \
         tool_name, arguments_json, side_effecting, requires_approval, approval_status, status, \
         version, created_at_unix_ms, updated_at_unix_ms) \
         VALUES('saved-write','run-1','batch','call','write_file','{}',1,0,'not_required','pending',1,1000,1000)",
    ).execute(&storage.pool).await.unwrap();
    let claim = storage
        .claim_next_tool(
            &command("tool-claim-1", "claim"),
            "user-1",
            "worker-1",
            "token-1",
            2_000,
            3_000,
            "tool-claimed-1",
            None,
            &[],
            None,
        )
        .await
        .unwrap()
        .unwrap();
    let outcome = chatos_local_agent_protocol::LocalAgentToolOutcome::Succeeded {
        output: serde_json::json!({"content":"written once"}),
    };
    storage
        .save_tool_outcome(&claim, &outcome, 2_001)
        .await
        .unwrap();
    drop(storage);

    let storage = SqliteClientStorage::connect_file(&path).await.unwrap();
    let recovered = storage
        .claim_next_tool(
            &command("tool-claim-2", "claim"),
            "user-1",
            "worker-2",
            "token-2",
            4_000,
            5_000,
            "tool-claimed-2",
            None,
            &[],
            None,
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        recovered.invocation.invocation_id,
        claim.invocation.invocation_id
    );
    assert_eq!(
        storage.load_tool_outcome(&recovered).await.unwrap(),
        Some(outcome)
    );
    assert!(storage.load_tool_outcome(&claim).await.unwrap().is_none());
}

#[tokio::test]
async fn platform_result_received_over_ipc_survives_a_failed_commit() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let mut initial = run(1_000);
    initial.status = LocalAgentRunStatus::WaitingToolResult;
    storage
        .create_run(&command("create", "create"), &initial, "created")
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(invocation_id, run_id, batch_id, call_id, \
         tool_name, execution_route, arguments_json, side_effecting, requires_approval, approval_status, \
         status, version, created_at_unix_ms, updated_at_unix_ms) \
         VALUES('platform-write','run-1','batch','call','write_file','platform','{}',1,0, \
                'not_required','pending',1,1000,1000)",
    ).execute(&storage.pool).await.unwrap();
    let claim = storage
        .claim_next_tool(
            &command("claim-platform", "claim"),
            "user-1",
            "worker-1",
            "token-1",
            2_000,
            3_000,
            "platform-claimed",
            None,
            &[],
            Some(LocalAgentToolExecutionRoute::Platform),
        )
        .await
        .unwrap()
        .unwrap();
    let outcome = LocalAgentToolOutcome::Succeeded {
        output: serde_json::json!({"content": "written once"}),
    };
    sqlx::query(
        "CREATE TRIGGER simulate_platform_commit_failure BEFORE UPDATE ON local_agent_tool_invocations \
         WHEN NEW.status = 'succeeded' BEGIN SELECT RAISE(ABORT, 'simulated commit failure'); END",
    ).execute(&storage.pool).await.unwrap();
    assert!(storage
        .commit_tool(
            &command("first-commit", "commit"),
            "user-1",
            "platform-write",
            "token-1",
            claim.invocation.version,
            &outcome,
            "first-commit-event",
            "first-batch-event",
            2_001,
        )
        .await
        .is_err());
    sqlx::query("DROP TRIGGER simulate_platform_commit_failure")
        .execute(&storage.pool)
        .await
        .unwrap();

    let recovered = storage
        .claim_next_tool(
            &command("reclaim-platform", "claim"),
            "user-1",
            "worker-2",
            "token-2",
            4_000,
            5_000,
            "platform-reclaimed",
            None,
            &[],
            Some(LocalAgentToolExecutionRoute::Platform),
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(recovered.preflight_outcome.as_ref(), Some(&outcome));
    let commit = command("retry-commit", "commit");
    for event_id in ["retry-commit-event", "duplicate-commit-event"] {
        let result = storage
            .commit_tool(
                &commit,
                "user-1",
                "platform-write",
                "token-2",
                recovered.invocation.version,
                &outcome,
                event_id,
                "retry-batch-event",
                4_001,
            )
            .await
            .unwrap();
        assert_eq!(result.invocation.status, LocalAgentToolStatus::Succeeded);
    }
    let events = storage.list_events(0, 100, Some("run-1")).await.unwrap();
    assert_eq!(
        events
            .iter()
            .filter(|event| event.event_type == "tool_invocation_completed")
            .count(),
        1
    );
}

#[tokio::test]
async fn returned_tool_errors_are_not_durable_success_facts() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    storage
        .create_run(
            &command("create-skill-facts", "create"),
            &run(1_000),
            "created",
        )
        .await
        .expect("create");
    for (index, result) in [
        serde_json::json!({"is_error": true, "content": "rejected"}),
        serde_json::json!({"isError": true, "content": "remote rejected"}),
        serde_json::json!({"is_error": false, "isError": true}),
        serde_json::json!({"is_error": false, "content": {"skill_ref": "valid"}}),
        serde_json::json!({"activated": true, "skill_ref": "legacy-shared"}),
    ]
    .into_iter()
    .enumerate()
    {
        let skill_ref = format!("skill-{index}");
        sqlx::query(
            "INSERT INTO local_agent_tool_invocations(\
             invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
             side_effecting, requires_approval, approval_status, status, result_json, \
             version, created_at_unix_ms, updated_at_unix_ms) \
             VALUES(?, 'run-1', 'batch-1', ?, 'agent_skill_activate', ?, \
             0, 0, 'not_required', 'succeeded', ?, 1, 1000, 1000)",
        )
        .bind(format!("activation-{index}"))
        .bind(format!("call-{index}"))
        .bind(serde_json::json!({"skill_ref": skill_ref}).to_string())
        .bind(result.to_string())
        .execute(&storage.pool)
        .await
        .expect("insert legacy fact");
        assert_eq!(
            storage
                .has_successful_tool_invocation_argument(
                    "run-1",
                    "agent_skill_activate",
                    "skill_ref",
                    &skill_ref
                )
                .await
                .expect("check fact"),
            index >= 3
        );
        assert_eq!(
            storage
                .latest_successful_tool_invocation_result(
                    "user-1",
                    "run-1",
                    "agent_skill_activate",
                    "skill_ref",
                    &skill_ref,
                    None
                )
                .await
                .expect("result fact")
                .is_some(),
            index >= 3
        );
    }
    assert_eq!(
        storage
            .successful_tool_invocation_count("run-1", "agent_skill_activate")
            .await
            .expect("count"),
        2
    );
    assert_eq!(
        storage
            .successful_tool_invocation_argument_values(
                "user-1",
                "run-1",
                "agent_skill_activate",
                "skill_ref"
            )
            .await
            .expect("restore"),
        vec!["skill-3", "skill-4"]
    );
    assert!(storage
        .successful_tool_invocation_argument_values(
            "user-2",
            "run-1",
            "agent_skill_activate",
            "skill_ref"
        )
        .await
        .expect("foreign restore")
        .is_empty());
    assert!(storage
        .latest_successful_tool_invocation_result(
            "user-2",
            "run-1",
            "agent_skill_activate",
            "skill_ref",
            "skill-3",
            None
        )
        .await
        .expect("foreign result fact")
        .is_none());
}

#[tokio::test]
async fn equivalent_read_reuse_is_owner_scoped_and_invalidated_by_later_mutation() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    storage
        .create_run(&command("create-reuse", "create"), &run(1_000), "created")
        .await
        .expect("create");
    for (id, tool, arguments, side_effecting, created_at) in [
        (
            "read-before-write",
            "read_file_range",
            serde_json::json!({"path":"src/lib.rs","start":1}),
            false,
            1_000,
        ),
        (
            "write",
            "commit_edit_session",
            serde_json::json!({"session_id":"edit-1"}),
            true,
            1_001,
        ),
    ] {
        sqlx::query(
            "INSERT INTO local_agent_tool_invocations(\
             invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
             side_effecting, requires_approval, approval_status, status, result_json, \
             version, created_at_unix_ms, updated_at_unix_ms) \
             VALUES(?, 'run-1', 'batch', ?, ?, ?, ?, 0, 'not_required', 'succeeded', ?, 1, ?, ?)",
        )
        .bind(id)
        .bind(format!("call-{id}"))
        .bind(tool)
        .bind(arguments.to_string())
        .bind(side_effecting)
        .bind(serde_json::json!({"content":"evidence"}).to_string())
        .bind(created_at)
        .bind(created_at)
        .execute(&storage.pool)
        .await
        .expect("insert invocation");
    }
    let equivalent_arguments = serde_json::json!({"start":1,"path":"src/lib.rs"});
    assert!(storage
        .latest_equivalent_tool_invocation(
            "user-1",
            "run-1",
            "read_file_range",
            &equivalent_arguments,
            true,
        )
        .await
        .expect("invalidated lookup")
        .is_none());
    assert!(storage
        .latest_equivalent_tool_invocation(
            "user-2",
            "run-1",
            "read_file_range",
            &equivalent_arguments,
            false,
        )
        .await
        .expect("foreign lookup")
        .is_none());

    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
         side_effecting, requires_approval, approval_status, status, result_json, \
         version, created_at_unix_ms, updated_at_unix_ms) \
         VALUES('read-after-write', 'run-1', 'batch', 'call-read-after', 'read_file_range', ?, \
         0, 0, 'not_required', 'succeeded', ?, 1, 1002, 1002)",
    )
    .bind(serde_json::json!({"path":"src/lib.rs","start":1}).to_string())
    .bind(serde_json::json!({"content":"fresh evidence"}).to_string())
    .execute(&storage.pool)
    .await
    .expect("insert fresh read");
    let reusable = storage
        .latest_equivalent_tool_invocation(
            "user-1",
            "run-1",
            "read_file_range",
            &equivalent_arguments,
            true,
        )
        .await
        .expect("fresh lookup")
        .expect("fresh read");
    assert_eq!(reusable.invocation_id, "read-after-write");
}

#[tokio::test]
async fn expired_claim_cannot_commit_a_late_step() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    storage
        .create_run(&command("create-1", "create"), &run(1_000), "event-created")
        .await
        .expect("create");
    let claim = storage
        .claim_next_run(
            &command("claim-1", "claim"),
            "user-1",
            "worker-1",
            "token-1",
            2_000,
            3_000,
            "event-claimed",
        )
        .await
        .expect("claim")
        .expect("claimed run");
    let error = storage
        .apply_transition(
            &command("commit-1", "commit"),
            &RunTransition {
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                expected_status: LocalAgentRunStatus::ModelRunning,
                next_status: LocalAgentRunStatus::Succeeded,
                next_model_attempt: 1,
                next_attempt_at_unix_ms: None,
                pending_tool_batch: None,
                tool_batch: None,
                checkpoint: None,
                clear_continuation_input: true,
                terminal_outcome: Some(serde_json::json!({"answer": 42})),
                event_id: "event-completed".to_string(),
                event_type: "run_succeeded".to_string(),
                event_payload: serde_json::json!({"answer": 42}),
                occurred_at_unix_ms: 3_001,
            },
        )
        .await
        .expect_err("expired claim must fail");
    assert!(matches!(error, ClientStorageError::Conflict(_)));
}

#[tokio::test]
async fn claim_renewal_preserves_versions_and_rejects_expired_or_foreign_leases() {
    let storage = SqliteClientStorage::connect_memory()
        .await
        .expect("storage");
    storage
        .create_run(
            &command("create-renew", "create"),
            &run(1_000),
            "event-created",
        )
        .await
        .expect("create");
    let claim = storage
        .claim_next_run(
            &command("claim-renew", "claim"),
            "user-1",
            "worker-1",
            "run-token",
            2_000,
            3_000,
            "event-claimed",
        )
        .await
        .expect("claim")
        .expect("claimed run");
    assert!(storage
        .renew_run_claim(
            "user-1",
            &claim.run.run_id,
            &claim.claim_token,
            claim.run.version,
            2_500,
            5_000,
        )
        .await
        .expect("renew run"));
    assert!(!storage
        .renew_run_claim(
            "user-2",
            &claim.run.run_id,
            &claim.claim_token,
            claim.run.version,
            2_600,
            6_000,
        )
        .await
        .expect("foreign renewal"));
    let renewed = storage
        .get_run(&claim.run.run_id)
        .await
        .expect("get run")
        .expect("run");
    assert_eq!(renewed.version, claim.run.version);
    assert_eq!(renewed.claim_until_unix_ms, Some(5_000));
    assert!(!storage
        .renew_run_claim(
            "user-1",
            &claim.run.run_id,
            &claim.claim_token,
            claim.run.version,
            5_001,
            8_000,
        )
        .await
        .expect("expired renewal"));

    sqlx::query(
        "UPDATE local_agent_runs SET status = 'waiting_tool_result', \
         claim_token = NULL, claim_until_unix_ms = NULL WHERE run_id = 'run-1'",
    )
    .execute(&storage.pool)
    .await
    .expect("prepare tool run");
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(\
         invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
         side_effecting, requires_approval, approval_status, status, result_json, error_text, \
         version, claim_token, claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) \
         VALUES('invocation-renew', 'run-1', 'batch-1', 'call-1', 'read_file', '{}', \
         0, 0, 'not_required', 'running', NULL, NULL, 2, 'tool-token', 3_000, 1_000, 2_000)",
    )
    .execute(&storage.pool)
    .await
    .expect("insert running tool");
    assert!(storage
        .renew_tool_claim("user-1", "invocation-renew", "tool-token", 2, 2_500, 5_000,)
        .await
        .expect("renew tool"));
    assert!(!storage
        .renew_tool_claim("user-2", "invocation-renew", "tool-token", 2, 2_600, 6_000,)
        .await
        .expect("foreign tool renewal"));
    let renewed_tool = storage
        .get_tool_invocation("invocation-renew")
        .await
        .expect("get tool")
        .expect("tool");
    assert_eq!(renewed_tool.version, 2);
    assert_eq!(renewed_tool.claim_until_unix_ms, Some(5_000));
    assert!(!storage
        .renew_tool_claim("user-1", "invocation-renew", "tool-token", 2, 5_001, 8_000,)
        .await
        .expect("expired tool renewal"));

    let receipt_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_command_receipts")
            .fetch_one(&storage.pool)
            .await
            .expect("receipt count");
    assert_eq!(receipt_count, 2);
}

#[tokio::test]
async fn version_two_database_migrates_through_conversation_schema() {
    let database_path = std::env::temp_dir().join(format!(
        "chatos-local-agent-migration-{}.sqlite",
        Uuid::new_v4()
    ));
    let options = SqliteConnectOptions::new()
        .filename(&database_path)
        .create_if_missing(true)
        .foreign_keys(true);
    let mut connection = SqliteConnection::connect_with(&options)
        .await
        .expect("legacy connection");
    sqlx::query(
        "CREATE TABLE client_schema_migrations (\
         version INTEGER PRIMARY KEY NOT NULL, applied_at_unix_ms INTEGER NOT NULL)",
    )
    .execute(&mut connection)
    .await
    .expect("migration table");
    for statement in crate::schema::SCHEMA_V1 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .expect("schema v1");
    }
    for statement in crate::schema::SCHEMA_V2 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .expect("schema v2");
    }
    sqlx::query(
        "INSERT INTO client_schema_migrations(version, applied_at_unix_ms) \
         VALUES(1, 1000), (2, 2000)",
    )
    .execute(&mut connection)
    .await
    .expect("legacy versions");
    connection.close().await.expect("close legacy database");

    let storage = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("migrate storage");
    let expected = run(3_000);
    let created = storage
        .create_run(
            &command("create-migrated", "create-migrated"),
            &expected,
            "event-created-migrated",
        )
        .await
        .expect("create after migration");
    assert_eq!(created.checkpoint, serde_json::Value::Null);
    assert!(created.continuation_input.is_none());
    assert_eq!(created.model_attempt, 1);
    let schema_version: i64 =
        sqlx::query_scalar("SELECT MAX(version) FROM client_schema_migrations")
            .fetch_one(&storage.pool)
            .await
            .expect("schema version");
    assert_eq!(schema_version, crate::migration::SCHEMA_VERSION);
    let memory_tenant_indexes: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' \
         AND name = 'local_memory_outbox_tenant_runnable'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("Memory tenant runnable index");
    assert_eq!(memory_tenant_indexes, 1);
    let owner_recovery_indexes: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name IN (\
         'local_agent_runs_owner_runnable', 'local_agent_tool_invocations_expired')",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("owner recovery indexes");
    assert_eq!(owner_recovery_indexes, 2);
    let task_tables: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN (\
         'local_task_graphs', 'local_tasks', 'local_task_dependencies')",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("task tables");
    assert_eq!(task_tables, 3);
    let plugin_tables: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' \
         AND name = 'local_plugin_installations'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("plugin table");
    assert_eq!(plugin_tables, 1);
    let conversation_tables: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN (\
         'local_conversations', 'local_conversation_turns', 'local_conversation_messages')",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("conversation tables");
    assert_eq!(conversation_tables, 3);
    let attachment_tables: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' \
         AND name = 'local_conversation_message_attachments'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("conversation attachment table");
    assert_eq!(attachment_tables, 1);
    let writeback_tables: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' \
         AND name = 'local_task_graph_writebacks'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("Task Graph writeback table");
    assert_eq!(writeback_tables, 1);
    let guidance_tables: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' \
         AND name = 'local_conversation_guidance'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("Conversation guidance table");
    assert_eq!(guidance_tables, 1);
    let capability_tables: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' \
         AND name = 'local_capability_policy_snapshots'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("capability snapshot table");
    assert_eq!(capability_tables, 1);
    let model_config_tables: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' \
         AND name = 'local_model_config_snapshots'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("model config snapshot table");
    assert_eq!(model_config_tables, 1);
    storage.pool.close().await;
    drop(storage);
    for path in [
        database_path.clone(),
        database_path.with_extension("sqlite-wal"),
        database_path.with_extension("sqlite-shm"),
    ] {
        if let Err(error) = std::fs::remove_file(&path) {
            assert_eq!(error.kind(), std::io::ErrorKind::NotFound);
        }
    }
}
