// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! PostgreSQL implementation of the Local Agent Host storage ports.

use async_trait::async_trait;
use chatos_local_agent_protocol::{
    LocalAgentEventRecord, LocalAgentRunClaim, LocalAgentRunListScope, LocalAgentRunPage,
    LocalAgentRunRecord, LocalAgentRunStatus,
};
use serde_json::Value;
use sqlx::{postgres::PgConnectOptions, PgConnection, PgPool, Row};
use std::{path::Path, str::FromStr, sync::Arc, time::Duration};
use tokio::sync::watch;

mod artifact_store;
mod capability_snapshot_store;
mod checkpoint_codec;
mod conversation_commands;
mod conversation_guidance;
mod conversation_history;
mod conversation_lifecycle;
mod conversation_query_store;
mod conversation_runtime_settings_store;
mod conversation_store;
mod hook_event_store;
mod maintenance;
mod memory_cache_store;
mod memory_outbox_store;
mod model_snapshot_store;
mod model_step_store;
mod notepad_store;
mod notepad_support;
mod plugin_hook_store;
mod plugin_query_store;
mod plugin_store;
mod project_graph_index;
mod project_history_write;
mod receipt_cache;
#[cfg(test)]
mod receipt_cache_tests;
mod receipt_fingerprint;
mod receipt_result;
#[cfg(test)]
mod receipt_result_tests;
mod receipt_store;
#[cfg(test)]
mod receipt_store_tests;
mod remote_connection_store;
mod requirement_inbox;
mod requirement_plan_store;
mod requirement_survey_store;
mod run_commands;
mod run_continuation;
mod run_owner_store;
mod run_query_store;
mod run_record;
mod run_recovery_store;
mod run_store;
mod schema;
mod storage_health;
use chatos_local_agent_domain::task_callback_display;
mod delivery_changes;
mod delivery_store;
mod direct_room_pause;
mod legacy_terminals;
mod task_commands;
mod task_conversation_writeback;
mod task_evidence;
mod task_followup_gate;
mod task_followup_resolution;
mod task_graph_store;
mod task_guidance;
mod task_lifecycle;
mod task_query_store;
mod task_replacement_validation;
#[cfg(test)]
mod task_restart_descendant_tests;
mod task_result;
mod task_retry_input;
mod task_store;
mod task_writeback_source;
mod task_writeback_summary;
mod tool_approval_store;
mod tool_store;
mod tool_store_execution;
mod tool_store_record;
mod transaction;
#[cfg(test)]
mod transaction_cancellation_tests;
#[cfg(test)]
mod transaction_tests;

pub use chatos_local_agent_ports::{
    ClientStorageError, IdempotentCommand, LocalAgentArtifactStore, LocalAgentArtifactWrite,
    LocalAgentRunStore, LocalAgentStore, LocalAgentTaskStore, LocalAgentToolStore,
    LocalCapabilityPolicySnapshot, LocalCapabilitySnapshotStore,
    LocalConversationRuntimeSettingsStore, LocalConversationStore, LocalHookEventStore,
    LocalMemoryContextCacheEntry, LocalMemoryContextCacheStore, LocalMemoryOutboxRecord,
    LocalMemoryOutboxStatus, LocalMemoryOutboxStore, LocalMemorySyncStatus,
    LocalModelConfigSnapshot, LocalModelConfigSnapshotStore, LocalNotepadImageWrite,
    LocalNotepadStore, LocalPluginHookBundleStore, LocalPluginInstallationStore,
    LocalRemoteConnectionStore, LocalRequirementSurveyStore, RunTransition,
};
pub use receipt_cache::ReceiptCacheUsage;
use run_record::{decode_run, decode_run_summary};
use schema::RUN_SELECT;

/// Converts SQLx failures inside the PostgreSQL adapter without leaking SQLx into
/// the application-facing storage ports. The identity implementation keeps
/// transaction helpers readable when they already return the port error.
pub(crate) trait PgResultExt<T> {
    fn db(self) -> Result<T, ClientStorageError>;
}

impl<T> PgResultExt<T> for Result<T, sqlx::Error> {
    fn db(self) -> Result<T, ClientStorageError> {
        self.map_err(storage_health::postgres_error)
    }
}

impl<T> PgResultExt<T> for Result<T, ClientStorageError> {
    fn db(self) -> Result<T, ClientStorageError> {
        self
    }
}

#[derive(Debug, Clone)]
pub struct PostgresClientStorage {
    pub(crate) pool: PgPool,
    write_pool: PgPool,
    health: storage_health::StorageHealth,
    pub(crate) artifact_root: std::path::PathBuf,
    pub(crate) artifact_staging_root: std::path::PathBuf,
    pub(crate) hook_output_root: std::path::PathBuf,
    hook_output_prefix: String,
    pub(crate) memory_outbox_activity: watch::Sender<u64>,
    _temporary_root: Option<std::sync::Arc<tempfile::TempDir>>,
    isolated_project_terminals: bool,
}

impl PostgresClientStorage {
    /// Prevent an interrupted device-only outbox from being drained by a cloud worker.
    pub async fn uses_device_memory(&self, owner: &str) -> Result<bool, ClientStorageError> {
        let installed: bool =
            sqlx::query_scalar("SELECT to_regclass('mem_device_owners') IS NOT NULL")
                .fetch_one(&self.pool)
                .await
                .db()?;
        if !installed {
            return Ok(false);
        }
        sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM mem_device_owners WHERE owner=$1)")
            .bind(owner)
            .fetch_one(&self.pool)
            .await
            .db()
    }

    /// The device engine uses the same database and writer queue as the conversation store.
    pub async fn device_memory(
        &self,
        owner: &str,
        source: &str,
    ) -> chatos_memory_core::Result<chatos_memory_core::LocalMemory> {
        let engine = chatos_memory_core::LocalMemory::open(
            self.pool.clone(),
            self.write_pool.clone(),
            owner,
            source,
        )
        .await?;
        // The Host outbox is partitioned by owner only. Pin it to one source so a
        // later launch cannot drain pending records into a different destination.
        let mut tx = self.write_pool.begin().await?;
        sqlx::query("CREATE TABLE IF NOT EXISTS mem_device_owners(owner TEXT PRIMARY KEY, source TEXT NOT NULL);").execute(&mut *tx).await?;
        sqlx::query(
            "INSERT INTO mem_device_owners(owner,source) VALUES($1,$2) ON CONFLICT DO NOTHING",
        )
        .bind(owner)
        .bind(source)
        .execute(&mut *tx)
        .await?;
        let bound: String =
            sqlx::query_scalar("SELECT source FROM mem_device_owners WHERE owner=$1")
                .bind(owner)
                .fetch_one(&mut *tx)
                .await?;
        if bound != source {
            return Err(chatos_memory_core::Error::Conflict);
        }
        tx.commit().await?;
        Ok(engine)
    }

    pub fn with_isolated_project_terminals(mut self, enabled: bool) -> Self {
        self.isolated_project_terminals = enabled;
        self
    }

    // Multi-query pages must not see different commits between related reads.
    pub(crate) async fn read_snapshot(
        &self,
    ) -> Result<sqlx::Transaction<'static, sqlx::Postgres>, ClientStorageError> {
        self.pool
            .begin_with("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
            .await
            .db()
    }

    pub async fn connect_local(path: &Path) -> Result<Self, ClientStorageError> {
        Self::connect_store(path, None).await
    }

    pub async fn connect_isolated() -> Result<Self, ClientStorageError> {
        let root = Arc::new(tempfile::tempdir().map_err(ClientStorageError::database)?);
        Self::connect_store(&root.path().join("host.pgstore"), Some(root.clone())).await
    }

    async fn connect_store(
        path: &Path,
        temporary_root: Option<Arc<tempfile::TempDir>>,
    ) -> Result<Self, ClientStorageError> {
        let schema =
            chatos_desktop_postgres::schema_name(path).map_err(ClientStorageError::database)?;
        let lease = tokio::task::spawn_blocking(chatos_desktop_postgres::DatabaseLease::acquire)
            .await
            .map_err(ClientStorageError::database)?
            .map_err(ClientStorageError::database)?;
        let options =
            PgConnectOptions::from_str(&lease.url().map_err(ClientStorageError::database)?)
                .db()?
                .options([("search_path", schema.as_str())]);
        let pools = || {
            // The pools can outlive the Host store, e.g. during a memory sync.
            let guard = lease.clone();
            sqlx::postgres::PgPoolOptions::new().after_connect(move |_, _| {
                let _ = &guard;
                Box::pin(async { Ok(()) })
            })
        };
        let pool = pools()
            .max_connections(4)
            .connect_with(options.clone())
            .await
            .db()?;
        let mut tx = pool.begin().await.db()?;
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(&schema)
            .execute(&mut *tx)
            .await
            .db()?;
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "CREATE SCHEMA IF NOT EXISTS {schema}"
        )))
        .execute(&mut *tx)
        .await
        .db()?;
        let installed: bool = sqlx::query_scalar("SELECT to_regclass('client_schema') IS NOT NULL")
            .fetch_one(&mut *tx)
            .await
            .db()?;
        if !installed {
            sqlx::raw_sql(concat!(
                include_str!("schema.sql"),
                include_str!("indexes_and_triggers.sql")
            ))
            .execute(&mut *tx)
            .await
            .db()?;
        }
        let version: i64 = sqlx::query_scalar("SELECT max(version) FROM client_schema")
            .fetch_one(&mut *tx)
            .await
            .db()?;
        if !(1..=2).contains(&version) {
            return Err(ClientStorageError::InvalidState(format!(
                "unsupported Host database version {version}"
            )));
        }
        if version == 1 {
            sqlx::raw_sql(include_str!("delivery_v2.sql"))
                .execute(&mut *tx)
                .await
                .db()?;
        }
        sqlx::raw_sql(concat!(
            include_str!("direct_room_pause.sql"),
            include_str!("task_guidance.sql")
        ))
        .execute(&mut *tx)
        .await
        .db()?;
        // An artifact directory can survive a cluster replacement and can also be
        // shared with SQLite or a different schema. Keep ownership in PostgreSQL,
        // independently of the path-derived schema name. The startup lock above
        // serializes installation for both fresh and existing v1 stores.
        sqlx::query(
            "CREATE TABLE IF NOT EXISTS local_hook_output_namespace (
                singleton BOOLEAN PRIMARY KEY CHECK (singleton),
                namespace UUID NOT NULL DEFAULT gen_random_uuid()
            )",
        )
        .execute(&mut *tx)
        .await
        .db()?;
        sqlx::query("INSERT INTO local_hook_output_namespace(singleton) VALUES (true) ON CONFLICT DO NOTHING")
            .execute(&mut *tx)
            .await
            .db()?;
        let namespace: String =
            sqlx::query_scalar("SELECT namespace::text FROM local_hook_output_namespace")
                .fetch_one(&mut *tx)
                .await
                .db()?;
        tx.commit().await.db()?;
        let artifact_root = path.with_extension("artifacts");
        let artifact_staging_root = path.with_extension("artifact-staging");
        maintenance::create_private_directory(&artifact_root)?;
        maintenance::create_private_directory(&artifact_staging_root)?;
        let hook_output_root = artifact_root.join(".hook-outputs");
        maintenance::create_private_directory(&hook_output_root)?;
        maintenance::remove_stale_artifact_staging_files(&artifact_staging_root)?;
        let storage = Self {
            write_pool: pools()
                .max_connections(1)
                .acquire_timeout(Duration::from_secs(60))
                .connect_lazy_with(options),
            pool,
            health: storage_health::StorageHealth::default(),
            artifact_root,
            artifact_staging_root,
            hook_output_root,
            hook_output_prefix: format!("pg-{namespace}-"),
            memory_outbox_activity: watch::channel(0).0,
            _temporary_root: temporary_root,
            isolated_project_terminals: false,
        };
        storage
            .prune_hook_output_blobs(chrono::Utc::now().timestamp_millis())
            .await?;
        Ok(storage)
    }

    #[doc(hidden)]
    pub fn artifact_staging_root(&self) -> &Path {
        &self.artifact_staging_root
    }

    pub(crate) async fn insert_event(
        connection: &mut PgConnection,
        event_id: &str,
        run_id: &str,
        event_type: &str,
        payload: &Value,
        now_unix_ms: i64,
    ) -> Result<(), ClientStorageError> {
        sqlx::query(
            "INSERT INTO local_agent_events(\
             event_id, run_id, event_type, payload_json, created_at_unix_ms) \
             VALUES($1, $2, $3, $4, $5)",
        )
        .bind(event_id)
        .bind(run_id)
        .bind(event_type)
        .bind(serde_json::to_string(payload)?)
        .bind(now_unix_ms)
        .execute(&mut *connection)
        .await
        .db()?;
        Ok(())
    }

    pub(crate) async fn fetch_run_on(
        connection: &mut PgConnection,
        run_id: &str,
    ) -> Result<Option<LocalAgentRunRecord>, ClientStorageError> {
        sqlx::query(RUN_SELECT)
            .bind(run_id)
            .fetch_optional(&mut *connection)
            .await
            .db()?
            .map(decode_run)
            .transpose()
    }

    pub(crate) async fn insert_run_on(
        connection: &mut PgConnection,
        run: &LocalAgentRunRecord,
    ) -> Result<(), ClientStorageError> {
        sqlx::query(
            "INSERT INTO local_agent_runs(\
             run_id, owner_user_id, owner_entity_type, owner_entity_id, profile_key, \
             model_config_ref, model_config_revision, capability_policy_revision, input_json, \
             status, iteration, model_attempt, max_iterations, version, claim_token, \
             claim_until_unix_ms, next_attempt_at_unix_ms, pending_tool_batch_json, \
             terminal_outcome_json, checkpoint_json, continuation_input_json, \
             created_at_unix_ms, updated_at_unix_ms) \
             VALUES($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, NULL, NULL, NULL, NULL, NULL, \
             $15, NULL, $16, $17)",
        )
        .bind(&run.run_id)
        .bind(&run.owner_user_id)
        .bind(&run.owner_entity_type)
        .bind(&run.owner_entity_id)
        .bind(&run.profile_key)
        .bind(&run.model_config_ref)
        .bind(&run.model_config_revision)
        .bind(&run.capability_policy_revision)
        .bind(serde_json::to_string(&run.input)?)
        .bind(run.status.as_str())
        .bind(i64::from(run.iteration))
        .bind(i64::from(run.model_attempt))
        .bind(i64::from(run.max_iterations))
        .bind(run.version as i64)
        .bind(checkpoint_codec::encode(&run.checkpoint)?)
        .bind(run.created_at_unix_ms)
        .bind(run.updated_at_unix_ms)
        .execute(&mut *connection)
        .await
        .map_err(|error| {
            if is_unique_violation(&error) {
                ClientStorageError::Conflict(format!("run id already exists: {}", run.run_id))
            } else {
                crate::storage_health::postgres_error(error)
            }
        })?;
        Ok(())
    }
}

/// Only the last returned row can be a continuation cursor. The extra row
/// fetched to detect another page is never part of the cursor.
fn continuation_row<T>(page: &[T], has_more: bool) -> Result<Option<&T>, ClientStorageError> {
    if !has_more {
        return Ok(None);
    }
    page.last()
        .map(Some)
        .ok_or_else(|| ClientStorageError::InvalidState("empty page with a continuation".into()))
}

fn json_option(value: &Option<Value>) -> Result<Option<String>, ClientStorageError> {
    value
        .as_ref()
        .map(serde_json::to_string)
        .transpose()
        .map_err(Into::into)
}

fn checkpoint_option(value: &Option<Value>) -> Result<Option<Vec<u8>>, ClientStorageError> {
    value.as_ref().map(checkpoint_codec::encode).transpose()
}

fn is_unique_violation(error: &sqlx::Error) -> bool {
    error
        .as_database_error()
        .is_some_and(|value| value.is_unique_violation())
}

#[cfg(test)]
mod tests;
