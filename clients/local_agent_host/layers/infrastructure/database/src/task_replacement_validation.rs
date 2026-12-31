// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{task_store::SCOPED_TASK_SELECT, ClientStorageError, PgResultExt};
use chatos_local_agent_protocol::{CreateTaskGraphCommand, LocalTaskStatus};
use sqlx::{PgConnection, Row};
use std::collections::HashSet;
use std::str::FromStr;

/// Recheck stop-before-replace under the graph creation write transaction.
/// The earlier application check alone can race a user retry of the old task.
pub(super) async fn validate_stopped_sources(
    connection: &mut PgConnection,
    graph: &CreateTaskGraphCommand,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    if graph.source_entity_type == "agent_direct_message" {
        if graph.tasks.iter().any(|t| {
            t.input.get("supersedes_task_ids").is_some()
                || t.input.get("direct_replacement_versions").is_some()
        }) {
            replace_direct_tasks(connection, graph, now_unix_ms).await?;
        }
        return Ok(());
    }
    let query = format!("{SCOPED_TASK_SELECT} AND t.task_id = $5");
    for task in &graph.tasks {
        let Some(value) = task.input.get("supersedes_task_ids") else {
            continue;
        };
        let ids = value
            .as_array()
            .filter(|ids| ids.len() <= 50)
            .ok_or_else(|| {
                ClientStorageError::InvalidState("invalid supersedes_task_ids".into())
            })?;
        if ids.is_empty() {
            continue;
        }
        let conversation_id = task
            .input
            .get("source_conversation_id")
            .and_then(|value| value.as_str())
            .ok_or_else(|| {
                ClientStorageError::InvalidState("replacement requires conversation context".into())
            })?;
        let mut seen = HashSet::new();
        for value in ids {
            let id = value
                .as_str()
                .filter(|id| !id.trim().is_empty() && seen.insert(*id))
                .ok_or_else(|| {
                    ClientStorageError::InvalidState("invalid superseded task id".into())
                })?;
            let row = sqlx::query(sqlx::AssertSqlSafe(query.clone()))
                .bind(conversation_id)
                .bind(&graph.owner_user_id)
                .bind(&graph.owner_user_id)
                .bind(&graph.owner_user_id)
                .bind(id)
                .fetch_optional(&mut *connection)
                .await
                .db()?
                .ok_or_else(|| ClientStorageError::NotFound(id.into()))?;
            let status: String = row.try_get("status").db()?;
            if !matches!(status.as_str(), "cancelled" | "failed" | "succeeded") {
                return Err(ClientStorageError::Conflict(format!(
                    "superseded task became active again: {id}"
                )));
            }
        }
    }
    Ok(())
}

// Private tasks are single-node graphs. Cancel each run and record its successor
// under the same write transaction as insertion. A stale target rolls back the set.
async fn replace_direct_tasks(
    connection: &mut PgConnection,
    graph: &CreateTaskGraphCommand,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    graph
        .validate_direct_project_task()
        .map_err(ClientStorageError::InvalidState)?;
    let replacement = &graph.tasks[0];
    let targets = graph
        .direct_replacements()
        .map_err(ClientStorageError::InvalidState)?;
    for (index, (id, version)) in targets.into_iter().enumerate() {
        let conflict = || {
            ClientStorageError::Conflict("Private task changed or outside replacement scope".into())
        };
        let row = sqlx::query(
            "SELECT t.input_json, t.active_run_id, t.status FROM local_tasks t \
             JOIN local_task_graphs g ON g.graph_id = t.graph_id \
             WHERE g.owner_user_id = $1 AND g.source_entity_type = 'agent_direct_message' \
               AND g.source_entity_id <> $2 AND t.task_id = $3 AND t.version = $4 \
               AND t.replacement_task_ids_json = '[]' AND t.status IN ('pending','ready','running','blocked') \
             FOR UPDATE OF t",
        ).bind(&graph.owner_user_id).bind(&graph.source_entity_id).bind(id).bind(version as i64)
        .fetch_optional(&mut *connection).await.db()?.ok_or_else(conflict)?;
        let input: serde_json::Value =
            serde_json::from_str(&row.try_get::<String, _>("input_json").db()?)?;
        if [
            "agent_id",
            "agent_direct_room_id",
            "source_conversation_id",
            "project_id",
        ]
        .iter()
        .any(|key| input.get(*key) != replacement.input.get(*key))
        {
            return Err(conflict());
        }
        let status = LocalTaskStatus::from_str(&row.try_get::<String, _>("status").db()?)
            .map_err(ClientStorageError::InvalidState)?;
        super::task_commands::cancel_one_task(
            connection,
            id,
            version,
            status,
            row.try_get("active_run_id").db()?,
            "Superseded by a newer private message",
            std::slice::from_ref(&replacement.task_id),
            None,
            None,
            &format!("{}:replace:{index}", graph.graph_id),
            now_unix_ms,
        )
        .await?;
    }
    Ok(())
}

/// Persists the reverse edge in the same transaction that creates the new
/// Task Graph. `supersedes_task_ids` remains the forward, immutable intent;
/// `replacement_task_ids_json` is the query index on each historical Task.
pub(super) async fn link_replacements(
    connection: &mut PgConnection,
    graph: &CreateTaskGraphCommand,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    // cancel_one_task already recorded these edges. Private chats have their own receipts.
    if graph.source_entity_type == "agent_direct_message" {
        return Ok(());
    }
    for replacement in &graph.tasks {
        let Some(superseded) = replacement
            .input
            .get("supersedes_task_ids")
            .and_then(serde_json::Value::as_array)
        else {
            continue;
        };
        for old_task_id in superseded.iter().filter_map(serde_json::Value::as_str) {
            let row = sqlx::query(
                "SELECT t.replacement_task_ids_json, \
                        COALESCE(payload_field(t.input_json, '$.source_conversation_id'), \
                                 source_turn.conversation_id) AS source_conversation_id \
                 FROM local_tasks t \
                 JOIN local_task_graphs g ON g.graph_id = t.graph_id \
                 LEFT JOIN local_conversation_turns source_turn \
                   ON g.source_entity_type = 'conversation_turn' \
                  AND source_turn.turn_id = g.source_entity_id \
                 WHERE t.task_id = $1 AND g.owner_user_id = $2",
            )
            .bind(old_task_id)
            .bind(&graph.owner_user_id)
            .fetch_optional(&mut *connection)
            .await
            .db()?
            .ok_or_else(|| ClientStorageError::NotFound(old_task_id.to_string()))?;
            let mut ids = serde_json::from_str::<Vec<String>>(
                &row.try_get::<String, _>("replacement_task_ids_json").db()?,
            )?;
            if !ids.iter().any(|id| id == &replacement.task_id) {
                ids.push(replacement.task_id.clone());
                ids.sort();
                sqlx::query(
                    "UPDATE local_tasks SET replacement_task_ids_json = $1, \
                     version = version + 1, updated_at_unix_ms = $2 WHERE task_id = $3",
                )
                .bind(serde_json::to_string(&ids)?)
                .bind(now_unix_ms)
                .bind(old_task_id)
                .execute(&mut *connection)
                .await
                .db()?;
            }
            if let Some(conversation_id) = row
                .try_get::<Option<String>, _>("source_conversation_id")
                .db()?
            {
                let deleted = sqlx::query(
                    "DELETE FROM local_conversation_messages \
                     WHERE conversation_id = $1 \
                       AND payload_field(metadata_json, '$.kind') = 'task_execution_callback' \
                       AND payload_field(metadata_json, '$.task_runner_async.event') = 'task.cancelled' \
                       AND payload_field(metadata_json, '$.task_runner_async.task_id') = $2",
                )
                .bind(&conversation_id)
                .bind(old_task_id)
                .execute(&mut *connection)
                .await
                .db()?;
                if deleted.rows_affected() > 0 {
                    sqlx::query(
                        "UPDATE local_conversations SET version = version + 1, \
                         updated_at_unix_ms = $1 WHERE conversation_id = $2",
                    )
                    .bind(now_unix_ms)
                    .bind(conversation_id)
                    .execute(&mut *connection)
                    .await
                    .db()?;
                }
            }
        }
    }
    Ok(())
}

pub(super) async fn validate_replacement_tasks(
    connection: &mut PgConnection,
    owner_user_id: &str,
    task_id: &str,
    replacement_task_ids: &[String],
) -> Result<(), ClientStorageError> {
    for replacement_task_id in replacement_task_ids {
        if replacement_task_id == task_id {
            return Err(ClientStorageError::InvalidState(
                "a cancelled task cannot replace itself".to_string(),
            ));
        }
        let exists: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM local_tasks task \
             JOIN local_task_graphs graph ON graph.graph_id = task.graph_id \
             WHERE task.task_id = $1 AND graph.owner_user_id = $2",
        )
        .bind(replacement_task_id)
        .bind(owner_user_id)
        .fetch_one(&mut *connection)
        .await
        .db()?;
        if exists != 1 {
            return Err(ClientStorageError::NotFound(replacement_task_id.clone()));
        }
    }
    Ok(())
}
