// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::{HashMap, HashSet};

use sqlx::types::Json;

use crate::config::AppConfig;
use crate::db::Db;
use crate::models::{
    BatchSyncRecordsRequest, EngineRecord, UpsertRecordInput, UpsertSubjectRequest,
    UpsertThreadRequest,
};
use crate::repositories::postgres::{decode, json, timestamp};
use crate::repositories::{subject_memory_scopes, subjects, threads};
use crate::models::record_summary_policy::classify_record;

use super::common::{
    estimate_pending_record_tokens, estimate_record_summary_tokens, summary_status_is_pending,
};
use super::compact_turns;

#[derive(Debug, Default, Clone, Copy)]
struct SummaryQueueDelta {
    count: i64,
    tokens: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct CompactTurnKey {
    thread_id: String,
    tenant_id: String,
    source_id: String,
    record_type: String,
    turn_id: String,
}

const SERVER_SUMMARY_POLICY_REVISION: &str = "server_authoritative_v1";

pub(crate) async fn reconcile_server_summary_policy(db: &Db) -> Result<(), String> {
    let mut tx = db.begin().await.map_err(|error| error.to_string())?;
    sqlx::query(
        "INSERT INTO engine_record_summary_policy_migrations(policy_revision,status) \
         VALUES($1,'running') ON CONFLICT(policy_revision) DO NOTHING",
    )
    .bind(SERVER_SUMMARY_POLICY_REVISION)
    .execute(&mut *tx)
    .await
    .map_err(|error| error.to_string())?;
    let status = sqlx::query_scalar::<_, String>(
        "SELECT status FROM engine_record_summary_policy_migrations \
         WHERE policy_revision=$1 FOR UPDATE",
    )
    .bind(SERVER_SUMMARY_POLICY_REVISION)
    .fetch_one(&mut *tx)
    .await
    .map_err(|error| error.to_string())?;
    if status == "completed" {
        tx.rollback().await.map_err(|error| error.to_string())?;
        return Ok(());
    }

    let rows = sqlx::query_as::<_, (Json<serde_json::Value>, Option<String>)>(
        "SELECT data,project_partition_key FROM engine_records \
         WHERE recall_eligible AND summary_status IN ('pending','ignored') FOR UPDATE",
    )
    .fetch_all(&mut *tx)
    .await
    .map_err(|error| error.to_string())?;
    let mut changed = 0_i64;
    let mut affected_partitions = HashSet::<(String, String, String, String)>::new();
    let mut terminal_partitions = HashSet::<(String, String, String, String)>::new();
    for (data, partition) in rows {
        let mut record = decode::<EngineRecord>(data)?;
        let policy = classify_record(&record);
        let desired = policy.summary_status();
        let should_change = (record.summary_status == "ignored" && policy.is_terminal())
            || (record.summary_status == "pending" && desired == "ignored");
        let partition_key = partition.map(|partition| {
            (
                record.tenant_id.clone(),
                record.source_id.clone(),
                record.thread_id.clone(),
                partition,
            )
        });
        if policy.is_terminal() && (record.summary_status == "pending" || should_change) {
            if let Some(partition_key) = partition_key.clone() {
                terminal_partitions.insert(partition_key);
            }
        }
        if !should_change {
            continue;
        }
        record.summary_status = desired.to_string();
        record.summary_id = None;
        record.summarized_at = None;
        sqlx::query(
            "UPDATE engine_records SET summary_status=$4,summary_id=NULL, \
             summary_job_run_id=NULL,summary_started_at=NULL,data=$5 \
             WHERE tenant_id=$1 AND source_id=$2 AND id=$3",
        )
        .bind(&record.tenant_id)
        .bind(&record.source_id)
        .bind(&record.id)
        .bind(&record.summary_status)
        .bind(json(&record)?)
        .execute(&mut *tx)
        .await
        .map_err(|error| error.to_string())?;
        if let Some(partition_key) = partition_key {
            affected_partitions.insert(partition_key);
        }
        changed += 1;
    }
    affected_partitions.extend(terminal_partitions.iter().cloned());

    for (tenant_id, source_id, thread_id, partition) in &affected_partitions {
        crate::repositories::thread_partitions::lock_or_create(
            &mut tx,
            tenant_id,
            source_id,
            thread_id,
            partition,
        )
        .await?;
        let pending_rows = sqlx::query_scalar::<_, Json<serde_json::Value>>(
            "SELECT data FROM engine_records WHERE tenant_id=$1 AND source_id=$2 \
             AND thread_id=$3 AND project_partition_key=$4 AND summary_status='pending' \
             AND recall_eligible",
        )
        .bind(tenant_id)
        .bind(source_id)
        .bind(thread_id)
        .bind(partition)
        .fetch_all(&mut *tx)
        .await
        .map_err(|error| error.to_string())?;
        let pending_count = pending_rows.len() as i64;
        let pending_tokens = pending_rows
            .into_iter()
            .map(decode::<EngineRecord>)
            .collect::<Result<Vec<_>, _>>()?
            .iter()
            .map(estimate_pending_record_tokens)
            .sum::<i64>();
        sqlx::query(
            "UPDATE engine_thread_summary_partitions SET pending_record_count=$5, \
             pending_summary_tokens=$6,summary_status=CASE WHEN summary_status='running' \
               THEN summary_status WHEN $5>0 THEN 'pending' ELSE 'idle' END,updated_at=now() \
             WHERE tenant_id=$1 AND source_id=$2 AND thread_id=$3 AND project_partition_key=$4",
        )
        .bind(tenant_id)
        .bind(source_id)
        .bind(thread_id)
        .bind(partition)
        .bind(pending_count)
        .bind(pending_tokens.max(0))
        .execute(&mut *tx)
        .await
        .map_err(|error| error.to_string())?;
    }

    for (tenant_id, source_id, thread_id, partition) in &terminal_partitions {
        if let Some(version) = crate::repositories::thread_partitions::apply_ingest_delta(
            &mut tx,
            tenant_id,
            source_id,
            thread_id,
            partition,
            0,
            0,
            true,
        )
        .await?
        {
            crate::repositories::derived_events::enqueue_thread_summary_request(
                &mut tx,
                tenant_id,
                source_id,
                thread_id,
                partition,
                version,
            )
            .await?;
        }
    }
    sqlx::query(
        "UPDATE engine_record_summary_policy_migrations SET status='completed', \
         changed_record_count=$2,completed_at=now() WHERE policy_revision=$1",
    )
    .bind(SERVER_SUMMARY_POLICY_REVISION)
    .bind(changed)
    .execute(&mut *tx)
    .await
    .map_err(|error| error.to_string())?;
    tx.commit().await.map_err(|error| error.to_string())
}

impl CompactTurnKey {
    fn from_record(record: &EngineRecord) -> Option<Self> {
        compact_turns::extract_turn_id_from_metadata(record.metadata.as_ref()).map(|turn_id| Self {
            thread_id: record.thread_id.clone(),
            tenant_id: record.tenant_id.clone(),
            source_id: record.source_id.clone(),
            record_type: record.record_type.clone(),
            turn_id: turn_id.to_string(),
        })
    }
}

#[cfg(test)]
pub async fn batch_sync_records(
    config: &AppConfig,
    db: &Db,
    thread_id: &str,
    req: &BatchSyncRecordsRequest,
) -> Result<usize, String> {
    batch_sync_records_with_thread(config, db, thread_id, req, None).await
}

pub async fn batch_sync_records_with_thread(
    config: &AppConfig,
    db: &Db,
    thread_id: &str,
    req: &BatchSyncRecordsRequest,
    thread: Option<UpsertThreadRequest>,
) -> Result<usize, String> {
    if thread.is_none() {
        threads::begin_record_sync(
            db,
            &req.tenant_id,
            &req.source_id,
            thread_id,
            config.record_sync_lease_timeout_secs,
        )
        .await?;
    }
    let result = batch_sync_records_inner(config, db, thread_id, req, thread).await;
    let finish = threads::finish_record_sync(db, &req.tenant_id, &req.source_id, thread_id).await;
    match (result, finish) {
        (Ok(value), Ok(())) => Ok(value),
        (Err(error), _) => Err(error),
        (Ok(_), Err(error)) => Err(format!("release record sync lease failed: {error}")),
    }
}

async fn batch_sync_records_inner(
    config: &AppConfig,
    db: &Db,
    thread_id: &str,
    req: &BatchSyncRecordsRequest,
    thread: Option<UpsertThreadRequest>,
) -> Result<usize, String> {
    let project_partition_key = batch_project_partition(req)?;
    let mut tx = db.begin().await.map_err(|e| e.to_string())?;
    let ensured_thread = if let Some(thread) = thread {
        if thread.tenant_id != req.tenant_id || thread.source_id != req.source_id {
            return Err("batch thread identity does not match record scope".to_string());
        }
        let thread =
            threads::ensure_thread_for_record_ingest_in_transaction(&mut tx, thread_id, thread)
                .await?;
        subject_memory_scopes::validate_thread_project_partition(
            &thread,
            project_partition_key.as_str(),
        )?;
        threads::begin_record_sync_in_transaction(
            &mut tx,
            &req.tenant_id,
            &req.source_id,
            thread_id,
            config.record_sync_lease_timeout_secs,
        )
        .await?;
        Some(thread)
    } else {
        None
    };
    crate::repositories::thread_partitions::lock_or_create(
        &mut tx,
        &req.tenant_id,
        &req.source_id,
        thread_id,
        project_partition_key.as_str(),
    )
    .await?;
    let mut inserted = 0usize;
    let mut inserted_terminal = false;
    let mut delta = SummaryQueueDelta::default();
    let mut keys = HashSet::new();
    let mut project_identities = HashMap::<String, Option<String>>::new();
    for input in &req.records {
        let previous=sqlx::query_as::<_,(Json<serde_json::Value>,Option<String>)>(
            "SELECT data,project_partition_key FROM engine_records WHERE tenant_id=$1 AND source_id=$2 AND thread_id=$3 AND id=$4 FOR UPDATE"
        ).bind(&req.tenant_id).bind(&req.source_id).bind(thread_id).bind(&input.id)
          .fetch_optional(&mut *tx).await.map_err(|e|e.to_string())?;
        let (previous, previous_partition) = match previous {
            Some((data, partition)) => (Some(decode::<EngineRecord>(data)?), partition),
            None => (None, None),
        };
        let mut record = make_record(thread_id, &req.tenant_id, &req.source_id, input.clone());
        let summary_policy = classify_record(&record);
        record.summary_status = summary_policy.summary_status().to_string();
        if let Some(previous) = previous.as_ref() {
            // A durable client may replay a committed batch after losing the HTTP response.
            // Summary lifecycle belongs to Memory Engine and must never be reset by that replay.
            record.summary_status = previous.summary_status.clone();
            record.summary_id = previous.summary_id.clone();
            record.summarized_at = previous.summarized_at.clone();
        }
        ensure_idempotent_record_replay(
            previous.as_ref(),
            previous_partition.as_deref(),
            &record,
            project_partition_key.as_str(),
        )?;
        if let Some((project_subject_id, project_name)) = record_project_identity(&record)? {
            let stored_name = project_identities.entry(project_subject_id).or_default();
            if project_name.is_some() {
                *stored_name = project_name;
            }
        }
        inserted += usize::from(previous.is_none());
        inserted_terminal |= previous.is_none() && summary_policy.is_terminal();
        merge_delta(&mut delta, previous.as_ref(), &record);
        if let Some(key) = CompactTurnKey::from_record(&record) {
            keys.insert(key);
        }
        if let Some(key) = previous.as_ref().and_then(CompactTurnKey::from_record) {
            keys.insert(key);
        }
        upsert_record_row_with_partition(&mut tx, &record, Some(project_partition_key.as_str()))
            .await?;
    }
    let partition_dispatch_version = crate::repositories::thread_partitions::apply_ingest_delta(
        &mut tx,
        &req.tenant_id,
        &req.source_id,
        thread_id,
        project_partition_key.as_str(),
        delta.count,
        delta.tokens,
        inserted_terminal,
    )
    .await?;
    if let Some(version) = partition_dispatch_version {
        crate::repositories::derived_events::enqueue_thread_summary_request(
            &mut tx,
            &req.tenant_id,
            &req.source_id,
            thread_id,
            project_partition_key.as_str(),
            version,
        )
        .await?;
    }
    tx.commit().await.map_err(|e| e.to_string())?;
    if let Some(thread) = ensured_thread.as_ref() {
        subject_memory_scopes::ensure_thread_identity_scopes(db, thread).await?;
    }
    for (project_subject_id, project_name) in project_identities {
        subject_memory_scopes::ensure_project_identity_scope(
            db,
            req.tenant_id.as_str(),
            req.source_id.as_str(),
            project_subject_id.as_str(),
        )
        .await?;
        if let Some(project_name) = project_name {
            subjects::upsert_subject(
                db,
                project_subject_id.as_str(),
                UpsertSubjectRequest {
                    tenant_id: req.tenant_id.clone(),
                    source_id: req.source_id.clone(),
                    subject_type: "project".to_string(),
                    display_name: Some(project_name),
                    attributes: None,
                    status: Some("active".to_string()),
                },
            )
            .await?;
        }
    }
    for key in keys {
        compact_turns::rebuild_compact_turn(
            db,
            &key.thread_id,
            &key.tenant_id,
            &key.source_id,
            &key.record_type,
            &key.turn_id,
        )
        .await?;
    }
    Ok(inserted)
}

fn batch_project_partition(req: &BatchSyncRecordsRequest) -> Result<String, String> {
    let partition = normalize_project_partition(req.project_partition_key.as_str())?;
    for record in &req.records {
        if let Some(declared) = record
            .metadata
            .as_ref()
            .and_then(|metadata| metadata.get("memory_project_id"))
            .filter(|value| !value.is_null())
        {
            let declared = declared
                .as_str()
                .ok_or_else(|| "record memory_project_id must be a string".to_string())?;
            if normalize_project_partition(declared)? != partition {
                return Err(
                    "record metadata project identity does not match verified partition"
                        .to_string(),
                );
            }
        }
    }
    Ok(partition)
}

fn normalize_project_partition(project_id: &str) -> Result<String, String> {
    let project_id = project_id.trim();
    if project_id == "__none__" || project_id.is_empty() {
        return Ok("__none__".to_string());
    }
    let normalized = project_id.strip_prefix("project:").unwrap_or(project_id);
    if normalized.is_empty() || normalized.chars().any(char::is_control) {
        return Err("record memory_project_id is invalid".to_string());
    }
    Ok(format!("project:{normalized}"))
}

fn ensure_idempotent_record_replay(
    previous: Option<&EngineRecord>,
    previous_partition: Option<&str>,
    next: &EngineRecord,
    next_partition: &str,
) -> Result<(), String> {
    let Some(previous) = previous else {
        return Ok(());
    };
    let previous_partition = previous_partition
        .ok_or_else(|| "committed record is missing its canonical project partition".to_string())?;
    if previous_partition != next_partition {
        return Err("record replay cannot change project_partition_key".to_string());
    }
    if previous.external_record_id != next.external_record_id
        || previous.role != next.role
        || previous.record_type != next.record_type
        || previous.content != next.content
        || previous.structured_payload != next.structured_payload
        || previous.metadata != next.metadata
        || previous.created_at != next.created_at
    {
        return Err(
            "record replay content identity does not match the committed record".to_string(),
        );
    }
    Ok(())
}

fn record_project_identity(
    record: &EngineRecord,
) -> Result<Option<(String, Option<String>)>, String> {
    let Some(metadata) = record.metadata.as_ref() else {
        return Ok(None);
    };
    let Some(project_id) = metadata
        .get("memory_project_id")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
    else {
        return Ok(None);
    };
    let project_subject_id = if project_id.starts_with("project:") {
        project_id.to_string()
    } else {
        format!("project:{project_id}")
    };
    let project_name = match metadata.get("project_name") {
        None | Some(serde_json::Value::Null) => None,
        Some(serde_json::Value::String(value)) => {
            let value = value.trim();
            if value.is_empty()
                || value.chars().count() > 240
                || value.chars().any(char::is_control)
            {
                return Err("record project_name must be 1..=240 printable characters".to_string());
            }
            Some(value.to_string())
        }
        Some(_) => return Err("record project_name must be a string".to_string()),
    };
    Ok(Some((project_subject_id, project_name)))
}

#[cfg(test)]
pub(crate) async fn upsert_record_row(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    record: &EngineRecord,
) -> Result<(), String> {
    upsert_record_row_with_partition(tx, record, None).await
}

async fn upsert_record_row_with_partition(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    record: &EngineRecord,
    project_partition_key: Option<&str>,
) -> Result<(), String> {
    let result = sqlx::query(
        "INSERT INTO engine_records(id,thread_id,tenant_id,source_id,external_record_id,role,record_type,summary_status,summary_id,created_at,data,project_partition_key) \
         SELECT $1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12 \
         WHERE EXISTS(SELECT 1 FROM engine_threads \
         WHERE id=$2 AND tenant_id=$3 AND source_id=$4) \
         ON CONFLICT(tenant_id,source_id,id) DO UPDATE SET \
         external_record_id=EXCLUDED.external_record_id,role=EXCLUDED.role,record_type=EXCLUDED.record_type, \
         summary_status=EXCLUDED.summary_status,summary_id=EXCLUDED.summary_id,created_at=EXCLUDED.created_at,data=EXCLUDED.data, \
         project_partition_key=COALESCE(engine_records.project_partition_key,EXCLUDED.project_partition_key) \
         WHERE engine_records.thread_id=EXCLUDED.thread_id AND (EXCLUDED.project_partition_key IS NULL \
           OR engine_records.project_partition_key IS NULL \
           OR engine_records.project_partition_key=EXCLUDED.project_partition_key)",
    )
    .bind(&record.id)
    .bind(&record.thread_id)
    .bind(&record.tenant_id)
    .bind(&record.source_id)
    .bind(&record.external_record_id)
    .bind(&record.role)
    .bind(&record.record_type)
    .bind(&record.summary_status)
    .bind(&record.summary_id)
    .bind(timestamp(&record.created_at)?)
    .bind(json(record)?)
    .bind(project_partition_key)
    .execute(&mut **tx)
    .await
    .map_err(|error| error.to_string())?;
    if result.rows_affected() == 0 {
        return Err(
            "record id is already owned by another thread in this tenant/source scope, or the thread scope does not exist"
                .to_string(),
        );
    }
    Ok(())
}

fn make_record(
    thread_id: &str,
    tenant_id: &str,
    source_id: &str,
    input: UpsertRecordInput,
) -> EngineRecord {
    EngineRecord {
        id: input.id,
        thread_id: thread_id.to_string(),
        tenant_id: tenant_id.to_string(),
        source_id: source_id.to_string(),
        external_record_id: input.external_record_id,
        role: input.role,
        record_type: input.record_type,
        content: input.content,
        structured_payload: input.structured_payload,
        metadata: input.metadata,
        summary_status: "pending".to_string(),
        summary_id: None,
        summarized_at: None,
        created_at: input.created_at,
    }
}

fn merge_delta(
    delta: &mut SummaryQueueDelta,
    previous: Option<&EngineRecord>,
    next: &EngineRecord,
) {
    let old_pending = previous
        .map(|r| summary_status_is_pending(Some(&r.summary_status)))
        .unwrap_or(false);
    let new_pending = summary_status_is_pending(Some(&next.summary_status));
    let old_tokens = previous
        .filter(|_| old_pending)
        .map(estimate_pending_record_tokens)
        .unwrap_or(0);
    let new_tokens = if new_pending {
        estimate_record_summary_tokens(
            &next.created_at,
            &next.role,
            &next.content,
            next.structured_payload.as_ref(),
            next.metadata.as_ref(),
        )
    } else {
        0
    };
    delta.count += i64::from(new_pending) - i64::from(old_pending);
    delta.tokens += new_tokens - old_tokens;
}

pub async fn delete_records_by_thread(
    db: &Db,
    thread_id: &str,
    tenant_id: &str,
    source_id: &str,
    record_type: Option<&str>,
) -> Result<i64, String> {
    let normalized = record_type.map(str::trim).filter(|v| !v.is_empty());
    let mut sql = "SELECT data,project_partition_key FROM engine_records \
                   WHERE tenant_id=$1 AND source_id=$2 AND thread_id=$3 AND recall_eligible"
        .to_string();
    if normalized.is_some() {
        sql.push_str(" AND record_type=$4");
    }
    sql.push_str(" FOR UPDATE");
    let mut tx = db.begin().await.map_err(|error| error.to_string())?;
    let mut query =
        sqlx::query_as::<_, (Json<serde_json::Value>, Option<String>)>(sqlx::AssertSqlSafe(sql))
            .bind(tenant_id)
            .bind(source_id)
            .bind(thread_id);
    if let Some(value) = normalized {
        query = query.bind(value);
    }
    let rows = query
        .fetch_all(&mut *tx)
        .await
        .map_err(|error| error.to_string())?;
    let now = crate::models::now_rfc3339();
    let mut partition_deltas = HashMap::<String, SummaryQueueDelta>::new();
    for (data, stored_partition) in &rows {
        let mut record = decode::<EngineRecord>(data.clone())?;
        let partition = stored_partition.clone().ok_or_else(|| {
            "stored record is missing its canonical project partition".to_string()
        })?;
        if summary_status_is_pending(Some(&record.summary_status)) {
            let delta = partition_deltas.entry(partition).or_default();
            delta.count -= 1;
            delta.tokens -= estimate_pending_record_tokens(&record);
        }
        record.summary_status = "retired".to_string();
        sqlx::query(
            "UPDATE engine_records SET recall_eligible=false,retired_at=$4, \
             retired_reason='business_delete',summary_status='retired',data=$5 \
             WHERE tenant_id=$1 AND source_id=$2 AND id=$3 AND recall_eligible",
        )
        .bind(tenant_id)
        .bind(source_id)
        .bind(&record.id)
        .bind(timestamp(&now)?)
        .bind(json(&record)?)
        .execute(&mut *tx)
        .await
        .map_err(|error| error.to_string())?;
        sqlx::query(
            "UPDATE engine_summary_record_coverage SET status='retired',retired_at=$4, \
             retired_reason='source_record_retired' WHERE tenant_id=$1 AND source_id=$2 \
             AND record_id=$3 AND status='active'",
        )
        .bind(tenant_id)
        .bind(source_id)
        .bind(&record.id)
        .bind(timestamp(&now)?)
        .execute(&mut *tx)
        .await
        .map_err(|error| error.to_string())?;
    }
    for (partition, delta) in partition_deltas {
        crate::repositories::thread_partitions::lock_or_create(
            &mut tx,
            tenant_id,
            source_id,
            thread_id,
            partition.as_str(),
        )
        .await?;
        crate::repositories::thread_partitions::apply_ingest_delta(
            &mut tx,
            tenant_id,
            source_id,
            thread_id,
            partition.as_str(),
            delta.count,
            delta.tokens,
            false,
        )
        .await?;
    }
    tx.commit().await.map_err(|error| error.to_string())?;
    compact_turns::delete_compact_turns_by_thread(db, thread_id, tenant_id, source_id, record_type)
        .await?;
    Ok(rows.len() as i64)
}

pub async fn delete_record_by_id(
    db: &Db,
    record_id: &str,
    tenant_id: &str,
    source_id: &str,
    thread_id: Option<&str>,
) -> Result<bool, String> {
    let normalized = thread_id.map(str::trim).filter(|v| !v.is_empty());
    let sql = if normalized.is_some() {
        "SELECT data,project_partition_key FROM engine_records WHERE id=$1 AND tenant_id=$2 \
         AND source_id=$3 AND thread_id=$4 AND recall_eligible FOR UPDATE"
    } else {
        "SELECT data,project_partition_key FROM engine_records WHERE id=$1 AND tenant_id=$2 \
         AND source_id=$3 AND recall_eligible FOR UPDATE"
    };
    let mut tx = db.begin().await.map_err(|error| error.to_string())?;
    let mut query = sqlx::query_as::<_, (Json<serde_json::Value>, Option<String>)>(sql)
        .bind(record_id)
        .bind(tenant_id)
        .bind(source_id);
    if let Some(value) = normalized {
        query = query.bind(value);
    }
    let selected = query
        .fetch_optional(&mut *tx)
        .await
        .map_err(|error| error.to_string())?;
    let Some((data, stored_partition)) = selected else {
        tx.rollback().await.map_err(|error| error.to_string())?;
        return Ok(false);
    };
    let mut record = decode::<EngineRecord>(data)?;
    let partition = stored_partition
        .ok_or_else(|| "stored record is missing its canonical project partition".to_string())?;
    let was_pending = summary_status_is_pending(Some(&record.summary_status));
    let pending_tokens = was_pending.then(|| estimate_pending_record_tokens(&record));
    let now = crate::models::now_rfc3339();
    record.summary_status = "retired".to_string();
    sqlx::query(
        "UPDATE engine_records SET recall_eligible=false,retired_at=$4, \
         retired_reason='business_delete',summary_status='retired',data=$5 \
         WHERE tenant_id=$1 AND source_id=$2 AND id=$3 AND recall_eligible",
    )
    .bind(tenant_id)
    .bind(source_id)
    .bind(record_id)
    .bind(timestamp(&now)?)
    .bind(json(&record)?)
    .execute(&mut *tx)
    .await
    .map_err(|error| error.to_string())?;
    sqlx::query(
        "UPDATE engine_summary_record_coverage SET status='retired',retired_at=$4, \
         retired_reason='source_record_retired' WHERE tenant_id=$1 AND source_id=$2 \
         AND record_id=$3 AND status='active'",
    )
    .bind(tenant_id)
    .bind(source_id)
    .bind(record_id)
    .bind(timestamp(&now)?)
    .execute(&mut *tx)
    .await
    .map_err(|error| error.to_string())?;
    if let Some(pending_tokens) = pending_tokens {
        crate::repositories::thread_partitions::lock_or_create(
            &mut tx,
            tenant_id,
            source_id,
            &record.thread_id,
            partition.as_str(),
        )
        .await?;
        crate::repositories::thread_partitions::apply_ingest_delta(
            &mut tx,
            tenant_id,
            source_id,
            &record.thread_id,
            partition.as_str(),
            -1,
            -pending_tokens,
            false,
        )
        .await?;
    }
    tx.commit().await.map_err(|error| error.to_string())?;
    {
        compact_turns::rebuild_compact_turn_for_record(
            db,
            &record.thread_id,
            &record.tenant_id,
            &record.source_id,
            &record.record_type,
            record.metadata.as_ref(),
        )
        .await?;
    }
    Ok(true)
}

#[cfg(test)]
mod project_identity_tests {
    use super::record_project_identity;
    use crate::models::EngineRecord;

    fn record(metadata: serde_json::Value) -> EngineRecord {
        EngineRecord {
            id: "record-1".to_string(),
            thread_id: "thread-1".to_string(),
            tenant_id: "tenant-1".to_string(),
            source_id: "chatos".to_string(),
            external_record_id: None,
            role: "user".to_string(),
            record_type: "message".to_string(),
            content: "hello".to_string(),
            structured_payload: None,
            metadata: Some(metadata),
            summary_status: "pending".to_string(),
            summary_id: None,
            summarized_at: None,
            created_at: "2026-11-05T00:00:00Z".to_string(),
        }
    }

    #[test]
    fn project_identity_keeps_the_application_display_name() {
        let identity = record_project_identity(&record(serde_json::json!({
            "memory_project_id": "project-1",
            "project_name": " 红果逆向 ",
        })))
        .expect("valid project identity")
        .expect("project identity");

        assert_eq!(identity.0, "project:project-1");
        assert_eq!(identity.1.as_deref(), Some("红果逆向"));
    }

    #[test]
    fn project_identity_rejects_non_string_display_names() {
        assert!(record_project_identity(&record(serde_json::json!({
            "memory_project_id": "project-1",
            "project_name": 42,
        })))
        .is_err());
    }

}
