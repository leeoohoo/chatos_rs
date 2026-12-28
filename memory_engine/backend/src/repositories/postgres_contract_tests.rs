// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_cloud_agent_runtime::{
    create_cloud_agent_run, CloudAgentRunStore, CloudAgentStateRepository, CloudAgentStateStore,
    NewCloudAgentRun,
};
use serde_json::json;
use std::collections::HashSet;
use uuid::Uuid;

use crate::config::test_app_config as test_config;
use crate::models::{EngineRecord, EngineSummary, UpsertSubjectMemoryRequest, UpsertThreadRequest};
use crate::repositories::postgres::{json, timestamp};

pub(crate) async fn pool() -> Option<crate::db::Db> {
    pool_with_options(sqlx::postgres::PgPoolOptions::new().max_connections(4)).await
}

async fn pool_with_options(options: sqlx::postgres::PgPoolOptions) -> Option<crate::db::Db> {
    let url = match std::env::var("MEMORY_ENGINE_DATABASE_URL") {
        Ok(url) => url,
        Err(std::env::VarError::NotPresent)
            if std::env::var_os("CHATOS_REQUIRE_MEMORY_POSTGRES_TESTS").is_none() =>
        {
            static NOTICE: std::sync::Once = std::sync::Once::new();
            NOTICE.call_once(|| {
                use std::io::Write;
                let _ = writeln!(
                    std::io::stderr(),
                    "SKIPPED Memory PostgreSQL contracts (MEMORY_ENGINE_DATABASE_URL is unset)"
                );
            });
            return None;
        }
        Err(_) => panic!("Memory PostgreSQL contracts require MEMORY_ENGINE_DATABASE_URL"),
    };
    assert!(!url.trim().is_empty(), "empty Memory test database URL");
    Some(
        options
            .connect(&url)
            .await
            .expect("connect to configured Memory PostgreSQL test database"),
    )
}

mod agent_directory_contracts;
mod compact_turn_contracts;
mod context_scope_contracts;
mod cursor_contracts;
mod derived_event_contracts;
mod forced_summary_contracts;
mod generation_commit_contracts;
mod history_migration_contracts;
mod lifecycle_contracts;
mod memory_fact_contracts;
mod memory_pipeline_contracts;
mod operator_audit_contracts;
mod partition_claim_contracts;
mod partition_ingest_contracts;
mod project_history_contracts;
mod reliability_audit_contracts;
mod repository_round_trip;
pub(crate) mod subject_memory_generation_contracts;
mod summary_cursor_contracts;
pub(crate) mod summary_generation_contracts;
mod tenant_key_contracts;
