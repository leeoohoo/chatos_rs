// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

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
