// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::{HashMap, HashSet};

use sqlx::types::Json;

use super::compact_turns::{extract_turn_id, metadata_is_hidden, metadata_is_session_summary};
use crate::db::Db;
use crate::models::{EngineRecord, TurnRecordSlice};
use crate::repositories::postgres::decode;

/// Compact rows supply pagination, not visibility. One read of the live rows
/// also covers compact turns written before transcript support was introduced.
pub(super) async fn complete_page(
    db: &Db,
    thread: &str,
    tenant: &str,
    source: &str,
    conversation: &str,
    record_type: &str,
    items: &mut Vec<TurnRecordSlice>,
    unavailable: &mut Vec<String>,
) -> Result<(), String> {
    let turn_ids: Vec<_> = items.iter().map(|item| item.turn_id.as_str()).collect();
    let rows = sqlx::query_as::<_, (String, Json<serde_json::Value>)>(
        "SELECT data #>> '{metadata,conversation_turn_id}',data FROM engine_records WHERE tenant_id=$1 AND source_id=$2 AND thread_id=$3 \
         AND (data->'metadata'->>'conversation_id')=$4 AND record_type=$5 AND recall_eligible \
         AND role IN ('user','assistant') AND data #>> '{metadata,conversation_turn_id}'=ANY($6) \
         AND data #>> '{metadata,response_status}' IS DISTINCT FROM 'tool_calls' \
         ORDER BY created_at,id",
    )
    .bind(tenant)
    .bind(source)
    .bind(thread)
    .bind(conversation)
    .bind(record_type)
    .bind(&turn_ids)
    .fetch_all(db)
    .await
    .map_err(|error| error.to_string())?;
    let mut by_turn = HashMap::<String, Vec<EngineRecord>>::new();
    let mut invalid = HashSet::new();
    for (turn, row) in rows {
        // Damage to a non-visible record must not hide a visible Turn.
        let metadata = row.0.get("metadata");
        if metadata_is_hidden(metadata) || metadata_is_session_summary(metadata) {
            continue;
        }
        let Ok(record) = decode::<EngineRecord>(row) else {
            invalid.insert(turn);
            continue;
        };
        if let Some(turn) = extract_turn_id(&record) {
            by_turn.entry(turn.to_owned()).or_default().push(record);
        }
    }
    items.retain_mut(|item| {
        // Do not silently replace an unreadable Turn with a stale compact copy.
        if invalid.contains(&item.turn_id) {
            unavailable.push(item.turn_id.clone());
            return false;
        }
        let Some(mut records) = by_turn.remove(&item.turn_id) else {
            return false;
        };
        let Some(first) = records.iter().position(|record| record.role == "user") else {
            return false;
        };
        item.user_record = records.remove(first);
        // The compact projection may lag a retirement. Never reinsert a
        // cached answer that was absent from the authoritative read.
        item.final_assistant_record = item.final_assistant_record.as_ref().and_then(|last| {
            let index = records
                .iter()
                .position(|r| r.id == last.id && r.role == "assistant")?;
            Some(records.remove(index))
        });
        item.transcript_extras = Some(records);
        true
    });
    Ok(())
}
