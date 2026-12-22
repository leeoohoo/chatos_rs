// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, PgResultExt, PostgresClientStorage};
use serde::Serialize;
use sqlx::Row;
use std::io::{self, Write};

/// Logical response JSON bytes charged per command, including referenced bodies
/// even when physically shared. Not database/WAL file size or tombstone usage.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceiptCacheUsage {
    pub response_bytes: i64,
    pub response_count: i64,
    pub budget_bytes: i64,
}

impl PostgresClientStorage {
    /// O(1) counters maintained in the same transaction as response mutations.
    pub async fn receipt_cache_usage(&self) -> Result<ReceiptCacheUsage, ClientStorageError> {
        let row = sqlx::query(
            "SELECT response_bytes, response_count, budget_bytes \
             FROM local_agent_receipt_cache_usage WHERE singleton = 1",
        )
        .fetch_one(&self.pool)
        .await
        .db()?;
        Ok(ReceiptCacheUsage {
            response_bytes: row.try_get("response_bytes").db()?,
            response_count: row.try_get("response_count").db()?,
            budget_bytes: row.try_get("budget_bytes").db()?,
        })
    }
}

/// Continue serializing after overflow to preserve validation/error semantics,
/// but stop retaining bytes. Never build a full oversized JSON String first.
pub(super) fn serialize_bounded<T: Serialize>(
    response: &T,
    limit: usize,
) -> Result<Option<String>, ClientStorageError> {
    let mut writer = CappedResponseWriter {
        bytes: Vec::new(),
        limit,
        overflowed: false,
    };
    serde_json::to_writer(&mut writer, response)?;
    if writer.overflowed {
        return Ok(None);
    }
    String::from_utf8(writer.bytes)
        .map(Some)
        .map_err(|error| ClientStorageError::InvalidState(error.to_string()))
}

struct CappedResponseWriter {
    bytes: Vec<u8>,
    limit: usize,
    overflowed: bool,
}

impl Write for CappedResponseWriter {
    fn write(&mut self, input: &[u8]) -> io::Result<usize> {
        if !self.overflowed {
            if input.len() > self.limit.saturating_sub(self.bytes.len()) {
                self.overflowed = true;
                self.bytes = Vec::new();
            } else {
                let required = self.bytes.len() + input.len();
                if required > self.bytes.capacity() {
                    let capacity = required
                        .max(self.bytes.capacity().saturating_mul(2).max(4096))
                        .min(self.limit);
                    self.bytes.reserve_exact(capacity - self.bytes.len());
                }
                self.bytes.extend_from_slice(input);
            }
        }
        Ok(input.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn serialization_keeps_exact_budget_boundary_including_utf8_and_escaping() {
        for value in ["hello", "你好🌏", "line\nquote\""] {
            let json = serde_json::to_string(value).unwrap();
            assert_eq!(
                serialize_bounded(&value, json.len()).unwrap(),
                Some(json.clone())
            );
            assert!(serialize_bounded(&value, json.len() - 1).unwrap().is_none());
        }
    }

    #[test]
    fn writer_growth_is_capped_and_overflow_releases_retained_buffer() {
        let mut writer = CappedResponseWriter {
            bytes: Vec::new(),
            limit: 10,
            overflowed: false,
        };
        for _ in 0..10 {
            writer.write_all(b"x").unwrap();
            assert!(writer.bytes.capacity() <= writer.limit);
        }
        assert_eq!(writer.bytes.len(), 10);
        writer.write_all(b"x").unwrap();
        assert!(writer.overflowed);
        assert_eq!(writer.bytes.capacity(), 0);
        writer.write_all(b"ignored data after overflow").unwrap();
        assert_eq!(writer.bytes.capacity(), 0);
    }
}
