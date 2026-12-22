// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    decode_run, run_commands, run_record::decode_event, ClientStorageError, IdempotentCommand,
    PgResultExt, PostgresClientStorage, RUN_SELECT,
};
use chatos_local_agent_protocol::{
    LocalAgentEventPayloadMode, LocalAgentEventRecord, LocalAgentRunRecord, LocalAgentRunStatus,
};
use serde_json::Value;
use sqlx::PgConnection;

pub(super) async fn get_run(
    storage: &PostgresClientStorage,
    owner_user_id: &str,
    run_id: &str,
) -> Result<Option<LocalAgentRunRecord>, ClientStorageError> {
    let mut connection = storage.pool.acquire().await.db()?;
    fetch_run(&mut connection, owner_user_id, run_id).await
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn renew_claim(
    storage: &PostgresClientStorage,
    owner_user_id: &str,
    run_id: &str,
    claim_token: &str,
    expected_version: u64,
    now_unix_ms: i64,
    claim_until_unix_ms: i64,
) -> Result<bool, ClientStorageError> {
    let queued = std::time::Instant::now();
    let mut connection = storage.acquire_write().await?;
    let elapsed = queued.elapsed().as_millis() as i64;
    let updated = sqlx::query(
        "UPDATE local_agent_runs SET claim_until_unix_ms = GREATEST(claim_until_unix_ms, $1) \
         WHERE run_id = $2 AND owner_user_id = $3 AND status = 'model_running' \
         AND version = $4 AND claim_token = $5 AND claim_until_unix_ms > $6",
    )
    .bind(claim_until_unix_ms.saturating_add(elapsed))
    .bind(run_id)
    .bind(owner_user_id)
    .bind(expected_version as i64)
    .bind(claim_token)
    .bind(now_unix_ms.saturating_add(elapsed))
    .execute(&mut *connection)
    .await
    .db()?;
    Ok(updated.rows_affected() == 1)
}

async fn fetch_run(
    connection: &mut PgConnection,
    owner_user_id: &str,
    run_id: &str,
) -> Result<Option<LocalAgentRunRecord>, ClientStorageError> {
    sqlx::query(sqlx::AssertSqlSafe(format!(
        "{RUN_SELECT} AND owner_user_id = $2"
    )))
    .bind(run_id)
    .bind(owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .map(decode_run)
    .transpose()
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn resume_run(
    storage: &PostgresClientStorage,
    command: &IdempotentCommand,
    owner_user_id: &str,
    run_id: &str,
    expected_version: u64,
    expected_status: LocalAgentRunStatus,
    continuation_input: &Value,
    event_id: &str,
    now_unix_ms: i64,
) -> Result<LocalAgentRunRecord, ClientStorageError> {
    let mut connection = storage.acquire_write().await.db()?;
    PostgresClientStorage::begin_write(&mut connection)
        .await
        .db()?;
    let result = async {
        let current = fetch_run(&mut connection, owner_user_id, run_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(run_id.to_string()))?;
        if let Some(replay) = PostgresClientStorage::replay(&mut connection, command)
            .await
            .db()?
        {
            return Ok(replay);
        }
        if expected_status == LocalAgentRunStatus::WaitingUser {
            super::requirement_survey_store::reject_resume_with_open_survey(
                &mut connection,
                run_id,
            )
            .await?;
        }
        let requested = continuation_input;
        let continuation_input =
            super::run_continuation::for_resume(&mut connection, &current, continuation_input)
                .await?;
        let updated = sqlx::query(
            "UPDATE local_agent_runs SET status = 'continuation_ready', \
             version = version + 1, continuation_input_json = $1, updated_at_unix_ms = $2 \
             WHERE run_id = $3 AND owner_user_id = $4 AND status = $5 AND version = $6",
        )
        .bind(serde_json::to_string(&continuation_input)?)
        .bind(now_unix_ms)
        .bind(run_id)
        .bind(owner_user_id)
        .bind(expected_status.as_str())
        .bind(expected_version as i64)
        .execute(&mut *connection)
        .await
        .db()?;
        if updated.rows_affected() != 1 {
            return Err(ClientStorageError::Conflict(format!(
                "run status or version changed while resuming: {run_id}"
            )));
        }
        super::project_history_write::write_reply_on_resume(
            &mut connection,
            &current,
            requested,
            now_unix_ms,
        )
        .await?;
        PostgresClientStorage::insert_event(
            &mut connection,
            event_id,
            run_id,
            "run_resumed",
            &continuation_input,
            now_unix_ms,
        )
        .await
        .db()?;
        let run = fetch_run(&mut connection, owner_user_id, run_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(run_id.to_string()))?;
        PostgresClientStorage::record_receipt(&mut connection, command, &run, now_unix_ms)
            .await
            .db()?;
        Ok(run)
    }
    .await;
    PostgresClientStorage::finish_write(&mut connection, result).await
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn cancel_run(
    storage: &PostgresClientStorage,
    command: &IdempotentCommand,
    owner_user_id: &str,
    run_id: &str,
    expected_version: Option<u64>,
    reason: &str,
    event_id: &str,
    now_unix_ms: i64,
) -> Result<LocalAgentRunRecord, ClientStorageError> {
    let mut connection = storage.acquire_write().await.db()?;
    PostgresClientStorage::begin_write(&mut connection)
        .await
        .db()?;
    let result = async {
        fetch_run(&mut connection, owner_user_id, run_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(run_id.to_string()))?;
        if let Some(replay) = PostgresClientStorage::replay(&mut connection, command)
            .await
            .db()?
        {
            return Ok(replay);
        }
        let run = run_commands::cancel_run_on(
            &mut connection,
            run_id,
            expected_version,
            reason,
            event_id,
            now_unix_ms,
        )
        .await?;
        PostgresClientStorage::record_receipt(&mut connection, command, &run, now_unix_ms)
            .await
            .db()?;
        Ok(run)
    }
    .await;
    PostgresClientStorage::finish_write(&mut connection, result).await
}

pub(super) async fn list_events(
    storage: &PostgresClientStorage,
    owner_user_id: &str,
    after_cursor: i64,
    limit: u32,
    run_id: Option<&str>,
    event_type: Option<&str>,
    newest_first: bool,
    payload_mode: LocalAgentEventPayloadMode,
) -> Result<Vec<LocalAgentEventRecord>, ClientStorageError> {
    let mut connection = storage.pool.acquire().await.db()?;
    let routing = payload_mode == LocalAgentEventPayloadMode::Routing;
    let payload_mode = match payload_mode {
        LocalAgentEventPayloadMode::Full => 3_i64,
        LocalAgentEventPayloadMode::Process => 2_i64,
        LocalAgentEventPayloadMode::Routing => 1_i64,
        LocalAgentEventPayloadMode::None => 0_i64,
    };
    // Use the same bounded projection for both cursor and single-Run pages.
    // Unfiltered cursor scans keep their owner-scoped EXISTS query and only
    // consult Run input when an event does not carry its own routing fields.
    const RUN_ROUTE: &str = "CASE \
        WHEN payload_kind(r.input_json, '$.conversation_id') = 'string' THEN \
          json_build_object('conversation_id', payload_field(r.input_json, '$.conversation_id')) \
        WHEN r.owner_entity_type = 'task' \
          AND payload_kind(r.input_json, '$.source_conversation_id') = 'string' \
          AND payload_kind(r.input_json, '$.source_turn_id') = 'string' THEN \
          json_build_object('conversation_id', payload_field(r.input_json, '$.source_conversation_id'), \
                      'task_turn_id', payload_field(r.input_json, '$.source_turn_id')) \
        WHEN payload_kind(r.input_json, '$.source_conversation_id') = 'string' THEN \
          json_build_object('conversation_id', payload_field(r.input_json, '$.source_conversation_id')) \
        ELSE 'null' END";
    let fallback = if run_id.is_some() {
        RUN_ROUTE.to_owned()
    } else {
        format!(
            "COALESCE((SELECT {RUN_ROUTE} FROM local_agent_runs r \
             WHERE r.run_id = e.run_id AND r.owner_user_id = ?), 'null')"
        )
    };
    let select = format!(
            "SELECT e.cursor, e.event_id, e.run_id, e.event_type, \
             CASE ? WHEN 3 THEN e.payload_json::json WHEN 2 THEN \
               CASE WHEN e.event_type = 'tool_batch_requested' THEN \
                 json_build_object('tool_calls', COALESCE((SELECT json_agg(\
                   json_build_object('call_id', substr(payload_field(tool_call.value, '$.call_id'), 1, 128), \
                     'tool_name', substr(payload_field(tool_call.value, '$.tool_name'), 1, 128))) \
                   FROM (SELECT value FROM payload_items(e.payload_json, '$.tool_calls') LIMIT 32) \
                     AS tool_call), '[]')) \
               ELSE json_build_object(\
                 'call_id', substr(payload_field(e.payload_json, '$.call_id'), 1, 128), \
                 'status', substr(payload_field(e.payload_json, '$.status'), 1, 64), \
                 'phase', CASE WHEN e.event_type = 'model_transport_phase' \
                   THEN substr(payload_field(e.payload_json, '$.phase'), 1, 64) ELSE NULL END, \
                 'run_version', CASE WHEN e.event_type IN (\
                   'model_request_dispatched', 'model_response_saved', 'model_transport_phase', 'run_claimed') \
                   THEN e.payload_json::json -> 'run_version' ELSE NULL END, \
                 'resume_saved_response', CASE WHEN e.event_type IN ('run_claimed', 'claim_expired_requeued') \
                   THEN COALESCE(e.payload_json::json -> 'resume_saved_response', 'false') ELSE NULL END, \
                 'reason', CASE WHEN payload_kind(e.payload_json, '$.reason') = 'string' \
                   THEN substr(payload_field(e.payload_json, '$.reason'), 1, 4000) ELSE NULL END, \
                 'error', CASE WHEN payload_kind(e.payload_json, '$.error') = 'string' \
                   THEN substr(payload_field(e.payload_json, '$.error'), 1, 4000) ELSE NULL END) END \
             WHEN 1 THEN \
               CASE \
                 WHEN payload_kind(e.payload_json, '$.conversation_id') = 'string' \
                   AND payload_kind(e.payload_json, '$.turn_id') = 'string' THEN \
                   json_build_object('conversation_id', \
                     payload_field(e.payload_json, '$.conversation_id'), \
                     'turn_id', payload_field(e.payload_json, '$.turn_id')) \
                 WHEN payload_kind(e.payload_json, '$.conversation_id') = 'string' THEN \
                   json_build_object('conversation_id', payload_field(e.payload_json, '$.conversation_id')) \
                 WHEN payload_kind(e.payload_json, '$.source_conversation_id') = 'string' THEN \
                   json_build_object('conversation_id', \
                     payload_field(e.payload_json, '$.source_conversation_id')) \
                 ELSE {fallback} END \
               ELSE 'null' END::text AS payload_json, \
             e.created_at_unix_ms FROM local_agent_events e"
    );
    let rows = if let Some(run_id) = run_id {
        let event_type_filter = if event_type.is_some() {
            " AND e.event_type = ?"
        } else {
            ""
        };
        let order = if newest_first { "DESC" } else { "ASC" };
        let sql = format!(
            "{select} \
             INNER JOIN local_agent_runs r ON r.run_id = e.run_id \
             WHERE r.owner_user_id = ? AND e.cursor > ? AND e.run_id = ? \
             {event_type_filter} ORDER BY e.cursor {order} LIMIT ?"
        );
        let mut query = sqlx::query(sqlx::AssertSqlSafe(crate::schema::number_parameters(&sql)))
            .bind(payload_mode)
            .bind(owner_user_id)
            .bind(after_cursor)
            .bind(run_id);
        if let Some(event_type) = event_type {
            query = query.bind(event_type);
        }
        query
            .bind(i64::from(limit))
            .fetch_all(&mut *connection)
            .await
            .db()?
    } else {
        let sql = format!(
            "{select} WHERE e.cursor > ? \
             AND EXISTS (SELECT 1 FROM local_agent_runs r \
               WHERE r.run_id = e.run_id AND r.owner_user_id = ?) \
             ORDER BY e.cursor LIMIT ?"
        );
        sqlx::query(sqlx::AssertSqlSafe(crate::schema::number_parameters(&sql)))
            .bind(payload_mode)
            .bind(owner_user_id)
            .bind(after_cursor)
            .bind(owner_user_id)
            .bind(i64::from(limit))
            .fetch_all(&mut *connection)
            .await
            .db()?
    };
    let mut events = rows
        .into_iter()
        .map(decode_event)
        .collect::<Result<Vec<_>, _>>()?;
    if routing && !events.is_empty() {
        resolve_conversation_routes(&mut connection, owner_user_id, &mut events).await?;
    }
    Ok(events)
}

// A routing page is already filtered by Run owner. Look up its conversation
// versions and missing main-Run links in one indexed query. A Task's source
// Turn is a separate hint and cannot stand in for a main-Run association.
async fn resolve_conversation_routes(
    connection: &mut PgConnection,
    owner: &str,
    events: &mut [LocalAgentEventRecord],
) -> Result<(), ClientStorageError> {
    let keys = events
        .iter()
        .map(|event| {
            let conversation = event.payload["conversation_id"].as_str();
            let needs_turn = conversation.is_none()
                || (event.payload["task_turn_id"].as_str().is_none()
                    && (event.payload["turn_id"].as_str().is_none()
                        || chatos_local_agent_domain::conversation_events::conversation_change(
                            &event.event_type,
                        ) != "writeback"));
            (conversation, needs_turn.then_some(event.run_id.as_str()))
        })
        .collect::<Vec<_>>();
    let routes = sqlx::query_as::<_, (i64, String, i64, Option<String>)>(
        "SELECT page.key, c.conversation_id, c.version, \
             CASE WHEN t.conversation_id = c.conversation_id THEN t.turn_id END \
         FROM payload_items($1) page \
         LEFT JOIN local_conversation_turns t ON t.run_id = (page.value::json ->> 1) \
         CROSS JOIN local_conversations c \
         WHERE c.conversation_id = COALESCE((page.value::json ->> 0), t.conversation_id) \
           AND c.owner_user_id = $2",
    )
    .bind(serde_json::to_string(&keys)?)
    .bind(owner)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    for (index, conversation, version, turn) in routes {
        let event = &mut events[index as usize];
        event.payload["conversation_id"] = Value::String(conversation);
        event.payload["conversation_version"] = Value::from(version);
        if let Some(turn) = turn {
            event.payload["run_turn_id"] = Value::String(turn);
        }
    }
    Ok(())
}

pub(super) async fn latest_event_cursor(
    storage: &PostgresClientStorage,
    owner_user_id: &str,
) -> Result<i64, ClientStorageError> {
    let mut connection = storage.pool.acquire().await.db()?;
    Ok(sqlx::query_scalar::<_, Option<i64>>(
        "SELECT MAX(e.cursor) FROM local_agent_events e \
         INNER JOIN local_agent_runs r ON r.run_id = e.run_id \
         WHERE r.owner_user_id = $1",
    )
    .bind(owner_user_id)
    .fetch_one(&mut *connection)
    .await
    .db()?
    .unwrap_or(0))
}

pub(super) async fn list_events_unscoped(
    storage: &PostgresClientStorage,
    after_cursor: i64,
    limit: u32,
    run_id: Option<&str>,
) -> Result<Vec<LocalAgentEventRecord>, ClientStorageError> {
    let mut connection = storage.pool.acquire().await.db()?;
    let rows = if let Some(run_id) = run_id {
        sqlx::query(
            "SELECT cursor, event_id, run_id, event_type, payload_json, created_at_unix_ms \
             FROM local_agent_events WHERE cursor > $1 AND run_id = $2 ORDER BY cursor LIMIT $3",
        )
        .bind(after_cursor)
        .bind(run_id)
        .bind(i64::from(limit))
        .fetch_all(&mut *connection)
        .await
        .db()?
    } else {
        sqlx::query(
            "SELECT cursor, event_id, run_id, event_type, payload_json, created_at_unix_ms \
             FROM local_agent_events WHERE cursor > $1 ORDER BY cursor LIMIT $2",
        )
        .bind(after_cursor)
        .bind(i64::from(limit))
        .fetch_all(&mut *connection)
        .await
        .db()?
    };
    rows.into_iter().map(decode_event).collect()
}
