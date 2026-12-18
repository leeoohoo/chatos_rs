// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    ClientStorageError, LocalAgentRunClaim, LocalAgentRunRecord, SqliteClientStorage,
    SqliteConnection, SqliteResultExt, Value,
};
use serde_json::json;
use std::time::Instant;

pub(super) async fn register_dispatch(
    storage: &SqliteClientStorage,
    claim: &LocalAgentRunClaim,
    attempt_limit: u32,
    now: i64,
) -> Result<bool, ClientStorageError> {
    let started = Instant::now();
    let mut connection = storage.acquire_write().await?;
    SqliteClientStorage::begin_immediate(&mut connection).await?;
    let now = now.saturating_add(started.elapsed().as_millis() as i64);
    let result = async {
        let owned = sqlx::query_scalar::<_, u32>(
            "SELECT model_attempt FROM local_agent_runs WHERE run_id = ? AND owner_user_id = ? \
             AND status = 'model_running' AND version = ? AND claim_token = ? \
             AND claim_until_unix_ms > ?",
        )
        .bind(&claim.run.run_id)
        .bind(&claim.run.owner_user_id)
        .bind(claim.run.version as i64)
        .bind(&claim.claim_token)
        .bind(now)
        .fetch_optional(&mut *connection)
        .await
        .db()?
        .ok_or_else(|| lost_claim(claim))?;
        let existing = sqlx::query_as::<_, (bool, u32)>(
            "SELECT dispatched, attempt_limit FROM local_agent_model_steps \
             WHERE run_id = ? AND run_version = ?",
        )
        .bind(&claim.run.run_id)
        .bind(claim.run.version as i64)
        .fetch_optional(&mut *connection)
        .await
        .db()?;
        let (dispatched, limit) = existing.unwrap_or((false, attempt_limit));
        if owned > limit {
            return Ok(false);
        }
        if dispatched {
            return Err(ClientStorageError::Conflict(format!(
                "Model request is already registered for this claim: {}",
                claim.run.run_id
            )));
        }
        sqlx::query(
            "INSERT INTO local_agent_model_steps(run_id, run_version, attempt_limit, dispatched) \
             VALUES (?, ?, ?, 1) ON CONFLICT(run_id) DO UPDATE SET dispatched = 1",
        )
        .bind(&claim.run.run_id)
        .bind(claim.run.version as i64)
        .bind(limit)
        .execute(&mut *connection)
        .await
        .db()?;
        SqliteClientStorage::insert_event(
            &mut connection,
            &format!("model-dispatch:{}:{}", claim.run.run_id, claim.run.version),
            &claim.run.run_id,
            "model_request_dispatched",
            &json!({"run_version": claim.run.version, "model_attempt": owned,
                    "phase": "request_started"}),
            now,
        )
        .await?;
        Ok(true)
    }
    .await;
    SqliteClientStorage::finish_write(&mut connection, result).await
}

pub(super) async fn save(
    storage: &SqliteClientStorage,
    claim: &LocalAgentRunClaim,
    step: &Value,
    now: i64,
) -> Result<(), ClientStorageError> {
    let encoded = serde_json::to_string(step)?;
    let started = Instant::now();
    let mut connection = storage.acquire_write().await?;
    SqliteClientStorage::begin_immediate(&mut connection).await?;
    let now = now.saturating_add(started.elapsed().as_millis() as i64);
    let result = async {
    let updated = sqlx::query(
        "UPDATE local_agent_model_steps SET step_json = ?, memory_json = CASE WHEN step_json IS NULL THEN (\
           SELECT json_group_array(json_object('record_id', record_id, 'tenant_id', tenant_id, \
             'source_id', source_id, 'thread_id', thread_id, 'payload_json', payload_json, \
             'created_at', created_at_unix_ms)) FROM local_agent_step_memory \
           WHERE run_id = ? AND run_version = ? AND claim_token = ?\
         ) ELSE memory_json END WHERE run_id = ? AND run_version = ? AND dispatched = 1 AND EXISTS (\
           SELECT 1 FROM local_agent_runs r WHERE r.run_id = local_agent_model_steps.run_id \
           AND r.owner_user_id = ? AND r.status = 'model_running' \
           AND r.version = local_agent_model_steps.run_version AND r.claim_token = ? \
           AND r.claim_until_unix_ms > ?\
         )",
    )
    .bind(encoded)
    .bind(&claim.run.run_id)
    .bind(claim.run.version as i64)
    .bind(&claim.claim_token)
    .bind(&claim.run.run_id)
    .bind(claim.run.version as i64)
    .bind(&claim.run.owner_user_id)
    .bind(&claim.claim_token)
    .bind(now)
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(lost_claim(claim));
    }
    if step["stage"] == "response" {
        SqliteClientStorage::insert_event(
            &mut connection,
            &format!("model-response:{}:{}", claim.run.run_id, claim.run.version),
            &claim.run.run_id,
            "model_response_saved",
            &json!({"run_version": claim.run.version, "model_attempt": claim.run.model_attempt}),
            now,
        )
        .await?;
    }
    Ok(())
    }.await;
    SqliteClientStorage::finish_write(&mut connection, result).await
}

pub(super) async fn load(
    storage: &SqliteClientStorage,
    claim: &LocalAgentRunClaim,
) -> Result<Option<Value>, ClientStorageError> {
    let step = sqlx::query_scalar::<_, String>(
        "SELECT step.step_json FROM local_agent_model_steps step JOIN local_agent_runs r \
         ON r.run_id = step.run_id AND r.version = step.run_version \
         WHERE r.run_id = ? AND r.version = ? AND r.claim_token = ? AND r.owner_user_id = ? \
         AND r.status = 'model_running' AND step.step_json IS NOT NULL",
    )
    .bind(&claim.run.run_id)
    .bind(claim.run.version as i64)
    .bind(&claim.claim_token)
    .bind(&claim.run.owner_user_id)
    .fetch_optional(&storage.pool)
    .await
    .db()?;
    step.map(|value| serde_json::from_str(&value))
        .transpose()
        .map_err(Into::into)
}

pub(super) async fn has_response(
    connection: &mut SqliteConnection,
    run_id: &str,
    version: u64,
) -> Result<bool, ClientStorageError> {
    sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM local_agent_model_steps \
         WHERE run_id = ? AND run_version = ? AND step_json IS NOT NULL)",
    )
    .bind(run_id)
    .bind(version as i64)
    .fetch_one(connection)
    .await
    .db()
}

/// Only scheduler-controlled transitions carry a saved step to a new Run version.
pub(super) async fn advance(
    connection: &mut SqliteConnection,
    run_id: &str,
    version: i64,
    discard_response: bool,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "UPDATE local_agent_model_steps SET run_version = run_version + 1, \
         dispatched = CASE WHEN ? THEN 0 ELSE dispatched END, \
         step_json = CASE WHEN ? THEN NULL ELSE step_json END, \
         memory_json = CASE WHEN ? THEN '[]' ELSE memory_json END \
         WHERE run_id = ? AND run_version = ?",
    )
    .bind(discard_response)
    .bind(discard_response)
    .bind(discard_response)
    .bind(run_id)
    .bind(version)
    .execute(connection)
    .await
    .db()?;
    Ok(())
}

pub(super) async fn restore_memory(
    connection: &mut SqliteConnection,
    run: &LocalAgentRunRecord,
    claim_token: &str,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "INSERT INTO local_agent_step_memory(run_id,claim_token,run_version,record_id,tenant_id, \
         source_id,thread_id,payload_json,created_at_unix_ms) \
         SELECT step.run_id, ?, step.run_version, json_extract(item.value,'$.record_id'), \
         json_extract(item.value,'$.tenant_id'), json_extract(item.value,'$.source_id'), \
         json_extract(item.value,'$.thread_id'), json_extract(item.value,'$.payload_json'), \
         json_extract(item.value,'$.created_at') FROM local_agent_model_steps step, \
         json_each(step.memory_json) item \
         WHERE step.run_id = ? AND step.run_version = ? AND step.step_json IS NOT NULL",
    )
    .bind(claim_token)
    .bind(&run.run_id)
    .bind(run.version as i64)
    .execute(connection)
    .await
    .db()?;
    Ok(())
}

fn lost_claim(claim: &LocalAgentRunClaim) -> ClientStorageError {
    ClientStorageError::Conflict(format!(
        "Model step claim is no longer current: {}",
        claim.run.run_id
    ))
}
