// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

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
    assert_eq!(version, super::super::migration::SCHEMA_VERSION);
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
