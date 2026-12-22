// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[allow(clippy::too_many_arguments)]
pub(super) async fn transition_claim(
    storage: &PostgresClientStorage,
    source_id: &str,
    record_id: &str,
    claim_token: &str,
    expected_version: u64,
    status: &str,
    next_attempt_at_unix_ms: Option<i64>,
    error: Option<String>,
    now_unix_ms: i64,
) -> Result<LocalMemoryOutboxRecord, ClientStorageError> {
    let mut connection = storage.acquire_write().await.db()?;
    PostgresClientStorage::begin_write(&mut connection).await?;
    let result = async {
        let row = sqlx::query(
            "SELECT source_id FROM local_memory_outbox WHERE source_id = $1 AND record_id = $2 \
             AND status = 'syncing' \
             AND claim_token = $3 AND version = $4 AND claim_until_unix_ms > $5",
        )
        .bind(source_id)
        .bind(record_id)
        .bind(claim_token)
        .bind(expected_version as i64)
        .bind(now_unix_ms)
        .fetch_optional(&mut *connection)
        .await
        .db()?;
        let Some(row) = row else {
            return Err(ClientStorageError::Conflict(format!(
                "Memory outbox claim or version changed: {record_id}"
            )));
        };
        let stored_source_id: String = row.try_get("source_id").db()?;
        sqlx::query(
            "UPDATE local_memory_outbox SET status = $1, attempt_count = attempt_count + 1, \
             version = version + 1, claim_token = NULL, claim_until_unix_ms = NULL, \
             next_attempt_at_unix_ms = $2, last_error = $3, updated_at_unix_ms = $4 \
             WHERE source_id = $5 AND record_id = $6",
        )
        .bind(status)
        .bind(next_attempt_at_unix_ms)
        .bind(error)
        .bind(now_unix_ms)
        .bind(&stored_source_id)
        .bind(record_id)
        .execute(&mut *connection)
        .await
        .db()?;
        let record = fetch_record(&mut connection, &stored_source_id, record_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(record_id.to_string()))?;
        if status == "synced" {
            insert_memory_transcript_synced_event(&mut connection, &record, now_unix_ms).await?;
        }
        Ok(record)
    }
    .await;
    PostgresClientStorage::finish_write(&mut connection, result).await
}

async fn insert_memory_transcript_synced_event(
    connection: &mut PgConnection,
    record: &LocalMemoryOutboxRecord,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    if !matches!(
        record.payload.get("role").and_then(Value::as_str),
        Some("user" | "assistant")
    ) {
        return Ok(());
    }
    let metadata = record.payload.get("metadata").and_then(Value::as_object);
    let Some(conversation_id) = metadata
        .and_then(|value| value.get("conversation_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
    else {
        return Ok(());
    };
    let Some(run_id) = metadata
        .and_then(|value| value.get("run_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
    else {
        return Ok(());
    };
    let payload = serde_json::json!({
        "conversation_id": conversation_id,
        "memory_record_id": record.record_id,
        "memory_thread_id": record.thread_id,
    });
    sqlx::query(
        "INSERT INTO local_agent_events(\
         event_id, run_id, event_type, payload_json, created_at_unix_ms) \
         SELECT $1, run_id, 'memory_transcript_record_synced', $2, $3 \
         FROM local_agent_runs WHERE run_id = $4 AND owner_user_id = $5",
    )
    .bind(Uuid::new_v4().to_string())
    .bind(serde_json::to_string(&payload)?)
    .bind(now_unix_ms)
    .bind(run_id)
    .bind(&record.tenant_id)
    .execute(&mut *connection)
    .await
    .db()?;
    Ok(())
}
