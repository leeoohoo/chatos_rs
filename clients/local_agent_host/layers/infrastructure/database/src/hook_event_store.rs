// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, PgResultExt, PostgresClientStorage};
use async_trait::async_trait;
use chatos_local_agent_ports::{
    LocalAsyncHookContextRecord, LocalHookEventRecord, LocalHookEventSpec, LocalHookEventStore,
    LocalHookInvocationCompletion, LocalHookInvocationRecord, LocalHookInvocationSpec,
    LocalHookOutputBlobRecord,
};
use chatos_local_agent_protocol::{
    ListPluginHookInvocationsCommand, LocalPluginHookInvocationDiagnostic,
    LocalPluginHookInvocationPage,
};
use sha2::{Digest, Sha256};
use sqlx::{postgres::PgRow, Row};
use std::{fs::OpenOptions, io::Write, path::Path};

const EVENT_SELECT: &str = "SELECT event_id, owner_user_id, event_type, subject_id, sequence, \
    payload_sha256, payload_json, matcher_value, active_bundle_ids_json, status, \
    additional_context, created_at_unix_ms, updated_at_unix_ms \
    FROM local_hook_events";
const INVOCATION_SELECT: &str = "SELECT invocation_id, event_id, bundle_id, hook_id, attempt, \
    is_async, status, exit_code, timed_out, duration_ms, stdout_sha256, stdout_bytes, stdout_overflow, \
    stderr_sha256, stderr_bytes, stderr_overflow, stderr_summary, \
    additional_context, async_delivery_key, created_at_unix_ms, updated_at_unix_ms \
    FROM local_hook_invocations";

const OUTPUT_BLOB_SELECT: &str = "SELECT blob_id, invocation_id, stream, sha256, byte_count, \
    storage_ref, expires_at_unix_ms, created_at_unix_ms FROM local_hook_output_blobs";
const OUTPUT_SPILL_THRESHOLD_BYTES: usize = 16 * 1_024;
const OUTPUT_RETENTION_MS: i64 = 7 * 24 * 60 * 60 * 1_000;

#[async_trait]
impl LocalHookEventStore for PostgresClientStorage {
    async fn has_hook_event(
        &self,
        owner_user_id: &str,
        event_type: &str,
        subject_id: &str,
    ) -> Result<bool, ClientStorageError> {
        for (name, value) in [
            ("owner_user_id", owner_user_id),
            ("event_type", event_type),
            ("subject_id", subject_id),
        ] {
            if value.trim().is_empty() || value.len() > 256 || value.chars().any(char::is_control) {
                return Err(ClientStorageError::InvalidState(format!("invalid {name}")));
            }
        }
        let count: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM local_hook_events \
             WHERE owner_user_id = $1 AND event_type = $2 AND subject_id = $3",
        )
        .bind(owner_user_id)
        .bind(event_type)
        .bind(subject_id)
        .fetch_one(&self.pool)
        .await
        .db()?;
        Ok(count != 0)
    }

    async fn get_hook_event(
        &self,
        owner_user_id: &str,
        event_type: &str,
        subject_id: &str,
        sequence: u64,
    ) -> Result<Option<LocalHookEventRecord>, ClientStorageError> {
        let sequence = i64::try_from(sequence)
            .ok()
            .filter(|value| *value > 0)
            .ok_or_else(|| {
                ClientStorageError::InvalidState("invalid Hook event sequence".into())
            })?;
        for (name, value) in [
            ("owner_user_id", owner_user_id),
            ("event_type", event_type),
            ("subject_id", subject_id),
        ] {
            if value.trim().is_empty() || value.len() > 256 || value.chars().any(char::is_control) {
                return Err(ClientStorageError::InvalidState(format!("invalid {name}")));
            }
        }
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "{EVENT_SELECT} WHERE owner_user_id = $1 AND event_type = $2 \
             AND subject_id = $3 AND sequence = $4"
        )))
        .bind(owner_user_id)
        .bind(event_type)
        .bind(subject_id)
        .bind(sequence)
        .fetch_optional(&self.pool)
        .await
        .db()?
        .map(decode_event)
        .transpose()
    }

    async fn list_pending_hook_events(
        &self,
        owner_user_id: &str,
        limit: u32,
    ) -> Result<Vec<LocalHookEventRecord>, ClientStorageError> {
        if owner_user_id.trim().is_empty()
            || owner_user_id.len() > 256
            || owner_user_id.chars().any(char::is_control)
            || !(1..=1_000).contains(&limit)
        {
            return Err(ClientStorageError::InvalidState(
                "invalid pending Hook event query".to_string(),
            ));
        }
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "{EVENT_SELECT} WHERE owner_user_id = $1 AND status = 'pending' \
             ORDER BY created_at_unix_ms, event_id LIMIT $2"
        )))
        .bind(owner_user_id)
        .bind(i64::from(limit))
        .fetch_all(&self.pool)
        .await
        .db()?
        .into_iter()
        .map(decode_event)
        .collect()
    }

    async fn list_plugin_hook_invocations(
        &self,
        owner_user_id: &str,
        plugin_id: &str,
        before_updated_at_unix_ms: Option<i64>,
        before_invocation_id: Option<&str>,
        limit: u32,
    ) -> Result<LocalPluginHookInvocationPage, ClientStorageError> {
        ListPluginHookInvocationsCommand {
            owner_user_id: owner_user_id.to_string(),
            plugin_id: plugin_id.to_string(),
            before_updated_at_unix_ms,
            before_invocation_id: before_invocation_id.map(str::to_string),
            limit,
        }
        .validate()
        .map_err(ClientStorageError::InvalidState)?;

        const DIAGNOSTIC_SELECT: &str =
            "SELECT i.invocation_id, i.bundle_id, i.hook_id, e.event_type, i.is_async, \
             i.attempt, i.status, i.exit_code, i.timed_out, i.duration_ms, i.stdout_bytes, \
             i.stdout_overflow, i.stderr_bytes, i.stderr_overflow, i.created_at_unix_ms, \
             i.updated_at_unix_ms FROM local_hook_invocations i \
             INNER JOIN local_hook_events e ON e.event_id = i.event_id \
             AND e.owner_user_id = i.owner_user_id WHERE i.owner_user_id = $1 \
             AND i.plugin_id = $2";
        let fetch_limit = i64::from(limit) + 1;
        let mut connection = self.pool.acquire().await.db()?;
        let rows = if let (Some(before_updated), Some(before_id)) =
            (before_updated_at_unix_ms, before_invocation_id)
        {
            sqlx::query(sqlx::AssertSqlSafe(format!(
                "{DIAGNOSTIC_SELECT} AND (i.updated_at_unix_ms < $3 OR \
                 (i.updated_at_unix_ms = $4 AND i.invocation_id < $5)) \
                 ORDER BY i.updated_at_unix_ms DESC, i.invocation_id DESC LIMIT $6"
            )))
            .bind(owner_user_id)
            .bind(plugin_id)
            .bind(before_updated)
            .bind(before_updated)
            .bind(before_id)
            .bind(fetch_limit)
            .fetch_all(&mut *connection)
            .await
            .db()?
        } else {
            sqlx::query(sqlx::AssertSqlSafe(format!(
                "{DIAGNOSTIC_SELECT} ORDER BY i.updated_at_unix_ms DESC, \
                 i.invocation_id DESC LIMIT $3"
            )))
            .bind(owner_user_id)
            .bind(plugin_id)
            .bind(fetch_limit)
            .fetch_all(&mut *connection)
            .await
            .db()?
        };
        let has_more = rows.len() > limit as usize;
        let mut invocations = rows
            .into_iter()
            .take(limit as usize)
            .map(decode_invocation_diagnostic)
            .collect::<Result<Vec<_>, _>>()?;
        let (next_before_updated_at_unix_ms, next_before_invocation_id) =
            super::continuation_row(&invocations, has_more)?
                .map(|last| (last.updated_at_unix_ms, last.invocation_id.clone()))
                .unzip();
        invocations.shrink_to_fit();
        Ok(LocalPluginHookInvocationPage {
            invocations,
            next_before_updated_at_unix_ms,
            next_before_invocation_id,
        })
    }

    async fn prepare_hook_event(
        &self,
        event: &LocalHookEventSpec,
        now_unix_ms: i64,
    ) -> Result<LocalHookEventRecord, ClientStorageError> {
        validate_event(event)?;
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await?;
        let result = async {
            let existing = sqlx::query(sqlx::AssertSqlSafe(format!(
                "{EVENT_SELECT} WHERE owner_user_id = $1 AND event_type = $2 \
                 AND subject_id = $3 AND sequence = $4"
            )))
            .bind(&event.owner_user_id)
            .bind(&event.event_type)
            .bind(&event.subject_id)
            .bind(i64::try_from(event.sequence).map_err(|_| {
                ClientStorageError::InvalidState("Hook event sequence overflow".to_string())
            })?)
            .fetch_optional(&mut *connection)
            .await
            .db()?;
            if let Some(row) = existing {
                let stored = decode_event(row)?;
                if stored.spec != *event {
                    return Err(ClientStorageError::Conflict(format!(
                        "Hook event identity contains different payload: {}",
                        event.event_id
                    )));
                }
                return Ok(stored);
            }
            sqlx::query(
                "INSERT INTO local_hook_events(\
                 event_id, owner_user_id, event_type, subject_id, sequence, payload_sha256, \
                 payload_json, matcher_value, active_bundle_ids_json, status, \
                 additional_context, created_at_unix_ms, updated_at_unix_ms) \
                 VALUES($1, $2, $3, $4, $5, $6, $7, $8, $9, 'pending', NULL, $10, $11)",
            )
            .bind(&event.event_id)
            .bind(&event.owner_user_id)
            .bind(&event.event_type)
            .bind(&event.subject_id)
            .bind(i64::try_from(event.sequence).map_err(|_| {
                ClientStorageError::InvalidState("Hook event sequence overflow".to_string())
            })?)
            .bind(&event.payload_sha256)
            .bind(&event.payload_json)
            .bind(&event.matcher_value)
            .bind(serde_json::to_string(&event.active_bundle_ids)?)
            .bind(now_unix_ms)
            .bind(now_unix_ms)
            .execute(&mut *connection)
            .await
            .db()?;
            Ok(LocalHookEventRecord {
                spec: event.clone(),
                status: "pending".to_string(),
                additional_context: None,
                created_at_unix_ms: now_unix_ms,
                updated_at_unix_ms: now_unix_ms,
            })
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn begin_hook_invocation(
        &self,
        invocation: &LocalHookInvocationSpec,
        now_unix_ms: i64,
    ) -> Result<LocalHookInvocationRecord, ClientStorageError> {
        validate_invocation(invocation)?;
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await?;
        let result = async {
            let existing = fetch_invocation(&mut connection, &invocation.invocation_id).await?;
            if let Some(existing) = existing {
                if existing.spec != *invocation {
                    return Err(ClientStorageError::Conflict(format!(
                        "Hook invocation identity contains different material: {}",
                        invocation.invocation_id
                    )));
                }
                if existing.status != "running" {
                    return Ok(existing);
                }
                let next_attempt = existing.attempt.checked_add(1).ok_or_else(|| {
                    ClientStorageError::InvalidState("Hook invocation attempt overflow".to_string())
                })?;
                sqlx::query(
                    "UPDATE local_hook_invocations SET attempt = $1, updated_at_unix_ms = $2 \
                     WHERE invocation_id = $3 AND attempt = $4 AND status = 'running'",
                )
                .bind(i64::from(next_attempt))
                .bind(now_unix_ms)
                .bind(&invocation.invocation_id)
                .bind(i64::from(existing.attempt))
                .execute(&mut *connection)
                .await
                .db()?;
                return fetch_invocation(&mut connection, &invocation.invocation_id)
                    .await?
                    .ok_or_else(|| ClientStorageError::NotFound(invocation.invocation_id.clone()));
            }
            let scope = sqlx::query(
                "SELECT e.owner_user_id, COALESCE(payload_field(b.spec_json, '$.plugin_id'), '') \
                 AS plugin_id FROM local_hook_events e LEFT JOIN local_plugin_hook_bundles b \
                 ON b.owner_user_id = e.owner_user_id AND b.bundle_id = $1 WHERE e.event_id = $2",
            )
            .bind(&invocation.bundle_id)
            .bind(&invocation.event_id)
            .fetch_optional(&mut *connection)
            .await
            .db()?;
            let Some(scope) = scope else {
                return Err(missing_event(&mut connection, &invocation.event_id).await);
            };
            let owner_user_id: String = scope.try_get("owner_user_id").db()?;
            let plugin_id: String = scope.try_get("plugin_id").db()?;
            sqlx::query(
                "INSERT INTO local_hook_invocations(\
                 invocation_id, event_id, bundle_id, hook_id, is_async, owner_user_id, plugin_id, \
                 attempt, status, exit_code, timed_out, stdout_sha256, stdout_bytes, stderr_summary, \
                 additional_context, created_at_unix_ms, updated_at_unix_ms) \
                 VALUES($1, $2, $3, $4, $5, $6, $7, 1, 'running', NULL, false, NULL, 0, NULL, NULL, $8, $9)",
            )
            .bind(&invocation.invocation_id)
            .bind(&invocation.event_id)
            .bind(&invocation.bundle_id)
            .bind(&invocation.hook_id)
            .bind(invocation.is_async)
            .bind(owner_user_id)
            .bind(plugin_id)
            .bind(now_unix_ms)
            .bind(now_unix_ms)
            .execute(&mut *connection)
            .await
            .db()?;
            fetch_invocation(&mut connection, &invocation.invocation_id)
                .await?
                .ok_or_else(|| ClientStorageError::NotFound(invocation.invocation_id.clone()))
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn complete_hook_invocation(
        &self,
        invocation_id: &str,
        expected_attempt: u32,
        completion: &LocalHookInvocationCompletion,
        now_unix_ms: i64,
    ) -> Result<LocalHookInvocationRecord, ClientStorageError> {
        validate_completion(completion)?;
        let prepared_blobs = prepare_output_blobs(
            self.hook_output_root.clone(),
            self.hook_output_prefix.clone(),
            invocation_id.to_string(),
            expected_attempt,
            completion.clone(),
            now_unix_ms,
        )
        .await?;
        let mut connection = match self.acquire_write().await.db() {
            Ok(connection) => connection,
            Err(error) => {
                cleanup_created_blobs(&prepared_blobs).await;
                return Err(error);
            }
        };
        if let Err(error) = Self::begin_write(&mut connection).await {
            cleanup_created_blobs(&prepared_blobs).await;
            return Err(error);
        }
        let mut expired_storage_refs = Vec::new();
        let mut blobs_committed = false;
        let result = async {
            let current = fetch_invocation(&mut connection, invocation_id)
                .await?
                .ok_or_else(|| ClientStorageError::NotFound(invocation_id.to_string()))?;
            if current.status != "running" {
                return Ok(current);
            }
            if current.attempt != expected_attempt {
                return Err(ClientStorageError::Conflict(format!(
                    "Hook invocation attempt changed: {invocation_id}"
                )));
            }
            let changed = sqlx::query(
                "UPDATE local_hook_invocations SET status = $1, exit_code = $2, timed_out = $3, \
                 duration_ms = $4, stdout_sha256 = $5, stdout_bytes = $6, stdout_overflow = $7, \
                 stderr_sha256 = $8, stderr_bytes = $9, stderr_overflow = $10, stderr_summary = $11, \
                 additional_context = $12, updated_at_unix_ms = $13 \
                 WHERE invocation_id = $14 AND attempt = $15 AND status = 'running'",
            )
            .bind(&completion.status)
            .bind(completion.exit_code)
            .bind(completion.timed_out)
            .bind(to_i64(completion.duration_ms, "Hook duration")?)
            .bind(&completion.stdout_sha256)
            .bind(to_i64(completion.stdout_bytes, "Hook stdout size")?)
            .bind(completion.stdout_overflow)
            .bind(&completion.stderr_sha256)
            .bind(to_i64(completion.stderr_bytes, "Hook stderr size")?)
            .bind(completion.stderr_overflow)
            .bind(&completion.stderr_summary)
            .bind(&completion.additional_context)
            .bind(now_unix_ms)
            .bind(invocation_id)
            .bind(i64::from(expected_attempt))
            .execute(&mut *connection)
            .await
            .db()?;
            if changed.rows_affected() != 1 {
                return Err(ClientStorageError::Conflict(format!(
                    "Hook invocation changed while completing: {invocation_id}"
                )));
            }
            for prepared in &prepared_blobs {
                sqlx::query(
                    "INSERT INTO local_hook_output_blobs(\
                     blob_id, invocation_id, stream, sha256, byte_count, storage_ref, \
                     expires_at_unix_ms, created_at_unix_ms) VALUES($1, $2, $3, $4, $5, $6, $7, $8)",
                )
                .bind(&prepared.record.blob_id)
                .bind(&prepared.record.invocation_id)
                .bind(&prepared.record.stream)
                .bind(&prepared.record.sha256)
                .bind(to_i64(prepared.record.byte_count, "Hook output blob size")?)
                .bind(&prepared.record.storage_ref)
                .bind(prepared.record.expires_at_unix_ms)
                .bind(prepared.record.created_at_unix_ms)
                .execute(&mut *connection)
                .await
                .db()?;
            }
            blobs_committed = true;
            expired_storage_refs = sqlx::query_scalar(
                "SELECT storage_ref FROM local_hook_output_blobs WHERE expires_at_unix_ms <= $1",
            )
            .bind(now_unix_ms)
            .fetch_all(&mut *connection)
            .await
            .db()?;
            sqlx::query("DELETE FROM local_hook_output_blobs WHERE expires_at_unix_ms <= $1")
                .bind(now_unix_ms)
                .execute(&mut *connection)
                .await
                .db()?;
            fetch_invocation(&mut connection, invocation_id)
                .await?
                .ok_or_else(|| ClientStorageError::NotFound(invocation_id.to_string()))
        }
        .await;
        let result = Self::finish_write(&mut connection, result).await;
        drop(connection);
        if result.is_err() || !blobs_committed {
            cleanup_created_blobs(&prepared_blobs).await;
        } else {
            self.cleanup_expired_blobs(&expired_storage_refs).await;
        }
        result
    }

    async fn list_hook_output_blobs(
        &self,
        invocation_id: &str,
    ) -> Result<Vec<LocalHookOutputBlobRecord>, ClientStorageError> {
        validate_output_identifier("invocation_id", invocation_id)?;
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "{OUTPUT_BLOB_SELECT} WHERE invocation_id = $1 ORDER BY stream"
        )))
        .bind(invocation_id)
        .fetch_all(&self.pool)
        .await
        .db()?
        .into_iter()
        .map(decode_output_blob)
        .collect()
    }

    async fn claim_async_hook_contexts(
        &self,
        owner_user_id: &str,
        session_id: &str,
        delivery_key: &str,
        limit: u32,
        now_unix_ms: i64,
    ) -> Result<Vec<LocalAsyncHookContextRecord>, ClientStorageError> {
        for (name, value) in [
            ("owner_user_id", owner_user_id),
            ("session_id", session_id),
            ("delivery_key", delivery_key),
        ] {
            if value.trim().is_empty() || value.len() > 256 || value.chars().any(char::is_control) {
                return Err(ClientStorageError::InvalidState(format!(
                    "invalid async Hook {name}"
                )));
            }
        }
        if !(1..=256).contains(&limit) || now_unix_ms < 0 {
            return Err(ClientStorageError::InvalidState(
                "invalid async Hook context claim".to_string(),
            ));
        }
        let available: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM local_hook_events e \
             INNER JOIN local_hook_invocations i ON i.event_id = e.event_id \
             WHERE e.owner_user_id = $1 AND CASE WHEN (e.payload_json IS JSON) \
             THEN payload_field(e.payload_json, '$.session_id') END = $2 \
             AND i.is_async = TRUE AND i.status = 'succeeded' \
             AND i.additional_context IS NOT NULL \
             AND (i.async_delivery_key IS NULL OR i.async_delivery_key = $3))",
        )
        .bind(owner_user_id)
        .bind(session_id)
        .bind(delivery_key)
        .fetch_one(&self.pool)
        .await
        .db()?;
        if !available {
            return Ok(Vec::new());
        }
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await?;
        let result = async {
            let rows = sqlx::query(
                "SELECT i.invocation_id, i.event_id, e.event_type, i.bundle_id, i.hook_id, \
                 i.additional_context, i.async_delivery_key \
                 FROM local_hook_invocations i \
                 INNER JOIN local_hook_events e ON e.event_id = i.event_id \
                 WHERE e.owner_user_id = $1 AND CASE WHEN (e.payload_json IS JSON) \
                 THEN payload_field(e.payload_json, '$.session_id') END = $2 \
                 AND i.is_async = TRUE AND i.status = 'succeeded' \
                 AND i.additional_context IS NOT NULL \
                 AND (i.async_delivery_key IS NULL OR i.async_delivery_key = $3) \
                 ORDER BY i.updated_at_unix_ms, i.invocation_id LIMIT $4",
            )
            .bind(owner_user_id)
            .bind(session_id)
            .bind(delivery_key)
            .bind(i64::from(limit))
            .fetch_all(&mut *connection)
            .await
            .db()?;
            let mut contexts = Vec::with_capacity(rows.len());
            for row in rows {
                let invocation_id: String = row.try_get("invocation_id").db()?;
                let existing_key: Option<String> = row.try_get("async_delivery_key").db()?;
                if existing_key.is_none() {
                    let changed = sqlx::query(
                        "UPDATE local_hook_invocations SET async_delivery_key = $1 \
                         WHERE invocation_id = $2 \
                         AND async_delivery_key IS NULL",
                    )
                    .bind(delivery_key)
                    .bind(&invocation_id)
                    .execute(&mut *connection)
                    .await
                    .db()?;
                    if changed.rows_affected() != 1 {
                        return Err(ClientStorageError::Conflict(format!(
                            "async Hook context changed while claiming: {invocation_id}"
                        )));
                    }
                }
                contexts.push(LocalAsyncHookContextRecord {
                    invocation_id,
                    event_id: row.try_get("event_id").db()?,
                    event_type: row.try_get("event_type").db()?,
                    bundle_id: row.try_get("bundle_id").db()?,
                    hook_id: row.try_get("hook_id").db()?,
                    additional_context: row.try_get("additional_context").db()?,
                    async_delivery_key: delivery_key.to_string(),
                });
            }
            Ok(contexts)
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn abandon_running_async_hook_invocations(
        &self,
        owner_user_id: &str,
        now_unix_ms: i64,
    ) -> Result<u64, ClientStorageError> {
        if owner_user_id.trim().is_empty()
            || owner_user_id.len() > 256
            || owner_user_id.chars().any(char::is_control)
            || now_unix_ms < 0
        {
            return Err(ClientStorageError::InvalidState(
                "invalid abandoned async Hook query".to_string(),
            ));
        }
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await?;
        let result = async {
            let result = sqlx::query(
                "UPDATE local_hook_invocations SET status = 'failed', \
                 stderr_summary = 'Host stopped before async Hook completion', \
                 updated_at_unix_ms = $1 WHERE is_async = TRUE AND status = 'running' \
                 AND event_id IN (SELECT event_id FROM local_hook_events WHERE owner_user_id = $2)",
            )
            .bind(now_unix_ms)
            .bind(owner_user_id)
            .execute(&mut *connection)
            .await
            .db()?;
            Ok(result.rows_affected())
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }

    async fn complete_hook_event(
        &self,
        event_id: &str,
        additional_context: Option<&str>,
        now_unix_ms: i64,
    ) -> Result<LocalHookEventRecord, ClientStorageError> {
        if additional_context.map(str::len).unwrap_or(0) > 512 * 1_024 {
            return Err(ClientStorageError::InvalidState(
                "Hook event context exceeds 524288 bytes".to_string(),
            ));
        }
        let mut connection = self.acquire_write().await.db()?;
        Self::begin_write(&mut connection).await?;
        let result = async {
            let existing = fetch_event(&mut connection, event_id).await?;
            if existing.status == "completed" {
                if existing.additional_context.as_deref() != additional_context {
                    return Err(ClientStorageError::Conflict(format!(
                        "Hook event already completed with different context: {event_id}"
                    )));
                }
                return Ok(existing);
            }
            let running: i64 = sqlx::query_scalar(
                "SELECT COUNT(*) FROM local_hook_invocations \
                 WHERE event_id = $1 AND status = 'running' AND is_async = FALSE",
            )
            .bind(event_id)
            .fetch_one(&mut *connection)
            .await
            .db()?;
            if running != 0 {
                return Err(ClientStorageError::Conflict(format!(
                    "Hook event still has running invocations: {event_id}"
                )));
            }
            sqlx::query(
                "UPDATE local_hook_events SET status = 'completed', additional_context = $1, \
                 updated_at_unix_ms = $2 WHERE event_id = $3 AND status = 'pending'",
            )
            .bind(additional_context)
            .bind(now_unix_ms)
            .bind(event_id)
            .execute(&mut *connection)
            .await
            .db()?;
            fetch_event(&mut connection, event_id).await
        }
        .await;
        Self::finish_write(&mut connection, result).await
    }
}

include!("hook_event_store/validation.rs");
include!("hook_event_store/decoding.rs");
include!("hook_event_store/output_blobs.rs");

#[cfg(test)]
mod tests {
    use super::*;
    use chatos_local_agent_ports::{IdempotentCommand, LocalPluginHookBundleStore};
    use chatos_local_agent_protocol::{LocalPluginHookBundleSpec, LocalPluginHookDefinition};

    include!("hook_event_store/tests/fixtures.rs");

    include!("hook_event_store/tests/history.rs");
    include!("hook_event_store/tests/replay.rs");
    include!("hook_event_store/tests/async_context.rs");
    include!("hook_event_store/tests/output_blobs.rs");
}
