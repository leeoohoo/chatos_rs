// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

pub(crate) const SCHEMA_V63: &[&str] = &[
    "CREATE TABLE IF NOT EXISTS local_memory_quarantine (
        id INTEGER PRIMARY KEY, tenant_id TEXT NOT NULL, source_id TEXT NOT NULL,
        thread_id TEXT NOT NULL, record_id TEXT NOT NULL, payload_json TEXT NOT NULL,
        created_at_unix_ms INTEGER NOT NULL, quarantined_at_unix_ms INTEGER NOT NULL,
        reason TEXT NOT NULL
    )",
    "CREATE INDEX IF NOT EXISTS local_memory_quarantine_scope
     ON local_memory_quarantine(tenant_id,source_id)",
    // Reserve a slot *before* the transition. An AFTER trigger ordered by wall
    // time could delete NEW itself on a clock rollback, breaking the receipt.
    "DROP TRIGGER IF EXISTS local_memory_outbox_prune",
    "CREATE TRIGGER local_memory_outbox_prune BEFORE UPDATE OF status ON local_memory_outbox
       WHEN NEW.status='synced' AND OLD.status<>'synced' BEGIN
         DELETE FROM local_memory_outbox WHERE status='synced' AND (source_id,record_id) IN (
             SELECT source_id,record_id FROM local_memory_outbox WHERE status='synced'
             ORDER BY updated_at_unix_ms DESC,source_id,record_id LIMIT -1 OFFSET 999
         );
       END",
];

// Continue only after committing a quarantine. Break returns the first
// decodable record or None when there is no eligible work.
pub(super) async fn claim_one(
    storage: &SqliteClientStorage,
    tenant_id: &str,
    claim_token: &str,
    now_unix_ms: i64,
    claim_until_unix_ms: i64,
) -> Result<ControlFlow<Option<LocalMemoryOutboxRecord>>, ClientStorageError> {
    let mut connection = storage.acquire_write().await.db()?;
    SqliteClientStorage::begin_immediate(&mut connection).await?;
    let result = async {
        sqlx::query(
            "UPDATE local_memory_outbox SET status = 'retry_scheduled', claim_token = NULL, \
             claim_until_unix_ms = NULL, next_attempt_at_unix_ms = ?, version = version + 1, \
             updated_at_unix_ms = ? WHERE tenant_id = ? AND status = 'syncing' \
             AND claim_until_unix_ms <= ?",
        )
        .bind(now_unix_ms)
        .bind(now_unix_ms)
        .bind(tenant_id)
        .bind(now_unix_ms)
        .execute(&mut *connection)
        .await
        .db()?;
        let candidate = sqlx::query(
            "SELECT source_id, record_id FROM local_memory_outbox WHERE tenant_id = ? AND (\
             status = 'pending' OR \
             (status = 'retry_scheduled' AND next_attempt_at_unix_ms <= ?)) \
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
            "UPDATE local_memory_outbox SET status = 'syncing', claim_token = ?, \
             claim_until_unix_ms = ?, next_attempt_at_unix_ms = NULL, version = version + 1, \
             updated_at_unix_ms = ? WHERE tenant_id = ? AND source_id = ? AND record_id = ?",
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
                // Only malformed payloads are isolated. A transient SQLite
                // failure must still roll back and retry the same record.
                sqlx::query(
                    "INSERT INTO local_memory_quarantine
                     (tenant_id,source_id,thread_id,record_id,payload_json,created_at_unix_ms,
                      quarantined_at_unix_ms,reason)
                     SELECT tenant_id,source_id,thread_id,record_id,payload_json,created_at_unix_ms,
                            ?, 'invalid_payload_json'
                     FROM local_memory_outbox WHERE tenant_id=? AND source_id=? AND record_id=?",
                )
                .bind(now_unix_ms).bind(tenant_id).bind(&source_id).bind(&record_id)
                .execute(&mut *connection).await.db()?;
                sqlx::query(
                    "DELETE FROM local_memory_outbox WHERE tenant_id=? AND source_id=? AND record_id=?",
                )
                .bind(tenant_id).bind(&source_id).bind(&record_id)
                .execute(&mut *connection).await.db()?;
                Ok(ControlFlow::Continue(()))
            }
            Err(error) => Err(error),
        }
    }
    .await;
    SqliteClientStorage::finish_write(&mut connection, result).await
}
