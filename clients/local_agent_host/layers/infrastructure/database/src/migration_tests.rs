// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{schema, SqliteClientStorage};
use sqlx::{sqlite::SqliteConnectOptions, Connection, Row, SqliteConnection};
use std::str::FromStr;
use uuid::Uuid;

#[tokio::test]
async fn version_sixty_preserves_existing_graph_bindings_and_allows_additional_revisions() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    for statement in [
        "DELETE FROM client_schema_migrations WHERE version = 60",
        "DROP INDEX local_requirement_plans_confirmed_scope",
        "DROP TABLE local_plan_execution_bindings",
        "CREATE TABLE local_plan_execution_bindings (\
           graph_id TEXT PRIMARY KEY NOT NULL, owner_user_id TEXT NOT NULL,\
           source_run_id TEXT NOT NULL, plan_id TEXT NOT NULL, revision INTEGER NOT NULL,\
           confirmed_at_unix_ms INTEGER NOT NULL, markdown_sha256 TEXT NOT NULL,\
           created_at_unix_ms INTEGER NOT NULL)",
        "INSERT INTO local_plan_execution_bindings VALUES('graph','owner','run','plan',1,100,'old-hash',200)",
    ] {
        sqlx::query(statement).execute(&mut *connection).await.unwrap();
    }
    drop(connection);

    storage.migrate().await.unwrap();

    sqlx::query("INSERT INTO local_plan_execution_bindings VALUES('graph','owner','run','plan',2,300,'new-hash',400)")
        .execute(&storage.pool).await.unwrap();
    let bindings: Vec<(String, String, i64, i64, String, i64)> = sqlx::query_as(
        "SELECT owner_user_id, source_run_id, revision, confirmed_at_unix_ms, markdown_sha256, created_at_unix_ms \
         FROM local_plan_execution_bindings WHERE graph_id = 'graph' ORDER BY revision",
    ).fetch_all(&storage.pool).await.unwrap();
    assert_eq!(bindings, vec![
        ("owner".into(), "run".into(), 1, 100, "old-hash".into(), 200),
        ("owner".into(), "run".into(), 2, 300, "new-hash".into(), 400),
    ]);
}

#[tokio::test]
async fn version_fifty_four_backfills_one_cas_workflow_head_per_scope() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    sqlx::query("PRAGMA foreign_keys = OFF")
        .execute(&mut *connection)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
         owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
         source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
         updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
         'user-1','survey-v54','project-1','conversation-1','run-1','task-1',\
         'Plan','[]','{}','resolved',1,100,100,100)",
    )
    .execute(&mut *connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_plans(\
         owner_user_id,plan_id,revision,project_resource_id,source_conversation_id,\
         source_survey_id,source_run_id,title,markdown,created_at_unix_ms,\
         confirmed_at_unix_ms,consumed_at_unix_ms,workflow_id,lifecycle_status,markdown_sha256)\
         VALUES('user-1','plan-v54',1,'project-1','conversation-1','survey-v54','run-1',\
         'Plan','verified markdown',200,300,NULL,'workflow-v54','confirmed',NULL)",
    )
    .execute(&mut *connection)
    .await
    .unwrap();
    rewind_v54(&mut connection).await;
    drop(connection);

    storage.migrate().await.unwrap();

    let row = sqlx::query(
        "SELECT workflow_id, plan_id, plan_revision, markdown_sha256, source_task_id,\
                state, version FROM local_requirement_workflow_heads",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(row.get::<String, _>("workflow_id"), "workflow-v54");
    assert_eq!(row.get::<String, _>("plan_id"), "plan-v54");
    assert_eq!(row.get::<i64, _>("plan_revision"), 1);
    assert_eq!(row.get::<String, _>("source_task_id"), "task-1");
    assert_eq!(row.get::<String, _>("state"), "confirmed_ready");
    assert_eq!(row.get::<i64, _>("version"), 1);
    assert_eq!(row.get::<String, _>("markdown_sha256").len(), 64);
    let removed_at: Option<i64> =
        sqlx::query_scalar("SELECT removed_at_unix_ms FROM local_requirement_surveys WHERE survey_id = 'survey-v54'")
            .fetch_one(&storage.pool)
            .await
            .unwrap();
    assert_eq!(removed_at, None);
}

#[tokio::test]
async fn version_fifty_three_collapses_plan_revisions_before_attaching_survey_evidence() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_requirement_surveys(\
           owner_user_id TEXT NOT NULL, survey_id TEXT NOT NULL, source_run_id TEXT NOT NULL,\
           PRIMARY KEY(owner_user_id, survey_id))",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_requirement_plans(\
           owner_user_id TEXT NOT NULL, plan_id TEXT NOT NULL, revision INTEGER NOT NULL,\
           source_survey_id TEXT NOT NULL, created_at_unix_ms INTEGER NOT NULL,\
           confirmed_at_unix_ms INTEGER, PRIMARY KEY(owner_user_id, plan_id, revision))",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_surveys VALUES\
           ('user-1', 'survey-a', 'planning-run'),\
           ('user-1', 'survey-b', 'planning-run')",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_plans VALUES\
           ('user-1', 'plan-a', 1, 'survey-a', 100, NULL),\
           ('user-1', 'plan-a', 2, 'survey-a', 200, 300),\
           ('user-1', 'plan-b', 1, 'survey-b', 400, NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V53 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    let evidence = sqlx::query(
        "SELECT survey_id, plan_id, workflow_id, created_at_unix_ms \
         FROM local_plan_evidence ORDER BY survey_id",
    )
    .fetch_all(&mut connection)
    .await
    .unwrap();
    assert_eq!(evidence.len(), 2);
    for row in &evidence {
        assert_eq!(row.get::<String, _>("plan_id"), "plan-a");
        assert_eq!(row.get::<String, _>("workflow_id"), "plan-a");
    }
    assert_eq!(evidence[0].get::<i64, _>("created_at_unix_ms"), 100);
    assert_eq!(evidence[1].get::<i64, _>("created_at_unix_ms"), 400);
    let plans = sqlx::query(
        "SELECT plan_id, revision, workflow_id, lifecycle_status \
         FROM local_requirement_plans ORDER BY plan_id, revision",
    )
    .fetch_all(&mut connection)
    .await
    .unwrap();
    assert_eq!(plans[0].get::<String, _>("lifecycle_status"), "draft");
    assert_eq!(plans[1].get::<String, _>("lifecycle_status"), "confirmed");
    assert_eq!(plans[2].get::<String, _>("workflow_id"), "plan-a");
    assert_eq!(plans[2].get::<String, _>("lifecycle_status"), "superseded");
}

#[tokio::test]
async fn version_fifty_two_recovers_orphaned_task_route_calls() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_agent_tool_invocations(\
           tool_name TEXT NOT NULL, execution_route TEXT NOT NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations VALUES\
           ('decide_task_route', 'platform'), ('read_file', 'platform')",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V52 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    let routes = sqlx::query(
        "SELECT tool_name, execution_route FROM local_agent_tool_invocations ORDER BY tool_name",
    )
    .fetch_all(&mut connection)
    .await
    .unwrap()
    .into_iter()
    .map(|row| {
        (
            row.get::<String, _>("tool_name"),
            row.get::<String, _>("execution_route"),
        )
    })
    .collect::<Vec<_>>();
    assert_eq!(
        routes,
        vec![
            ("decide_task_route".to_string(), "shared".to_string()),
            ("read_file".to_string(), "platform".to_string()),
        ]
    );
}

#[tokio::test]
async fn version_fifty_one_marks_plans_already_frozen_into_tasks_as_consumed() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_requirement_plans(\
           owner_user_id TEXT NOT NULL, plan_id TEXT NOT NULL, revision INTEGER NOT NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_tasks(input_json TEXT NOT NULL, created_at_unix_ms INTEGER NOT NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_plans VALUES\
           ('user-1', 'consumed-plan', 1), ('user-1', 'unused-plan', 1)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_tasks VALUES(\
           '{\"requirement_plan\":{\"snapshot\":{\"plan_id\":\"consumed-plan\",\"revision\":1}}}',\
           1234)",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V51 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    let rows = sqlx::query(
        "SELECT plan_id, consumed_at_unix_ms FROM local_requirement_plans ORDER BY plan_id",
    )
    .fetch_all(&mut connection)
    .await
    .unwrap();
    assert_eq!(rows[0].get::<String, _>("plan_id"), "consumed-plan");
    assert_eq!(
        rows[0].get::<Option<i64>, _>("consumed_at_unix_ms"),
        Some(1234)
    );
    assert_eq!(rows[1].get::<String, _>("plan_id"), "unused-plan");
    assert_eq!(rows[1].get::<Option<i64>, _>("consumed_at_unix_ms"), None);
}

#[tokio::test]
async fn version_fifty_allows_team_conversations_to_share_contact_identity() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_conversations(\
           conversation_id TEXT PRIMARY KEY NOT NULL, owner_user_id TEXT NOT NULL,\
           resource_kind TEXT, resource_id TEXT)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "CREATE UNIQUE INDEX local_conversations_owner_resource ON local_conversations(\
           owner_user_id, resource_kind, resource_id)\
         WHERE resource_kind IS NOT NULL AND resource_id IS NOT NULL",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_conversations VALUES(\
           'agent-direct-v2-room-1', 'user-1', 'contact', 'agent-1')",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V50 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    sqlx::query(
        "INSERT INTO local_conversations VALUES(\
           'agent-team-v2-team-1-agent-1', 'user-1', 'contact', 'agent-1')",
    )
    .execute(&mut connection)
    .await
    .expect("contact identity can be shared across conversations");
    sqlx::query(
        "INSERT INTO local_conversations VALUES(\
           'project-conversation-1', 'user-1', 'project', 'project-1')",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    assert!(sqlx::query(
        "INSERT INTO local_conversations VALUES(\
               'project-conversation-2', 'user-1', 'project', 'project-1')",
    )
    .execute(&mut connection)
    .await
    .is_err());
}

#[tokio::test]
async fn version_forty_eight_discards_runtime_settings_before_referenced_snapshots() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_model_config_snapshots(\
           owner_user_id TEXT NOT NULL, model_config_ref TEXT NOT NULL,\
           model_config_revision TEXT NOT NULL, responses_compaction_threshold INTEGER,\
           PRIMARY KEY(owner_user_id, model_config_ref, model_config_revision))",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_conversation_runtime_settings(\
           owner_user_id TEXT NOT NULL, conversation_id TEXT NOT NULL,\
           selected_model_config_ref TEXT NOT NULL, selected_model_config_revision TEXT NOT NULL,\
           PRIMARY KEY(owner_user_id, conversation_id),\
           FOREIGN KEY(owner_user_id, selected_model_config_ref, selected_model_config_revision)\
             REFERENCES local_model_config_snapshots(\
               owner_user_id, model_config_ref, model_config_revision))",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_model_config_snapshots VALUES('user-1', 'model-1', 'revision-1', NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_conversation_runtime_settings VALUES(\
           'user-1', 'conversation-1', 'model-1', 'revision-1')",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V48 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    for table in [
        "local_conversation_runtime_settings",
        "local_model_config_snapshots",
    ] {
        let count: i64 =
            sqlx::query_scalar(sqlx::AssertSqlSafe(format!("SELECT COUNT(*) FROM {table}")))
                .fetch_one(&mut connection)
                .await
                .unwrap();
        assert_eq!(count, 0);
    }
}

#[tokio::test]
async fn version_nineteen_discards_ownerless_control_plane_snapshots() {
    let database_path = std::env::temp_dir().join(format!(
        "chatos-local-control-plane-migration-{}.sqlite",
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
    let legacy_schemas: &[(i64, &[&str])] = &[
        (1, schema::SCHEMA_V1),
        (2, schema::SCHEMA_V2),
        (3, schema::SCHEMA_V3),
        (4, schema::SCHEMA_V4),
        (5, schema::SCHEMA_V5),
        (6, schema::SCHEMA_V6),
        (7, schema::SCHEMA_V7),
        (8, schema::SCHEMA_V8),
        (9, schema::SCHEMA_V9),
        (10, schema::SCHEMA_V10),
        (11, schema::SCHEMA_V11),
        (12, schema::SCHEMA_V12),
        (13, schema::SCHEMA_V13),
        (14, schema::SCHEMA_V14),
        (15, schema::SCHEMA_V15),
        (16, schema::SCHEMA_V16),
        (17, schema::SCHEMA_V17),
        (18, schema::SCHEMA_V18),
    ];
    for (version, statements) in legacy_schemas {
        for statement in *statements {
            sqlx::query(sqlx::AssertSqlSafe(*statement))
                .execute(&mut connection)
                .await
                .expect("legacy schema statement");
        }
        sqlx::query(
            "INSERT INTO client_schema_migrations(version, applied_at_unix_ms) VALUES(?, ?)",
        )
        .bind(version)
        .bind(version * 1_000)
        .execute(&mut connection)
        .await
        .expect("legacy migration record");
    }
    sqlx::query(
        "INSERT INTO local_capability_policy_snapshots(\
         profile_key, capability_policy_revision, instructions, prefixed_input_items_json, \
         tools_json, created_at_unix_ms) VALUES('main_chat', 'policy-1', 'old', '[]', '[]', 1)",
    )
    .execute(&mut connection)
    .await
    .expect("legacy capability");
    sqlx::query(
        "INSERT INTO local_model_config_snapshots(\
         model_config_ref, model_config_revision, credential_ref, base_url, model, provider, \
         supports_responses, supports_images, include_prompt_cache_retention, \
         created_at_unix_ms) VALUES(\
         'default', 'revision-1', 'env:MODEL_KEY', 'https://example.test', 'old-model', \
         'openai', 1, 1, 0, 1)",
    )
    .execute(&mut connection)
    .await
    .expect("legacy model");
    sqlx::query(
        "INSERT INTO local_agent_command_receipts(\
         command_id, request_fingerprint, response_json, created_at_unix_ms) VALUES\
         ('internal-control-plane-model:default:revision-1', 'old', '{}', 1),\
         ('unrelated-command', 'other', '{}', 1)",
    )
    .execute(&mut connection)
    .await
    .expect("legacy receipts");
    connection.close().await.expect("close legacy database");

    let storage = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("migrate storage");
    let backups = migration_backups(&database_path);
    assert_eq!(backups.len(), 1);
    assert_recovery_snapshot(&backups[0], 18).await;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;

        assert_eq!(
            std::fs::metadata(&database_path)
                .expect("database metadata")
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }
    for table in [
        "local_capability_policy_snapshots",
        "local_model_config_snapshots",
    ] {
        let count: i64 =
            sqlx::query_scalar(sqlx::AssertSqlSafe(format!("SELECT COUNT(*) FROM {table}")))
                .fetch_one(&storage.pool)
                .await
                .expect("snapshot count");
        assert_eq!(
            count, 0,
            "legacy {table} rows must not be assigned an owner"
        );
    }
    assert_eq!(
        primary_key_columns(&storage, "local_capability_policy_snapshots").await,
        vec!["owner_user_id", "profile_key", "capability_policy_revision"]
    );
    assert_eq!(
        primary_key_columns(&storage, "local_model_config_snapshots").await,
        vec!["owner_user_id", "model_config_ref", "model_config_revision"]
    );
    let receipt_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_agent_command_receipts WHERE command_id = 'unrelated-command'",
    )
    .fetch_one(&storage.pool)
    .await
    .expect("unrelated receipt");
    assert_eq!(
        receipt_count, 1,
        "future upgrades must preserve write identities"
    );
    let schema_version: i64 =
        sqlx::query_scalar("SELECT MAX(version) FROM client_schema_migrations")
            .fetch_one(&storage.pool)
            .await
            .expect("schema version");
    assert_eq!(schema_version, super::migration::SCHEMA_VERSION);

    storage.pool.close().await;
    drop(storage);
    for path in [
        database_path.clone(),
        database_path.with_extension("sqlite-wal"),
        database_path.with_extension("sqlite-shm"),
    ]
    .into_iter()
    .chain(backups)
    {
        if let Err(error) = std::fs::remove_file(path) {
            assert_eq!(error.kind(), std::io::ErrorKind::NotFound);
        }
    }
}

#[tokio::test]
async fn current_database_reopen_preserves_existing_backups_without_creating_more() {
    let database_path = std::env::temp_dir().join(format!(
        "chatos-local-current-schema-{}.sqlite",
        Uuid::new_v4()
    ));
    let storage = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("create current database");
    storage.pool.close().await;
    drop(storage);
    assert!(migration_backups(&database_path).is_empty());
    let stale_backup = database_path.with_file_name(format!(
        "{}.pre-migration-v31-to-v32-stale.backup.sqlite",
        database_path
            .file_name()
            .expect("database file name")
            .to_string_lossy()
    ));
    std::fs::write(&stale_backup, b"stale migration backup").expect("write stale backup");

    let reopened = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("reopen current database");
    assert_eq!(
        migration_backups(&database_path),
        vec![stale_backup.clone()]
    );
    assert_eq!(
        std::fs::read(&stale_backup).expect("read retained backup"),
        b"stale migration backup"
    );
    reopened.pool.close().await;
    drop(reopened);
    for path in [
        database_path.clone(),
        database_path.with_extension("sqlite-wal"),
        database_path.with_extension("sqlite-shm"),
        stale_backup,
    ] {
        if let Err(error) = std::fs::remove_file(path) {
            assert_eq!(error.kind(), std::io::ErrorKind::NotFound);
        }
    }
}

#[tokio::test]
async fn upgrade_through_version_thirty_three_preserves_receipts_and_bounds_response_rows() {
    let database_path = std::env::temp_dir().join(format!(
        "chatos-transient-history-migration-{}.sqlite",
        Uuid::new_v4()
    ));
    let storage = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("create current database");
    storage.pool.close().await;
    drop(storage);

    let options = SqliteConnectOptions::new()
        .filename(&database_path)
        .foreign_keys(true);
    let mut connection = SqliteConnection::connect_with(&options)
        .await
        .expect("open version 32 database");
    rewind_receipt_v35(&mut connection).await;
    for statement in [
        "DROP TRIGGER local_agent_step_memory_discard",
        "DROP TABLE local_agent_step_memory",
        "DROP TRIGGER local_agent_command_receipts_prune",
        "DROP INDEX local_agent_command_receipts_retention",
        "DROP TRIGGER local_memory_outbox_prune",
        "DROP INDEX local_memory_outbox_synced_retention",
        "DELETE FROM client_schema_migrations WHERE version >= 33",
    ] {
        sqlx::query(statement)
            .execute(&mut connection)
            .await
            .expect("rewind version 33 schema");
    }
    sqlx::query(
        "INSERT INTO local_agent_command_receipts(\
         command_id, request_fingerprint, response_json, created_at_unix_ms\
         ) VALUES('legacy-receipt', 'legacy', '{\"large\":true}', 1)",
    )
    .execute(&mut connection)
    .await
    .expect("insert legacy receipt");
    for (record_id, status) in [("synced-record", "synced"), ("pending-record", "pending")] {
        sqlx::query(
            "INSERT INTO local_memory_outbox(\
             record_id, tenant_id, source_id, thread_id, payload_json, status,\
             created_at_unix_ms, updated_at_unix_ms\
             ) VALUES(?, 'tenant', 'source', 'thread', '{}', ?, 1, 1)",
        )
        .bind(record_id)
        .bind(status)
        .execute(&mut connection)
        .await
        .expect("insert legacy outbox row");
    }
    connection.close().await.expect("close version 32 database");

    let migrated = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("migrate transient history");
    let receipt_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_command_receipts")
            .fetch_one(&migrated.pool)
            .await
            .expect("count migrated receipts");
    assert_eq!(
        receipt_count, 1,
        "legacy responses and identities survive upgrade"
    );
    let outbox_statuses: Vec<String> =
        sqlx::query_scalar("SELECT status FROM local_memory_outbox ORDER BY status")
            .fetch_all(&migrated.pool)
            .await
            .expect("read migrated outbox");
    assert_eq!(outbox_statuses, vec!["pending"]);
    let backups = migration_backups(&database_path);
    assert_eq!(backups.len(), 1);
    assert_recovery_snapshot(&backups[0], 32).await;

    sqlx::query(
        "INSERT INTO local_agent_command_receipts(\
         command_id, request_fingerprint, response_json, created_at_unix_ms\
         ) VALUES('expired', 'old', '{}', 1)",
    )
    .execute(&migrated.pool)
    .await
    .expect("insert expired receipt");
    sqlx::query(
        "INSERT INTO local_agent_command_receipts(\
         command_id, request_fingerprint, response_json, created_at_unix_ms\
         ) VALUES('current', 'new', '{}', 86400002)",
    )
    .execute(&migrated.pool)
    .await
    .expect("insert current receipt");
    let expired_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_agent_command_receipts WHERE command_id = 'expired'",
    )
    .fetch_one(&migrated.pool)
    .await
    .expect("count expired receipts");
    assert_eq!(expired_count, 0);

    sqlx::query(
        "WITH RECURSIVE sequence(value) AS (\
           SELECT 1 UNION ALL SELECT value + 1 FROM sequence WHERE value < 5001\
         ) INSERT INTO local_agent_command_receipts(\
           command_id, request_fingerprint, response_json, created_at_unix_ms\
         ) SELECT printf('bulk-%05d', value), 'bulk', '{}', 86400002 + value FROM sequence",
    )
    .execute(&migrated.pool)
    .await
    .expect("insert bounded receipts");
    let bounded_receipt_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_agent_command_receipts")
            .fetch_one(&migrated.pool)
            .await
            .expect("count bounded receipts");
    assert_eq!(bounded_receipt_count, 5_000);

    sqlx::query(
        "WITH RECURSIVE sequence(value) AS (\
           SELECT 1 UNION ALL SELECT value + 1 FROM sequence WHERE value < 1001\
         ) INSERT INTO local_memory_outbox(\
           record_id, tenant_id, source_id, thread_id, payload_json, status,\
           created_at_unix_ms, updated_at_unix_ms\
         ) SELECT printf('bulk-%05d', value), 'tenant', 'bulk-source', 'thread', '{}',\
                  'pending', value, value FROM sequence",
    )
    .execute(&migrated.pool)
    .await
    .expect("insert outbox rows");
    sqlx::query("UPDATE local_memory_outbox SET status = 'synced' WHERE source_id = 'bulk-source'")
        .execute(&migrated.pool)
        .await
        .expect("sync outbox rows");
    let synced_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_memory_outbox WHERE status = 'synced'")
            .fetch_one(&migrated.pool)
            .await
            .expect("count bounded outbox rows");
    assert_eq!(synced_count, 1_000);

    migrated.pool.close().await;
    drop(migrated);
    remove_database_files(&database_path);
    for backup in backups {
        std::fs::remove_file(backup).expect("remove test recovery snapshot");
    }
}

#[tokio::test]
async fn failed_migration_preserves_recovery_backup() {
    let database_path = std::env::temp_dir().join(format!(
        "chatos-failed-migration-backup-{}.sqlite",
        Uuid::new_v4()
    ));
    let storage = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("create current database");
    storage.pool.close().await;
    drop(storage);

    let options = SqliteConnectOptions::new()
        .filename(&database_path)
        .foreign_keys(true);
    let mut connection = SqliteConnection::connect_with(&options)
        .await
        .expect("open database to damage migration source");
    rewind_receipt_v35(&mut connection).await;
    sqlx::query("DELETE FROM client_schema_migrations WHERE version >= 33")
        .execute(&mut connection)
        .await
        .expect("rewind schema version");
    sqlx::query("DROP TABLE local_memory_outbox")
        .execute(&mut connection)
        .await
        .expect("remove required migration table");
    connection.close().await.expect("close damaged database");

    assert!(SqliteClientStorage::connect_file(&database_path)
        .await
        .is_err());
    let backups = migration_backups(&database_path);
    assert_eq!(backups.len(), 1);
    let first_backup = backups[0].clone();
    let first_bytes = std::fs::read(&first_backup).expect("read first recovery snapshot");
    assert_recovery_snapshot(&first_backup, 32).await;
    assert!(SqliteClientStorage::connect_file(&database_path)
        .await
        .is_err());
    let backups = migration_backups(&database_path);
    assert_eq!(backups, vec![first_backup.clone()]);
    assert_eq!(
        std::fs::read(&first_backup).expect("first recovery snapshot survives retry"),
        first_bytes
    );

    for backup in backups {
        std::fs::remove_file(backup).expect("remove test migration backup");
    }
    remove_database_files(&database_path);
}

#[tokio::test]
async fn version_twenty_nine_backfills_failed_conversation_messages() {
    let database_path = std::env::temp_dir().join(format!(
        "chatos-failed-conversation-migration-{}.sqlite",
        Uuid::new_v4()
    ));
    let storage = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("create current database");
    storage.pool.close().await;
    drop(storage);

    let options = SqliteConnectOptions::new()
        .filename(&database_path)
        .foreign_keys(true);
    let mut connection = SqliteConnection::connect_with(&options)
        .await
        .expect("open version 28 database");
    rewind_receipt_v35(&mut connection).await;
    sqlx::query("DROP TRIGGER local_agent_command_receipts_prune")
        .execute(&mut connection)
        .await
        .expect("remove version 33 receipt trigger");
    sqlx::query("DROP TRIGGER local_agent_step_memory_discard")
        .execute(&mut connection)
        .await
        .expect("remove version 34 trigger");
    sqlx::query("DROP TABLE local_agent_step_memory")
        .execute(&mut connection)
        .await
        .expect("remove version 34 table");
    sqlx::query("DROP INDEX local_agent_command_receipts_retention")
        .execute(&mut connection)
        .await
        .expect("remove version 33 receipt index");
    sqlx::query("DROP TRIGGER local_memory_outbox_prune")
        .execute(&mut connection)
        .await
        .expect("remove version 33 outbox trigger");
    sqlx::query("DROP INDEX local_memory_outbox_synced_retention")
        .execute(&mut connection)
        .await
        .expect("remove version 33 outbox index");
    sqlx::query("DROP TABLE local_requirement_plans")
        .execute(&mut connection)
        .await
        .expect("remove version 32 table");
    sqlx::query("DROP TABLE local_task_followup_reviews")
        .execute(&mut connection)
        .await
        .expect("remove version 30 table");
    sqlx::query("DROP INDEX local_agent_tool_invocations_route_claimable")
        .execute(&mut connection)
        .await
        .expect("remove version 31 route index");
    sqlx::query("ALTER TABLE local_agent_tool_invocations DROP COLUMN execution_route")
        .execute(&mut connection)
        .await
        .expect("remove version 31 route column");
    sqlx::query("DELETE FROM client_schema_migrations WHERE version >= 29")
        .execute(&mut connection)
        .await
        .expect("rewind schema version");
    sqlx::query(
        "INSERT INTO local_conversations(\
         conversation_id, owner_user_id, title, version, created_at_unix_ms, updated_at_unix_ms\
         ) VALUES('conversation-failed', 'user-1', 'Failed conversation', 1, 1000, 1000)",
    )
    .execute(&mut connection)
    .await
    .expect("insert conversation");
    sqlx::query(
        "INSERT INTO local_agent_runs(\
         run_id, owner_user_id, owner_entity_type, owner_entity_id, profile_key,\
         model_config_ref, model_config_revision, capability_policy_revision, input_json, status,\
         iteration, model_attempt, max_iterations, version, terminal_outcome_json, checkpoint_json,\
         created_at_unix_ms, updated_at_unix_ms\
         ) VALUES(\
         'run-failed', 'user-1', 'conversation_turn', 'turn-failed', 'main_chat',\
         'model-1', 'revision-1', 'policy-1', '{}', 'failed',\
         1, 5, 8, 2, '{\"error\":\"provider rejected request\"}', 'null', 2000, 3000\
         )",
    )
    .execute(&mut connection)
    .await
    .expect("insert failed Run");
    sqlx::query(
        "INSERT INTO local_conversation_turns(\
         turn_id, conversation_id, user_message_id, run_id, status,\
         created_at_unix_ms, updated_at_unix_ms\
         ) VALUES(\
         'turn-failed', 'conversation-failed', 'message-user', 'run-failed', 'failed', 2000, 3000\
         )",
    )
    .execute(&mut connection)
    .await
    .expect("insert failed Turn");
    sqlx::query(
        "INSERT INTO local_conversation_messages(\
         message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json,\
         created_at_unix_ms\
         ) VALUES(\
         'message-user', 'conversation-failed', 'turn-failed', 1, 'user',\
         '{\"message\":\"hello\"}', '{}', 2000\
         )",
    )
    .execute(&mut connection)
    .await
    .expect("insert user message");
    connection.close().await.expect("close version 28 database");

    let migrated = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("migrate failed conversation");
    let rows = sqlx::query(
        "SELECT message_id, ordinal, role, content_json, metadata_json \
         FROM local_conversation_messages \
         WHERE conversation_id = 'conversation-failed' ORDER BY ordinal",
    )
    .fetch_all(&migrated.pool)
    .await
    .expect("read migrated messages");
    assert_eq!(rows.len(), 2);
    assert_eq!(
        rows[1].get::<String, _>("message_id"),
        "assistant:run-failed"
    );
    assert_eq!(rows[1].get::<i64, _>("ordinal"), 2);
    assert_eq!(rows[1].get::<String, _>("role"), "assistant");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&rows[1].get::<String, _>("content_json"))
            .expect("assistant content"),
        serde_json::json!({"error": "provider rejected request"})
    );
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&rows[1].get::<String, _>("metadata_json"))
            .expect("assistant metadata"),
        serde_json::json!({"run_id": "run-failed", "terminal_status": "failed"})
    );
    let conversation: (i64, i64) = sqlx::query_as(
        "SELECT version, updated_at_unix_ms FROM local_conversations \
         WHERE conversation_id = 'conversation-failed'",
    )
    .fetch_one(&migrated.pool)
    .await
    .expect("read migrated conversation");
    assert_eq!(conversation, (2, 3000));
    let schema_version: i64 =
        sqlx::query_scalar("SELECT MAX(version) FROM client_schema_migrations")
            .fetch_one(&migrated.pool)
            .await
            .expect("schema version");
    assert_eq!(schema_version, super::migration::SCHEMA_VERSION);

    migrated.pool.close().await;
    drop(migrated);
    for path in std::iter::once(database_path.clone())
        .chain(std::iter::once(database_path.with_extension("sqlite-wal")))
        .chain(std::iter::once(database_path.with_extension("sqlite-shm")))
        .chain(migration_backups(&database_path))
    {
        if let Err(error) = std::fs::remove_file(path) {
            assert_eq!(error.kind(), std::io::ErrorKind::NotFound);
        }
    }
}

async fn primary_key_columns(storage: &SqliteClientStorage, table: &str) -> Vec<String> {
    let mut columns = sqlx::query(sqlx::AssertSqlSafe(format!("PRAGMA table_info({table})")))
        .fetch_all(&storage.pool)
        .await
        .expect("table info")
        .into_iter()
        .filter_map(|row| {
            let position: i64 = row.get("pk");
            (position > 0).then(|| (position, row.get::<String, _>("name")))
        })
        .collect::<Vec<_>>();
    columns.sort_by_key(|(position, _)| *position);
    columns.into_iter().map(|(_, name)| name).collect()
}

pub(super) async fn rewind_receipt_v35(connection: &mut SqliteConnection) {
    rewind_receipt_v36(connection).await;
    for statement in [
        "DROP TRIGGER local_agent_command_receipts_dedupe",
        "DROP TABLE local_agent_command_tombstones",
        "DELETE FROM client_schema_migrations WHERE version = 35",
    ] {
        sqlx::query(statement)
            .execute(&mut *connection)
            .await
            .expect("rewind v35 receipt schema for legacy fixture");
    }
}

#[tokio::test]
async fn version_forty_two_accepts_legacy_hook_events_without_recovery_payloads() {
    let database_path = std::env::temp_dir().join(format!(
        "chatos-hook-async-migration-{}.sqlite",
        Uuid::new_v4()
    ));
    let storage = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("current storage");
    sqlx::query(
        "INSERT INTO local_hook_events(\
         event_id, owner_user_id, event_type, subject_id, sequence, payload_sha256, \
         payload_json, matcher_value, active_bundle_ids_json, status, additional_context, \
         created_at_unix_ms, updated_at_unix_ms) VALUES(\
         'legacy-hook-event', 'user-1', 'SessionStart', 'conversation-1', 1, ?, \
         '', '', '[]', 'completed', NULL, 1, 1)",
    )
    .bind("a".repeat(64))
    .execute(&storage.pool)
    .await
    .expect("legacy Hook event");
    sqlx::query(
        "INSERT INTO local_plugin_hook_bundles(\
         owner_user_id, bundle_id, spec_json, created_at_unix_ms) VALUES(\
         'user-1', 'legacy-hook-bundle', '{\"plugin_id\":\"plugin-legacy\"}', 1)",
    )
    .execute(&storage.pool)
    .await
    .expect("legacy Hook bundle");
    sqlx::query(
        "INSERT INTO local_hook_invocations(\
         invocation_id, event_id, bundle_id, hook_id, attempt, status, exit_code, timed_out, \
         stdout_sha256, stdout_bytes, stderr_summary, additional_context, created_at_unix_ms, \
         updated_at_unix_ms) VALUES(\
         'legacy-hook-invocation', 'legacy-hook-event', 'legacy-hook-bundle', 'hook-1', 1, \
         'succeeded', 0, 0, NULL, 0, NULL, NULL, 1, 1)",
    )
    .execute(&storage.pool)
    .await
    .expect("legacy Hook invocation");
    let mut connection = storage.pool.acquire().await.expect("connection");
    rewind_v53(&mut connection).await;
    for statement in [
        "DELETE FROM client_schema_migrations WHERE version = 52",
        "ALTER TABLE local_requirement_plans DROP COLUMN consumed_at_unix_ms",
        "DELETE FROM client_schema_migrations WHERE version = 51",
        "DELETE FROM client_schema_migrations WHERE version = 50",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN tokenizer_id",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN protocol_overhead_estimator_id",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN output_reserve_tokens",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN context_window_tokens",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN model_capability_revision",
        "DELETE FROM client_schema_migrations WHERE version = 49",
        "DELETE FROM client_schema_migrations WHERE version = 48",
        "DROP TRIGGER local_memory_outbox_activity_update",
        "DROP TRIGGER local_memory_outbox_activity_insert",
        "DROP TABLE local_memory_outbox_activity",
        "DELETE FROM client_schema_migrations WHERE version = 47",
        "DROP TABLE local_memory_projection_config",
        "DELETE FROM client_schema_migrations WHERE version = 46",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN responses_compaction_threshold",
        "DELETE FROM client_schema_migrations WHERE version = 45",
        "ALTER TABLE local_task_followup_reviews DROP COLUMN decision_action",
        "DELETE FROM client_schema_migrations WHERE version = 44",
        "DROP INDEX local_hook_invocations_plugin_history",
        "ALTER TABLE local_hook_invocations DROP COLUMN plugin_id",
        "ALTER TABLE local_hook_invocations DROP COLUMN owner_user_id",
        "DELETE FROM client_schema_migrations WHERE version = 43",
        "DROP INDEX local_hook_events_async_session",
        "DROP INDEX local_hook_invocations_async_delivery",
        "ALTER TABLE local_hook_invocations DROP COLUMN async_delivery_key",
        "ALTER TABLE local_hook_invocations DROP COLUMN is_async",
        "DELETE FROM client_schema_migrations WHERE version = 42",
    ] {
        sqlx::query(statement)
            .execute(&mut *connection)
            .await
            .expect("rewind v42 Hook schema");
    }
    drop(connection);
    storage.pool.close().await;

    let migrated = SqliteClientStorage::connect_file(&database_path)
        .await
        .expect("migrate legacy Hook event through v42");
    let version: i64 = sqlx::query_scalar("SELECT MAX(version) FROM client_schema_migrations")
        .fetch_one(&migrated.pool)
        .await
        .expect("schema version");
    assert_eq!(version, super::migration::SCHEMA_VERSION);
    let legacy_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM local_hook_events WHERE event_id = ?")
            .bind("legacy-hook-event")
            .fetch_one(&migrated.pool)
            .await
            .expect("legacy Hook event preserved");
    assert_eq!(legacy_count, 1);
    let scope: (String, String) = sqlx::query_as(
        "SELECT owner_user_id, plugin_id FROM local_hook_invocations \
         WHERE invocation_id = 'legacy-hook-invocation'",
    )
    .fetch_one(&migrated.pool)
    .await
    .expect("backfilled Hook invocation scope");
    assert_eq!(scope, ("user-1".to_string(), "plugin-legacy".to_string()));
    migrated.pool.close().await;
    for backup in migration_backups(&database_path) {
        std::fs::remove_file(backup).expect("remove migration backup");
    }
    remove_database_files(&database_path);
}

pub(super) async fn rewind_receipt_v36(connection: &mut SqliteConnection) {
    rewind_receipt_v37(connection).await;
    for statement in [
        "DROP TRIGGER local_agent_command_receipts_prune",
        "DROP TRIGGER local_agent_command_receipts_resize",
        "DROP TRIGGER local_agent_receipt_cache_rebudget",
        "DROP TABLE local_agent_receipt_sizes",
        "DROP TABLE local_agent_receipt_cache_usage",
        "DELETE FROM client_schema_migrations WHERE version = 36",
        "CREATE TRIGGER local_agent_command_receipts_prune AFTER INSERT ON local_agent_command_receipts BEGIN \
           DELETE FROM local_agent_command_receipts WHERE created_at_unix_ms < (\
             SELECT MAX(created_at_unix_ms) - 86400000 FROM local_agent_command_receipts); \
           DELETE FROM local_agent_command_receipts WHERE command_id IN (\
             SELECT command_id FROM local_agent_command_receipts \
             ORDER BY created_at_unix_ms DESC, command_id DESC LIMIT -1 OFFSET 5000); END",
    ] {
        sqlx::query(statement)
            .execute(&mut *connection)
            .await
            .expect("rewind v36 receipt cache for legacy fixture");
    }
}

pub(super) async fn rewind_receipt_v37(connection: &mut SqliteConnection) {
    rewind_v53(connection).await;
    for statement in [
        "DELETE FROM client_schema_migrations WHERE version = 52",
        "ALTER TABLE local_requirement_plans DROP COLUMN consumed_at_unix_ms",
        "DELETE FROM client_schema_migrations WHERE version = 51",
        "DELETE FROM client_schema_migrations WHERE version = 50",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN tokenizer_id",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN protocol_overhead_estimator_id",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN output_reserve_tokens",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN context_window_tokens",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN model_capability_revision",
        "DELETE FROM client_schema_migrations WHERE version = 49",
        "DELETE FROM client_schema_migrations WHERE version = 48",
        "DROP TRIGGER local_memory_outbox_activity_update",
        "DROP TRIGGER local_memory_outbox_activity_insert",
        "DROP TABLE local_memory_outbox_activity",
        "DELETE FROM client_schema_migrations WHERE version = 47",
        "DROP TABLE local_memory_projection_config",
        "DELETE FROM client_schema_migrations WHERE version = 46",
        "ALTER TABLE local_model_config_snapshots DROP COLUMN responses_compaction_threshold",
        "DELETE FROM client_schema_migrations WHERE version = 45",
        "ALTER TABLE local_task_followup_reviews DROP COLUMN decision_action",
        "DELETE FROM client_schema_migrations WHERE version = 44",
        "DELETE FROM client_schema_migrations WHERE version = 43",
        "DELETE FROM client_schema_migrations WHERE version = 42",
        "DELETE FROM client_schema_migrations WHERE version = 41",
        "DROP TABLE local_hook_output_blobs",
        "DELETE FROM client_schema_migrations WHERE version = 40",
        "DROP TABLE local_hook_invocations",
        "DROP TABLE local_hook_events",
        "DELETE FROM client_schema_migrations WHERE version = 39",
        "DROP TABLE local_plugin_hook_activations",
        "DROP TABLE local_plugin_hook_bundles",
        "DELETE FROM client_schema_migrations WHERE version = 38",
        "DROP TRIGGER local_agent_command_receipts_validate",
        "DROP TRIGGER local_agent_command_receipts_validate_update",
        "DROP TRIGGER local_agent_command_receipts_collect",
        "DROP TRIGGER local_agent_receipt_results_immutable",
        "DROP TRIGGER local_agent_command_receipts_prune",
        "DROP TRIGGER local_agent_command_receipts_resize",
        "DROP INDEX local_agent_command_receipts_result",
        "ALTER TABLE local_agent_command_receipts DROP COLUMN result_digest",
        "DROP TABLE local_agent_receipt_results",
        "DELETE FROM client_schema_migrations WHERE version = 37",
    ] {
        sqlx::query(statement)
            .execute(&mut *connection)
            .await
            .expect("rewind v37 receipt results for legacy fixture");
    }
    for statement in super::receipt_cache::SCHEMA_V36.iter().filter(|statement| {
        statement.starts_with("CREATE TRIGGER local_agent_command_receipts_prune")
            || statement.starts_with("CREATE TRIGGER local_agent_command_receipts_resize")
    }) {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut *connection)
            .await
            .unwrap();
    }
}

async fn rewind_v53(connection: &mut SqliteConnection) {
    rewind_v54(connection).await;
    for statement in [
        "DELETE FROM client_schema_migrations WHERE version = 53",
        "DROP TABLE local_plan_execution_bindings",
        "DROP INDEX local_plan_evidence_plan",
        "DROP TABLE local_plan_evidence",
        "DROP INDEX local_requirement_plans_workflow",
        "ALTER TABLE local_requirement_plans DROP COLUMN markdown_sha256",
        "ALTER TABLE local_requirement_plans DROP COLUMN lifecycle_status",
        "ALTER TABLE local_requirement_plans DROP COLUMN workflow_id",
    ] {
        sqlx::query(statement)
            .execute(&mut *connection)
            .await
            .expect("rewind v53 workflow plan schema");
    }
}

async fn rewind_v54(connection: &mut SqliteConnection) {
    for statement in [
        "DELETE FROM client_schema_migrations WHERE version >= 54",
        "ALTER TABLE local_requirement_surveys DROP COLUMN removed_at_unix_ms",
        "DROP TABLE local_project_history_backfill",
        "DROP INDEX local_requirement_workflow_heads_state",
        "DROP TABLE local_requirement_workflow_heads",
    ] {
        sqlx::query(statement)
            .execute(&mut *connection)
            .await
            .expect("rewind v54 workflow head schema");
    }
}

async fn assert_recovery_snapshot(path: &std::path::Path, expected_version: i64) {
    let options = SqliteConnectOptions::new().filename(path).read_only(true);
    let mut connection = SqliteConnection::connect_with(&options)
        .await
        .expect("open retained recovery snapshot");
    let integrity: String = sqlx::query_scalar("PRAGMA integrity_check")
        .fetch_one(&mut connection)
        .await
        .expect("verify recovery snapshot");
    assert_eq!(integrity, "ok");
    let version: i64 = sqlx::query_scalar("SELECT MAX(version) FROM client_schema_migrations")
        .fetch_one(&mut connection)
        .await
        .expect("recovery schema version");
    assert_eq!(version, expected_version);
    connection.close().await.expect("close recovery snapshot");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(path).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
}

pub(super) fn migration_backups(database_path: &std::path::Path) -> Vec<std::path::PathBuf> {
    let backup_prefix = format!(
        "{}.pre-migration-",
        database_path
            .file_name()
            .expect("database file name")
            .to_string_lossy()
    );
    std::fs::read_dir(database_path.parent().expect("database parent"))
        .expect("list migration backups")
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| {
            path.file_name()
                .and_then(|value| value.to_str())
                .is_some_and(|name| {
                    name.starts_with(&backup_prefix) && name.ends_with(".backup.sqlite")
                })
        })
        .collect()
}

fn remove_database_files(database_path: &std::path::Path) {
    for path in [
        database_path.to_path_buf(),
        database_path.with_extension("sqlite-wal"),
        database_path.with_extension("sqlite-shm"),
    ] {
        if let Err(error) = std::fs::remove_file(path) {
            assert_eq!(error.kind(), std::io::ErrorKind::NotFound);
        }
    }
}
