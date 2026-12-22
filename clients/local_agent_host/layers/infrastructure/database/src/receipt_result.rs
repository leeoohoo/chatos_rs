// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, PgResultExt};
use sha2::{Digest, Sha256};
use sqlx::{PgConnection, Row};

pub(super) const INLINE_LIMIT: usize = 512 * 1024;

fn digest(json: &str) -> String {
    format!("sha256:v1:{:x}", Sha256::digest(json.as_bytes()))
}

/// The caller holds the business/migration transaction. Shared bodies are
/// immutable and are collected only when their last receipt is deleted.
pub(super) async fn store(
    connection: &mut PgConnection,
    json: &str,
) -> Result<String, ClientStorageError> {
    let digest = digest(json);
    let inserted = sqlx::query(
        "INSERT INTO local_agent_receipt_results(result_digest, response_json, response_bytes) \
         VALUES($1, $2, $3) ON CONFLICT(result_digest) DO NOTHING",
    )
    .bind(&digest)
    .bind(json)
    .bind(json.len() as i64)
    .execute(&mut *connection)
    .await
    .db()?;
    if inserted.rows_affected() == 0 {
        // Do not silently attach a new successful command to a corrupted blob
        // (or a hash collision). Compare inside PostgreSQL, without fetching a copy.
        let identical: bool = sqlx::query_scalar(
            "SELECT response_json = $1 AND response_bytes = $2 FROM local_agent_receipt_results \
             WHERE result_digest = $3",
        )
        .bind(json)
        .bind(json.len() as i64)
        .bind(&digest)
        .fetch_one(&mut *connection)
        .await
        .db()?;
        if !identical {
            return Err(ClientStorageError::InvalidState(
                "receipt result digest collision or corrupt shared body".into(),
            ));
        }
    }
    Ok(digest)
}

pub(super) async fn load(
    connection: &mut PgConnection,
    reference: &str,
) -> Result<String, ClientStorageError> {
    let row = sqlx::query(
        "SELECT response_json, response_bytes FROM local_agent_receipt_results WHERE result_digest = $1",
    )
    .bind(reference)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .ok_or_else(|| ClientStorageError::InvalidState("missing immutable receipt result".into()))?;
    let json: String = row.try_get("response_json").db()?;
    let bytes: i64 = row.try_get("response_bytes").db()?;
    if json.len() <= INLINE_LIMIT || bytes != json.len() as i64 || digest(&json) != reference {
        return Err(ClientStorageError::InvalidState(
            "immutable receipt result failed length/digest verification".into(),
        ));
    }
    Ok(json)
}
