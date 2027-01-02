// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    task_graph_store::fetch_graph, ClientStorageError, IdempotentCommand, PgResultExt,
    PostgresClientStorage,
};
use chatos_local_agent_protocol::{GuideTaskCommand, LocalAgentToolStatus, LocalTaskGraph};
use serde_json::json;
use sha2::{Digest, Sha256};
use sqlx::PgConnection;

/// Called under the Host write lock, serialized with claims, commits and cancellation.
/// Store separately from pending tool results, which replace continuation_input_json.
pub(super) async fn queue(
    connection: &mut PgConnection,
    command: &IdempotentCommand,
    update: &GuideTaskCommand,
    now: i64,
) -> Result<LocalTaskGraph, ClientStorageError> {
    if let Some(replay) = PostgresClientStorage::replay(connection, command).await? {
        return Ok(replay);
    }
    update
        .validate()
        .map_err(ClientStorageError::InvalidState)?;
    let work = if update.also.is_empty() {
        None
    } else {
        Some(
            sqlx::query_scalar::<_, String>(
                "SELECT payload_field(input_json,'$.agent_work.work_ref') FROM local_tasks
             WHERE task_id=$1 AND payload_field(input_json,'$.agent_work.work_ref') IS NOT NULL",
            )
            .bind(&update.task_id)
            .fetch_optional(&mut *connection)
            .await
            .db()?
            .ok_or_else(|| ClientStorageError::Conflict("missing work binding".into()))?,
        )
    };
    enqueue(connection, update, work.as_deref(), now).await?;
    for target in &update.also {
        enqueue(connection, &update.for_target(target), work.as_deref(), now).await?;
    }
    let graph = fetch_graph(connection, &update.graph_id)
        .await
        .db()?
        .ok_or_else(|| ClientStorageError::NotFound(update.graph_id.clone()))?;
    PostgresClientStorage::record_receipt(connection, command, &graph, now)
        .await
        .db()?;
    Ok(graph)
}

pub(super) async fn enqueue(
    connection: &mut PgConnection,
    update: &GuideTaskCommand,
    work: Option<&str>,
    now: i64,
) -> Result<(), ClientStorageError> {
    let status: String = sqlx::query_scalar(
        "SELECT COALESCE(r.status,'unstarted') FROM local_tasks t
         JOIN local_task_graphs g ON g.graph_id = t.graph_id
         LEFT JOIN local_agent_runs r ON r.run_id = t.active_run_id AND r.owner_user_id = g.owner_user_id
           AND r.owner_entity_type = 'task' AND r.owner_entity_id = t.task_id
         WHERE g.owner_user_id = $1 AND g.graph_id = $2 AND g.source_entity_type = 'agent_direct_message'
           AND t.task_id = $3 AND t.version = $4 AND t.profile_key='task_execution'
           AND g.source_entity_id = $6 AND payload_field(t.input_json, '$.agent_direct_message_id') = $6
           AND payload_field(t.input_json, '$.agent_direct_room_id') = $7
           AND payload_field(t.input_json, '$.agent_id') = $8
           AND ($9::text IS NULL OR payload_field(t.input_json,'$.agent_work.work_ref')=$9)
           AND ((t.active_run_id IS NULL AND t.status IN ('ready','pending') AND $5='')
            OR (r.run_id = $5 AND r.profile_key = 'task_execution' AND t.status IN ('running','ready')
           AND r.status IN ('queued','model_ready','model_running','waiting_tool_result',
                            'continuation_ready','retry_scheduled')
           AND (r.status = 'model_running' OR r.iteration < r.max_iterations)))",
    )
    .bind(&update.owner_user_id)
    .bind(&update.graph_id)
    .bind(&update.task_id)
    .bind(update.expected_version as i64)
    .bind(&update.run_id)
    .bind(&update.source_message_id)
    .bind(&update.room_id)
    .bind(&update.agent_id)
    .bind(work)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .ok_or_else(|| ClientStorageError::Conflict("task attempt or scope changed".into()))?;

    // Different model tool calls can repeat the same update, even with fresh IPC IDs.
    let instruction = update.instruction.trim();
    let digest = Sha256::digest(serde_json::to_vec(&(
        &update.task_id,
        &update.message_id,
        instruction,
    ))?);
    let key = format!("{digest:x}");
    let id = format!("task-guidance-{}-{key}", update.run_id);
    let mut payload = json!({"message_id": update.message_id, "message": instruction});
    if let Some(source) = &update.source {
        // IPC retries can arrive after a later correction on the very same
        // attempt. Task version alone does not order two different messages.
        if let Some(order) = update.source_order {
            let newer: bool = sqlx::query_scalar(
                "SELECT EXISTS(SELECT 1 FROM local_task_work_updates
                 WHERE task_id=$1 AND source_order > $2)",
            )
            .bind(&update.task_id)
            .bind(order)
            .fetch_one(&mut *connection)
            .await
            .db()?;
            if newer {
                return Err(ClientStorageError::Conflict(
                    "superseded task update".into(),
                ));
            }
        }
        // A manager can add several different notes for one chat turn.
        // Each note is useful, but the sender spoke only once.
        let sent: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM local_task_work_updates WHERE task_id = $1
             AND payload_json::json ->> 'message_id' = $2 AND payload_json::json -> 'source' IS NOT NULL)",
        )
        .bind(&update.task_id)
        .bind(&update.message_id)
        .fetch_one(&mut *connection)
        .await
        .db()?;
        if !sent {
            payload["source"] = json!(source);
        }
    }
    if status == "unstarted" || payload.get("source").is_some() {
        sqlx::query(
            "INSERT INTO local_task_work_updates(task_id,update_id,payload_json,created_at_unix_ms,queued,source_order)
             VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT DO NOTHING"
        ).bind(&update.task_id).bind(&key).bind(payload.to_string()).bind(now)
         .bind(status == "unstarted").bind(update.source_order).execute(&mut *connection).await.db()?;
        if status == "unstarted" {
            return Ok(());
        }
    }
    let inserted = sqlx::query(
        "INSERT INTO local_task_guidance(run_id, guidance_id, payload_json, created_at_unix_ms, previous_tool_order)
         SELECT $1,$2,$3,$4,COALESCE(max(insertion_order),0)
         FROM local_agent_tool_invocations WHERE run_id = $1
         ON CONFLICT DO NOTHING",
    )
    .bind(&update.run_id)
    .bind(&id)
    .bind(payload.to_string())
    .bind(now)
    .execute(&mut *connection)
    .await
    .db()?;
    if inserted.rows_affected() == 1 {
        if status == "waiting_tool_result" && update.source.is_some() {
            retire_unclaimed(connection, &update.run_id, &id, now).await?;
        }
        if status == "model_running" {
            // Only an uncommitted model step can be superseded. Return its iteration
            // and invalidate both the claim and cached response, including on the last step.
            sqlx::query(
                "UPDATE local_agent_runs SET status = 'continuation_ready', version = version + 1,
                 iteration = greatest(0,iteration - 1), claim_token = NULL, claim_until_unix_ms = NULL,
                 updated_at_unix_ms = $2 WHERE run_id = $1 AND status = 'model_running'",
            )
            .bind(&update.run_id)
            .bind(now)
            .execute(&mut *connection)
            .await
            .db()?;
            sqlx::query("DELETE FROM local_agent_model_steps WHERE run_id = $1")
                .bind(&update.run_id)
                .execute(&mut *connection)
                .await
                .db()?;
        }
        PostgresClientStorage::insert_event(
            connection,
            &id,
            &update.run_id,
            "task_guidance_queued",
            &json!({"message_id": update.message_id, "task_id": update.task_id}),
            now,
        )
        .await?;
    }
    Ok(())
}

pub(super) async fn bind_queued(
    connection: &mut PgConnection,
    task: &str,
    run: &str,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "INSERT INTO local_task_guidance(run_id,guidance_id,payload_json,created_at_unix_ms,previous_tool_order)
         SELECT $1,'task-guidance-' || $1 || '-' || update_id,
                CASE WHEN queued THEN payload_json
                     ELSE jsonb_set(payload_json::jsonb,'{message}',payload_json::jsonb #> '{source,content}')::text
                END,created_at_unix_ms,0
         FROM local_task_work_updates WHERE task_id=$2 AND (queued OR payload_json::json -> 'source' IS NOT NULL)
         ORDER BY insertion_order ON CONFLICT DO NOTHING"
    ).bind(run).bind(task).execute(&mut *connection).await.db()?;
    sqlx::query("UPDATE local_task_work_updates SET queued=false WHERE task_id=$1 AND queued")
        .bind(task)
        .execute(&mut *connection)
        .await
        .db()?;
    Ok(())
}

/// A compacted provider checkpoint can omit messages already acknowledged by
/// the queue. Recover only the original sources for this attempt, never tool output.
pub(super) async fn restore_sources(
    connection: &mut PgConnection,
    run: &mut chatos_local_agent_protocol::LocalAgentRunRecord,
) -> Result<(), ClientStorageError> {
    if run.owner_entity_type != "task" || !run.input["agent_direct_message_id"].is_string() {
        return Ok(());
    }
    let compacted = [
        "/retry_input_items",
        "/response/request_input_items",
        "/response/response_output_items",
    ]
    .iter()
    .any(|path| {
        run.checkpoint
            .pointer(path)
            .and_then(serde_json::Value::as_array)
            .is_some_and(|items| items.iter().any(|i| i["type"] == "compaction"))
    });
    if !compacted {
        return Ok(());
    }
    let rows = sqlx::query_scalar::<_, String>(
        "SELECT (payload_json::json -> 'source')::text FROM local_task_guidance
         WHERE run_id=$1 AND delivered_run_version IS NOT NULL AND payload_json::json -> 'source' IS NOT NULL
         ORDER BY insertion_order"
    ).bind(&run.run_id).fetch_all(&mut *connection).await.db()?;
    if !rows.is_empty() {
        run.input["agent_work_updates"] = serde_json::Value::Array(
            rows.into_iter()
                .map(|row| serde_json::from_str(&row))
                .collect::<Result<_, _>>()?,
        );
    }
    Ok(())
}

/// Tool claims and this update use the same writer lock. An issued call (including
/// one with a saved result awaiting recovery) must keep its original evidence.
async fn retire_unclaimed(
    connection: &mut PgConnection,
    run: &str,
    event: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    let batches = sqlx::query_scalar::<_, String>(
        "UPDATE local_agent_tool_invocations i SET status='failed',version=version+1,
           result_json=$2,error_text='Unissued call superseded by updated request',updated_at_unix_ms=$3
         WHERE run_id=$1 AND status='pending' AND NOT EXISTS
           (SELECT 1 FROM local_agent_tool_results s WHERE s.invocation_id=i.invocation_id)
         RETURNING batch_id"
    ).bind(run).bind(json!({"error_code":"request_updated","executed":false}).to_string())
     .bind(now).fetch_all(&mut *connection).await.db()?;
    if let Some(batch) = batches.first() {
        super::tool_store_execution::advance_run_after_tool(
            connection,
            run,
            batch,
            LocalAgentToolStatus::Failed,
            &format!("{event}:superseded"),
            now,
        )
        .await?;
    }
    Ok(())
}
