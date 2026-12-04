// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{task_commands, ClientStorageError, IdempotentCommand, RunTransition, SqliteResultExt};
use chatos_local_agent_protocol::{
    CreateTaskGraphCommand, LocalAgentRunRecord, LocalAgentRunStatus,
};
use serde_json::{json, Value};
use sqlx::{Row, SqliteConnection};

pub(super) fn task_input(row: &sqlx::sqlite::SqliteRow) -> Result<Value, ClientStorageError> {
    let mut input: Value = serde_json::from_str(&row.try_get::<String, _>("input_json").db()?)?;
    if let Some(object) = input.as_object_mut() {
        object.remove("followup_review_state");
        if let Some(state) = row
            .try_get::<Option<String>, _>("followup_review_state")
            .db()?
        {
            if state == "held" {
                object.insert("followup_review_state".into(), Value::String(state));
            }
        }
    }
    Ok(input)
}

pub(super) async fn begin_review(
    connection: &mut SqliteConnection,
    conversation_id: &str,
    run_id: &str,
    message_id: &str,
    now: i64,
) -> Result<(), ClientStorageError> {
    // A new message replaces advisory candidates. Explicit holds survive until an
    // actual decision releases them, even when the next message only asks for status.
    sqlx::query(
        "DELETE FROM local_task_followup_reviews WHERE conversation_id = ?
         AND (state <> 'held' OR NOT EXISTS (
            SELECT 1 FROM local_tasks t WHERE t.task_id = local_task_followup_reviews.task_id
              AND t.status IN ('pending','ready','running')
         ))",
    )
    .bind(conversation_id)
    .execute(&mut *connection)
    .await
    .db()?;
    // Exact conversation scope, not every conversation bound to the same project.
    let tasks: Vec<String> = sqlx::query_scalar(
        "SELECT t.task_id FROM local_tasks t \
         JOIN local_task_graphs g ON g.graph_id = t.graph_id \
         JOIN local_conversation_turns source ON g.source_entity_type = 'conversation_turn' \
           AND source.turn_id = g.source_entity_id \
         WHERE source.conversation_id = ? AND t.status IN ('pending','ready','running') LIMIT 501",
    )
    .bind(conversation_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    if tasks.len() > 500 {
        return Err(ClientStorageError::Conflict(
            "too many active tasks for one follow-up review".into(),
        ));
    }
    for task_id in tasks {
        sqlx::query(
            "INSERT INTO local_task_followup_reviews(task_id, conversation_id, main_chat_run_id, \
             review_message_id, state, updated_at_unix_ms) VALUES(?,?,?,?,'pending',?) \
             ON CONFLICT(task_id) DO UPDATE SET main_chat_run_id = excluded.main_chat_run_id, \
             review_message_id = excluded.review_message_id, \
             state = CASE WHEN local_task_followup_reviews.state = 'held' THEN 'held' ELSE 'pending' END, \
             decision_action = NULL, \
             updated_at_unix_ms = excluded.updated_at_unix_ms",
        )
        .bind(&task_id)
        .bind(conversation_id)
        .bind(run_id)
        .bind(message_id)
        .bind(now)
        .execute(&mut *connection)
        .await
        .db()?;
    }
    Ok(())
}

pub(super) async fn attach_context(
    connection: &mut SqliteConnection,
    run: &mut LocalAgentRunRecord,
) -> Result<(), ClientStorageError> {
    if run.profile_key != "main_chat" {
        return Ok(());
    }
    let rows = sqlx::query(
        "SELECT f.review_message_id, f.state, f.reason, f.decision_action, \
                t.task_id, t.title, t.input_json, t.status \
         FROM local_task_followup_reviews f JOIN local_tasks t ON t.task_id = f.task_id \
         WHERE f.main_chat_run_id = ? ORDER BY t.task_id",
    )
    .bind(&run.run_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    if rows.is_empty() {
        return Ok(());
    }
    let mut tasks = Vec::new();
    let mut pending = false;
    let mut replacement_pending = false;
    let mut review_message_id = String::new();
    for row in rows {
        let state: String = row.try_get("state").db()?;
        let decision_action: Option<String> = row.try_get("decision_action").db()?;
        let needs_decision = state == "pending" || (state == "held" && decision_action.is_none());
        pending |= needs_decision;
        replacement_pending |= state == "held" && decision_action.as_deref() == Some("replace");
        review_message_id = row.try_get("review_message_id").db()?;
        let input: Value = serde_json::from_str(&row.try_get::<String, _>("input_json").db()?)?;
        tasks.push(json!({
            "task_id": row.try_get::<String, _>("task_id").db()?,
            "title": row.try_get::<String, _>("title").db()?,
            "status": row.try_get::<String, _>("status").db()?,
            "review_state": state, "needs_decision": needs_decision, "decision_action": decision_action,
            "reason": row.try_get::<Option<String>, _>("reason").db()?,
            "objective": input.get("objective"), "description": input.get("description"),
        }));
    }
    run.input["task_followup_review"] = json!({
        "type": "task_followup_review", "review_message_id": review_message_id,
        "pending": pending, "replacement_pending": replacement_pending, "tasks": tasks,
    });
    Ok(())
}

pub(super) async fn guard_final(
    connection: &mut SqliteConnection,
    transition: &RunTransition,
) -> Result<RunTransition, ClientStorageError> {
    let mut effective = transition.clone();
    if !matches!(
        transition.next_status,
        LocalAgentRunStatus::Succeeded | LocalAgentRunStatus::NeedsReview
    ) {
        return Ok(effective);
    }
    let count: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM local_task_followup_reviews WHERE main_chat_run_id = ? \
         AND state = 'held' AND decision_action = 'replace'",
    )
    .bind(&transition.run_id)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    if count > 0 {
        // Fail closed, with a real assistant error bubble rather than a false success.
        effective.next_status = LocalAgentRunStatus::Failed;
        effective.terminal_outcome = Some(json!({"error":
            "本轮已选择替换旧任务，但替换任务尚未创建。"
        }));
        effective.event_type = "task_replacement_required".into();
        effective.event_payload = json!({
            "pending_replacement_count": count,
            "attempted_status": transition.next_status.as_str(),
        });
    }
    Ok(effective)
}

/// Stop only the held Tasks selected by this graph and this review message.
/// The graph insert and replacement links share this write transaction.
pub(super) async fn cancel_replaced_tasks(
    connection: &mut SqliteConnection,
    graph: &CreateTaskGraphCommand,
    now: i64,
) -> Result<(), ClientStorageError> {
    if graph.source_entity_type != "conversation_turn" {
        return Ok(());
    }
    let mut requested = std::collections::HashMap::new();
    for task in &graph.tasks {
        if let Some(ids) = task.input["supersedes_task_ids"].as_array() {
            let review_message_id = task.input["followup_message_id"].as_str();
            for id in ids.iter().filter_map(Value::as_str) {
                if let Some(previous) = requested.insert(id, review_message_id) {
                    if previous != review_message_id {
                        return Err(ClientStorageError::Conflict(
                            format!("replacement requests use different review messages: {id}"),
                        ));
                    }
                }
            }
        }
    }
    if requested.is_empty() {
        return Ok(());
    }
    let rows = sqlx::query(
        "SELECT f.task_id, f.reason, f.review_message_id, f.decision_action, t.status,
                source.run_id = f.main_chat_run_id AS current_run
         FROM local_task_followup_reviews f
         JOIN local_tasks t ON t.task_id = f.task_id
         JOIN local_conversation_turns source ON source.conversation_id = f.conversation_id
         JOIN local_conversations c ON c.conversation_id = source.conversation_id
         WHERE source.turn_id = ? AND c.owner_user_id = ? AND f.state = 'held'
         ORDER BY f.task_id",
    )
    .bind(&graph.source_entity_id)
    .bind(&graph.owner_user_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    for row in rows {
        let task_id: String = row.try_get("task_id").db()?;
        let Some(requested_message) = requested.get(task_id.as_str()) else {
            continue;
        };
        let active_message: String = row.try_get("review_message_id").db()?;
        let action: Option<String> = row.try_get("decision_action").db()?;
        if !row.try_get::<bool, _>("current_run").db()?
            || *requested_message != Some(active_message.as_str())
            || action.as_deref() != Some("replace")
        {
            return Err(ClientStorageError::Conflict(
                format!("task is held without a current replacement decision: {task_id}"),
            ));
        }
        let status: String = row.try_get("status").db()?;
        let already_finished = matches!(status.as_str(), "succeeded" | "failed" | "cancelled");
        if !already_finished {
            let reason = row
                .try_get::<Option<String>, _>("reason")
                .db()?
                .unwrap_or_else(|| "replaced by the user's latest request".to_string());
            let command = IdempotentCommand {
                command_id: format!("replace:{}:{task_id}", graph.graph_id),
                request_fingerprint: graph.graph_id.clone(),
                persist_receipt: false,
            };
            task_commands::cancel_task(
                connection,
                &command,
                &graph.owner_user_id,
                &task_id,
                None,
                &reason,
                &[],
                &format!("followup-replace:{}:{task_id}", graph.graph_id),
                now,
            )
            .await?;
        }
        let review_state = if already_finished && status != "cancelled" {
            "released"
        } else {
            "cancelled"
        };
        sqlx::query(
            "UPDATE local_task_followup_reviews SET state = ?, \
             updated_at_unix_ms = ? WHERE task_id = ? AND decision_action = 'replace'",
        )
        .bind(review_state)
        .bind(now)
        .bind(&task_id)
        .execute(&mut *connection)
        .await
        .db()?;
    }
    Ok(())
}
