// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    tool_store_execution::{tool_batch_continuation, tool_batch_event_payload},
    ClientStorageError, SqliteResultExt,
};
use chatos_local_agent_ports::TaskRunEvidenceSource;
use sqlx::{Row, SqliteConnection};

pub(super) async fn source(
    connection: &mut SqliteConnection,
    owner_user_id: &str,
    run_id: &str,
) -> Result<Option<TaskRunEvidenceSource>, ClientStorageError> {
    let row = sqlx::query(
            "SELECT t.task_id, t.input_json, r.status, r.terminal_outcome_json \
             FROM local_agent_runs r JOIN local_tasks t ON r.owner_entity_id = t.task_id \
             JOIN local_task_graphs g ON g.graph_id = t.graph_id AND g.owner_user_id = r.owner_user_id \
             WHERE r.run_id = ? AND r.owner_user_id = ? AND r.owner_entity_type = 'task'",
        )
        .bind(run_id)
        .bind(owner_user_id)
        .fetch_optional(&mut *connection)
        .await
        .db()?;
    let Some(row) = row else { return Ok(None) };
    let status: String = row.try_get("status").db()?;
    let outcome: Option<String> = row.try_get("terminal_outcome_json").db()?;
    let terminal_outcome: Option<serde_json::Value> =
        outcome.as_deref().map(serde_json::from_str).transpose()?;
    let terminal_batch = if status == "succeeded"
        && terminal_outcome
            .as_ref()
            .is_some_and(|v| v.get("task_acceptance").is_some())
    {
        reported_batch_summary(connection, owner_user_id, run_id).await?
    } else {
        None
    };
    Ok(Some(TaskRunEvidenceSource {
        terminal_batch,
        task_id: row.try_get("task_id").db()?,
        task_input: serde_json::from_str(row.try_get("input_json").db()?)?,
        status: status.parse().map_err(ClientStorageError::InvalidState)?,
        terminal_outcome,
    }))
}

/// A final outcome can close the Run with only a run_succeeded event. Recreate
/// that batch's normal inspector summary without changing the event stream.
async fn reported_batch_summary(
    connection: &mut SqliteConnection,
    owner: &str,
    run_id: &str,
) -> Result<Option<chatos_local_agent_protocol::LocalAgentEventRecord>, ClientStorageError> {
    let row = sqlx::query(
        "SELECT e.cursor, e.event_id, e.created_at_unix_ms,
                json_extract(e.payload_json, '$.batch_id') AS batch_id
         FROM local_agent_events e JOIN local_agent_runs r ON r.run_id = e.run_id
         WHERE e.run_id = ? AND r.owner_user_id = ? AND e.event_type = 'run_succeeded'
           AND json_extract(e.payload_json, '$.source') = 'task_outcome_report'
           AND NOT EXISTS (
               SELECT 1 FROM local_agent_events b
               WHERE b.run_id = e.run_id AND b.event_type = 'tool_batch_completed'
                 AND json_extract(b.payload_json, '$.batch_id') = json_extract(e.payload_json, '$.batch_id')
           )
         ORDER BY e.cursor DESC LIMIT 1",
    )
    .bind(run_id)
    .bind(owner)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(row) = row else { return Ok(None) };
    let Some(batch_id) = row.try_get::<Option<String>, _>("batch_id").db()? else {
        return Ok(None);
    };
    let continuation = tool_batch_continuation(connection, run_id, &batch_id).await?;
    Ok(Some(chatos_local_agent_protocol::LocalAgentEventRecord {
        cursor: row.try_get("cursor").db()?,
        event_id: row.try_get("event_id").db()?,
        created_at_unix_ms: row.try_get("created_at_unix_ms").db()?,
        run_id: run_id.into(),
        event_type: "tool_batch_completed".into(),
        payload: tool_batch_event_payload(&continuation),
    }))
}
