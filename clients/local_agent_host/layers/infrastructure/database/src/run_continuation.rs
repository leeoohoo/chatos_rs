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
         WHERE record.tenant_id = ? ORDER BY ids.key",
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
mod tests {
    use super::*;
    use crate::{IdempotentCommand, LocalAgentRunStore, SqliteClientStorage};
    use chatos_local_agent_protocol::LocalAgentRunStatus;

    fn historical_run() -> LocalAgentRunRecord {
        LocalAgentRunRecord {
            run_id: "run-recover-tools".into(),
            owner_user_id: "user-1".into(),
            owner_entity_type: "conversation_turn".into(),
            owner_entity_id: "turn-1".into(),
            profile_key: "task_execution".into(),
            model_config_ref: "model-1".into(),
            model_config_revision: "revision-1".into(),
            capability_policy_revision: "policy-1".into(),
            input: json!({"message":"write the plan"}),
            status: LocalAgentRunStatus::NeedsReview,
            iteration: 2,
            model_attempt: 1,
            max_iterations: 8,
            version: 4,
            claim_token: None,
            claim_until_unix_ms: None,
            next_attempt_at_unix_ms: None,
            pending_tool_batch: None,
            checkpoint: json!({"response":{"response_output_items":[{
                "type":"function_call",
                "call_id":"call-stage",
                "name":"stage_edit_batch",
                "arguments":"{}"
            }]}}),
            continuation_input: None,
            terminal_outcome: Some(json!({"error":"request exceeds budget"})),
            created_at_unix_ms: 1_000,
            updated_at_unix_ms: 2_000,
        }
    }

    #[test]
    fn resume_is_added_without_replacing_tool_results() {
        let merged = merge_resume_guidance(
            json!({"type":"tool_results", "invocations":[{"call_id":"call-1"}]}),
            &json!({
                "type":"resume",
                "reason":"human retry",
                "input":{"message":"continue", "attachments":[]}
            }),
        )
        .expect("merge");
        assert_eq!(merged["type"], "tool_results");
        assert_eq!(merged["invocations"][0]["call_id"], "call-1");
        assert_eq!(merged["guidance"][0]["message"], "continue");
    }

    #[tokio::test]
    async fn graph_recovery_without_function_calls_keeps_its_original_payload() {
        let storage = SqliteClientStorage::connect_memory()
            .await
            .expect("storage");
        let mut run = historical_run();
        run.status = LocalAgentRunStatus::Succeeded;
        run.checkpoint = json!({"response":{"response_output_items":[]}});
        let requested = json!({"type":"task_graph_recovery", "graph_id":"graph-1"});
        let mut connection = storage.pool.acquire().await.expect("connection");

        assert_eq!(
            for_resume(&mut connection, &run, &requested)
                .await
                .expect("unchanged recovery"),
            requested
        );
    }

    #[tokio::test]
    async fn missing_historical_continuation_is_rebuilt_without_reexecuting_tool() {
        let storage = SqliteClientStorage::connect_memory()
            .await
            .expect("storage");
        let run = historical_run();
        storage
            .create_run(
                &IdempotentCommand {
                    command_id: "create-recovery-run".into(),
                    request_fingerprint: "create-recovery-run".into(),
                    persist_receipt: true,
                },
                &run,
                "event-created",
            )
            .await
            .expect("create run");
        sqlx::query(
            "INSERT INTO local_agent_tool_invocations(\
             invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
             side_effecting, status, result_json, error_text, version, claim_token, \
             claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) \
             VALUES('invocation-stage', ?, 'batch-stage', 'call-stage', \
             'stage_edit_batch', '{}', 1, 'succeeded', ?, NULL, 3, NULL, NULL, 1500, 1600)",
        )
        .bind(&run.run_id)
        .bind(r#"{"changed":true,"path":"plan.md"}"#)
        .execute(&storage.pool)
        .await
        .expect("insert completed invocation");
        let mut connection = storage.pool.acquire().await.expect("connection");
        let recovered = for_resume(
            &mut connection,
            &run,
            &json!({
                "type":"resume",
                "reason":"human_team_run_resume",
                "input":{"message":"continue from saved tool results", "attachments":[]}
            }),
        )
        .await
        .expect("recover continuation");
        assert_eq!(recovered["type"], "tool_results");
        assert_eq!(recovered["batch_id"], "batch-stage");
        assert_eq!(recovered["invocations"].as_array().map(Vec::len), Some(1));
        assert_eq!(recovered["invocations"][0]["call_id"], "call-stage");
        assert_eq!(recovered["invocations"][0]["status"], "succeeded");
        assert_eq!(
            recovered["guidance"][0]["message"],
            "continue from saved tool results"
        );
        drop(connection);
        let invocation_count: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM local_agent_tool_invocations WHERE run_id = ?",
        )
        .bind(&run.run_id)
        .fetch_one(&storage.pool)
        .await
        .expect("count invocations");
        assert_eq!(
            invocation_count, 1,
            "recovery must not execute the tool again"
        );
    }

    #[tokio::test]
    async fn resumed_recovered_batch_preserves_synced_memory_slots_and_guidance() {
        let storage = SqliteClientStorage::connect_memory()
            .await
            .expect("storage");
        let mut run = historical_run();
        let invocations = [
            json!({"invocation_id":"inv-2","call_id":"criterion-2","result":{"accepted":true}}),
            json!({"invocation_id":"inv-3","call_id":"criterion-3","result":{"accepted":true}}),
            json!({"invocation_id":"inv-1","call_id":"criterion-4","result":{"accepted":true}}),
        ];
        run.continuation_input = Some(json!({
            "type":"tool_results",
            "batch_id":"batch-1",
            "invocations":invocations,
            "recovered_from_durable_invocations":true,
            "guidance":[{"message":"plan confirmed"}]
        }));
        let mut connection = storage.pool.acquire().await.expect("connection");
        let requested = json!({"type":"resume","input":{"message":"continue"}});
        let fresh = for_resume(&mut connection, &run, &requested)
            .await
            .expect("canonical order before a Memory write");
        assert_eq!(
            fresh["invocations"],
            json!([invocations[2], invocations[0], invocations[1]])
        );

        for (slot, invocation) in [0, 2, 1].into_iter().enumerate() {
            sqlx::query(
                "INSERT INTO local_memory_outbox(\
                 record_id,tenant_id,source_id,thread_id,payload_json,status,attempt_count,version,created_at_unix_ms,updated_at_unix_ms) \
                 VALUES(?,?,'chatos','thread',?,'synced',1,1,1000,1000)",
            )
            .bind(format!("{}:tool:batch-1:{slot}", run.run_id))
            .bind(&run.owner_user_id)
            .bind(json!({"tool_call_id":invocations[invocation]["call_id"]}).to_string())
            .execute(&mut *connection)
            .await
            .expect("persist existing slot");
        }
        let replay = for_resume(&mut connection, &run, &requested)
            .await
            .expect("restore the already written Memory order");
        assert_eq!(
            replay["invocations"],
            json!([invocations[0], invocations[2], invocations[1]])
        );
        assert_eq!(replay["guidance"][0]["message"], "plan confirmed");
        assert_eq!(replay["guidance"][1]["message"], "continue");

        run.checkpoint = json!({"response":{"response_output_items":invocations.iter()
            .map(|invocation| json!({
                "type":"function_call","name":"todo_acceptance_update","call_id":invocation["call_id"]
            })).collect::<Vec<_>>()}});
        run.terminal_outcome = Some(json!({
            "reason_code":"step_requires_review",
            "error":format!(
                "storage conflict: Memory record id was reused with different content: chatos/{}:tool:batch-1:1",
                run.run_id
            )
        }));
        drop(connection);
        storage
            .create_run(
                &IdempotentCommand {
                    command_id: "create-replay-recovery".into(),
                    request_fingerprint: "create-replay-recovery".into(),
                    persist_receipt: true,
                },
                &run,
                "replay-created",
            )
            .await
            .expect("persist paused run");
        let mut connection = storage.pool.acquire().await.expect("connection");
        sqlx::query("UPDATE local_agent_runs SET continuation_input_json=?, terminal_outcome_json=? WHERE run_id=?")
            .bind(run.continuation_input.as_ref().unwrap().to_string())
            .bind(run.terminal_outcome.as_ref().unwrap().to_string())
            .bind(&run.run_id)
            .execute(&mut *connection).await.expect("persist interrupted continuation");
        sqlx::query("INSERT INTO local_conversations(conversation_id,owner_user_id,title,version,created_at_unix_ms,updated_at_unix_ms) VALUES ('conversation-1','user-1','Team Todo',1,1,1)")
            .execute(&mut *connection).await.expect("original conversation");
        sqlx::query(
            "INSERT INTO local_conversation_turns(turn_id,conversation_id,user_message_id,run_id,status,created_at_unix_ms,updated_at_unix_ms) \
             VALUES('turn-1','conversation-1','message-1',?,'failed',1,1)",
        ).bind(&run.run_id).execute(&mut *connection).await.expect("failed turn");
        for invocation in &invocations {
            sqlx::query(
                "INSERT INTO local_agent_tool_invocations(invocation_id,run_id,batch_id,call_id,tool_name,arguments_json,side_effecting,status,result_json,version,created_at_unix_ms,updated_at_unix_ms) \
                 VALUES(?,?,'batch-1',?,'todo_acceptance_update','{}',1,'succeeded',?,1,1,1)",
            )
            .bind(invocation["invocation_id"].as_str())
            .bind(&run.run_id)
            .bind(invocation["call_id"].as_str())
            .bind(invocation["result"].to_string())
            .execute(&mut *connection).await.expect("durable tool result");
        }
        assert_eq!(
            crate::run_recovery_store::recover_expired_claims(&mut connection, "user-1", 5_000)
                .await
                .expect("auto recover confirmed replay"),
            1
        );
        assert_eq!(
            crate::run_recovery_store::recover_expired_claims(&mut connection, "user-1", 5_001)
                .await
                .expect("no duplicate recovery"),
            0
        );
        let mut recovered = SqliteClientStorage::fetch_run_on(&mut connection, &run.run_id)
            .await
            .expect("read original run")
            .expect("existing run");
        assert_eq!(recovered.status, LocalAgentRunStatus::ContinuationReady);
        bind_memory_records(&mut connection, &mut recovered)
            .await
            .expect("restore legacy identities");
        let recovered = recovered.continuation_input.unwrap();
        assert_eq!(
            recovered["legacy_memory_ids_by_call"]["criterion-4"],
            format!("{}:tool:batch-1:1", run.run_id)
        );
        assert_eq!(recovered["guidance"][0]["message"], "plan confirmed");
    }

    #[tokio::test]
    async fn waiting_user_resume_restores_the_whole_batch_and_replaces_ask_user_output() {
        let storage = SqliteClientStorage::connect_memory()
            .await
            .expect("storage");
        let mut run = historical_run();
        run.status = LocalAgentRunStatus::WaitingUser;
        run.checkpoint = json!({"response":{"response_output_items":[
            {"type":"function_call","call_id":"call-stage","name":"stage_edit_batch","arguments":"{}"},
            {"type":"function_call","call_id":"call-ask","name":"ask_user_prompt_choices","arguments":"{}"}
        ]}});
        storage
            .create_run(
                &IdempotentCommand {
                    command_id: "create-waiting-user-run".into(),
                    request_fingerprint: "create-waiting-user-run".into(),
                    persist_receipt: true,
                },
                &run,
                "event-created",
            )
            .await
            .expect("create run");
        for (invocation_id, call_id, tool_name, result) in [
            (
                "invocation-0-stage",
                "call-stage",
                "stage_edit_batch",
                json!({"changed":true}),
            ),
            (
                "invocation-1-ask",
                "call-ask",
                "ask_user_prompt_choices",
                json!({"prompt":{"title":"Choose"}}),
            ),
        ] {
            sqlx::query(
                "INSERT INTO local_agent_tool_invocations(\
                 invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
                 side_effecting, status, result_json, error_text, version, claim_token, \
                 claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) \
                 VALUES(?, ?, 'batch-mixed', ?, ?, '{}', 1, 'succeeded', ?, NULL, 3, NULL, NULL, 1500, 1600)",
            )
            .bind(invocation_id)
            .bind(&run.run_id)
            .bind(call_id)
            .bind(tool_name)
            .bind(result.to_string())
            .execute(&storage.pool)
            .await
            .expect("insert completed invocation");
        }
        let requested = json!({
            "type":"resume",
            "reason":"ask_user_submitted",
            "input":{
                "source":"ask_user",
                "tool_call_id":"call-ask",
                "values":{"note":""},
                "selection":"yes"
            }
        });
        let mut connection = storage.pool.acquire().await.expect("connection");
        let result = for_resume(&mut connection, &run, &requested)
            .await
            .expect("rebuild interactive resume");
        assert_eq!(result["type"], "tool_results");
        assert_eq!(result["invocations"].as_array().map(Vec::len), Some(2));
        assert_eq!(result["invocations"][0]["call_id"], "call-stage");
        assert_eq!(result["invocations"][0]["result"]["changed"], true);
        assert_eq!(result["invocations"][1]["call_id"], "call-ask");
        assert_eq!(result["invocations"][1]["result"]["selection"], "yes");
        assert_eq!(result["invocations"][1]["result"]["status"], "ok");
    }

    #[tokio::test]
    async fn waiting_plan_guidance_restores_the_saved_plan_output_before_the_message() {
        let storage = SqliteClientStorage::connect_memory()
            .await
            .expect("storage");
        let mut run = historical_run();
        run.status = LocalAgentRunStatus::WaitingUser;
        run.checkpoint = json!({"response":{"response_output_items":[{
            "type":"function_call",
            "call_id":"call-plan",
            "name":"requirement_plan_save",
            "arguments":"{}"
        }]}});
        storage
            .create_run(
                &IdempotentCommand {
                    command_id: "create-waiting-plan-run".into(),
                    request_fingerprint: "create-waiting-plan-run".into(),
                    persist_receipt: true,
                },
                &run,
                "event-created",
            )
            .await
            .expect("create run");
        sqlx::query(
            "INSERT INTO local_agent_tool_invocations(\
             invocation_id, run_id, batch_id, call_id, tool_name, arguments_json, \
             side_effecting, status, result_json, error_text, version, claim_token, \
             claim_until_unix_ms, created_at_unix_ms, updated_at_unix_ms) \
             VALUES('invocation-plan', ?, 'batch-plan', 'call-plan', \
             'requirement_plan_save', '{}', 1, 'succeeded', ?, NULL, 3, NULL, NULL, 1500, 1600)",
        )
        .bind(&run.run_id)
        .bind(r#"{"plan":{"revision":2},"requires_user_confirmation":true}"#)
        .execute(&storage.pool)
        .await
        .expect("insert completed invocation");
        let requested = json!({
            "type":"guidance",
            "guidance":[{"message":"try again", "attachments":[]}]
        });
        let mut connection = storage.pool.acquire().await.expect("connection");

        let result = for_resume(&mut connection, &run, &requested)
            .await
            .expect("rebuild plan continuation");

        assert_eq!(result["type"], "tool_results");
        assert_eq!(result["invocations"][0]["call_id"], "call-plan");
        assert_eq!(result["invocations"][0]["result"]["plan"]["revision"], 2);
        assert_eq!(result["guidance"][0]["message"], "try again");
    }
}
