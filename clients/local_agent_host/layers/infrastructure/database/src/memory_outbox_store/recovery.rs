// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

// Continue only after committing a quarantine. Break returns the first
// decodable record or None when there is no eligible work.
pub(super) async fn claim_one(
    storage: &PostgresClientStorage,
    tenant_id: &str,
    claim_token: &str,
    now_unix_ms: i64,
    claim_until_unix_ms: i64,
) -> Result<ControlFlow<Option<LocalMemoryOutboxRecord>>, ClientStorageError> {
    let mut connection = storage.acquire_write().await.db()?;
    PostgresClientStorage::begin_write(&mut connection).await?;
    let result = async {
        sqlx::query(
            "UPDATE local_memory_outbox SET status = 'retry_scheduled', claim_token = NULL, \
             claim_until_unix_ms = NULL, next_attempt_at_unix_ms = $1, version = version + 1, \
             updated_at_unix_ms = $2 WHERE tenant_id = $3 AND status = 'syncing' \
             AND claim_until_unix_ms <= $4",
        )
        .bind(now_unix_ms)
        .bind(now_unix_ms)
        .bind(tenant_id)
        .bind(now_unix_ms)
        .execute(&mut *connection)
        .await
        .db()?;
        let candidate = sqlx::query(
            "SELECT source_id, record_id FROM local_memory_outbox WHERE tenant_id = $1 AND (\
             status = 'pending' OR \
             (status = 'retry_scheduled' AND next_attempt_at_unix_ms <= $2)) \
             ORDER BY created_at_unix_ms, source_id, record_id LIMIT 1",
        )
        .bind(tenant_id)
        .bind(now_unix_ms)
        .fetch_optional(&mut *connection)
        .await
        .db()?;
        let Some(candidate) = candidate else {
            return Ok(ControlFlow::Break(None));
        };
        let source_id: String = candidate.try_get("source_id").db()?;
        let record_id: String = candidate.try_get("record_id").db()?;
        sqlx::query(
            "UPDATE local_memory_outbox SET status = 'syncing', claim_token = $1, \
             claim_until_unix_ms = $2, next_attempt_at_unix_ms = NULL, version = version + 1, \
             updated_at_unix_ms = $3 WHERE tenant_id = $4 AND source_id = $5 AND record_id = $6",
        )
        .bind(claim_token)
        .bind(claim_until_unix_ms)
        .bind(now_unix_ms)
        .bind(tenant_id)
        .bind(&source_id)
        .bind(&record_id)
        .execute(&mut *connection)
        .await
        .db()?;
        match fetch_record(&mut connection, &source_id, &record_id).await {
            Ok(record) => Ok(ControlFlow::Break(record)),
            Err(ClientStorageError::Serialization(_)) => {
                // Only malformed payloads are isolated. A transient PostgreSQL
                // failure must still roll back and retry the same record.
                sqlx::query(
                    "INSERT INTO local_memory_quarantine
                     (tenant_id,source_id,thread_id,record_id,payload_json,created_at_unix_ms,
                      quarantined_at_unix_ms,reason)
                     SELECT tenant_id,source_id,thread_id,record_id,payload_json,created_at_unix_ms,
                            $1, 'invalid_payload_json'
                     FROM local_memory_outbox WHERE tenant_id=$2 AND source_id=$3 AND record_id=$4",
                )
                .bind(now_unix_ms).bind(tenant_id).bind(&source_id).bind(&record_id)
                .execute(&mut *connection).await.db()?;
                sqlx::query(
                    "DELETE FROM local_memory_outbox WHERE tenant_id=$1 AND source_id=$2 AND record_id=$3",
                )
                .bind(tenant_id).bind(&source_id).bind(&record_id)
                .execute(&mut *connection).await.db()?;
                Ok(ControlFlow::Continue(()))
            }
            Err(error) => Err(error),
        }
    }
    .await;
    PostgresClientStorage::finish_write(&mut connection, result).await
}
