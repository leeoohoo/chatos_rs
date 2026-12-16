// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{task_callback_display::callback_prefers_english, ClientStorageError, SqliteResultExt};
use chatos_local_agent_protocol::LocalTaskGraphNotificationPolicy;
use serde_json::Value;
use sqlx::{Row, SqliteConnection};

pub(super) struct CallbackSource {
    pub(super) graph_id: String,
    pub(super) task_id: String,
    pub(super) task_title: String,
    pub(super) task_objective: String,
    pub(super) task_status: String,
    pub(super) terminal_run_id: Option<String>,
    pub(super) task_version: u64,
    pub(super) task_updated_at_unix_ms: i64,
    pub(super) conversation_id: String,
    pub(super) turn_id: String,
    pub(super) source_user_message_id: String,
    pub(super) source_run_id: String,
    pub(super) owner_user_id: String,
    pub(super) source_run_input: Value,
    pub(super) prefers_english: bool,
    pub(super) replacement_task_ids: Vec<String>,
    pub(super) cancelled_because_task_id: Option<String>,
    pub(super) schedule_mode: String,
    pub(super) notification_policy: LocalTaskGraphNotificationPolicy,
    pub(super) notification_milestone: bool,
}

pub(super) async fn callback_source(
    connection: &mut SqliteConnection,
    task_id: &str,
) -> Result<Option<CallbackSource>, ClientStorageError> {
    let row = sqlx::query(
        "SELECT g.graph_id, t.task_id, t.title, t.input_json, t.status, t.version, t.terminal_run_id, \
         t.updated_at_unix_ms AS task_updated_at_unix_ms, \
         t.replacement_task_ids_json, t.cancelled_because_task_id, \
         turn.conversation_id, turn.turn_id, turn.user_message_id, turn.run_id AS source_run_id, \
         conversation.owner_user_id, source_run.input_json AS source_run_input_json, \
         message.content_json AS source_message_content, \
         (SELECT COUNT(*) FROM local_tasks graph_task WHERE graph_task.graph_id = g.graph_id) \
           AS graph_task_count \
         FROM local_tasks t \
         JOIN local_task_graphs g ON g.graph_id = t.graph_id \
         JOIN local_conversation_turns turn \
           ON g.source_entity_type = 'conversation_turn' \
          AND turn.turn_id = g.source_entity_id \
         JOIN local_conversations conversation \
           ON conversation.conversation_id = turn.conversation_id \
          AND conversation.owner_user_id = g.owner_user_id \
         JOIN local_agent_runs source_run ON source_run.run_id = turn.run_id \
         JOIN local_conversation_messages message \
           ON message.message_id = turn.user_message_id \
         WHERE t.task_id = ?",
    )
    .bind(task_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    row.map(|row| {
        let source_message_content: String = row.try_get("source_message_content").db()?;
        let source_message_content: Value = serde_json::from_str(&source_message_content)?;
        let task_input_json: String = row.try_get("input_json").db()?;
        let task_input: Value = serde_json::from_str(&task_input_json)?;
        let task_title: String = row.try_get("title").db()?;
        let source_run_input_json: String = row.try_get("source_run_input_json").db()?;
        let replacement_task_ids_json: String = row.try_get("replacement_task_ids_json").db()?;
        let graph_task_count = usize::try_from(row.try_get::<i64, _>("graph_task_count").db()?)
            .map_err(|_| {
                ClientStorageError::InvalidState("invalid graph task count".to_string())
            })?;
        let delivery =
            chatos_local_agent_domain::TaskDeliveryInput::read(&task_input, graph_task_count)
                .map_err(ClientStorageError::InvalidState)?;
        let task_objective = delivery.objective.trim();
        Ok(CallbackSource {
            graph_id: row.try_get("graph_id").db()?,
            task_id: row.try_get("task_id").db()?,
            task_title: task_title.clone(),
            task_objective: task_objective.to_owned(),
            task_status: row.try_get("status").db()?,
            terminal_run_id: row.try_get("terminal_run_id").db()?,
            task_version: u64::try_from(row.try_get::<i64, _>("version").db()?).map_err(|_| {
                ClientStorageError::InvalidState("invalid Task version".to_string())
            })?,
            task_updated_at_unix_ms: row.try_get("task_updated_at_unix_ms").db()?,
            conversation_id: row.try_get("conversation_id").db()?,
            turn_id: row.try_get("turn_id").db()?,
            source_user_message_id: row.try_get("user_message_id").db()?,
            source_run_id: row.try_get("source_run_id").db()?,
            owner_user_id: row.try_get("owner_user_id").db()?,
            source_run_input: serde_json::from_str(&source_run_input_json)?,
            prefers_english: callback_prefers_english(
                &source_message_content,
                &task_title,
                task_objective,
            ),
            replacement_task_ids: serde_json::from_str(&replacement_task_ids_json)?,
            cancelled_because_task_id: row.try_get("cancelled_because_task_id").db()?,
            schedule_mode: delivery.schedule_mode.to_owned(),
            notification_policy: delivery.policy,
            notification_milestone: delivery.milestone,
        })
    })
    .transpose()
}
