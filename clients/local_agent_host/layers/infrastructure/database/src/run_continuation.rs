// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{tool_store_record::decode_invocation, ClientStorageError, SqliteResultExt};
use chatos_local_agent_protocol::{LocalAgentRunRecord, LocalAgentRunStatus};
use serde_json::{json, Value};
use sqlx::SqliteConnection;
use std::collections::{HashMap, HashSet};

/// Preserve an unconsumed tool continuation whenever a Run is resumed. Waiting workflows and
/// older Hosts may have cleared it, so reconstruct it from the durable tool invocations that
/// correspond exactly to the latest checkpoint's function calls.
pub(super) async fn for_resume(
    connection: &mut SqliteConnection,
    run: &LocalAgentRunRecord,
    requested: &Value,
) -> Result<Value, ClientStorageError> {
    let ask_user_resume = run.status == LocalAgentRunStatus::WaitingUser
        && requested.get("reason").and_then(Value::as_str) == Some("ask_user_submitted")
        && requested.pointer("/input/source").and_then(Value::as_str) == Some("ask_user");
    let tool_results = match run.continuation_input.as_ref() {
        Some(existing) if existing.get("type").and_then(Value::as_str) == Some("tool_results") => {
            Some(existing.clone())
        }
        _ => reconstruct_tool_results(connection, run).await?,
    };
    let Some(mut tool_results) = tool_results else {
        return Ok(requested.clone());
    };
    restore_recovered_batch_order(connection, run, &mut tool_results).await?;
    if ask_user_resume {
        apply_ask_user_answer(&mut tool_results, requested)?;
        return Ok(tool_results);
    }
    merge_resume_guidance(tool_results, requested)
}

fn apply_ask_user_answer(
    tool_results: &mut Value,
    requested: &Value,
) -> Result<(), ClientStorageError> {
    let input = requested.get("input").ok_or_else(|| {
        ClientStorageError::InvalidState("Ask User resume requires input".to_string())
    })?;
    let call_id = input
        .get("tool_call_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| {
            ClientStorageError::InvalidState("Ask User resume requires tool_call_id".to_string())
        })?;
    let invocations = tool_results
        .get_mut("invocations")
        .and_then(Value::as_array_mut)
        .ok_or_else(|| {
            ClientStorageError::InvalidState(
                "tool results continuation requires invocations".to_string(),
            )
        })?;
    let invocation = invocations
        .iter_mut()
        .find(|invocation| invocation.get("call_id").and_then(Value::as_str) == Some(call_id))
        .ok_or_else(|| {
            ClientStorageError::InvalidState(format!(
                "Ask User resume call is absent from the latest tool batch: {call_id}"
            ))
        })?;
    let tool_name = invocation
        .get("tool_name")
        .and_then(Value::as_str)
        .unwrap_or_default();
    if !tool_name.starts_with("ask_user_") {
        return Err(ClientStorageError::InvalidState(format!(
            "Ask User resume call does not target an Ask User tool: {call_id}"
        )));
    }
    invocation["status"] = Value::String("succeeded".to_string());
    invocation["result"] = json!({
        "status": "ok",
        "values": input.get("values").cloned().unwrap_or_else(|| json!({})),
        "selection": input.get("selection").cloned().unwrap_or(Value::Null)
    });
    invocation["error"] = Value::Null;
    Ok(())
}

async fn reconstruct_tool_results(
    connection: &mut SqliteConnection,
    run: &LocalAgentRunRecord,
) -> Result<Option<Value>, ClientStorageError> {
    let calls = latest_function_calls(&run.checkpoint);
    if calls.is_empty() {
        return Ok(None);
    }
    let rows = sqlx::query(
        "SELECT invocation_id, run_id, batch_id, call_id, tool_name, execution_route, \
         arguments_json, side_effecting, requires_approval, approval_status, \
         approval_decided_by, approval_reason, approval_decided_at_unix_ms, status, \
         result_json, error_text, version, claim_token, claim_until_unix_ms, \
         created_at_unix_ms, updated_at_unix_ms \
         FROM local_agent_tool_invocations WHERE run_id = ? \
           AND status IN ('succeeded','failed','needs_review') \
         ORDER BY created_at_unix_ms, invocation_id",
    )
    .bind(&run.run_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    let requested_ids = calls
        .iter()
        .map(|(call_id, _)| call_id.as_str())
        .collect::<HashSet<_>>();
    let mut by_call_id = HashMap::new();
    for row in rows {
        let invocation = decode_invocation(row)?;
        if !requested_ids.contains(invocation.call_id.as_str()) {
            continue;
        }
        if by_call_id
            .insert(invocation.call_id.clone(), invocation)
            .is_some()
        {
            // Ambiguous historical data must not be guessed at.
            return Ok(None);
        }
    }
    let mut invocations = Vec::with_capacity(calls.len());
    let mut batch_id = None;
    for (call_id, tool_name) in calls {
        let Some(invocation) = by_call_id.remove(&call_id) else {
            return Ok(None);
        };
        if invocation.tool_name != tool_name {
            return Ok(None);
        }
        if let Some(existing) = batch_id.as_ref() {
            if existing != &invocation.batch_id {
                return Ok(None);
            }
        } else {
            batch_id = Some(invocation.batch_id.clone());
        }
        invocations.push(invocation);
    }
    Ok(Some(json!({
        "type": "tool_results",
        "batch_id": batch_id,
        "invocations": invocations,
        "recovered_from_durable_invocations": true
    })))
}

pub(super) async fn recover_tool_results(
    connection: &mut SqliteConnection,
    run: &LocalAgentRunRecord,
) -> Result<Option<Value>, ClientStorageError> {
    let Some(mut tool_results) = reconstruct_tool_results(connection, run).await? else {
        return Ok(None);
    };
    restore_recovered_batch_order(connection, run, &mut tool_results).await?;
    let Some(requested) = run.continuation_input.as_ref() else {
        return Ok(Some(tool_results));
    };
    let ask_user_resume = requested.get("reason").and_then(Value::as_str)
        == Some("ask_user_submitted")
        && requested.pointer("/input/source").and_then(Value::as_str) == Some("ask_user");
    if ask_user_resume {
        apply_ask_user_answer(&mut tool_results, requested)?;
        return Ok(Some(tool_results));
    }
    match requested.get("type").and_then(Value::as_str) {
        Some("guidance" | "resume" | "task_graph_recovery") => {
            merge_resume_guidance(tool_results, requested).map(Some)
        }
        Some("tool_results") => {
            let Some(guidance) = requested.get("guidance").and_then(Value::as_array) else {
                return Ok(Some(tool_results));
            };
            merge_resume_guidance(
                tool_results,
                &json!({"type":"guidance", "guidance":guidance}),
            )
            .map(Some)
        }
        _ => Ok(None),
    }
}

async fn restore_recovered_batch_order(
    connection: &mut SqliteConnection,
    run: &LocalAgentRunRecord,
    tool_results: &mut Value,
) -> Result<(), ClientStorageError> {
    if tool_results["recovered_from_durable_invocations"].as_bool() != Some(true) {
        return Ok(());
    }
    let batch_id = tool_results["batch_id"].as_str().ok_or_else(|| {
        ClientStorageError::InvalidState("recovered tool results require a batch ID".into())
    })?;
    let prefix = format!("{}:tool:{batch_id}", run.run_id);
    let invocations = tool_results["invocations"].as_array_mut().ok_or_else(|| {
        ClientStorageError::InvalidState("recovered tool results require invocations".into())
    })?;
    // Normal completion orders by invocation_id. Memory keys encode the position
    // in that list, so preserve any positions an older Host has already written.
    invocations.sort_unstable_by(|left, right| {
        left["invocation_id"]
            .as_str()
            .cmp(&right["invocation_id"].as_str())
    });
    if invocations.len() <= 1 {
        return Ok(());
    }
    for (index, _, call_id) in
        legacy_memory_slots(connection, &run.owner_user_id, &prefix, invocations.len()).await?
    {
        let index = index as usize;
        let position = call_id
            .as_deref()
            .and_then(|call_id| {
                invocations[index..]
                    .iter()
                    .position(|invocation| invocation["call_id"].as_str() == Some(call_id))
            })
            .ok_or_else(|| {
                ClientStorageError::Conflict(
                    "existing Memory record does not match the recovered tool batch".into(),
                )
            })?;
        invocations[index..=index + position].rotate_right(1);
    }
    Ok(())
}

async fn legacy_memory_slots(
    connection: &mut SqliteConnection,
    tenant_id: &str,
    prefix: &str,
    count: usize,
) -> Result<Vec<(i64, String, Option<String>)>, ClientStorageError> {
    let record_ids = (0..count)
        .map(|index| format!("{prefix}:{index}"))
        .collect::<Vec<_>>();
    sqlx::query_as(
        "SELECT ids.key, record.record_id, json_extract(record.payload_json, '$.tool_call_id') \
         FROM json_each(?) ids JOIN local_memory_outbox record ON record.record_id = ids.value \
         WHERE record.tenant_id = ? AND json_valid(record.payload_json) ORDER BY ids.key",
    )
    .bind(serde_json::to_string(&record_ids)?)
    .bind(tenant_id)
    .fetch_all(connection)
    .await
    .db()
}

/// Attach legacy keys to the claim delivered to the worker. Newly persisted
/// results derive their keys from the call, independently of array position.
pub(super) async fn bind_memory_records(
    connection: &mut SqliteConnection,
    run: &mut LocalAgentRunRecord,
) -> Result<(), ClientStorageError> {
    let Some(continuation) = run.continuation_input.as_mut() else {
        return Ok(());
    };
    if continuation["type"].as_str() != Some("tool_results") {
        return Ok(());
    }
    let (Some(batch), Some(invocations)) = (
        continuation["batch_id"].as_str(),
        continuation["invocations"].as_array(),
    ) else {
        return Ok(());
    };
    let prefix = format!("{}:tool:{batch}", run.run_id);
    let slots =
        legacy_memory_slots(connection, &run.owner_user_id, &prefix, invocations.len()).await?;
    let calls = invocations
        .iter()
        .filter_map(|row| row["call_id"].as_str())
        .collect::<HashSet<_>>();
    let by_call: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM local_agent_events WHERE run_id = ? \
           AND event_type = 'tool_batch_requested' AND json_extract(payload_json, '$.batch_id') = ? \
           AND json_extract(payload_json, '$.memory_key_by_call') = 1)",
    )
    .bind(&run.run_id)
    .bind(batch)
    .fetch_one(connection)
    .await
    .db()?;
    let mut ids = serde_json::Map::new();
    let mut occupied = HashSet::new();
    for (index, record_id, call_id) in slots {
        let Some(call_id) = call_id.filter(|id| calls.contains(id.as_str())) else {
            continue;
        };
        occupied.insert(index as usize);
        ids.entry(call_id).or_insert(Value::String(record_id));
    }
    if !by_call {
        // Successfully synced outbox rows can be pruned. Historical batches
        // still use their original slot IDs even when those rows are gone.
        let mut unbound = invocations
            .iter()
            .filter(|invocation| {
                invocation["call_id"]
                    .as_str()
                    .is_some_and(|id| !ids.contains_key(id))
            })
            .collect::<Vec<_>>();
        unbound.sort_unstable_by(|left, right| {
            left["invocation_id"]
                .as_str()
                .cmp(&right["invocation_id"].as_str())
        });
        for (invocation, index) in unbound
            .into_iter()
            .zip((0..invocations.len()).filter(|index| !occupied.contains(index)))
        {
            if let Some(call_id) = invocation["call_id"].as_str() {
                ids.insert(call_id.into(), Value::String(format!("{prefix}:{index}")));
            }
        }
    }
    continuation["legacy_memory_ids_by_call"] = Value::Object(ids);
    Ok(())
}

pub(super) async fn repair_interrupted_memory_replay(
    connection: &mut SqliteConnection,
    run: &LocalAgentRunRecord,
) -> Result<Option<Value>, ClientStorageError> {
    let Some(continuation) = run.continuation_input.as_ref() else {
        return Ok(None);
    };
    if continuation["recovered_from_durable_invocations"].as_bool() != Some(true) {
        return Ok(None);
    }
    let (Some(batch), Some(invocations), Some(error)) = (
        continuation["batch_id"].as_str(),
        continuation["invocations"].as_array(),
        run.terminal_outcome
            .as_ref()
            .and_then(|outcome| outcome["error"].as_str()),
    ) else {
        return Ok(None);
    };
    let Some(record) = error
        .strip_prefix("storage conflict: Memory record id was reused with different content: ")
        .and_then(|error| error.rsplit_once('/').map(|(_, record)| record))
    else {
        return Ok(None);
    };
    let prefix = format!("{}:tool:{batch}", run.run_id);
    let Some(failed_index) = record
        .strip_prefix(&prefix)
        .and_then(|suffix| suffix.strip_prefix(':'))
        .and_then(|index| index.parse::<usize>().ok())
    else {
        return Ok(None);
    };
    let stored =
        legacy_memory_slots(connection, &run.owner_user_id, &prefix, invocations.len()).await?;
    let Some((_, _, Some(saved_call))) = stored
        .iter()
        .find(|(index, id, _)| *index as usize == failed_index && id == record)
    else {
        return Ok(None);
    };
    if invocations
        .get(failed_index)
        .and_then(|item| item["call_id"].as_str())
        == Some(saved_call)
    {
        return Ok(None);
    }
    let repaired = match recover_tool_results(connection, run).await {
        Err(ClientStorageError::Conflict(_)) => return Ok(None),
        result => result?,
    };
    Ok(repaired.filter(|repaired| {
        repaired["invocations"]
            .as_array()
            .is_some_and(|invocations| {
                invocations
                    .iter()
                    .all(|item| item["status"].as_str() == Some("succeeded"))
                    && invocations
                        .get(failed_index)
                        .and_then(|item| item["call_id"].as_str())
                        == Some(saved_call)
            })
    }))
}

fn latest_function_calls(checkpoint: &Value) -> Vec<(String, String)> {
    checkpoint
        .pointer("/response/response_output_items")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|item| item.get("type").and_then(Value::as_str) == Some("function_call"))
        .filter_map(|item| {
            let call_id = item.get("call_id")?.as_str()?.trim();
            let tool_name = item.get("name")?.as_str()?.trim();
            (!call_id.is_empty() && !tool_name.is_empty())
                .then(|| (call_id.to_string(), tool_name.to_string()))
        })
        .collect()
}

fn merge_resume_guidance(
    mut tool_results: Value,
    requested: &Value,
) -> Result<Value, ClientStorageError> {
    let Some(object) = tool_results.as_object_mut() else {
        return Err(ClientStorageError::InvalidState(
            "tool results continuation must be an object".to_string(),
        ));
    };
    let mut pending = match requested.get("type").and_then(Value::as_str) {
        Some("guidance") => requested
            .get("guidance")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default(),
        Some("resume") => resume_guidance(requested).into_iter().collect(),
        Some("task_graph_recovery") => vec![json!({
            "message": requested.to_string(),
            "attachments": [],
            "role": "system"
        })],
        _ => return Ok(requested.clone()),
    };
    if pending.is_empty() {
        return Ok(tool_results);
    }
    let guidance = object
        .entry("guidance")
        .or_insert_with(|| Value::Array(Vec::new()))
        .as_array_mut()
        .ok_or_else(|| {
            ClientStorageError::InvalidState(
                "tool results continuation guidance must be an array".to_string(),
            )
        })?;
    guidance.append(&mut pending);
    Ok(tool_results)
}

fn resume_guidance(resume: &Value) -> Option<Value> {
    let input = resume.get("input").cloned().unwrap_or(Value::Null);
    let is_workflow_control = input.get("control_event").is_some();
    let message = input
        .get("message")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|message| !message.is_empty())
        .map(ToOwned::to_owned)
        .or_else(|| {
            (!input.is_null()).then(|| {
                let reason = resume
                    .get("reason")
                    .and_then(Value::as_str)
                    .unwrap_or("resumed");
                format!("Local Agent resumed ({reason}). User input: {input}")
            })
        });
    let attachments = input
        .get("attachments")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    (message.is_some() || !attachments.is_empty()).then(|| {
        let mut item = json!({
            "message": message,
            "attachments": attachments,
            "source": "run_resume"
        });
        if is_workflow_control {
            item["role"] = Value::String("system".into());
        }
        item
    })
}

#[cfg(test)]
mod tests;
